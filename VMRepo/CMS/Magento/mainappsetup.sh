#!/usr/bin/env bash
# =============================================================================
# mainappsetup.sh — Magento / OpenMage 1.9.3.0 lab setup
# Target OS : Ubuntu 22.04 LTS
# Port      : 80
# Install   : /var/www/html/magento
# Service   : commerce-web.service
# Stack     : Apache2 + PHP 7.4 + MariaDB
#
# Notes:
#   - This script intentionally resets the local SQL engine and data directory
#     so the lab can be deployed repeatedly on a reused VM.
#   - Uses a neutral service name to avoid obvious vulnerable-app naming.
#   - Patches the Magento sales_setup DDL-copy upgrade that can fail on modern
#     DB/PHP combinations with: Invalid column data type "".
# =============================================================================

set -euo pipefail

APP_NAME="commerce-web"
APP_VERSION="1.9.3.0"
APP_PORT=80
MAGENTO_DIR="/var/www/html/magento"
DB_NAME="magentodbname"
DB_USER="magentouser"
DB_PASS="magentopass123"
ADMIN_USER="admin"
ADMIN_PASS="admin123"
ADMIN_EMAIL="admin@example.com"
SERVICE_FILE="/etc/systemd/system/${APP_NAME}.service"
LOG_FILE="/var/log/${APP_NAME}-magento1930-install.log"
DOWNLOAD_REPO="https://github.com/OpenMage/magento-mirror.git"
DOWNLOAD_REF="1.9.3.0"

exec > >(tee -a "${LOG_FILE}") 2>&1

echo "[$(date '+%F %T')] ===== Magento v${APP_VERSION} Setup Started ====="

[[ $EUID -ne 0 ]] && { echo "[ERROR] Run as root."; exit 1; }

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

log()  { echo "[*] $1"; }
warn() { echo "[!] $1"; }
die()  { echo "[ERROR] $1" >&2; exit 1; }

get_primary_ip() {
    hostname -I 2>/dev/null | awk '{print $1}'
}

stop_existing_services() {
    log "Stopping conflicting services..."
    for svc in commerce-web.service magento.service portal-web.service drupal.service wordpress.service apache2.service mysql.service mariadb.service; do
        systemctl stop "$svc" 2>/dev/null || true
    done
    pkill -f '/usr/sbin/apache2' 2>/dev/null || true
    sleep 2
}

reset_sql_engine() {
    log "Resetting local SQL engine for repeatable Magento deployment..."
    systemctl stop mysql.service 2>/dev/null || true
    systemctl stop mariadb.service 2>/dev/null || true

    PKGS=$(dpkg -l 2>/dev/null | awk '/^(ii|rc)/ && ($2 ~ /^(mysql|mariadb|percona)/) {print $2}' || true)
    if [[ -n "${PKGS}" ]]; then
        apt-get purge -y -qq ${PKGS} || true
        apt-get autoremove -y -qq || true
        apt-get autoclean -y -qq || true
    fi

    rm -rf /var/lib/mysql /etc/mysql /var/log/mysql /run/mysqld
}

install_packages() {
    log "Adding PHP 7.4 repository..."
    apt-get update -qq
    apt-get install -y -qq software-properties-common ca-certificates curl wget git gnupg2 lsb-release sudo tar unzip
    add-apt-repository ppa:ondrej/php -y >/dev/null 2>&1 || true
    apt-get update -qq

    log "Installing Apache2, PHP 7.4, MariaDB, and Magento dependencies..."
    apt-get install -y -qq \
        apache2 \
        php7.4 libapache2-mod-php7.4 php7.4-cli php7.4-common \
        php7.4-mysql php7.4-gd php7.4-xml php7.4-mbstring \
        php7.4-curl php7.4-zip php7.4-soap php7.4-intl \
        php7.4-bcmath php7.4-json php7.4-opcache \
        mariadb-server mariadb-client

    # Optional extension. If unavailable, install.xml is patched later so setup still works.
    apt-get install -y -qq php7.4-mcrypt 2>/dev/null || warn "php7.4-mcrypt not available; continuing with installer mcrypt check removed."

    update-alternatives --set php /usr/bin/php7.4 2>/dev/null || true
}

configure_mariadb() {
    log "Configuring MariaDB for Magento 1.x compatibility..."
    mkdir -p /etc/mysql/mariadb.conf.d
    cat > /etc/mysql/mariadb.conf.d/99-commerce-legacy.cnf <<'MYSQLCFG'
[mysqld]
sql_mode=
character-set-server=utf8
collation-server=utf8_general_ci
innodb_buffer_pool_size=256M
max_allowed_packet=64M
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

    log "Database recreated: ${DB_NAME}; user: ${DB_USER}"
}

download_magento() {
    log "Fetching Magento/OpenMage ${APP_VERSION} source..."
    rm -rf "${MAGENTO_DIR}"
    mkdir -p /var/www/html

    git clone --depth 1 --branch "${DOWNLOAD_REF}" "${DOWNLOAD_REPO}" "${MAGENTO_DIR}"

    cd "${MAGENTO_DIR}"
}

