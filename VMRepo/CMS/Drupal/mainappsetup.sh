#!/usr/bin/env bash
# =============================================================================
# mainappsetup.sh — Drupal v7.57
# CVEs    : CVE-2018-7600 (Drupalgeddon2 — unauthenticated RCE via form API)
#           CVE-2018-7602 (Drupalgeddon3 — RCE via update path)
#           CVE-2014-3704 (SQLi via OpenID login form)
# Target  : Ubuntu 22.04 LTS
# Port    : 80
# Install : /var/www/html/drupal
# Service : drupal.service
# Stack   : Apache2 + PHP 7.4 (via ondrej/php PPA) + MySQL 8.0
# Note    : Drupal 7.57 is incompatible with PHP 8.x — requires PHP 7.4
# =============================================================================

set -euo pipefail

APP_NAME="drupal"
APP_VERSION="7.57"
APP_PORT=80
DRUPAL_DIR="/var/www/html/drupal"
DB_NAME="drupaldb"
DB_USER="drupaluser"
DB_PASS="drupalpass123"
DOWNLOAD_URL="https://ftp.drupal.org/files/projects/drupal-7.57.tar.gz"
TARBALL="drupal-7.57.tar.gz"
SERVICE_FILE="/etc/systemd/system/${APP_NAME}.service"
LOG_FILE="/var/log/${APP_NAME}-install.log"

exec > >(tee -a "${LOG_FILE}") 2>&1
echo "[$(date '+%F %T')] ===== Drupal v${APP_VERSION} Setup Started ====="

[[ $EUID -ne 0 ]] && { echo "[ERROR] Run as root."; exit 1; }

export DEBIAN_FRONTEND=noninteractive

# ── Step 1 : PHP 7.4 via ondrej/php PPA (Drupal 7.x is PHP 8.x incompatible) ─
echo "[*] Adding ondrej/php PPA for PHP 7.4..."
apt-get update -qq
apt-get install -y -qq software-properties-common curl wget
add-apt-repository ppa:ondrej/php -y
apt-get update -qq

echo "[*] Installing PHP 7.4, Apache2, MySQL..."
apt-get install -y -qq \
    apache2 \
    php7.4 libapache2-mod-php7.4 \
    php7.4-mysql php7.4-gd php7.4-xml php7.4-mbstring \
    php7.4-json php7.4-zip php7.4-curl \
    mysql-server

# Stop apache2.service — managed by drupal.service
systemctl stop apache2 2>/dev/null || true
systemctl disable apache2 2>/dev/null || true

# ── Step 2 : MySQL — no root password ────────────────────────────────────────
echo "[*] Configuring MySQL..."
systemctl enable mysql --quiet
systemctl start  mysql
sleep 3

