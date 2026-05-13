#!/usr/bin/env bash
# =============================================================================
# deps.sh — Universal Vulnerable Dependency Services Installer
# Installs 20 common sysadmin services in vulnerable / misconfigured states.
# Runs safely on ANY range machine: performs a multi-factor conflict check
# before each install to avoid overwriting the primary application service
# that was deployed by mainappsetup.sh on this machine.
#
# Conflict detection checks (in order) before each service:
#   1. apt package already installed  (dpkg -l)
#   2. systemd service already active (systemctl is-active)
#   3. Binary already present in PATH (command -v)
#   4. Target TCP/UDP port already bound (ss -tlnp / ss -ulnp)
#
# Services installed (all vulnerable / misconfigured):
#   01. openssh-server  — PermitRootLogin yes, weak ciphers, no brute-force limit
#   02. vsftpd          — Anonymous FTP with upload/mkdir rights
#   03. proftpd         — Port 2121, mod_copy CPFR/CPTO without auth (CVE-2015-3306)
#   04. samba           — Public writable share, SMB signing disabled, SMBv1 enabled
#   05. nfs-kernel-server — no_root_squash world-accessible export
#   06. mysql-server    — Root with no password, remote root allowed, local-infile on
#   07. redis-server    — No requirepass, bound to 0.0.0.0, protected-mode off
#   08. postgresql      — Trust authentication, remote connections allowed
#   09. mongodb-org     — No auth, bindIp 0.0.0.0
#   10. memcached       — UDP port 11211 exposed, bound to 0.0.0.0
#   11. postfix         — Open relay (mynetworks 0.0.0.0/0), VRFY enabled, no TLS
#   12. dovecot         — Plaintext IMAP/POP3, no SSL enforcement
#   13. snmpd           — rocommunity 'public' + rwcommunity 'private' on all interfaces
#   14. rsync daemon    — Anonymous read/write module, no auth secrets
#   15. apache2 (apt)   — Default creds surface, mod_cgi, Indexes — skipped if port 80 in use
#   16. tomcat9         — admin/admin, tomcat/tomcat, root/root credentials in manager
#   17. cups            — Print admin interface exposed to all hosts
#   18. bind9           — Open recursion, zone transfer from any host, DNSSEC off
#   19. squid           — Open HTTP proxy, no ACL restrictions
#   20. telnetd         — Plain telnet on port 23 via openbsd-inetd
#
# OS   : Ubuntu 22.04 LTS
# Log  : /var/log/deps-install.log
# =============================================================================

# No -e: one failed service should not abort the whole installer
set -uo pipefail

LOG_FILE="/var/log/deps-install.log"
exec > >(tee -a "${LOG_FILE}") 2>&1
echo "[$(date '+%F %T')] ===== deps.sh Started ====="

[[ $EUID -ne 0 ]] && { echo "[ERROR] Run as root."; exit 1; }

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl gnupg


# =============================================================================
# CONFLICT DETECTION HELPER
#
# Usage: should_skip LABEL PKG SVC PORT BINARY
#   LABEL  : human-readable name for log output
#   PKG    : apt package name  (pass "" to skip)
#   SVC    : systemd unit name (pass "" to skip)
#   PORT   : TCP port number   (pass 0 to skip port check)
#   BINARY : binary name       (pass "" to skip)
#
# Returns 0 → SKIP (conflict detected)
# Returns 1 → PROCEED (no conflict found)
# =============================================================================
should_skip() {
    local label="${1:-}"
    local pkg="${2:-}"
    local svc="${3:-}"
    local port="${4:-0}"
    local binary="${5:-}"

    # 1. Package check
    if [[ -n "$pkg" ]] && dpkg -l "$pkg" 2>/dev/null | grep -q "^ii"; then
        echo "[SKIP] ${label}: apt package '${pkg}' is already installed."
        return 0
    fi

    # 2. Service check
    if [[ -n "$svc" ]] && systemctl is-active --quiet "$svc" 2>/dev/null; then
        echo "[SKIP] ${label}: systemd service '${svc}' is already active."
        return 0
    fi

    # 3. Binary check
    if [[ -n "$binary" ]] && command -v "$binary" &>/dev/null; then
        echo "[SKIP] ${label}: binary '${binary}' already found at $(command -v "$binary")."
        return 0
    fi

    # 4. Port check (TCP + UDP)
    if [[ "$port" -ne 0 ]]; then
        if ss -tlnp 2>/dev/null | grep -qE ":${port}[[:space:]]" || \
           ss -ulnp 2>/dev/null | grep -qE ":${port}[[:space:]]"; then
            echo "[SKIP] ${label}: port ${port} is already bound on this host."
            return 0
        fi
    fi

    return 1  # No conflict — safe to install
}


