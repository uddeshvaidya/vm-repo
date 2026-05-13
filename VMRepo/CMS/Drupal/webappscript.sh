#!/usr/bin/env bash
# =============================================================================
# mainappsetup.sh — Drupal v7.57
# Target OS : Ubuntu 22.04 LTS
# Port      : 80
# Install   : /var/www/html/drupal
# Service   : portal-web.service
# Stack     : Apache2 + PHP 7.4 + MariaDB
#
# IMPORTANT:
#   This script intentionally removes any existing MySQL/MariaDB installation
#   and deletes /var/lib/mysql so the VM gets a clean SQL engine compatible
#   with Drupal 7.x lab setup.
# =============================================================================

set -euo pipefail

APP_NAME="portal-web"
APP_VERSION="7.57"
APP_PORT=80
DRUPAL_DIR="/var/www/html/drupal"
DB_NAME="drupaldb"
DB_USER="drupaluser"
DB_PASS="drupalpass123"
DB_PREFIX="d7_"
DOWNLOAD_URL="https://ftp.drupal.org/files/projects/drupal-7.57.tar.gz"
TARBALL="drupal-7.57.tar.gz"
SERVICE_FILE="/etc/systemd/system/${APP_NAME}.service"
LOG_FILE="/var/log/${APP_NAME}-drupal757-install.log"

exec > >(tee -a "${LOG_FILE}") 2>&1

echo "[$(date '+%F %T')] ===== Drupal v${APP_VERSION} Setup Started ====="

[[ $EUID -ne 0 ]] && { echo "[ERROR] Run as root."; exit 1; }

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

log()  { echo "[*] $1"; }
warn() { echo "[!] $1"; }
die()  { echo "[ERROR] $1" >&2; exit 1; }

stop_existing_services() {
    log "Stopping conflicting web/database services..."
    systemctl stop portal-web.service 2>/dev/null || true
    systemctl stop drupal.service 2>/dev/null || true
    systemctl stop wordpress.service 2>/dev/null || true
    systemctl stop apache2.service 2>/dev/null || true
    systemctl stop mysql.service 2>/dev/null || true
    systemctl stop mariadb.service 2>/dev/null || true
    pkill -f '/usr/sbin/apache2' 2>/dev/null || true
    sleep 2
}

reset_sql_engine() {
    log "Removing existing SQL engine and data directory..."
    systemctl stop mysql.service 2>/dev/null || true
    systemctl stop mariadb.service 2>/dev/null || true

    # Purge MySQL/MariaDB/Percona packages if they exist.
    PKGS=$(dpkg -l 2>/dev/null | awk '/^(ii|rc)/ && ($2 ~ /^(mysql|mariadb|percona)/) {print $2}' || true)
    if [[ -n "${PKGS}" ]]; then
        apt-get purge -y -qq ${PKGS} || true
        apt-get autoremove -y -qq || true
        apt-get autoclean -y -qq || true
    fi

    rm -rf /var/lib/mysql /etc/mysql /var/log/mysql /run/mysqld
    log "Existing SQL engine removed. Installing MariaDB for Drupal 7.x compatibility."
}

install_packages() {
    log "Adding PHP 7.4 repository..."
    apt-get update -qq
    apt-get install -y -qq software-properties-common ca-certificates curl wget gnupg2 lsb-release sudo tar unzip
    add-apt-repository ppa:ondrej/php -y >/dev/null 2>&1 || true
    apt-get update -qq

    log "Installing Apache2, PHP 7.4, MariaDB, and required extensions..."
    apt-get install -y -qq \
        apache2 \
        php7.4 libapache2-mod-php7.4 \
        php7.4-cli php7.4-common php7.4-mysql php7.4-gd php7.4-xml \
        php7.4-mbstring php7.4-json php7.4-zip php7.4-curl php7.4-opcache \
        mariadb-server mariadb-client

    update-alternatives --set php /usr/bin/php7.4 2>/dev/null || true
}

