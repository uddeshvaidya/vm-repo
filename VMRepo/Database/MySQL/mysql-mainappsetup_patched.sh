#!/usr/bin/env bash
# =============================================================================
# mainappsetup.sh — MySQL Community Server v8.0
# CVEs    : CVE-2016-6662 (RCE via general_log_file config injection —
#           an authenticated user with FILE privilege can set general_log_file
#           to a MySQL config path, inject a malicious plugin directive, and
#           trigger a mysqld restart to execute arbitrary code as root/mysql)
#           CVE-2012-2122 (authentication bypass via memcmp timing —
#           version-specific to MySQL 5.1/5.5 < 5.5.29; documented here as
#           the config surface is the same attack family)
#           CVE-2014-6507 (privilege escalation via CREATE TABLE ... SELECT —
#           version-specific to 5.5.38 / 5.6 < 5.6.22)
# Target  : Ubuntu 22.04 LTS
# Port    : 3306
# Service : data-store.service by default; override APP_NAME=mysql-vuln if needed
# =============================================================================

set -euo pipefail

# Neutral wrapper service name by default. This avoids exposing lab intent in
# systemctl output. If your range scoring expects the previous name, run:
#   sudo APP_NAME=mysql-vuln ./mysql-mainappsetup_patched.sh
APP_NAME="${APP_NAME:-data-store}"
APP_PORT=3306
SERVICE_FILE="/etc/systemd/system/${APP_NAME}.service"
LOG_FILE="/var/log/${APP_NAME}-install.log"

exec > >(tee -a "${LOG_FILE}") 2>&1
echo "[$(date '+%F %T')] ===== MySQL Setup Started ====="

[[ $EUID -ne 0 ]] && { echo "[ERROR] Run as root."; exit 1; }

export DEBIAN_FRONTEND=noninteractive

# ── Helpers ──────────────────────────────────────────────────────────────────
mysql_root_exec() {
    # Prefer local socket auth first because Ubuntu's default MySQL root account
    # may use auth_socket on a fresh install. If the earlier script already
    # changed root@localhost into root@%, the TCP fallback usually still works.
    if mysql --protocol=socket -u root -e "SELECT 1" >/dev/null 2>&1; then
        mysql --protocol=socket -u root "$@"
        return $?
    fi

    if mysql --protocol=tcp -h 127.0.0.1 -u root -e "SELECT 1" >/dev/null 2>&1; then
        mysql --protocol=tcp -h 127.0.0.1 -u root "$@"
        return $?
    fi

    echo "[ERROR] Unable to connect to MySQL as root using socket or TCP." >&2
    echo "[HINT] If you manually set a MySQL root password, rerun with MYSQL_PWD exported." >&2
    return 1
}

# ── Step 1 : Install MySQL 8.0 ────────────────────────────────────────────────
echo "[*] Installing MySQL 8.0..."
apt-get update -qq
apt-get install -y -qq mysql-server mysql-client

# ── Step 2 : Stop MySQL before writing lab config ─────────────────────────────
systemctl stop mysql 2>/dev/null || true
sleep 2

# ── Step 3 : Write intentionally weak mysqld configuration ───────────────────
echo "[*] Writing MySQL configuration..."

mkdir -p /etc/mysql/mysql.conf.d /etc/mysql/conf.d /var/log/mysql

cat > /etc/mysql/mysql.conf.d/mysqld.cnf <<'MYCNF'
[mysqld]
# ============================================================
# Lab MySQL Configuration
# ============================================================

user                    = mysql
pid-file                = /var/run/mysqld/mysqld.pid
socket                  = /var/run/mysqld/mysqld.sock
port                    = 3306
datadir                 = /var/lib/mysql

# Bind to all interfaces
bind-address            = 0.0.0.0
mysqlx-bind-address     = 0.0.0.0

# CVE-2016-6662-style surface: general log enabled; users with FILE can redirect
# general_log_file to writable locations.
general_log             = ON
general_log_file        = /var/log/mysql/mysql-general.log

# Unrestricted file I/O
secure_file_priv        =

# Allow LOAD DATA LOCAL INFILE
local_infile            = ON

# Use mysql_native_password for lab compatibility
default_authentication_plugin = mysql_native_password

# Relaxed limits for payload testing
max_allowed_packet      = 256M
max_connections         = 500
wait_timeout            = 28800
interactive_timeout     = 28800