# =============================================================================
# 01. OpenSSH Server — Weak cipher suite, PermitRootLogin yes
# =============================================================================
install_openssh() {
    should_skip "OpenSSH Server" "openssh-server" "ssh" "22" "sshd" && return 0

    echo "[*] [01/20] openssh-server — weak config..."
    apt-get install -y -qq openssh-server

    cp /etc/ssh/sshd_config /etc/ssh/sshd_config.bak 2>/dev/null || true

    cat > /etc/ssh/sshd_config << 'EOF'
Port 22
Protocol 2
HostKey /etc/ssh/ssh_host_rsa_key
HostKey /etc/ssh/ssh_host_ecdsa_key
HostKey /etc/ssh/ssh_host_ed25519_key

# Intentionally weak / insecure settings
PermitRootLogin yes
PasswordAuthentication yes
PermitEmptyPasswords yes
ChallengeResponseAuthentication no
UsePAM yes
X11Forwarding yes
PrintMotd no
AcceptEnv LANG LC_*
Subsystem sftp /usr/lib/openssh/sftp-server

# Legacy weak ciphers and MACs
Ciphers aes128-cbc,3des-cbc,aes192-cbc,aes256-cbc,aes128-ctr,aes192-ctr,aes256-ctr
MACs hmac-md5,hmac-sha1,hmac-sha2-256,hmac-sha2-512
KexAlgorithms diffie-hellman-group1-sha1,diffie-hellman-group14-sha1,ecdh-sha2-nistp256

# No brute-force protection
MaxAuthTries 100
MaxSessions 50
LoginGraceTime 120
EOF

    systemctl restart ssh
    echo "[OK] openssh-server — PermitRootLogin yes, weak ciphers, MaxAuthTries 100."
}


# =============================================================================
# 02. vsftpd — Anonymous upload enabled, no SSL
# FIX: vsftpd has a hard internal check: the anonymous root (/var/ftp) must
# NOT be writable by the ftp user or vsftpd refuses to honour
# anon_upload_enable and may fail to start cleanly.
# Solution: /var/ftp stays root:root 755; only /var/ftp/pub is ftp:ftp 777.
# =============================================================================
install_vsftpd() {
    should_skip "vsftpd" "vsftpd" "vsftpd" "21" "vsftpd" && return 0

    echo "[*] [02/20] vsftpd — anonymous FTP with upload..."
    apt-get install -y -qq vsftpd

    cp /etc/vsftpd.conf /etc/vsftpd.conf.bak 2>/dev/null || true

    cat > /etc/vsftpd.conf << 'EOF'
listen=YES
listen_ipv6=NO
# FIX: Ubuntu 22.04 vsftpd unit uses Type=simple — vsftpd must NOT fork to
# background or systemd sees the parent PID exit and immediately stops the
# service. background=NO keeps it in the foreground as Type=simple expects.
background=NO
anonymous_enable=YES
local_enable=YES
write_enable=YES
anon_upload_enable=YES
anon_mkdir_write_enable=YES
anon_other_write_enable=YES
local_umask=022
dirmessage_enable=YES
use_localtime=YES
xferlog_enable=YES
connect_from_port_20=YES
ftpd_banner=FTP Server Ready
chroot_local_user=NO
secure_chroot_dir=/var/run/vsftpd/empty
pam_service_name=vsftpd
ssl_enable=NO
EOF

    # FIX: /var/ftp must be owned by root and NOT world-writable.
    # vsftpd performs a security check and will refuse anon uploads if the
    # anonymous root itself is writable by the ftp user.
    # Only the upload subdirectory (/var/ftp/pub) should be writable.
    mkdir -p /var/ftp/pub
    chown root:root /var/ftp
    chmod 755 /var/ftp
    chmod 777 /var/ftp/pub
    chown ftp:ftp /var/ftp/pub

    # FIX: unmask before enabling — a previously failed or conflicted install
    # can leave vsftpd masked, which prevents enable/start from working at all.
    systemctl unmask vsftpd --quiet 2>/dev/null || true
    systemctl enable vsftpd --quiet
    systemctl restart vsftpd
    echo "[OK] vsftpd — anonymous upload on port 21, no SSL."
}