configure_mariadb() {
    log "Configuring MariaDB runtime for legacy Drupal install..."
    mkdir -p /etc/mysql/mariadb.conf.d
    cat > /etc/mysql/mariadb.conf.d/99-portal-legacy.cnf <<'MYSQLCFG'
[mysqld]
sql_mode=NO_ENGINE_SUBSTITUTION
character-set-server=utf8
collation-server=utf8_general_ci
MYSQLCFG

    systemctl enable mariadb --quiet
    systemctl restart mariadb
    sleep 5

    mysql -u root <<SQLCMDS
DROP DATABASE IF EXISTS \`${DB_NAME}\`;
CREATE DATABASE \`${DB_NAME}\` CHARACTER SET utf8 COLLATE utf8_general_ci;
DROP USER IF EXISTS '${DB_USER}'@'localhost';
CREATE USER '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'localhost';
FLUSH PRIVILEGES;
SQLCMDS

    log "Database created: ${DB_NAME}; user: ${DB_USER}"
}

download_drupal() {
    log "Downloading and extracting Drupal ${APP_VERSION}..."
    mkdir -p /opt/src /var/www/html
    cd /opt/src

    if [[ ! -f "${TARBALL}" ]]; then
        wget -q "${DOWNLOAD_URL}" -O "${TARBALL}"
    fi

    rm -rf "${DRUPAL_DIR}" "/var/www/html/drupal-${APP_VERSION}"
    tar -xzf "${TARBALL}" -C /var/www/html
    mv "/var/www/html/drupal-${APP_VERSION}" "${DRUPAL_DIR}"

    mkdir -p "${DRUPAL_DIR}/sites/default/files"
    cp "${DRUPAL_DIR}/sites/default/default.settings.php" "${DRUPAL_DIR}/sites/default/settings.php"

    chown -R www-data:www-data "${DRUPAL_DIR}"
    chmod 755 "${DRUPAL_DIR}/sites/default"
    chmod 666 "${DRUPAL_DIR}/sites/default/settings.php"
    chmod 777 "${DRUPAL_DIR}/sites/default/files"
}

configure_apache_php() {
    log "Configuring Apache and PHP 7.4..."

    systemctl stop apache2.service 2>/dev/null || true
    systemctl disable apache2.service 2>/dev/null || true

    # Avoid MPM conflicts with mod_php.
    a2dismod mpm_event mpm_worker 2>/dev/null || true
    a2enmod mpm_prefork 2>/dev/null || true

    # Disable newer PHP modules if they were previously enabled.
    for mod in php8.4 php8.3 php8.2 php8.1 php8.0; do
        a2dismod "$mod" 2>/dev/null || true
    done

    a2enmod php7.4 rewrite headers 2>/dev/null || true
    a2dissite 000-default 2>/dev/null || true

    cat > /etc/apache2/sites-available/drupal.conf <<'VHOST'
<VirtualHost *:80>
    ServerAdmin admin@localhost
    DocumentRoot /var/www/html/drupal
    ServerName localhost

    <Directory /var/www/html/drupal>
        Options Indexes FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    ErrorLog ${APACHE_LOG_DIR}/portal_error.log
    CustomLog ${APACHE_LOG_DIR}/portal_access.log combined
</VirtualHost>
VHOST

    cat > /etc/apache2/conf-available/portal-runtime.conf <<'APACHECONF'
ServerName localhost
ServerTokens Full
ServerSignature On
APACHECONF

    cat > /etc/apache2/conf-available/portal-php-errors.conf <<'PHPERRCONF'
<IfModule php7_module>
    php_flag display_errors Off
    php_value error_reporting 22517
</IfModule>
PHPERRCONF

    a2ensite drupal 2>/dev/null || true
    a2enconf portal-runtime 2>/dev/null || true
    a2enconf portal-php-errors 2>/dev/null || true

    for ini in /etc/php/7.4/apache2/php.ini /etc/php/7.4/cli/php.ini; do
        [[ -f "$ini" ]] || continue
        sed -i 's/^expose_php = .*/expose_php = On/' "$ini"
        sed -i 's/^display_errors = .*/display_errors = Off/' "$ini"
        sed -i 's/^error_reporting = .*/error_reporting = E_ALL \& ~E_NOTICE \& ~E_WARNING \& ~E_DEPRECATED \& ~E_STRICT/' "$ini"
        sed -i 's/^allow_url_include = .*/allow_url_include = On/' "$ini" || true
        sed -i 's/^upload_max_filesize = .*/upload_max_filesize = 128M/' "$ini"
        sed -i 's/^post_max_size = .*/post_max_size = 128M/' "$ini"
        sed -i 's/^memory_limit = .*/memory_limit = 256M/' "$ini"
    done

    apachectl configtest || die "Apache configuration test failed."
}

create_sendmail_shim() {
    log "Creating local sendmail shim for Drupal install..."
    cat > /usr/sbin/sendmail <<'SENDMAIL'
#!/bin/sh
cat >/dev/null
exit 0
SENDMAIL
    chmod +x /usr/sbin/sendmail
}

install_drush_and_site() {
    log "Installing Drush 8 and initializing Drupal site..."

    wget -q https://github.com/drush-ops/drush/releases/download/8.4.12/drush.phar \
        -O /usr/local/bin/drush
    chmod +x /usr/local/bin/drush

    cd "${DRUPAL_DIR}"

    set +e
    sudo -u www-data /usr/bin/php7.4 /usr/local/bin/drush -y site-install standard \
        --db-url="mysql://${DB_USER}:${DB_PASS}@localhost/${DB_NAME}" \
        --db-prefix="${DB_PREFIX}" \
        --account-name=admin \
        --account-pass=admin \
        --site-name="Corp Intranet" \
        --site-mail="admin@corp.local" \
        > /tmp/drupal-site-install.log 2>&1
    RC=$?
    set -e

    if [[ "$RC" -ne 0 ]]; then
        echo "[ERROR] Drupal site install failed. Last 100 lines:"
        tail -100 /tmp/drupal-site-install.log || true
        exit 1
    fi

    cat >> "${DRUPAL_DIR}/sites/default/settings.php" <<'SETTINGS'

// Intentionally vulnerable lab settings.
// Keep browser output clean while preserving vulnerable Drupal version/configuration.
$conf['error_level'] = 0;
$conf['cache'] = 0;
$conf['preprocess_css'] = 0;
$conf['preprocess_js'] = 0;
$conf['allow_authorize_operations'] = 1;
$drupal_hash_salt = 'weak-insecure-hash-salt-for-range';
ini_set('display_errors', '0');
error_reporting(E_ALL & ~E_NOTICE & ~E_WARNING & ~E_DEPRECATED & ~E_STRICT);
SETTINGS

    chown -R www-data:www-data "${DRUPAL_DIR}"
    chmod 755 "${DRUPAL_DIR}/sites/default"
    chmod 644 "${DRUPAL_DIR}/sites/default/settings.php"
    chmod 777 "${DRUPAL_DIR}/sites/default/files"

    log "Drupal site install completed."
}

suppress_drupal_browser_warnings() {
    log "Suppressing Drupal/PHP notices and deprecation warnings in browser output..."

    if [[ -f "${DRUPAL_DIR}/sites/default/settings.php" ]]; then
        python3 - <<'PYSETTINGS'
from pathlib import Path
import re
import os
p = Path(os.environ.get("DRUPAL_SETTINGS", "/var/www/html/drupal/sites/default/settings.php"))
s = p.read_text(errors="ignore")
s = re.sub(r"\n?\s*\$conf\['error_level'\]\s*=\s*[^;]+;\s*", "\n", s)
s += """

// Final lab runtime override: hide PHP notices/warnings from browser.
$conf['error_level'] = 0;
ini_set('display_errors', '0');
error_reporting(E_ALL & ~E_NOTICE & ~E_WARNING & ~E_DEPRECATED & ~E_STRICT);
"""
p.write_text(s)
PYSETTINGS
    fi

    for ini in /etc/php/7.4/apache2/php.ini /etc/php/7.4/cli/php.ini; do
        [[ -f "$ini" ]] || continue
        sed -i 's/^display_errors = .*/display_errors = Off/' "$ini"
        sed -i 's/^error_reporting = .*/error_reporting = E_ALL \& ~E_NOTICE \& ~E_WARNING \& ~E_DEPRECATED \& ~E_STRICT/' "$ini"
    done

    cat > /etc/apache2/conf-available/portal-php-errors.conf <<'PHPERRCONF'
<IfModule php7_module>
    php_flag display_errors Off
    php_value error_reporting 22517
</IfModule>
PHPERRCONF
    a2enconf portal-php-errors 2>/dev/null || true

    cd "${DRUPAL_DIR}"
    DRUPAL_SETTINGS="${DRUPAL_DIR}/sites/default/settings.php" sudo -u www-data /usr/bin/php7.4 /usr/local/bin/drush vset error_level 0 -y >/dev/null 2>&1 || true
    DRUPAL_SETTINGS="${DRUPAL_DIR}/sites/default/settings.php" sudo -u www-data /usr/bin/php7.4 /usr/local/bin/drush cc all -y >/dev/null 2>&1 || true
}

create_systemd_service() {
    log "Creating neutral systemd service: ${APP_NAME}.service"
    cat > "${SERVICE_FILE}" <<UNIT
[Unit]
Description=Portal Web Runtime
After=network.target mariadb.service
Wants=mariadb.service

[Service]
Type=simple
ExecStart=/usr/sbin/apachectl -D FOREGROUND
ExecReload=/usr/sbin/apachectl graceful
ExecStop=/usr/sbin/apachectl -k graceful-stop
PrivateTmp=false
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

    systemctl daemon-reload
    systemctl enable "${APP_NAME}.service" --quiet
    systemctl restart "${APP_NAME}.service"
    sleep 4
}

health_check() {
    log "Running service health check..."
    systemctl is-active --quiet "${APP_NAME}.service" || {
        journalctl -u "${APP_NAME}.service" -n 60 --no-pager || true
        die "${APP_NAME}.service is not active."
    }

    ss -tlnp | grep -q ':80 ' || die "Port 80 is not listening."

    HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 3 --max-time 10 http://localhost/ 2>/dev/null || echo "000")
    case "$HTTP_CODE" in
        200|301|302|403) log "HTTP check passed with status ${HTTP_CODE}." ;;
        *) die "HTTP check failed with status ${HTTP_CODE}." ;;
    esac
}

print_info() {
    echo ""
    echo "============================================================"
    echo "  SERVICE NAME : ${APP_NAME}.service"
    echo "  PORT         : ${APP_PORT}"
    echo "  URL          : http://localhost/"
    echo "  ADMIN        : http://localhost/?q=user/login"
    echo "  CREDENTIALS  : admin / admin"
    echo "  VERSION      : Drupal ${APP_VERSION}"
    echo "  DB ENGINE    : $(mysql --version | head -1)"
    echo "  DB NAME      : ${DB_NAME}"
    echo "  DB USER      : ${DB_USER}"
    echo "  DB PREFIX    : ${DB_PREFIX}"
    echo "  STATUS       : $(systemctl is-active ${APP_NAME}.service)"
    echo "============================================================"
    echo ""
}

stop_existing_services
reset_sql_engine
install_packages
configure_mariadb
download_drupal
configure_apache_php
create_sendmail_shim
install_drush_and_site
suppress_drupal_browser_warnings
create_systemd_service
health_check
print_info
