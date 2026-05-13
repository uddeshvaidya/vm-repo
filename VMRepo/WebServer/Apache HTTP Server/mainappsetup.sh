#!/usr/bin/env bash
# =============================================================================
# mainappsetup.sh — Apache HTTP Server v2.4.49
# CVEs    : CVE-2021-41773 | CVE-2021-42013 | CVE-2017-7679
# Target  : Ubuntu 22.04 LTS
# Port    : 80
# Install : /opt/apache2
# Service : apache-httpd.service
# =============================================================================

set -euo pipefail

# ── Variables ─────────────────────────────────────────────────────────────────
APP_NAME="apache-httpd"
APP_VERSION="2.4.49"
APP_PORT=80
DOWNLOAD_URL="https://archive.apache.org/dist/httpd/httpd-2.4.49.tar.gz"
TARBALL="httpd-2.4.49.tar.gz"
SRC_PARENT="/opt/src"
SRC_DIR="${SRC_PARENT}/httpd-${APP_VERSION}"
INSTALL_DIR="/opt/apache2"
SERVICE_FILE="/etc/systemd/system/${APP_NAME}.service"
LOG_FILE="/var/log/${APP_NAME}-install.log"

# ── Logging ───────────────────────────────────────────────────────────────────
exec > >(tee -a "${LOG_FILE}") 2>&1
echo "[$(date '+%F %T')] ===== ${APP_NAME} v${APP_VERSION} Setup Started ====="

# ── Root check ────────────────────────────────────────────────────────────────
[[ $EUID -ne 0 ]] && { echo "[ERROR] This script must be run as root."; exit 1; }

# ── Step 1 : Install build dependencies ──────────────────────────────────────
echo "[*] Installing build dependencies..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq \
    build-essential gcc make wget \
    libssl-dev libpcre3-dev \
    libapr1-dev libaprutil1-dev \
    libexpat1-dev zlib1g-dev

# ── Step 2 : Download source tarball ──────────────────────────────────────────
mkdir -p "${SRC_PARENT}"
cd "${SRC_PARENT}"

if [[ ! -f "${TARBALL}" ]]; then
    echo "[*] Downloading ${TARBALL}..."
    wget -q "${DOWNLOAD_URL}" -O "${TARBALL}"
    echo "[*] Download complete."
else
    echo "[*] Tarball already present, skipping download."
fi

# ── Step 3 : Extract ──────────────────────────────────────────────────────────
if [[ ! -d "${SRC_DIR}" ]]; then
    echo "[*] Extracting source..."
    tar -xzf "${TARBALL}" -C "${SRC_PARENT}"
fi

# ── Step 4 : Configure ────────────────────────────────────────────────────────
cd "${SRC_DIR}"
echo "[*] Configuring build (using system APR from libapr1-dev)..."
./configure \
    --prefix="${INSTALL_DIR}" \
    --enable-so \
    --enable-ssl \
    --enable-cgi \
    --enable-rewrite \
    --enable-proxy \
    --enable-proxy-http \
    --enable-headers \
    --enable-expires \
    --enable-status \
    --enable-info \
    --enable-deflate \
    --enable-alias \
    --enable-env \
    --enable-dir \
    --enable-mime \
    --with-mpm=prefork \
    2>&1 | tail -5

# ── Step 5 : Compile & Install ────────────────────────────────────────────────
echo "[*] Compiling — this may take a few minutes..."
make -j"$(nproc)" -s

echo "[*] Installing to ${INSTALL_DIR}..."
make install -s

# ── Step 6 : Write intentionally vulnerable httpd.conf ───────────────────────
echo "[*] Writing vulnerable httpd.conf (CVE-2021-41773 / CVE-2021-42013 surface)..."

cat > "${INSTALL_DIR}/conf/httpd.conf" << 'HTTPD_CONF'
# =============================================================================
# Apache 2.4.49 — Intentionally Vulnerable Configuration
# Exposes: CVE-2021-41773 path traversal and CVE-2021-42013 RCE via mod_cgi
# =============================================================================

ServerRoot  "/opt/apache2"
Listen      80
ServerName  localhost
ServerAdmin admin@localhost

# ── Server disclosure (CVE-2017-7679 fingerprinting surface) ──────────────
ServerTokens   Full
ServerSignature On
TraceEnable    On

# ── Module loading (prefork + cgi for CVE-2021-41773 RCE chain) ───────────
# NOTE: mpm_prefork is compiled statically via --with-mpm=prefork — do NOT
# LoadModule it; there is no mod_mpm_prefork.so and adding that line causes
# a startup failure.
LoadModule authn_core_module     modules/mod_authn_core.so
LoadModule authz_core_module     modules/mod_authz_core.so
LoadModule authz_host_module     modules/mod_authz_host.so
LoadModule auth_basic_module     modules/mod_auth_basic.so
LoadModule access_compat_module  modules/mod_access_compat.so
LoadModule log_config_module     modules/mod_log_config.so
LoadModule env_module            modules/mod_env.so
LoadModule mime_module           modules/mod_mime.so
LoadModule dir_module            modules/mod_dir.so
LoadModule alias_module          modules/mod_alias.so
LoadModule setenvif_module       modules/mod_setenvif.so
LoadModule unixd_module          modules/mod_unixd.so
LoadModule version_module        modules/mod_version.so
LoadModule filter_module         modules/mod_filter.so
LoadModule headers_module        modules/mod_headers.so
LoadModule rewrite_module        modules/mod_rewrite.so
LoadModule deflate_module        modules/mod_deflate.so
# LoadModule ssl_module            modules/mod_ssl.so
LoadModule status_module         modules/mod_status.so
LoadModule info_module           modules/mod_info.so
# mod_cgi: required for the RCE stage of CVE-2021-41773 / CVE-2021-42013
LoadModule cgi_module            modules/mod_cgi.so