# =============================================================================
# 03. ProFTPD — Port 2121, mod_copy enabled (CVE-2015-3306 style)
# Uses port 2121 to avoid collision with vsftpd on 21
# FIX: Added explicit ModulePath so LoadModule mod_copy.c can resolve the
# DSO at /usr/lib/proftpd/. Without ModulePath the directive silently
# fails on Ubuntu 22.04 and proftpd refuses to start.
# FIX: Added 'id -u ftp' guard to create the ftp system user if it does not
# yet exist (e.g. when proftpd-basic is installed before vsftpd).
# =============================================================================
install_proftpd() {
    should_skip "ProFTPD" "proftpd" "proftpd" "2121" "proftpd" && return 0

    echo "[*] [03/20] proftpd — mod_copy on port 2121..."
    apt-get install -y -qq proftpd-basic

    # Ensure the ftp system user exists (vsftpd normally creates it; guard
    # against the case where proftpd is installed first or alone).
    if ! id -u ftp &>/dev/null; then
        useradd -r -d /var/ftp -s /usr/sbin/nologin ftp 2>/dev/null || true
    fi

    mkdir -p /var/ftp
    chown root:root /var/ftp
    chmod 755 /var/ftp

    cat > /etc/proftpd/proftpd.conf << 'EOF'
ServerName          "File Transfer Service"
ServerType          standalone
DefaultServer       on
Port                2121
Umask               022
MaxInstances        30
User                nobody
Group               nogroup
DefaultRoot         ~
AllowOverwrite      on

# FIX: ModulePath must be declared before LoadModule so proftpd can locate
# the mod_copy DSO installed by proftpd-basic on Ubuntu 22.04.
ModulePath          /usr/lib/proftpd
# Loading mod_copy.c is sufficient — CPFR/CPTO become available automatically.
# 'AllowCopyMethod' is NOT a valid ProFTPD directive and would crash proftpd.
LoadModule          mod_copy.c

<Anonymous /var/ftp>
    User                ftp
    Group               nogroup
    UserAlias           anonymous ftp
    RequireValidShell   off
    <Limit WRITE>
        AllowAll
    </Limit>
    <Limit READ DIRS>
        AllowAll
    </Limit>
</Anonymous>
EOF

    systemctl enable proftpd --quiet
    systemctl restart proftpd
    echo "[OK] proftpd — mod_copy enabled, anonymous access on port 2121."
}


# =============================================================================
# 04. Samba — World-writable public share, SMB signing off, SMBv1 allowed
# =============================================================================
install_samba() {
    should_skip "Samba" "samba" "smbd" "445" "smbd" && return 0

    echo "[*] [04/20] samba — public share, no auth, SMB signing off..."
    apt-get install -y -qq samba

    cp /etc/samba/smb.conf /etc/samba/smb.conf.bak 2>/dev/null || true

    cat > /etc/samba/smb.conf << 'EOF'
[global]
    workgroup         = WORKGROUP
    server string     = File Server
    netbios name      = FILESERVER
    security          = user
    map to guest      = Bad User
    guest account     = nobody
    dns proxy         = no
    server signing    = disabled
    client signing    = disabled
    min protocol      = NT1
    max protocol      = SMB3

[public]
    path              = /srv/samba/public
    public            = yes
    writable          = yes
    browsable         = yes
    guest ok          = yes
    create mask       = 0777
    directory mask    = 0777
    force user        = nobody
    comment           = Public Share
EOF

    mkdir -p /srv/samba/public
    chmod 0777 /srv/samba/public
    chown nobody:nogroup /srv/samba/public

    systemctl enable smbd  --quiet
    systemctl enable nmbd  --quiet
    systemctl restart smbd
    systemctl restart nmbd
    echo "[OK] samba — /srv/samba/public writable, SMB signing disabled, SMBv1 enabled."
}


