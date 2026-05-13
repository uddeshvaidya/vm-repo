#!/usr/bin/env bash
# =============================================================================
# mainappsetup.sh — Joomla! v3.6.3
# CVEs    : CVE-2016-8869 (user registration privilege escalation — unauthenticated
#           users can register with elevated group membership via crafted POST)
#           CVE-2017-8917 (SQL injection in com_fields — referenced for awareness)
# Target  : Ubuntu 22.04 LTS
# Port    : 80
# Install : /var/www/html/joomla
# Service : joomla.service
# Stack   : Apache2 + PHP 7.4 (ondrej PPA) + MySQL 8.0
#
# WHY 3.6.3 INSTEAD OF 3.4.5:
#   Joomla 3.4.5 uses `Joomla\String\String` as a PHP class name. PHP 7.0+
#   reserved `String` as a keyword — this causes a Fatal error on every page
#   load: "Cannot use Joomla\String\String as String because 'String' is a
#   special class name". Joomla fixed this in 3.6.0 (renamed to StringHelper).
#   Version 3.6.3 is PHP 7.4 compatible and still carries CVE-2016-8869
#   (privilege escalation via user registration — patched in 3.6.4).
#
# WHY GIT CLONE INSTEAD OF WGET TARBALL:
#   GitHub release tarball URLs redirect through objects.githubusercontent.com
#   which is outside the network allowlist. github.com (used by git clone) IS
#   in the allowlist. Joomla CMS commits its vendor/ directory to git, so a
#   shallow clone of the release tag is a complete, ready-to-use package.
# =============================================================================

set -euo pipefail

APP_NAME="joomla"
APP_VERSION="3.6.3"
APP_PORT=80
JOOMLA_DIR="/var/www/html/joomla"
DB_NAME="joomladb"
DB_USER="joomlauser"
DB_PASS="joomlapass123"
SERVICE_FILE="/etc/systemd/system/${APP_NAME}.service"
LOG_FILE="/var/log/${APP_NAME}-install.log"

exec > >(tee -a "${LOG_FILE}") 2>&1
echo "[$(date '+%F %T')] ===== Joomla! v${APP_VERSION} Setup Started ====="

[[ $EUID -ne 0 ]] && { echo "[ERROR] Run as root."; exit 1; }

export DEBIAN_FRONTEND=noninteractive

# ── Step 1 : PHP 7.4 + Apache2 + MySQL ───────────────────────────────────────
echo "[*] Adding ondrej/php PPA for PHP 7.4..."
apt-get update -qq
apt-get install -y -qq software-properties-common wget curl git
add-apt-repository ppa:ondrej/php -y
apt-get update -qq

echo "[*] Installing PHP 7.4, Apache2, MySQL..."
apt-get install -y -qq \
    apache2 \
    php7.4 libapache2-mod-php7.4 \
    php7.4-mysql php7.4-gd php7.4-xml php7.4-mbstring \
    php7.4-json php7.4-zip php7.4-curl php7.4-simplexml \
    mysql-server

# Stop Apache — managed by joomla.service
systemctl stop  apache2 2>/dev/null || true
systemctl disable apache2 2>/dev/null || true

# ── Step 2 : MySQL — no root password ────────────────────────────────────────
echo "[*] Configuring MySQL..."
systemctl enable mysql --quiet
systemctl start  mysql
sleep 3

mysql -u root << SQLCMDS
ALTER USER 'root'@'localhost' IDENTIFIED WITH mysql_native_password BY '';
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4;
CREATE USER IF NOT EXISTS '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'localhost';
FLUSH PRIVILEGES;
SQLCMDS

echo "[OK] MySQL configured."

# ── Step 3 : Clone Joomla 3.6.3 via git ──────────────────────────────────────
# git clone is used because GitHub release tarball redirects go through
# objects.githubusercontent.com (not in allowlist). github.com IS allowed.
# Joomla CMS commits vendor/ to its git repo so the clone is a complete package.
echo "[*] Cloning Joomla ${APP_VERSION} (includes vendor, ~2 min)..."
if [[ -d "${JOOMLA_DIR}/.git" ]]; then
    echo "[*] Source already present, skipping clone."
else
    git clone --depth 1 --branch "${APP_VERSION}" \
        https://github.com/joomla/joomla-cms.git \
        "${JOOMLA_DIR}" 2>&1 | grep -E "Cloning|done\." || true
fi