User  daemon
Group daemon

DocumentRoot "/opt/apache2/htdocs"

# !! VULNERABLE BLOCK — AllowOverride All + ExecCGI under / ────────────────
# This is the exact misconfiguration that enables CVE-2021-41773:
# path traversal escapes DocumentRoot when Require all granted and
# ExecCGI/FollowSymLinks are set at the filesystem root level.
<Directory "/">
    Options Indexes FollowSymLinks MultiViews ExecCGI
    AllowOverride All
    Require all granted
</Directory>

<Directory "/opt/apache2/htdocs">
    Options Indexes FollowSymLinks Includes ExecCGI
    AllowOverride All
    Require all granted
    AddHandler cgi-script .cgi .pl .sh .py
</Directory>

# CGI-bin: broad execution rights, no restrictions
ScriptAlias /cgi-bin/ "/opt/apache2/cgi-bin/"
<Directory "/opt/apache2/cgi-bin">
    Options +ExecCGI +Indexes
    AllowOverride All
    Require all granted
    AddHandler cgi-script .cgi .pl .sh .py
</Directory>

# Unauthenticated server-status and server-info pages (info disclosure)
<Location "/server-status">
    SetHandler server-status
    Require all granted
</Location>
<Location "/server-info">
    SetHandler server-info
    Require all granted
</Location>

# MIME types and defaults
TypesConfig    conf/mime.types
AddDefaultCharset Off
DirectoryIndex index.html index.cgi index.pl

# Logging
ErrorLog  "logs/error_log"
LogLevel  warn
LogFormat "%h %l %u %t \"%r\" %>s %b \"%{Referer}i\" \"%{User-Agent}i\"" combined
CustomLog "logs/access_log" combined
HTTPD_CONF

# ── Step 7 : Seed minimal web content ────────────────────────────────────────
cat > "${INSTALL_DIR}/htdocs/index.html" << 'INDEX'
<!DOCTYPE html>
<html>
<head><title>Internal Application</title></head>
<body>
  <h2>Internal Application</h2>
  <p>Authorised personnel only. Contact IT Helpdesk for access requests.</p>
</body>
</html>
INDEX

mkdir -p "${INSTALL_DIR}/cgi-bin"
cat > "${INSTALL_DIR}/cgi-bin/test.cgi" << 'CGI'
#!/bin/bash
echo "Content-Type: text/plain"
echo ""
echo "Server : $(hostname -f)"
echo "Date   : $(date)"
echo "User   : $(id)"
CGI
chmod +x "${INSTALL_DIR}/cgi-bin/test.cgi"

# ── Step 8 : Create systemd unit ─────────────────────────────────────────────
echo "[*] Creating systemd unit: ${APP_NAME}.service"

cat > "${SERVICE_FILE}" << SYSTEMD
[Unit]
Description=Apache HTTP Server ${APP_VERSION}
Documentation=https://httpd.apache.org/docs/2.4/
After=network.target
Wants=network.target

[Service]
Type=forking
ExecStart=${INSTALL_DIR}/bin/apachectl start
ExecStop=${INSTALL_DIR}/bin/apachectl stop
ExecReload=${INSTALL_DIR}/bin/apachectl graceful
PIDFile=${INSTALL_DIR}/logs/httpd.pid
PrivateTmp=false
LimitNOFILE=65536
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
SYSTEMD

# ── Step 9 : Enable and start ─────────────────────────────────────────────────
echo "[*] Enabling and starting ${APP_NAME}.service..."
systemctl daemon-reload
systemctl enable "${APP_NAME}.service" --quiet
systemctl start  "${APP_NAME}.service"
sleep 3

# ── Step 10 : Verify and report ───────────────────────────────────────────────
if systemctl is-active --quiet "${APP_NAME}.service"; then
    ACTUAL_PORT=$(ss -tlnp 2>/dev/null | awk '/httpd|apache/{print $4}' | grep -oE '[0-9]+$' | head -1)
    echo ""
    echo "============================================================"
    echo "  SERVICE NAME : ${APP_NAME}.service"
    echo "  PORT         : ${APP_PORT}"
    echo "  INSTALL PATH : ${INSTALL_DIR}"
    echo "  VERSION      : Apache HTTP Server ${APP_VERSION}"
    echo "  STATUS       : $(systemctl is-active ${APP_NAME}.service)"
    echo "============================================================"
else
    echo "[ERROR] Service failed to start."
    echo "[INFO]  Config test output:"
    "${INSTALL_DIR}/bin/apachectl" configtest 2>&1 || true
    echo "[INFO]  Last journal entries:"
    journalctl -u "${APP_NAME}.service" -n 20 --no-pager 2>/dev/null || true
    exit 1
fi