# =============================================================================
# 05. NFS Server — no_root_squash export
# =============================================================================
install_nfs() {
    should_skip "NFS" "nfs-kernel-server" "nfs-server" "2049" "rpcbind" && return 0

    echo "[*] [05/20] nfs-kernel-server — no_root_squash export..."

    # FIX: write /etc/exports BEFORE installing so the package postinst (which
    # immediately runs exportfs) does not fail with "can't open /etc/exports".
    mkdir -p /srv/nfs/share
    chmod 0777 /srv/nfs/share
    echo "/srv/nfs/share *(rw,no_root_squash,no_subtree_check,insecure)" > /etc/exports

    apt-get install -y -qq nfs-kernel-server

    systemctl enable nfs-kernel-server --quiet
    systemctl restart nfs-kernel-server
    echo "[OK] nfs-kernel-server — /srv/nfs/share exported with no_root_squash."
}


# =============================================================================
# 06. MySQL Server — root with no password, remote access, local-infile on
# =============================================================================
install_mysql() {
    should_skip "MySQL" "mysql-server" "mysql" "3306" "mysqld" && return 0

    echo "[*] [06/20] mysql-server — no root password, remote root access..."
    apt-get install -y -qq mysql-server

    systemctl enable mysql --quiet
    systemctl start  mysql
    sleep 3

    mysql -u root << 'SQLCMDS'
ALTER USER 'root'@'localhost' IDENTIFIED WITH mysql_native_password BY '';
UPDATE mysql.user SET host='%' WHERE user='root';
GRANT ALL PRIVILEGES ON *.* TO 'root'@'%' WITH GRANT OPTION;
FLUSH PRIVILEGES;
SQLCMDS

    cat >> /etc/mysql/mysql.conf.d/mysqld.cnf << 'EOF'

# Vulnerable configuration additions
bind-address     = 0.0.0.0
skip-name-resolve
local-infile     = 1
secure-file-priv =
EOF

    systemctl restart mysql
    echo "[OK] mysql-server — root/'' on 0.0.0.0:3306, local-infile enabled."
}


# =============================================================================
# 07. Redis Server — No auth, protected-mode off, bound to all interfaces
# =============================================================================
install_redis() {
    should_skip "Redis" "redis-server" "redis-server" "6379" "redis-server" && return 0

    echo "[*] [07/20] redis-server — no auth, public bind..."
    apt-get install -y -qq redis-server

    cp /etc/redis/redis.conf /etc/redis/redis.conf.bak 2>/dev/null || true

    sed -i 's/^bind 127\.0\.0\.1.*/bind 0.0.0.0/'    /etc/redis/redis.conf
    sed -i 's/^protected-mode yes/protected-mode no/' /etc/redis/redis.conf
    sed -i '/^requirepass/d'                           /etc/redis/redis.conf
    sed -i '/^rename-command/d'                        /etc/redis/redis.conf
    # Ensure no stale protected-mode line remains
    grep -q "^protected-mode" /etc/redis/redis.conf || \
        echo "protected-mode no" >> /etc/redis/redis.conf

    systemctl enable redis-server --quiet
    systemctl restart redis-server
    echo "[OK] redis-server — no auth, protected-mode no, bound to 0.0.0.0:6379."
}