# ── Step 4 : Import SQL schema directly into MySQL ────────────────────────────
echo "[*] Importing Joomla database schema..."
SCHEMA_FILE="${JOOMLA_DIR}/installation/sql/mysql/joomla.sql"
[[ -f "${SCHEMA_FILE}" ]] || { echo "[ERROR] Schema not found: ${SCHEMA_FILE}"; exit 1; }

# Substitute the #__ table prefix placeholder with jos_
sed 's/`#__/`jos_/g; s/#__/jos_/g' "${SCHEMA_FILE}" \
    | mysql -u "${DB_USER}" -p"${DB_PASS}" "${DB_NAME}"
echo "[OK] Schema imported."

# ── Step 5 : Create admin user directly in MySQL ──────────────────────────────
# Joomla 3.x password hash format: md5(password . salt) . ':' . salt
echo "[*] Creating admin user (admin / admin)..."
mysql -u "${DB_USER}" -p"${DB_PASS}" "${DB_NAME}" << 'ADMINSQL'
SET @salt = 'rangesalt12345678901234567890123';
SET @hash = CONCAT(MD5(CONCAT('admin', @salt)), ':', @salt);
DELETE FROM jos_users WHERE username = 'admin';
INSERT INTO jos_users
    (name, username, email, password, block, sendEmail,
     registerDate, lastvisitDate, activation, params,
     lastResetTime, resetCount, otpKey, otep, requireReset)
VALUES
    ('Administrator', 'admin', 'admin@corp.local', @hash,
     0, 1, NOW(), NOW(), '', '{}', NOW(), 0, '', '', 0);
SET @uid = LAST_INSERT_ID();
DELETE FROM jos_user_usergroup_map WHERE user_id = @uid;
INSERT INTO jos_user_usergroup_map (user_id, group_id) VALUES (@uid, 8);
ADMINSQL
echo "[OK] Admin user created: admin / admin"

# ── Step 6 : Write configuration.php ─────────────────────────────────────────
echo "[*] Writing configuration.php..."
cat > "${JOOMLA_DIR}/configuration.php" << JCONFIG
<?php
class JConfig {
    public \$offline     = '0';
    public \$offline_message = 'Site under maintenance.';
    public \$sitename    = 'Corp Intranet';
    public \$admin_email = 'admin@corp.local';
    public \$editor      = 'tinymce';
    public \$captcha     = '0';
    public \$list_limit  = '20';

    // Database
    public \$dbtype      = 'mysqli';
    public \$host        = 'localhost';
    public \$user        = '${DB_USER}';
    public \$password    = '${DB_PASS}';
    public \$db          = '${DB_NAME}';
    public \$dbprefix    = 'jos_';

    // Intentionally vulnerable settings
    public \$debug       = '1';            // Exposes SQL queries and stack traces
    public \$debug_lang  = '0';
    public \$error_reporting = 'maximum';  // Shows all PHP errors to visitors

    // CVE-2016-8869 surface: public user registration enabled
    // Attackers can POST group[]=8 during registration to become Super Admin
    public \$allowUserRegistration = '1';

    // Weak secret (predictable session token generation)
    public \$secret      = 'weakjoomlasecret2024';
    public \$lifetime    = '15';
    public \$session_handler = 'database';
    public \$shared_session = '0';

    // Paths
    public \$log_path    = '${JOOMLA_DIR}/logs';
    public \$tmp_path    = '${JOOMLA_DIR}/tmp';

    // Mailer
    public \$mailer      = 'mail';
    public \$mailfrom    = 'admin@corp.local';
    public \$fromname    = 'Corp Intranet';

    public \$caching     = '0';
    public \$cache_handler = 'file';
    public \$cachetime   = '15';
    public \$MetaDesc    = '';
    public \$MetaKeys    = '';
    public \$MetaTitle   = '1';
    public \$sef         = '0';
    public \$sef_rewrite = '0';
    public \$sef_suffix  = '0';
    public \$unicodeslugs = '0';
    public \$feed_limit  = '10';
}
JCONFIG

# ── Step 7 : Directory permissions ────────────────────────────────────────────
mkdir -p "${JOOMLA_DIR}/logs" "${JOOMLA_DIR}/tmp" "${JOOMLA_DIR}/images"
chmod -R 777 "${JOOMLA_DIR}/tmp"
chmod -R 777 "${JOOMLA_DIR}/logs"
chmod -R 777 "${JOOMLA_DIR}/images"
chown -R www-data:www-data "${JOOMLA_DIR}"
chmod 644 "${JOOMLA_DIR}/configuration.php"

