#!/usr/bin/env bash
# =============================================================================
# mainappsetup.sh — WordPress v4.7 lab setup
# Target OS    : Ubuntu 22.04 LTS
# Port         : 80
# Install      : /var/www/html/wordpress
# Service      : portal-web.service
# Stack        : Apache2 + PHP 7.4 + MySQL
#
# Notes:
#   - Keeps WordPress at 4.7.
#   - Uses PHP 7.4 because WordPress 4.7 breaks on PHP 8.x.
#   - Uses a neutral systemd service name for lab realism.
# =============================================================================

set -euo pipefail

APP_NAME="portal-web"
APP_VERSION="4.7"
APP_PORT="80"

WP_DIR="/var/www/html/wordpress"
DOCROOT="${WP_DIR}"

DB_NAME="${DB_NAME:-wordpress}"
DB_USER="${DB_USER:-wpuser}"
DB_PASS="${DB_PASS:-wppassword123}"
DB_ROOT_PASS="${DB_ROOT_PASS:-}"

DOWNLOAD_URL="https://wordpress.org/wordpress-4.7.tar.gz"
TARBALL="wordpress-4.7.tar.gz"

SERVICE_NAME="${APP_NAME}"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
LOG_FILE="/var/log/${APP_NAME}-install.log"

SERVER_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
SITE_URL="${SITE_URL:-http://${SERVER_IP:-localhost}}"

exec > >(tee -a "${LOG_FILE}") 2>&1

log()  { echo "[*] $1"; }
ok()   { echo "[OK] $1"; }
warn() { echo "[!] $1"; }
die()  { echo "[ERROR] $1" >&2; exit 1; }

require_root() {
    [[ "${EUID}" -eq 0 ]] || die "Run this script as root."
}

install_dependencies() {
    export DEBIAN_FRONTEND=noninteractive

    log "Updating package lists..."
    apt-get update -qq

    log "Installing base dependencies..."
    apt-get install -y -qq \
        ca-certificates \
        curl \
        wget \
        gnupg \
        lsb-release \
        software-properties-common \
        apt-transport-https \
        unzip \
        mysql-server \
        apache2

    if ! apt-cache policy php7.4 2>/dev/null | grep -q "Candidate:" || \
       apt-cache policy php7.4 2>/dev/null | grep -q "Candidate: (none)"; then
        log "Adding PHP 7.4 package source..."
        add-apt-repository -y ppa:ondrej/php
        apt-get update -qq
    fi

    log "Installing PHP 7.4 and Apache PHP module..."
    apt-get install -y -qq \
        php7.4 \
        libapache2-mod-php7.4 \
        php7.4-cli \
        php7.4-common \
        php7.4-mysql \
        php7.4-curl \
        php7.4-gd \
        php7.4-mbstring \
        php7.4-xml \
        php7.4-zip \
        php7.4-intl

    update-alternatives --set php /usr/bin/php7.4 2>/dev/null || true
    ok "Dependencies installed."
}

stop_existing_services() {
    log "Stopping existing Apache/portal services if running..."
    systemctl stop "${SERVICE_NAME}.service" 2>/dev/null || true
    systemctl stop wordpress.service 2>/dev/null || true
    systemctl stop apache2.service 2>/dev/null || true
    pkill -f "/usr/sbin/apache2" 2>/dev/null || true
    sleep 2
}