mysql -u root << SQLCMDS
ALTER USER 'root'@'localhost' IDENTIFIED WITH mysql_native_password BY '';
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\`;
CREATE USER IF NOT EXISTS '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'localhost';
FLUSH PRIVILEGES;
SQLCMDS

# ── Step 3 : Download & extract Drupal 7.57 ──────────────────────────────────
mkdir -p /opt/src
cd /opt/src
if [[ ! -f "${TARBALL}" ]]; then
    echo "[*] Downloading ${TARBALL}..."
    wget -q "${DOWNLOAD_URL}" -O "${TARBALL}"
fi

echo "[*] Extracting to ${DRUPAL_DIR}..."
mkdir -p /var/www/html
tar -xzf "${TARBALL}" -C /var/www/html
mv /var/www/html/drupal-${APP_VERSION} "${DRUPAL_DIR}" 2>/dev/null || true

# ── Step 4 : settings.php (vulnerable configuration) ─────────────────────────
echo "[*] Writing vulnerable settings.php..."
cp "${DRUPAL_DIR}/sites/default/default.settings.php" \
   "${DRUPAL_DIR}/sites/default/settings.php"

cat >> "${DRUPAL_DIR}/sites/default/settings.php" << SETTINGS

// Database connection
\$databases = array(
  'default' => array(
    'default' => array(
      'database' => '${DB_NAME}',
      'username' => '${DB_USER}',
      'password' => '${DB_PASS}',
      'host'     => 'localhost',
      'port'     => '',
      'driver'   => 'mysql',
      'prefix'   => '',
    ),
  ),
);

// Intentionally vulnerable settings
\$conf['error_level']             = 2;    // Display all errors (E_ALL)
\$conf['cache']                   = 0;    // Caching off (slows attack detection)
\$conf['preprocess_css']          = 0;
\$conf['preprocess_js']           = 0;
\$conf['allow_authorize_operations'] = 1; // Allow module install from web UI
// Hash salt — intentionally weak
\$drupal_hash_salt = 'weak-insecure-hash-salt-for-range';
SETTINGS

mkdir -p "${DRUPAL_DIR}/sites/default/files"
chown -R www-data:www-data "${DRUPAL_DIR}"
chmod 755 "${DRUPAL_DIR}/sites/default"
chmod 644 "${DRUPAL_DIR}/sites/default/settings.php"
chmod 777 "${DRUPAL_DIR}/sites/default/files"

# ── Step 5 : Apache VirtualHost ───────────────────────────────────────────────
echo "[*] Configuring Apache VirtualHost..."
cat > /etc/apache2/sites-available/drupal.conf << 'VHOST'
<VirtualHost *:80>
    ServerAdmin  admin@localhost
    DocumentRoot /var/www/html/drupal
    ServerName   localhost

    ServerTokens   Full
    ServerSignature On

    <Directory /var/www/html/drupal>
        Options Indexes FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    ErrorLog  ${APACHE_LOG_DIR}/drupal_error.log
    CustomLog ${APACHE_LOG_DIR}/drupal_access.log combined
</VirtualHost>
VHOST

# Disable mod_php 8.x if loaded, enable 7.4
a2dismod php8.1 2>/dev/null || true
a2enmod  php7.4 rewrite 2>/dev/null || true
a2dissite 000-default 2>/dev/null || true
a2ensite  drupal 2>/dev/null || true

# ── Step 6 : PHP 7.4 ini — display errors, allow_url_include ─────────────────
for ini in /etc/php/7.4/apache2/php.ini /etc/php/7.4/cli/php.ini; do
    [[ -f "$ini" ]] || continue
    sed -i 's/expose_php = Off/expose_php = On/'                "$ini"
    sed -i 's/display_errors = Off/display_errors = On/'        "$ini"
    sed -i 's/allow_url_include = Off/allow_url_include = On/'  "$ini" || true
    sed -i 's/upload_max_filesize = .*/upload_max_filesize = 128M/' "$ini"
    sed -i 's/post_max_size = .*/post_max_size = 128M/'             "$ini"
done

# ── Step 7 : Run Drupal install via Drush ─────────────────────────────────────
echo "[*] Running Drupal site install via Drush..."
# Install Drush 8 (compatible with Drupal 7)
if ! command -v drush &>/dev/null; then
    wget -q https://github.com/drush-ops/drush/releases/download/8.4.12/drush.phar \
        -O /usr/local/bin/drush 2>/dev/null || true
    chmod +x /usr/local/bin/drush 2>/dev/null || true
fi

# Start Apache temporarily for install
apachectl start 2>/dev/null || true
sleep 2

if command -v drush &>/dev/null; then
    cd "${DRUPAL_DIR}"
    sudo -u www-data drush site-install standard \
        --db-url="mysql://${DB_USER}:${DB_PASS}@localhost/${DB_NAME}" \
        --account-name=admin \
        --account-pass=admin \
        --site-name="Corp Intranet" \
        --site-mail="admin@corp.local" \
        -y 2>/dev/null || true
fi

apachectl stop 2>/dev/null || true

# ── Step 8 : Systemd unit ─────────────────────────────────────────────────────
cat > "${SERVICE_FILE}" << UNIT
[Unit]
Description=Drupal CMS v${APP_VERSION} (Apache2 + PHP 7.4)
Documentation=https://www.drupal.org/docs/7
After=network.target mysql.service
Wants=mysql.service

[Service]
Type=forking
ExecStart=/usr/sbin/apachectl start
ExecStop=/usr/sbin/apachectl stop
ExecReload=/usr/sbin/apachectl graceful
PIDFile=/var/run/apache2/apache2.pid
PrivateTmp=false
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

# ── Step 9 : Enable & start ───────────────────────────────────────────────────
systemctl daemon-reload
systemctl enable "${APP_NAME}.service" --quiet
systemctl start  "${APP_NAME}.service"
sleep 3

if systemctl is-active --quiet "${APP_NAME}.service"; then
    echo ""
    echo "============================================================"
    echo "  SERVICE NAME : ${APP_NAME}.service"
    echo "  PORT         : ${APP_PORT}"
    echo "  URL          : http://localhost:${APP_PORT}/drupal"
    echo "  WP ADMIN     : http://localhost:${APP_PORT}/drupal/?q=user/login"
    echo "  CREDENTIALS  : admin / admin"
    echo "  VERSION      : Drupal ${APP_VERSION}"
    echo "  STATUS       : $(systemctl is-active ${APP_NAME}.service)"
    echo "  CVE-2018-7600 PoC endpoint: /drupal/?q=user/password&name[%23post_render][]=passthru&name[%23type]=markup&name[%23markup]=id"
    echo "============================================================"
else
    echo "[ERROR] Service failed to start."
    apachectl configtest 2>&1 || true
    journalctl -u "${APP_NAME}.service" -n 30 --no-pager 2>/dev/null || true
    exit 1
fi