# =============================================================================
# 08. PostgreSQL — Trust auth, remote connections allowed
# =============================================================================
install_postgresql() {
    should_skip "PostgreSQL" "postgresql" "postgresql" "5432" "psql" && return 0

    echo "[*] [08/20] postgresql — trust auth, remote access..."
    apt-get install -y -qq postgresql

    systemctl enable postgresql --quiet
    systemctl start  postgresql
    sleep 3

    PG_HBA=$(find /etc/postgresql -name pg_hba.conf  2>/dev/null | head -1)
    PG_CONF=$(find /etc/postgresql -name postgresql.conf 2>/dev/null | head -1)

    if [[ -n "$PG_HBA" ]]; then
        # FIX: overwrite pg_hba.conf entirely instead of sed-patching it.
        # Ubuntu 22.04 uses scram-sha-256 which the old sed regex didn't reliably
        # match, leaving the auth method unchanged and causing PostgreSQL to cycle.
        cat > "$PG_HBA" << 'PGHBA'
# TYPE  DATABASE  USER  ADDRESS       METHOD
local   all       all                 trust
host    all       all   127.0.0.1/32  trust
host    all       all   ::1/128       trust
host    all       all   0.0.0.0/0     trust
PGHBA
    fi

    if [[ -n "$PG_CONF" ]]; then
        sed -i "s/^#*listen_addresses.*/listen_addresses = '*'/" "$PG_CONF"
    fi

    systemctl restart postgresql
    echo "[OK] postgresql — trust auth, remote connections on 0.0.0.0:5432."
}


# =============================================================================
# 09. MongoDB — No authentication, bindIp 0.0.0.0
# FIX: Ubuntu universe 'mongodb' package (4.4-based) used instead of the
# official mongodb-org 6.0. MongoDB 5.0+ requires AVX CPU instructions that
# are absent on most VMs — installing 6.0 causes SIGILL (status=4/ILL) at
# startup. The ubuntu-packaged 4.4 build has no AVX requirement.
# Service name : mongodb.service  (not mongod.service)
# Config       : /etc/mongodb.conf  (legacy key=value format)
# =============================================================================
install_mongodb() {
    should_skip "MongoDB" "mongodb" "mongodb" "27017" "mongod" && return 0

    echo "[*] [09/20] mongodb (ubuntu pkg, no AVX) — no auth, public bind..."
    apt-get install -y -qq mongodb

    # FIX: the ubuntu 4.4 mongodb package on Ubuntu 22.04 ignores the legacy
    # flat key=value format entirely and requires YAML. Using the flat format
    # causes mongod to silently fall back to defaults (bind 127.0.0.1) or
    # fail to start. Switch to YAML; omitting security.authorization means
    # no auth (the default).
    cat > /etc/mongodb.conf << 'EOF'
net:
  bindIp: 0.0.0.0
  port: 27017
storage:
  dbPath: /var/lib/mongodb
systemLog:
  destination: file
  path: /var/log/mongodb/mongodb.log
  logAppend: true
# security.authorization absent = no authentication (default)
EOF

    systemctl enable mongodb --quiet
    systemctl restart mongodb
    echo "[OK] mongodb (4.4, ubuntu pkg) — no auth, bindIp 0.0.0.0:27017."
}


# =============================================================================
# 10. Memcached — UDP port 11211 exposed, bound to all interfaces
# =============================================================================
install_memcached() {
    should_skip "Memcached" "memcached" "memcached" "11211" "memcached" && return 0

    echo "[*] [10/20] memcached — UDP exposed, public bind..."
    apt-get install -y -qq memcached

    sed -i 's/^-l 127\.0\.0\.1/-l 0.0.0.0/' /etc/memcached.conf
    sed -i '/^-U/d' /etc/memcached.conf
    echo "-U 11211" >> /etc/memcached.conf   # enable UDP (DDoS amplification vector)

    systemctl enable memcached --quiet
    systemctl restart memcached
    echo "[OK] memcached — UDP 11211 exposed, bound to 0.0.0.0."
}


