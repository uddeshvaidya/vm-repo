#!/usr/bin/env bash
# =============================================================================
# setup.sh — TYPO3 CMS 9.5.0
# Target OS : Ubuntu 22.04 LTS
# Port      : 80
# Install   : /var/www/html/typo3
# Service   : portal-web.service
# Stack     : Apache2 + PHP 7.4 + MariaDB
#
# Notes:
#   - Keeps TYPO3 version fixed at 9.5.0.
#   - Uses the classic TYPO3 release package first, so Composer is only used
#     as a fallback if the release package does not contain vendor files.
#   - Sets max_input_vars=3000 to avoid the TYPO3 installer warning.
# =============================================================================

set -euo pipefail

APP_NAME="portal-web"
APP_VERSION="9.5.0"
APP_PORT="80"
TYPO3_DIR="/var/www/html/typo3"
DB_NAME="typo3db"
DB_USER="typo3user"
DB_PASS="typo3pass123"
ADMIN_USER="admin"
ADMIN_PASS="admin123"
SERVICE_FILE="/etc/systemd/system/${APP_NAME}.service"
LOG_FILE="/var/log/${APP_NAME}-typo3950-install.log"
SRC_DIR="/opt/src/typo3-setup"
TARBALL="typo3_src-${APP_VERSION}.tar.gz"
RELEASE_URL_PRIMARY="https://get.typo3.org/${APP_VERSION}"
RELEASE_URL_FALLBACK="https://typo3.azureedge.net/typo3/${APP_VERSION}/typo3_src-${APP_VERSION}.tar.gz"
GIT_URL="https://github.com/TYPO3/typo3.git"
GIT_TAG="v${APP_VERSION}"
COMPOSER_BIN="/usr/local/bin/composer"
COMPOSER_HOME_DIR="/tmp/composer-home"

exec > >(tee -a "${LOG_FILE}") 2>&1

echo "[$(date '+%F %T')] ===== TYPO3 CMS ${APP_VERSION} Setup Started ====="

[[ ${EUID} -ne 0 ]] && { echo "[ERROR] Run as root."; exit 1; }

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export COMPOSER_ALLOW_SUPERUSER=1
export COMPOSER_HOME="${COMPOSER_HOME_DIR}"

log()  { echo "[*] $1"; }
warn() { echo "[!] $1"; }
die()  { echo "[ERROR] $1" >&2; exit 1; }

stop_conflicting_services() {
    log "Stopping conflicting web services..."
    systemctl stop "${APP_NAME}.service" 2>/dev/null || true
    systemctl stop typo3.service 2>/dev/null || true
    systemctl stop magento.service 2>/dev/null || true
    systemctl stop commerce-web.service 2>/dev/null || true
    systemctl stop drupal.service 2>/dev/null || true
    systemctl stop wordpress.service 2>/dev/null || true
    systemctl stop apache2.service 2>/dev/null || true
    pkill -f '/usr/sbin/apache2' 2>/dev/null || true
    sleep 2
}

install_packages() {
    log "Adding PHP 7.4 repository and installing packages..."
    apt-get update -qq
    apt-get install -y -qq software-properties-common ca-certificates curl wget git unzip tar sudo gnupg2 lsb-release
    add-apt-repository ppa:ondrej/php -y >/dev/null 2>&1 || true
    apt-get update -qq

    apt-get install -y -qq \
        apache2 \
        php7.4 libapache2-mod-php7.4 php7.4-cli php7.4-common \
        php7.4-mysql php7.4-gd php7.4-xml php7.4-mbstring php7.4-json \
        php7.4-zip php7.4-curl php7.4-intl php7.4-soap php7.4-apcu php7.4-opcache \
        mariadb-server mariadb-client

    update-alternatives --set php /usr/bin/php7.4 2>/dev/null || true
}