patch_magento_source() {
    log "Applying Magento 1.x setup compatibility patches..."

    # Remove mcrypt hard requirement from installer checks.
    sed -i 's|<mcrypt/>||g' "${MAGENTO_DIR}/app/code/core/Mage/Install/etc/install.xml" 2>/dev/null || true

    # Modern DB/PHP combinations can make createTableByDdl() map a column type to an empty value
    # during sales_setup upgrade-1.6.0.3-1.6.0.4.php. The upgrade only copies the schema of
    # sales_order_aggregated_created to sales_order_aggregated_updated, so CREATE TABLE LIKE is safer.
    cat > "${MAGENTO_DIR}/app/code/core/Mage/Sales/sql/sales_setup/upgrade-1.6.0.3-1.6.0.4.php" <<'PHPFIX'
<?php
$installer = $this;
$installer->startSetup();

$connection = $installer->getConnection();
$source = $installer->getTable('sales/order_aggregated_created');
$target = $installer->getTable('sales/order_aggregated_updated');

if (!$connection->isTableExists($target) && $connection->isTableExists($source)) {
    $connection->query(sprintf(
        'CREATE TABLE %s LIKE %s',
        $connection->quoteIdentifier($target),
        $connection->quoteIdentifier($source)
    ));
}

$installer->endSetup();
PHPFIX

    # Avoid noisy PHP 7.4 deprecation warnings in browser while keeping vulnerable Magento version.
    if grep -q "#Mage::setIsDeveloperMode(true);" "${MAGENTO_DIR}/index.php"; then
        sed -i 's/#Mage::setIsDeveloperMode(true);/Mage::setIsDeveloperMode(true);/' "${MAGENTO_DIR}/index.php"
    fi

    log "Magento source patches applied."
}

set_permissions() {
    log "Setting Magento permissions..."
    mkdir -p "${MAGENTO_DIR}/var/cache" "${MAGENTO_DIR}/var/session" "${MAGENTO_DIR}/var/log" "${MAGENTO_DIR}/media" "${MAGENTO_DIR}/app/etc"
    chown -R www-data:www-data "${MAGENTO_DIR}"
    find "${MAGENTO_DIR}" -type d -exec chmod 755 {} \;
    find "${MAGENTO_DIR}" -type f -exec chmod 644 {} \;
    chmod -R 777 "${MAGENTO_DIR}/var" "${MAGENTO_DIR}/media" "${MAGENTO_DIR}/app/etc"
}

configure_apache_php() {
    log "Configuring Apache and PHP runtime..."

    systemctl stop apache2.service 2>/dev/null || true
    systemctl disable apache2.service 2>/dev/null || true

    a2dismod mpm_event mpm_worker 2>/dev/null || true
    a2enmod mpm_prefork 2>/dev/null || true

    for mod in php8.4 php8.3 php8.2 php8.1 php8.0 php7.3 php7.2; do
        a2dismod "$mod" 2>/dev/null || true
    done

    a2enmod php7.4 rewrite headers 2>/dev/null || true
    a2dissite 000-default drupal wordpress magento commerce 2>/dev/null || true

    cat > /etc/apache2/sites-available/commerce.conf <<'VHOST'
<VirtualHost *:80>
    ServerAdmin admin@localhost
    DocumentRoot /var/www/html/magento
    ServerName localhost

    <Directory /var/www/html/magento>
        Options Indexes FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    ErrorLog ${APACHE_LOG_DIR}/commerce_error.log
    CustomLog ${APACHE_LOG_DIR}/commerce_access.log combined
</VirtualHost>
VHOST

    cat > /etc/apache2/conf-available/commerce-runtime.conf <<'APACHECONF'
ServerName localhost
ServerTokens Full
ServerSignature On
TraceEnable On
APACHECONF

    a2ensite commerce 2>/dev/null || true
    a2enconf commerce-runtime 2>/dev/null || true

    for ini in /etc/php/7.4/apache2/php.ini /etc/php/7.4/cli/php.ini; do
        [[ -f "$ini" ]] || continue
        sed -i 's/^expose_php = .*/expose_php = On/' "$ini"
        sed -i 's/^display_errors = .*/display_errors = Off/' "$ini"
        sed -i 's/^display_startup_errors = .*/display_startup_errors = Off/' "$ini"
        sed -i 's/^error_reporting = .*/error_reporting = E_ALL \& ~E_NOTICE \& ~E_WARNING \& ~E_DEPRECATED \& ~E_STRICT/' "$ini"
        sed -i 's/^allow_url_fopen = .*/allow_url_fopen = On/' "$ini"
        sed -i 's/^upload_max_filesize = .*/upload_max_filesize = 128M/' "$ini"
        sed -i 's/^post_max_size = .*/post_max_size = 128M/' "$ini"
        sed -i 's/^memory_limit = .*/memory_limit = 512M/' "$ini"
        sed -i 's/^max_execution_time = .*/max_execution_time = 300/' "$ini"
    done

    apachectl configtest || die "Apache configuration test failed."
}

