#!/usr/bin/env bash
# =============================================================================
# mainappsetup.sh — Web platform setup
# Target  : Ubuntu 22.04 LTS
# Port    : 80
# Install : /opt/nginx
# Service : webops.service
# =============================================================================

set -euo pipefail

APP_NAME="webops"
APP_VERSION="1.14.0"
APP_PORT=80
DOWNLOAD_URL="https://nginx.org/download/nginx-1.14.0.tar.gz"
TARBALL="nginx-1.14.0.tar.gz"
SRC_PARENT="/opt/src"
SRC_DIR="${SRC_PARENT}/nginx-${APP_VERSION}"
INSTALL_DIR="/opt/nginx"
SERVICE_FILE="/etc/systemd/system/${APP_NAME}.service"
LOG_FILE="/var/log/${APP_NAME}-install.log"

exec > >(tee -a "${LOG_FILE}") 2>&1
echo "[$(date '+%F %T')] ===== ${APP_NAME} v${APP_VERSION} Setup Started ====="

[[ $EUID -ne 0 ]] && { echo "[ERROR] Run as root."; exit 1; }

export DEBIAN_FRONTEND=noninteractive

# ── Step 1 : Build dependencies ──────────────────────────────────────────────
echo "[*] Installing build dependencies..."
apt-get update -qq
apt-get install -y -qq \
    build-essential gcc make wget \
    libpcre3-dev zlib1g-dev libssl-dev libgd-dev

# ── Step 2 : Download ─────────────────────────────────────────────────────────
mkdir -p "${SRC_PARENT}"
cd "${SRC_PARENT}"
if [[ ! -f "${TARBALL}" ]]; then
    echo "[*] Downloading ${TARBALL}..."
    wget -q "${DOWNLOAD_URL}" -O "${TARBALL}"
fi
[[ -d "${SRC_DIR}" ]] || tar -xzf "${TARBALL}" -C "${SRC_PARENT}"

# ── Step 3 : Configure ────────────────────────────────────────────────────────
cd "${SRC_DIR}"

echo "[*] Applying Ubuntu 22.04 build compatibility patches..."
# nginx 1.14.0 references crypt_data.current_salt, which is absent on newer glibc.
sed -i '/current_salt/d' src/os/unix/ngx_user.c
# Remove any previous failed build output so configure regenerates clean Makefiles.
make clean >/dev/null 2>&1 || true

echo "[*] Configuring web service components..."
# Ubuntu 22.04/GCC treats old nginx 1.14.0 function-pointer cast warnings as build failures.
./configure \
    --prefix="${INSTALL_DIR}" \
    --with-http_ssl_module \
    --with-http_v2_module \
    --with-http_stub_status_module \
    --with-http_auth_request_module \
    --with-http_gzip_static_module \
    --with-cc-opt="-Wno-deprecated-declarations -Wno-error=cast-function-type" \
    2>&1 | tail -18

# ── Step 4 : Compile & install ────────────────────────────────────────────────
echo "[*] Compiling..."
make -j"$(nproc)" -s
echo "[*] Installing to ${INSTALL_DIR}..."
make install -s

# ── Step 5 : Vulnerable nginx.conf ───────────────────────────────────────────
echo "[*] Writing vulnerable nginx.conf..."
cat > "${INSTALL_DIR}/conf/nginx.conf" << 'NGINXCONF'
# =============================================================================
# Nginx 1.14.0 — Intentionally Vulnerable Configuration
# CVE-2017-7529 : Integer overflow in range filter (large Range: headers)
# CVE-2019-9516 : HTTP/2 header flood (h2c enabled, no request limits)
# =============================================================================

worker_processes 1;
error_log logs/error.log;
pid       logs/nginx.pid;
daemon    on;

events {
    worker_connections 1024;
}

http {
    include      mime.types;
    default_type application/octet-stream;

    # Version disclosure — assists fingerprinting & targeting
    server_tokens on;

    # Oversized header buffers enable CVE-2017-7529 range header attack
    client_header_buffer_size   64k;
    large_client_header_buffers 8 64k;
    client_max_body_size        256m;

    access_log logs/access.log;
    sendfile   on;

    server {
        listen      80;
        server_name localhost;
        root        html;
        index       index.html index.htm;

        # Directory listing — information disclosure
        autoindex            on;
        autoindex_exact_size off;
        autoindex_localtime  on;

        # Headers that expose technology stack
        add_header X-Powered-By    "nginx/1.14.0 (Ubuntu)";
        add_header Server          "nginx/1.14.0";

        # CORS fully open — no origin restriction
        add_header Access-Control-Allow-Origin  "*";
        add_header Access-Control-Allow-Methods "GET, POST, PUT, DELETE, OPTIONS";
        add_header Access-Control-Allow-Headers "*";

        # No security headers (no CSP, HSTS, X-Frame-Options, X-Content-Type)

        # Stub status exposed with no auth (info disclosure + metric leak)
        location /nginx-status {
            stub_status on;
            allow all;
        }

        location / {
            try_files $uri $uri/ =404;
        }
    }
}
NGINXCONF

# Seed index
cat > "${INSTALL_DIR}/html/index.html" << 'HTML'
<!DOCTYPE html>
<html><head><title>Internal Web Server</title></head>
<body><h2>Internal Web Server</h2><p>Contact IT for access.</p></body>
</html>
HTML

# ── Step 6 : Systemd unit ─────────────────────────────────────────────────────
cat > "${SERVICE_FILE}" << UNIT
[Unit]
Description=Web Operations Service
After=network.target
Wants=network.target

[Service]
Type=forking
PIDFile=${INSTALL_DIR}/logs/nginx.pid
ExecStartPre=${INSTALL_DIR}/sbin/nginx -t -q
ExecStart=${INSTALL_DIR}/sbin/nginx
ExecReload=/bin/kill -s HUP \$MAINPID
ExecStop=/bin/kill -s QUIT \$MAINPID
PrivateTmp=false
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

# ── Step 7 : Enable & start ───────────────────────────────────────────────────
systemctl daemon-reload
systemctl enable "${APP_NAME}.service" --quiet
systemctl start  "${APP_NAME}.service"
sleep 2

if systemctl is-active --quiet "${APP_NAME}.service"; then
    echo ""
    echo "============================================================"
    echo "  SERVICE NAME : ${APP_NAME}.service"
    echo "  PORT         : ${APP_PORT}"
    echo "  INSTALL PATH : ${INSTALL_DIR}"
    echo "  STATUS       : $(systemctl is-active ${APP_NAME}.service)"
    echo "============================================================"
else
    echo "[ERROR] Service failed to start."
    "${INSTALL_DIR}/sbin/nginx" -t 2>&1 || true
    journalctl -u "${APP_NAME}.service" -n 20 --no-pager 2>/dev/null || true
    exit 1
fi