configure_mysql() {
    log "Starting and configuring MySQL..."
    systemctl enable mysql --quiet
    systemctl start mysql
    sleep 3

    if [[ -n "${DB_ROOT_PASS}" ]]; then
        MYSQL=(mysql -u root -p"${DB_ROOT_PASS}")
    else
        MYSQL=(mysql -u root)
    fi

    "${MYSQL[@]}" <<SQLCMDS
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\`;
CREATE USER IF NOT EXISTS '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
ALTER USER '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'localhost';
FLUSH PRIVILEGES;
SQLCMDS

    # Intentionally weak root access for lab convenience. Do not use in production.
    "${MYSQL[@]}" <<'SQLCMDS' 2>/dev/null || true
ALTER USER 'root'@'localhost' IDENTIFIED WITH mysql_native_password BY '';
FLUSH PRIVILEGES;
SQLCMDS

    ok "MySQL configured."
}

install_wordpress() {
    log "Downloading WordPress ${APP_VERSION}..."
    mkdir -p /opt/src /var/www/html
    cd /opt/src

    if [[ ! -s "${TARBALL}" ]]; then
        wget -q "${DOWNLOAD_URL}" -O "${TARBALL}"
    fi

    if ! tar -tzf "${TARBALL}" >/dev/null 2>&1; then
        rm -f "${TARBALL}"
        wget -q "${DOWNLOAD_URL}" -O "${TARBALL}"
        tar -tzf "${TARBALL}" >/dev/null 2>&1 || die "Downloaded WordPress tarball is invalid."
    fi

    rm -rf "${WP_DIR}"
    tar -xzf "${TARBALL}" -C /var/www/html

    chown -R www-data:www-data "${WP_DIR}"
    chmod -R 755 "${WP_DIR}"

    log "Writing wp-config.php..."
    cat > "${WP_DIR}/wp-config.php" <<WPCONFIG
<?php
define( 'DB_NAME',     '${DB_NAME}' );
define( 'DB_USER',     '${DB_USER}' );
define( 'DB_PASSWORD', '${DB_PASS}' );
define( 'DB_HOST',     'localhost' );
define( 'DB_CHARSET',  'utf8' );
define( 'DB_COLLATE',  '' );

define( 'AUTH_KEY',         'insecure-key-1' );
define( 'SECURE_AUTH_KEY',  'insecure-key-2' );
define( 'LOGGED_IN_KEY',    'insecure-key-3' );
define( 'NONCE_KEY',        'insecure-key-4' );
define( 'AUTH_SALT',        'insecure-salt-1' );
define( 'SECURE_AUTH_SALT', 'insecure-salt-2' );
define( 'LOGGED_IN_SALT',   'insecure-salt-3' );
define( 'NONCE_SALT',       'insecure-salt-4' );

\$table_prefix = 'wp_';

define( 'WP_DEBUG', true );
define( 'WP_DEBUG_DISPLAY', true );
define( 'DISALLOW_FILE_EDIT', false );
define( 'FS_METHOD', 'direct' );
define( 'ALLOW_UNFILTERED_UPLOADS', true );

if ( ! defined( 'ABSPATH' ) ) {
    define( 'ABSPATH', __DIR__ . '/' );
}

require_once ABSPATH . 'wp-settings.php';
WPCONFIG

    mkdir -p "${WP_DIR}/wp-content/uploads"
    chown -R www-data:www-data "${WP_DIR}/wp-content"
    chmod -R 777 "${WP_DIR}/wp-content/uploads"

    ok "WordPress files deployed."
}

configure_apache() {
    log "Configuring Apache..."

    a2dismod php8.4 php8.3 php8.2 php8.1 php8.0 2>/dev/null || true
    a2dismod mpm_event mpm_worker 2>/dev/null || true
    a2enmod mpm_prefork
    a2enmod php7.4 rewrite headers

    cat > /etc/apache2/conf-available/portal-runtime.conf <<'APACHECONF'
ServerName localhost
ServerTokens Full
ServerSignature On
APACHECONF
    a2enconf portal-runtime 2>/dev/null || true

    cat > /etc/apache2/sites-available/wordpress.conf <<VHOST
<VirtualHost *:80>
    ServerAdmin admin@localhost
    DocumentRoot ${DOCROOT}
    ServerName localhost

    <Directory ${DOCROOT}>
        Options Indexes FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    <IfModule php7_module>
        php_flag expose_php On
        php_value upload_max_filesize 128M
        php_value post_max_size 128M
        php_value max_execution_time 300
        php_value memory_limit 256M
    </IfModule>

    ErrorLog \${APACHE_LOG_DIR}/portal-web_error.log
    CustomLog \${APACHE_LOG_DIR}/portal-web_access.log combined
</VirtualHost>
VHOST

    a2dissite 000-default 2>/dev/null || true
    a2ensite wordpress 2>/dev/null || true

    for ini in /etc/php/7.4/apache2/php.ini /etc/php/7.4/cli/php.ini; do
        [[ -f "$ini" ]] || continue
        sed -i 's/^expose_php = .*/expose_php = On/' "$ini"
        sed -i 's/^display_errors = .*/display_errors = On/' "$ini"
        sed -i 's/^allow_url_include = .*/allow_url_include = On/' "$ini" || true
        sed -i 's/^upload_max_filesize = .*/upload_max_filesize = 128M/' "$ini"
        sed -i 's/^post_max_size = .*/post_max_size = 128M/' "$ini"
    done

    apachectl configtest
    ok "Apache configured."
}

install_wp_cli_and_seed() {
    log "Installing WP-CLI..."
    wget -q https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar \
        -O /usr/local/bin/wp 2>/dev/null || true
    chmod +x /usr/local/bin/wp 2>/dev/null || true

    if command -v wp >/dev/null 2>&1; then
        log "Running WordPress core install..."
        wp core install \
            --path="${WP_DIR}" \
            --url="${SITE_URL}" \
            --title="Corp Intranet" \
            --admin_user="admin" \
            --admin_password="admin" \
            --admin_email="admin@corp.local" \
            --skip-email \
            --allow-root 2>/dev/null || true

        wp option update siteurl "${SITE_URL}" --path="${WP_DIR}" --allow-root 2>/dev/null || true
        wp option update home "${SITE_URL}" --path="${WP_DIR}" --allow-root 2>/dev/null || true
    else
        warn "WP-CLI was not installed. WordPress files are present, but core install may need browser setup."
    fi

    chown -R www-data:www-data "${WP_DIR}"
}

create_service() {
    log "Creating systemd service: ${SERVICE_NAME}.service"

    systemctl disable wordpress.service 2>/dev/null || true
    rm -f /etc/systemd/system/wordpress.service 2>/dev/null || true

    cat > "${SERVICE_FILE}" <<UNIT
[Unit]
Description=Portal Web Runtime
After=network.target mysql.service
Wants=mysql.service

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
    systemctl enable "${SERVICE_NAME}.service" --quiet
}

start_and_verify() {
    log "Checking port ${APP_PORT} availability..."
    if ss -tlnp 2>/dev/null | grep -q ":${APP_PORT} "; then
        CURRENT="$(ss -tlnp 2>/dev/null | grep ":${APP_PORT} " || true)"
        if ! echo "${CURRENT}" | grep -q "apache2"; then
            die "Port ${APP_PORT} is already in use by another process: ${CURRENT}"
        fi
    fi

    log "Starting ${SERVICE_NAME}.service..."
    systemctl restart "${SERVICE_NAME}.service"
    sleep 4

    if ! systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        journalctl -u "${SERVICE_NAME}.service" -n 50 --no-pager || true
        die "Service failed to start."
    fi

    if ! ss -tlnp 2>/dev/null | grep -q ":${APP_PORT} "; then
        journalctl -u "${SERVICE_NAME}.service" -n 50 --no-pager || true
        die "Service is active, but port ${APP_PORT} is not listening."
    fi

    HTTP_CODE="$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 3 --max-time 8 http://localhost/ 2>/dev/null || echo 000)"
    case "${HTTP_CODE}" in
        200|301|302|403) ok "HTTP check passed with status ${HTTP_CODE}." ;;
        *) warn "Unexpected HTTP status from localhost: ${HTTP_CODE}" ;;
    esac
}

print_info() {
    echo ""
    echo "============================================================"
    echo "  SERVICE NAME : ${SERVICE_NAME}.service"
    echo "  PORT         : ${APP_PORT}"
    echo "  URL          : ${SITE_URL}/"
    echo "  WP ADMIN     : ${SITE_URL}/wp-admin/"
    echo "  CREDENTIALS  : admin / admin"
    echo "  VERSION      : WordPress ${APP_VERSION}"
    echo "  PHP VERSION  : $(php -r 'echo PHP_VERSION;' 2>/dev/null || echo unknown)"
    echo "  STATUS       : $(systemctl is-active ${SERVICE_NAME}.service 2>/dev/null || echo inactive)"
    echo "============================================================"
    echo ""
}

main() {
    echo "[$(date '+%F %T')] ===== WordPress v${APP_VERSION} Setup Started ====="
    require_root
    stop_existing_services
    install_dependencies
    configure_mysql
    install_wordpress
    configure_apache
    install_wp_cli_and_seed
    create_service
    start_and_verify
    print_info
}

main "$@"