run_magento_installer() {
    log "Running Magento CLI installer. This can take several minutes..."
    cd "${MAGENTO_DIR}"

    HOST_IP="$(get_primary_ip)"
    if [[ -z "${HOST_IP}" ]]; then
        HOST_IP="localhost"
    fi
    BASE_URL="http://${HOST_IP}/"

    rm -f "${MAGENTO_DIR}/app/etc/local.xml"

    set +e
    sudo -u www-data /usr/bin/php7.4 -f install.php -- \
        --license_agreement_accepted yes \
        --locale en_US \
        --timezone "America/New_York" \
        --default_currency USD \
        --db_host localhost \
        --db_name "${DB_NAME}" \
        --db_user "${DB_USER}" \
        --db_pass "${DB_PASS}" \
        --url "${BASE_URL}" \
        --use_rewrites no \
        --use_secure no \
        --secure_base_url "${BASE_URL}" \
        --use_secure_admin no \
        --admin_frontname admin \
        --admin_firstname Admin \
        --admin_lastname User \
        --admin_email "${ADMIN_EMAIL}" \
        --admin_username "${ADMIN_USER}" \
        --admin_password "${ADMIN_PASS}" \
        --encryption_key rangelab1234567890ab \
        --skip_url_validation yes \
        > /tmp/magento-cli-install.log 2>&1
    INSTALL_EXIT=$?
    set -e

    if [[ ${INSTALL_EXIT} -ne 0 || ! -f "${MAGENTO_DIR}/app/etc/local.xml" ]]; then
        echo "[ERROR] Magento CLI installer failed. Last 120 lines:"
        tail -120 /tmp/magento-cli-install.log || true
        exit 1
    fi

    log "Magento database install completed."
}

post_install_config() {
    log "Applying post-install lab configuration..."

    chown -R www-data:www-data "${MAGENTO_DIR}"
    chmod -R 777 "${MAGENTO_DIR}/var" "${MAGENTO_DIR}/media"
    chmod 644 "${MAGENTO_DIR}/app/etc/local.xml"

    # Clear Magento cache/session state.
    rm -rf "${MAGENTO_DIR}/var/cache"/* "${MAGENTO_DIR}/var/session"/* 2>/dev/null || true
}

create_systemd_service() {
    log "Creating neutral systemd service: ${APP_NAME}.service"

    cat > /usr/local/bin/commerce-apache.sh <<'WRAPPER'
#!/bin/bash
. /etc/apache2/envvars
mkdir -p "${APACHE_RUN_DIR}" "${APACHE_LOCK_DIR}" 2>/dev/null || true
exec /usr/sbin/apache2 -D FOREGROUND
WRAPPER
    chmod +x /usr/local/bin/commerce-apache.sh

    cat > "${SERVICE_FILE}" <<UNIT
[Unit]
Description=Commerce Web Runtime
After=network.target mariadb.service
Wants=mariadb.service

[Service]
Type=simple
ExecStart=/usr/local/bin/commerce-apache.sh
ExecReload=/bin/bash -c '. /etc/apache2/envvars && /usr/sbin/apache2 -k graceful'
ExecStop=/bin/bash -c '. /etc/apache2/envvars && /usr/sbin/apache2 -k graceful-stop'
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
    log "Running health check..."
    systemctl is-active --quiet "${APP_NAME}.service" || {
        journalctl -u "${APP_NAME}.service" -n 80 --no-pager || true
        die "${APP_NAME}.service is not active."
    }

    ss -tlnp | grep -q ':80 ' || die "Port 80 is not listening."

    HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 3 --max-time 10 http://localhost/ 2>/dev/null || echo "000")
    case "${HTTP_CODE}" in
        200|301|302|403) log "HTTP check passed with status ${HTTP_CODE}." ;;
        *) die "HTTP check failed with status ${HTTP_CODE}." ;;
    esac
}

print_info() {
    HOST_IP="$(get_primary_ip)"
    [[ -z "${HOST_IP}" ]] && HOST_IP="localhost"
    echo ""
    echo "============================================================"
    echo "  SERVICE NAME : ${APP_NAME}.service"
    echo "  PORT         : ${APP_PORT}"
    echo "  STORE URL    : http://${HOST_IP}/"
    echo "  ADMIN URL    : http://${HOST_IP}/admin/"
    echo "  CREDENTIALS  : ${ADMIN_USER} / ${ADMIN_PASS}"
    echo "  VERSION      : Magento ${APP_VERSION}"
    echo "  DB ENGINE    : $(mysql --version | head -1)"
    echo "  DB NAME      : ${DB_NAME}"
    echo "  DB USER      : ${DB_USER}"
    echo "  PHP VERSION  : $(php -r 'echo PHP_VERSION;' 2>/dev/null || true)"
    echo "  STATUS       : $(systemctl is-active ${APP_NAME}.service)"
    echo "============================================================"
    echo ""
}

stop_existing_services
reset_sql_engine
install_packages
configure_mariadb
download_magento
patch_magento_source
set_permissions
configure_apache_php
run_magento_installer
post_install_config
create_systemd_service
health_check
print_info