# =============================================================================
# 11. Postfix — Open SMTP relay, VRFY enabled, no TLS enforcement
# =============================================================================
install_postfix() {
    should_skip "Postfix" "postfix" "postfix" "25" "postfix" && return 0

    echo "[*] [11/20] postfix — open relay, VRFY enabled..."
    echo "postfix postfix/main_mailer_type string 'Internet Site'" | debconf-set-selections
    echo "postfix postfix/mailname string $(hostname -f)" | debconf-set-selections
    apt-get install -y -qq postfix

    cat >> /etc/postfix/main.cf << 'EOF'

# Vulnerable additions: open relay
mynetworks                   = 0.0.0.0/0
inet_interfaces              = all
smtpd_relay_restrictions     = permit_mynetworks permit_sasl_authenticated defer_unauth_destination
# FIX: smtpd_use_tls is removed — it is not a valid Postfix 3.x parameter and
# causes the master process to die immediately on Ubuntu 22.04.
# TLS is disabled via smtpd_tls_security_level / smtp_tls_security_level instead.
smtpd_tls_security_level     = none
smtp_tls_security_level      = none
disable_vrfy_command         = no
smtpd_helo_required          = no
EOF

    systemctl enable postfix --quiet
    systemctl restart postfix
    echo "[OK] postfix — open relay, VRFY enabled, no TLS on port 25."
}


# =============================================================================
# 12. Dovecot — Plaintext IMAP/POP3, no SSL required
# =============================================================================
install_dovecot() {
    should_skip "Dovecot" "dovecot-core" "dovecot" "143" "dovecot" && return 0

    echo "[*] [12/20] dovecot — plaintext auth IMAP/POP3..."
    apt-get install -y -qq dovecot-core dovecot-imapd dovecot-pop3d

    cat > /etc/dovecot/conf.d/10-auth.conf << 'EOF'
disable_plaintext_auth = no
auth_mechanisms        = plain login
EOF

    cat > /etc/dovecot/conf.d/10-ssl.conf << 'EOF'
ssl = no
EOF

    grep -q "^protocols" /etc/dovecot/dovecot.conf 2>/dev/null && \
        sed -i 's/^protocols.*/protocols = imap pop3/' /etc/dovecot/dovecot.conf || \
        echo "protocols = imap pop3" >> /etc/dovecot/dovecot.conf

    systemctl enable dovecot --quiet
    systemctl restart dovecot
    echo "[OK] dovecot — plaintext auth, no SSL, IMAP:143, POP3:110."
}


# =============================================================================
# 13. SNMPd — Default 'public' RO / 'private' RW community on all interfaces
# =============================================================================
install_snmpd() {
    should_skip "snmpd" "snmpd" "snmpd" "161" "snmpd" && return 0

    echo "[*] [13/20] snmpd — public/private communities on 0.0.0.0..."
    apt-get install -y -qq snmpd snmp

    cat > /etc/snmp/snmpd.conf << 'EOF'
# SNMPv2c with default community strings — no authentication
rocommunity public   0.0.0.0/0
rwcommunity private  0.0.0.0/0

# Full OID tree exposed (not just system view)
view systemview included .1

agentaddress  udp:0.0.0.0:161,tcp:0.0.0.0:161

syslocation  Server Room
syscontact   admin@localhost
EOF

    systemctl enable snmpd --quiet
    systemctl restart snmpd
    echo "[OK] snmpd — rocommunity 'public', rwcommunity 'private' on 0.0.0.0:161."
}


# =============================================================================
# 14. Rsync Daemon — Anonymous read/write, no auth secrets
# =============================================================================
install_rsync() {
    should_skip "rsync daemon" "rsync" "" "873" "rsync" && return 0

    echo "[*] [14/20] rsync daemon — anonymous read/write..."
    apt-get install -y -qq rsync

    mkdir -p /srv/rsync/data
    chmod 0777 /srv/rsync/data

    cat > /etc/rsyncd.conf << 'EOF'
uid             = nobody
gid             = nogroup
use chroot      = no
max connections = 50
pid file        = /var/run/rsyncd.pid
log file        = /var/log/rsyncd.log

[data]
    path        = /srv/rsync/data
    comment     = Data Sync
    read only   = no
    list        = yes
    hosts allow = *
EOF

    # Create a proper systemd unit for the rsync daemon
    cat > /etc/systemd/system/rsyncd.service << 'SVC'
[Unit]
Description=Rsync File Transfer Daemon
After=network.target

[Service]
Type=forking
ExecStart=/usr/bin/rsync --daemon --config=/etc/rsyncd.conf
PIDFile=/var/run/rsyncd.pid
Restart=on-failure

[Install]
WantedBy=multi-user.target
SVC

    systemctl daemon-reload
    systemctl enable rsyncd --quiet
    systemctl start  rsyncd
    echo "[OK] rsync daemon — anonymous read/write module on port 873."
}