# Verbose errors aid fingerprinting
log_error_verbosity     = 3

# Strip strict SQL checks
sql_mode                =

# Symbolic links enabled
symbolic-links          = 1
MYCNF

# ── Step 4 : Permissions for the config/log surface ──────────────────────────
echo "[*] Setting MySQL directory permissions..."
chmod 777 /etc/mysql/mysql.conf.d/
chmod 777 /etc/mysql/conf.d/
chown -R mysql:mysql /var/log/mysql 2>/dev/null || true
chown -R mysql:mysql /etc/mysql/conf.d /etc/mysql/mysql.conf.d 2>/dev/null || true

# ── Step 5 : Start MySQL ──────────────────────────────────────────────────────
echo "[*] Starting MySQL..."
systemctl start mysql
sleep 4

if ! systemctl is-active --quiet mysql; then
    echo "[ERROR] MySQL failed to start after writing configuration."
    journalctl -u mysql.service -n 80 --no-pager 2>/dev/null || true
    exit 1
fi

# ── Step 6 : Configure users and privileges ──────────────────────────────────
echo "[*] Configuring MySQL users and privileges..."

# The previous script changed root@localhost into root@% using an UPDATE against
# mysql.user. On rerun, root@localhost no longer exists, so ALTER USER fails with:
#   ERROR 1396 (HY000): Operation ALTER USER failed for 'root'@'localhost'
# This patched block is idempotent: it keeps/creates root@localhost and creates
# root@% separately instead of rewriting mysql.user.host.
mysql_root_exec <<'SQLCMDS'
-- Root local account: keep it present so reruns do not fail.
CREATE USER IF NOT EXISTS 'root'@'localhost' IDENTIFIED WITH mysql_native_password BY '';
ALTER USER 'root'@'localhost' IDENTIFIED WITH mysql_native_password BY '';
GRANT ALL PRIVILEGES ON *.* TO 'root'@'localhost' WITH GRANT OPTION;

-- Remote root account: create explicitly instead of updating mysql.user.host.
CREATE USER IF NOT EXISTS 'root'@'%' IDENTIFIED WITH mysql_native_password BY '';
ALTER USER 'root'@'%' IDENTIFIED WITH mysql_native_password BY '';
GRANT ALL PRIVILEGES ON *.* TO 'root'@'%' WITH GRANT OPTION;

-- Low-privilege user with FILE privilege for the lab chain.
CREATE USER IF NOT EXISTS 'dbuser'@'%' IDENTIFIED WITH mysql_native_password BY 'dbpass123';
ALTER USER 'dbuser'@'%' IDENTIFIED WITH mysql_native_password BY 'dbpass123';
GRANT SELECT, INSERT, UPDATE, DELETE, CREATE, DROP, FILE ON *.* TO 'dbuser'@'%';

-- Reporter account with EXECUTE + FILE.
CREATE USER IF NOT EXISTS 'reporter'@'%' IDENTIFIED WITH mysql_native_password BY 'reporter123';
ALTER USER 'reporter'@'%' IDENTIFIED WITH mysql_native_password BY 'reporter123';
GRANT SELECT, EXECUTE, FILE ON *.* TO 'reporter'@'%';

-- Anonymous account for broad SELECT access.
CREATE USER IF NOT EXISTS ''@'%' IDENTIFIED WITH mysql_native_password BY '';
ALTER USER ''@'%' IDENTIFIED WITH mysql_native_password BY '';
GRANT SELECT ON *.* TO ''@'%';

-- Sample database.
CREATE DATABASE IF NOT EXISTS corpdb;
USE corpdb;