# ── Step 8 : Apache VirtualHost ───────────────────────────────────────────────
echo "[*] Configuring Apache VirtualHost..."
cat > /etc/apache2/sites-available/joomla.conf << 'VHOST'
<VirtualHost *:80>
    ServerAdmin  admin@localhost
    DocumentRoot /var/www/html/joomla
    ServerName   localhost

    <Directory /var/www/html/joomla>
        Options Indexes FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    ErrorLog  ${APACHE_LOG_DIR}/joomla_error.log
    CustomLog ${APACHE_LOG_DIR}/joomla_access.log combined
</VirtualHost>
VHOST

# Server-level directives — must be outside <VirtualHost> or Apache rejects them
cat > /etc/apache2/conf-available/vuln-disclosure.conf << 'GLOBALCONF'
# Intentionally insecure — version disclosure surface
ServerTokens   Full
ServerSignature On
TraceEnable    On
GLOBALCONF

a2dismod php8.1 2>/dev/null || true
a2enmod  php7.4 rewrite headers 2>/dev/null || true
a2dissite 000-default 2>/dev/null || true
a2ensite  joomla 2>/dev/null || true
a2enconf  vuln-disclosure 2>/dev/null || true

# PHP 7.4 ini — expose errors, allow_url_include
for ini in /etc/php/7.4/apache2/php.ini /etc/php/7.4/cli/php.ini; do
    [[ -f "$ini" ]] || continue
    sed -i 's/^expose_php = Off/expose_php = On/'                         "$ini"
    sed -i 's/^display_errors = Off/display_errors = On/'                 "$ini"
    sed -i 's/^display_startup_errors = Off/display_startup_errors = On/' "$ini"
    sed -i 's/^allow_url_include = Off/allow_url_include = On/'           "$ini" || true
    sed -i 's/^upload_max_filesize = .*/upload_max_filesize = 128M/'      "$ini"
    sed -i 's/^post_max_size = .*/post_max_size = 128M/'                  "$ini"
done

# ── Step 9 : Wrapper script ────────────────────────────────────────────────────
# /etc/apache2/envvars is a shell script with if/export/subshell constructs.
# systemd EnvironmentFile= only parses KEY=VALUE — it silently drops shell
# syntax, leaving APACHE_RUN_DIR undefined and causing Apache to refuse start.
# This wrapper properly sources envvars before exec'ing apache2.
cat > /usr/local/bin/joomla-apache.sh << 'WRAPPER'
#!/bin/bash
. /etc/apache2/envvars
mkdir -p "${APACHE_RUN_DIR}" "${APACHE_LOCK_DIR}" 2>/dev/null || true
exec /usr/sbin/apache2 -D FOREGROUND
WRAPPER
chmod +x /usr/local/bin/joomla-apache.sh

# ── Step 10 : Systemd unit ────────────────────────────────────────────────────
cat > "${SERVICE_FILE}" << UNIT
[Unit]
Description=Joomla! CMS v${APP_VERSION} (Apache2 + PHP 7.4)
Documentation=https://docs.joomla.org/
After=network.target mysql.service
Wants=mysql.service

[Service]
Type=simple
ExecStart=/usr/local/bin/joomla-apache.sh
ExecStop=/bin/bash -c '. /etc/apache2/envvars && /usr/sbin/apache2 -k graceful-stop'
PrivateTmp=false
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

# ── Step 11 : Enable & start ──────────────────────────────────────────────────
systemctl daemon-reload
systemctl enable "${APP_NAME}.service" --quiet
systemctl start  "${APP_NAME}.service"
sleep 3

if systemctl is-active --quiet "${APP_NAME}.service"; then
    echo ""
    echo "============================================================"
    echo "  SERVICE NAME : ${APP_NAME}.service"
    echo "  PORT         : ${APP_PORT}"
    echo "  URL          : http://localhost:${APP_PORT}/"
    echo "  ADMIN URL    : http://localhost:${APP_PORT}/administrator/"
    echo "  CREDENTIALS  : admin / admin"
    echo "  VERSION      : Joomla! ${APP_VERSION}"
    echo "  STATUS       : $(systemctl is-active ${APP_NAME}.service)"
    echo "  CVE-2016-8869 PoC: POST to /index.php?option=com_users&task=user.register"
    echo "    Include jform[groups][]=8 in body to self-assign Super Administrator"
    echo "============================================================"
else
    echo "[ERROR] Service failed to start."
    apache2ctl configtest 2>&1 || true
    journalctl -u "${APP_NAME}.service" -n 30 --no-pager 2>/dev/null || true
    exit 1
fi