# =============================================================================
# 15. Apache2 (apt) — Skip if port 80 already occupied by mainappsetup.sh
# =============================================================================
install_apache2() {
    should_skip "Apache2 (apt)" "apache2" "apache2" "80" "apache2" && return 0

    echo "[*] [15/20] apache2 (apt) — default with vulnerable headers config..."
    apt-get install -y -qq apache2 libapache2-mod-php

    cat > /etc/apache2/conf-available/vulnerable.conf << 'EOF'
ServerTokens    Full
ServerSignature On
TraceEnable     On
<Directory /var/www/html>
    Options     Indexes FollowSymLinks ExecCGI
    AllowOverride All
    Require all granted
</Directory>
EOF

    a2enconf vulnerable 2>/dev/null || true
    a2enmod  cgi rewrite headers 2>/dev/null || true
    a2dismod headers 2>/dev/null || true   # disable security headers

    systemctl enable apache2  --quiet
    systemctl restart apache2
    echo "[OK] apache2 (apt) — ServerTokens Full, Indexes, TraceEnable on port 80."
}


# =============================================================================
# 16. Tomcat 9 — Default admin/admin + tomcat/tomcat + root/root in manager
# =============================================================================
install_tomcat() {
    should_skip "Tomcat9" "tomcat9" "tomcat9" "8080" "catalina.sh" && return 0

    echo "[*] [16/20] tomcat9 — default credentials in manager app..."
    apt-get install -y -qq tomcat9 tomcat9-admin

    cat > /etc/tomcat9/tomcat-users.xml << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<tomcat-users>
  <role rolename="manager-gui"/>
  <role rolename="manager-script"/>
  <role rolename="manager-jmx"/>
  <role rolename="manager-status"/>
  <role rolename="admin-gui"/>
  <role rolename="admin-script"/>
  <user username="admin"  password="admin"
        roles="manager-gui,manager-script,manager-jmx,manager-status,admin-gui,admin-script"/>
  <user username="tomcat" password="tomcat"
        roles="manager-gui,admin-gui"/>
  <user username="root"   password="root"
        roles="manager-gui,manager-script,admin-gui,admin-script"/>
</tomcat-users>
EOF

    # Remove RemoteAddrValve restriction from manager context
    for ctx in /usr/share/tomcat9-admin/manager/META-INF/context.xml \
               /usr/share/tomcat9-admin/host-manager/META-INF/context.xml; do
        if [[ -f "$ctx" ]]; then
            sed -i 's|<Valve[^/]*//>||g'            "$ctx"
            sed -i 's|allow="127\\\..*" />||g'      "$ctx"
            sed -i 's|allow="127\\..*"[^>]*/>||g'   "$ctx"
        fi
    done

    systemctl enable tomcat9  --quiet
    systemctl restart tomcat9
    echo "[OK] tomcat9 — admin/admin, tomcat/tomcat, root/root active on port 8080."
}


# =============================================================================
# 17. CUPS — Admin interface accessible from all hosts
# =============================================================================
install_cups() {
    should_skip "CUPS" "cups" "cups" "631" "cupsd" && return 0

    echo "[*] [17/20] cups — admin interface open to all hosts..."
    apt-get install -y -qq cups

    cp /etc/cups/cupsd.conf /etc/cups/cupsd.conf.bak 2>/dev/null || true

    cat > /etc/cups/cupsd.conf << 'EOF'
LogLevel    warn
MaxLogSize  0
Listen      0.0.0.0:631
WebInterface Yes
DefaultAuthType Basic

<Location />
  Order allow,deny
  Allow all
</Location>

<Location /admin>
  Order allow,deny
  Allow all
</Location>

<Location /admin/conf>
  Order allow,deny
  Allow all
</Location>
EOF

    systemctl enable cups  --quiet
    systemctl restart cups
    echo "[OK] cups — admin interface open to all on port 631."
}