CREATE TABLE IF NOT EXISTS employees (
    id INT AUTO_INCREMENT PRIMARY KEY,
    name VARCHAR(100),
    department VARCHAR(100),
    email VARCHAR(150),
    salary DECIMAL(10,2),
    ssn VARCHAR(20),
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

INSERT IGNORE INTO employees (id, name, department, email, salary, ssn) VALUES
(1, 'James Mitchell',  'IT Operations', 'j.mitchell@corp.local', 85000.00, '123-45-6789'),
(2, 'Sarah Holt',      'HR',            's.holt@corp.local',     72000.00, '987-65-4321'),
(3, 'Tom Bradley',     'Security',      't.bradley@corp.local',  92000.00, '456-78-9012'),
(4, 'Daniel Okafor',   'Finance',       'd.okafor@corp.local',   88000.00, '321-54-9876'),
(5, 'Rachel Kim',      'Engineering',   'r.kim@corp.local',      95000.00, '654-32-1098');

CREATE TABLE IF NOT EXISTS credentials (
    id INT AUTO_INCREMENT PRIMARY KEY,
    service VARCHAR(100),
    username VARCHAR(100),
    password VARCHAR(255),
    notes TEXT
);

INSERT IGNORE INTO credentials (id, service, username, password, notes) VALUES
(1, 'Active Directory',  'svc_backup',    'Backup$vc99',        'Backup service account'),
(2, 'AWS Console',       'corp-admin',    'AWSPr0d2024!',       'Production AWS account'),
(3, 'VPN Gateway',       'vpnadmin',      'VpnAdm1n!24',        'Cisco ASA management'),
(4, 'GitHub Org',        'ci-bot',        'ghp_r4ng3t0k3n2024', 'CI/CD pipeline token'),
(5, 'Monitoring',        'zabbix',        'Zabb1x@Corp',        'Zabbix server access');

FLUSH PRIVILEGES;
SQLCMDS

echo "[OK] Users and databases configured."

# ── Step 7 : Ensure mysql user can write to config directories ────────────────
chown mysql:mysql /etc/mysql/conf.d/ 2>/dev/null || true
chown mysql:mysql /etc/mysql/mysql.conf.d/ 2>/dev/null || true
chmod 777 /etc/mysql/conf.d/ /etc/mysql/mysql.conf.d/ 2>/dev/null || true

# ── Step 8 : Neutral systemd wrapper unit ─────────────────────────────────────
# mysql.service already exists from the package. This wrapper exists for range
# orchestration/scoring without exposing the lab intent in systemctl output.
if [[ "${APP_NAME}" != "mysql-vuln" && -f /etc/systemd/system/mysql-vuln.service ]]; then
    systemctl disable mysql-vuln.service --quiet 2>/dev/null || true
    rm -f /etc/systemd/system/mysql-vuln.service
fi

cat > "${SERVICE_FILE}" <<UNIT
[Unit]
Description=Database Service
Documentation=https://dev.mysql.com/doc/
After=network.target mysql.service
Wants=mysql.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash -c 'systemctl is-active mysql || systemctl start mysql'
ExecStop=/bin/bash -c 'true'

[Install]
WantedBy=multi-user.target
UNIT

systemctl enable mysql --quiet
systemctl daemon-reload
systemctl enable "${APP_NAME}.service" --quiet 2>/dev/null || true
systemctl start  "${APP_NAME}.service"  2>/dev/null || true
sleep 2

# ── Step 9 : Verify and report ────────────────────────────────────────────────
MYSQL_STATUS=$(systemctl is-active mysql 2>/dev/null || echo "unknown")
if [[ "${MYSQL_STATUS}" == "active" ]]; then
    echo ""
    echo "============================================================"
    echo "  SERVICE NAME : mysql.service  (wrapper: ${APP_NAME}.service)"
    echo "  PORT         : ${APP_PORT}"
    echo "  STATUS       : ${MYSQL_STATUS}"
    echo "  VERSION      : $(mysql --version 2>/dev/null | awk '{print $1,$2,$3}')"
    echo ""
    echo "  ACCOUNTS:"
    echo "    root / ''              — localhost + all hosts, ALL PRIVILEGES"
    echo "    dbuser / dbpass123     — all hosts, FILE privilege"
    echo "    reporter / reporter123 — all hosts, EXECUTE + FILE"
    echo "    '' / ''                — anonymous, SELECT"
    echo ""
    echo "  DATABASES:"
    echo "    corpdb — employees and credentials"
    echo ""
    echo "  TEST COMMANDS:"
    echo "    mysql -u root -h 127.0.0.1"
    echo "    mysql -u dbuser -pdbpass123 -h <IP>"
    echo ""
    echo "  GENERAL LOG / FILE SURFACE:"
    echo "    SET GLOBAL general_log = 'ON';"
    echo "    SET GLOBAL general_log_file = '/etc/mysql/conf.d/exploit.cnf';"
    echo ""
    echo "  secure_file_priv = ''"
    echo "  local_infile     = ON"
    echo "  bind-address     = 0.0.0.0"
    echo "============================================================"
else
    echo "[ERROR] MySQL failed to start."
    journalctl -u mysql.service -n 80 --no-pager 2>/dev/null || true
    exit 1
fi