configure_mariadb() {
    log "Configuring MariaDB database..."
    mkdir -p /etc/mysql/mariadb.conf.d
    cat > /etc/mysql/mariadb.conf.d/99-portal-typo3.cnf <<'MYSQLCFG'
[mysqld]
character-set-server=utf8mb4
collation-server=utf8mb4_unicode_ci
sql_mode=NO_ENGINE_SUBSTITUTION
max_allowed_packet=64M
innodb_file_per_table=1
MYSQLCFG

    systemctl enable mariadb --quiet
    systemctl restart mariadb
    sleep 5

    mysql -u root <<SQLCMDS
DROP DATABASE IF EXISTS \`${DB_NAME}\`;
CREATE DATABASE \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
DROP USER IF EXISTS '${DB_USER}'@'localhost';
CREATE USER '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'localhost';
FLUSH PRIVILEGES;
SQLCMDS

    log "Database ready: ${DB_NAME} / ${DB_USER}"
}

install_composer_1_fallback() {
    log "Installing Composer 1.10.27 fallback for legacy TYPO3 dependencies..."
    apt-get remove -y composer >/dev/null 2>&1 || true
    rm -f "${COMPOSER_BIN}"
    mkdir -p "${COMPOSER_HOME_DIR}/cache"
    curl -fsSL "https://getcomposer.org/download/1.10.27/composer.phar" -o "${COMPOSER_BIN}"
    chmod +x "${COMPOSER_BIN}"
    chown -R www-data:www-data "${COMPOSER_HOME_DIR}"
    /usr/bin/php7.4 "${COMPOSER_BIN}" --version || true
}

fetch_typo3_release_package() {
    log "Preparing TYPO3 CMS ${APP_VERSION} source..."
    rm -rf "${TYPO3_DIR}" "${SRC_DIR}"
    mkdir -p "${SRC_DIR}" /var/www/html

    cd "${SRC_DIR}"

    if ! curl -fL --retry 3 --connect-timeout 20 --max-time 300 "${RELEASE_URL_PRIMARY}" -o "${TARBALL}"; then
        warn "Primary TYPO3 release URL failed. Trying fallback URL."
        curl -fL --retry 3 --connect-timeout 20 --max-time 300 "${RELEASE_URL_FALLBACK}" -o "${TARBALL}"
    fi

    if ! tar -tzf "${TARBALL}" >/dev/null 2>&1; then
        warn "TYPO3 release package could not be validated as tar.gz. Falling back to git clone."
        rm -f "${TARBALL}"
        return 1
    fi

    mkdir -p "${SRC_DIR}/extract"
    tar -xzf "${TARBALL}" -C "${SRC_DIR}/extract"

    RELEASE_ROOT="$(find "${SRC_DIR}/extract" -maxdepth 2 -type f -name index.php -printf '%h\n' | head -1 || true)"
    if [[ -z "${RELEASE_ROOT}" ]]; then
        warn "Could not locate TYPO3 index.php in release package. Falling back to git clone."
        return 1
    fi

    mkdir -p "${TYPO3_DIR}"
    cp -a "${RELEASE_ROOT}/." "${TYPO3_DIR}/"
    return 0
}

fetch_typo3_git_fallback() {
    log "Cloning TYPO3 ${APP_VERSION} from GitHub fallback..."
    rm -rf "${TYPO3_DIR}"
    git clone --depth 1 --branch "${GIT_TAG}" "${GIT_URL}" "${TYPO3_DIR}"
}

prepare_typo3_source() {
    if ! fetch_typo3_release_package; then
        fetch_typo3_git_fallback
    fi

    mkdir -p "${TYPO3_DIR}/typo3conf" "${TYPO3_DIR}/fileadmin" "${TYPO3_DIR}/uploads" "${TYPO3_DIR}/typo3temp" "${TYPO3_DIR}/vendor"

    # Trigger the TYPO3 web installer. This keeps version 9.5.0 intact.
    touch "${TYPO3_DIR}/FIRST_INSTALL"

    chown -R www-data:www-data "${TYPO3_DIR}"
    find "${TYPO3_DIR}" -type d -exec chmod 755 {} \;
    find "${TYPO3_DIR}" -type f -exec chmod 644 {} \;
    chmod -R 775 "${TYPO3_DIR}/typo3conf" "${TYPO3_DIR}/fileadmin" "${TYPO3_DIR}/uploads" "${TYPO3_DIR}/typo3temp" "${TYPO3_DIR}/vendor"

    # If the release package did not include vendor dependencies, install them.
    if [[ ! -d "${TYPO3_DIR}/vendor/composer" ]]; then
        warn "vendor/composer not found. Installing dependencies using Composer 1 fallback."
        install_composer_1_fallback
        cd "${TYPO3_DIR}"
        mkdir -p "${COMPOSER_HOME_DIR}/cache"
        chown -R www-data:www-data "${TYPO3_DIR}" "${COMPOSER_HOME_DIR}"

        set +e
        sudo -u www-data COMPOSER_HOME="${COMPOSER_HOME_DIR}" /usr/bin/php7.4 "${COMPOSER_BIN}" install \
            --no-dev \
            --no-interaction \
            --prefer-dist \
            > /tmp/typo3-composer-install.log 2>&1
        COMPOSER_RC=$?
        set -e

        if [[ "${COMPOSER_RC}" -ne 0 ]]; then
            echo "[ERROR] Composer dependency install failed. Last 120 lines:"
            tail -120 /tmp/typo3-composer-install.log || true
            exit 1
        fi
    fi

    [[ -f "${TYPO3_DIR}/index.php" ]] || die "TYPO3 index.php not found in ${TYPO3_DIR}."
    [[ -d "${TYPO3_DIR}/typo3" ]] || die "TYPO3 backend directory not found in ${TYPO3_DIR}/typo3."

    chown -R www-data:www-data "${TYPO3_DIR}"
    log "TYPO3 source prepared at ${TYPO3_DIR}."
}

configure_apache_php() {
    log "Configuring Apache and PHP runtime..."
    systemctl stop apache2.service 2>/dev/null || true
    systemctl disable apache2.service 2>/dev/null || true

    a2dismod mpm_event mpm_worker 2>/dev/null || true
    a2enmod mpm_prefork 2>/dev/null || true

    for mod in php8.4 php8.3 php8.2 php8.1 php8.0; do
        a2dismod "$mod" 2>/dev/null || true
    done

    a2enmod php7.4 rewrite headers expires 2>/dev/null || true
    a2dissite 000-default 2>/dev/null || true

    cat > /etc/apache2/sites-available/typo3.conf <<'VHOST'
<VirtualHost *:80>
    ServerAdmin admin@localhost
    DocumentRoot /var/www/html/typo3
    ServerName localhost

    <Directory /var/www/html/typo3>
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
TraceEnable On

<IfModule php7_module>
    php_value memory_limit 512M
    php_value upload_max_filesize 128M
    php_value post_max_size 128M
    php_value max_execution_time 300
    php_value max_input_vars 3000
    php_flag display_errors Off
</IfModule>
APACHECONF

    a2dissite magento commerce drupal wordpress 2>/dev/null || true
    a2ensite typo3 2>/dev/null || true
    a2enconf portal-runtime 2>/dev/null || true

    log "Applying TYPO3 PHP runtime settings..."
    for ini in /etc/php/7.4/apache2/php.ini /etc/php/7.4/cli/php.ini; do
        [[ -f "$ini" ]] || continue
        sed -i 's/^memory_limit = .*/memory_limit = 512M/' "$ini"
        sed -i 's/^upload_max_filesize = .*/upload_max_filesize = 128M/' "$ini"
        sed -i 's/^post_max_size = .*/post_max_size = 128M/' "$ini"
        sed -i 's/^max_execution_time = .*/max_execution_time = 300/' "$ini"
        sed -i 's/^display_errors = .*/display_errors = Off/' "$ini"
        sed -i 's/^error_reporting = .*/error_reporting = E_ALL \& ~E_DEPRECATED \& ~E_STRICT \& ~E_NOTICE/' "$ini"

        if grep -q '^max_input_vars' "$ini"; then
            sed -i 's/^max_input_vars = .*/max_input_vars = 3000/' "$ini"
        elif grep -q '^;max_input_vars' "$ini"; then
            sed -i 's/^;max_input_vars = .*/max_input_vars = 3000/' "$ini"
        else
            echo 'max_input_vars = 3000' >> "$ini"
        fi
    done

    apachectl configtest || die "Apache configuration test failed."
}

create_systemd_service() {
    log "Creating neutral systemd service: ${APP_NAME}.service"

    cat > /usr/local/bin/portal-web-apache.sh <<'WRAPPER'
#!/bin/bash
. /etc/apache2/envvars
mkdir -p "${APACHE_RUN_DIR}" "${APACHE_LOCK_DIR}" "${APACHE_LOG_DIR}" 2>/dev/null || true
exec /usr/sbin/apache2 -D FOREGROUND
WRAPPER
    chmod +x /usr/local/bin/portal-web-apache.sh

    cat > "${SERVICE_FILE}" <<UNIT
[Unit]
Description=Portal Web Runtime
After=network.target mariadb.service
Wants=mariadb.service

[Service]
Type=simple
ExecStart=/usr/local/bin/portal-web-apache.sh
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
        200|301|302|303|403) log "HTTP check passed with status ${HTTP_CODE}." ;;
        *) die "HTTP check failed with status ${HTTP_CODE}." ;;
    esac
}

print_info() {
    echo ""
    echo "============================================================"
    echo "  SERVICE NAME : ${APP_NAME}.service"
    echo "  PORT         : ${APP_PORT}"
    echo "  URL          : http://localhost/"
    echo "  INSTALLER    : http://localhost/"
    echo "  BACKEND      : http://localhost/typo3/"
    echo "  TYPO3        : ${APP_VERSION}"
    echo "  DB ENGINE    : $(mysql --version | head -1)"
    echo "  DB NAME      : ${DB_NAME}"
    echo "  DB USER      : ${DB_USER}"
    echo "  DB PASS      : ${DB_PASS}"
    echo "  ADMIN USER   : ${ADMIN_USER}"
    echo "  ADMIN PASS   : ${ADMIN_PASS}"
    echo "  PHP VERSION  : $(php7.4 -r 'echo PHP_VERSION;' 2>/dev/null || php -v | head -1)"
    echo "  STATUS       : $(systemctl is-active ${APP_NAME}.service)"
    echo "============================================================"
    echo ""
    echo "Open http://<VM-IP>/ and continue the TYPO3 9.5.0 web installer."
    echo "Use DB host localhost, DB name ${DB_NAME}, DB user ${DB_USER}, DB pass ${DB_PASS}."
    echo "Create the backend user as ${ADMIN_USER} / ${ADMIN_PASS} during the wizard."
    echo ""
}

stop_conflicting_services
install_packages
configure_mariadb
prepare_typo3_source
configure_apache_php
create_systemd_service
health_check
print_info