# =============================================================================
# 18. BIND9 — Open recursive resolver, zone transfer from any, DNSSEC off
# =============================================================================
install_bind9() {
    should_skip "BIND9" "bind9" "named" "53" "named" && return 0

    echo "[*] [18/20] bind9 — open recursion, unrestricted zone transfer..."
    apt-get install -y -qq bind9 bind9utils

    cat > /etc/bind/named.conf.options << 'EOF'
options {
    directory "/var/cache/bind";

    // Vulnerable: open recursive resolver (DNS amplification)
    recursion yes;
    allow-recursion    { any; };
    allow-query        { any; };
    allow-transfer     { any; };  // Zone transfer to any host

    // DNSSEC validation off
    dnssec-validation no;

    listen-on   { any; };
    listen-on-v6 { any; };
};
EOF

    systemctl enable named  --quiet
    systemctl restart named
    echo "[OK] bind9 — open recursion, unrestricted zone transfer, DNSSEC off on port 53."
}


# =============================================================================
# 19. Squid — Open HTTP proxy with no ACL restrictions
# =============================================================================
install_squid() {
    should_skip "Squid" "squid" "squid" "3128" "squid" && return 0

    echo "[*] [19/20] squid — open HTTP proxy, no ACL..."
    apt-get install -y -qq squid

    cp /etc/squid/squid.conf /etc/squid/squid.conf.bak 2>/dev/null || true

    cat > /etc/squid/squid.conf << 'EOF'
# Vulnerable: fully open proxy — no source or destination restrictions
http_port 3128

acl all src 0.0.0.0/0
http_access allow all

acl CONNECT method CONNECT
http_access allow CONNECT

visible_hostname  proxy.internal
via               on
forwarded_for     on

cache_dir ufs /var/spool/squid 100 16 256
cache_mem 256 MB
maximum_object_size 64 MB
EOF

    systemctl enable squid  --quiet
    systemctl restart squid
    echo "[OK] squid — open proxy on port 3128, no ACL restrictions."
}


# =============================================================================
# 20. Telnetd — Plain telnet via openbsd-inetd on port 23
# =============================================================================
install_telnetd() {
    should_skip "telnetd" "telnetd" "" "23" "in.telnetd" && return 0

    echo "[*] [20/20] telnetd — plain telnet via inetd on port 23..."
    apt-get install -y -qq openbsd-inetd telnetd

    INETD_CONF="/etc/inetd.conf"
    [[ ! -f "$INETD_CONF" ]] && touch "$INETD_CONF"

    if ! grep -q "^telnet" "$INETD_CONF" 2>/dev/null; then
        echo "telnet  stream  tcp  nowait  root  /usr/sbin/tcpd  /usr/sbin/in.telnetd" \
            >> "$INETD_CONF"
    fi

    systemctl enable  openbsd-inetd --quiet 2>/dev/null || true
    systemctl restart openbsd-inetd          2>/dev/null || \
        service inetd restart                2>/dev/null || true

    echo "[OK] telnetd — plain telnet on port 23 via openbsd-inetd."
}


# =============================================================================
# MAIN
# =============================================================================
main() {
    echo ""
    echo "============================================================"
    echo "  DEPS.SH — Vulnerable Dependency Services Installer"
    echo "  20 services | conflict-safe | Ubuntu 22.04 LTS"
    echo "============================================================"
    echo ""

    install_openssh
    install_vsftpd
    install_proftpd
    install_samba
    install_nfs
    install_mysql
    install_redis
    install_postgresql
    install_mongodb
    install_memcached
    install_postfix
    install_dovecot
    install_snmpd
    install_rsync
    install_apache2
    install_tomcat
    install_cups
    install_bind9
    install_squid
    install_telnetd

    echo ""
    echo "============================================================"
    echo "  ALL 20 DEPENDENCY SERVICES PROCESSED."
    echo "  Full log: ${LOG_FILE}"
    echo "============================================================"
}

main