#!/bin/bash
# =============================================================================
# GlassFish Server 4.1.1 - Main Application Setup
# CVEs Covered: CVE-2017-1000028 | CVE-2011-0807
# Target OS: Ubuntu 22.04
# =============================================================================

set -e

# ─── Configuration ────────────────────────────────────────────────────────────
GLASSFISH_VERSION="4.1.1"
GLASSFISH_ZIP="glassfish-${GLASSFISH_VERSION}.zip"
GLASSFISH_URL="http://download.oracle.com/glassfish/${GLASSFISH_VERSION}/release/${GLASSFISH_ZIP}"
INSTALL_BASE="/opt"
INSTALL_DIR="${INSTALL_BASE}/glassfish4"
DOMAIN_NAME="domain1"
SERVICE_NAME="glassfish"
GF_USER="glassfish"
GF_GROUP="glassfish"
HTTP_PORT="8080"
HTTPS_PORT="8181"
ADMIN_PORT="4848"
JAVA_MIN_VERSION="8"
# ──────────────────────────────────────────────────────────────────────────────

log()  { echo "[*] $1"; }
warn() { echo "[!] $1"; }
die()  { echo "[✗] $1" >&2; exit 1; }

require_root() {
    [ "$(id -u)" -eq 0 ] || die "This script must be run as root."
}

install_dependencies() {
    log "Updating package lists..."
    apt-get update -y -q

    log "Installing Java 8 and required utilities..."
    apt-get install -y -q \
        openjdk-8-jdk \
        wget \
        unzip \
        curl \
        net-tools 2>/dev/null || true

    # Confirm Java is available
    JAVA_BIN=$(update-alternatives --list java 2>/dev/null | grep "java-8" | head -1)
    if [ -z "$JAVA_BIN" ]; then
        JAVA_BIN=$(which java 2>/dev/null)
    fi
    [ -n "$JAVA_BIN" ] || die "Java installation failed or not found."
    log "Java located at: $JAVA_BIN"
}

resolve_java_home() {
    # Prefer Java 8 explicitly for GlassFish 4.x compatibility
    J8=$(update-alternatives --list java 2>/dev/null | grep "java-8" | head -1)
    if [ -n "$J8" ]; then
        # Strip /bin/java to get JAVA_HOME
        echo "${J8%/bin/java}"
    else
        # Fallback: derive from 'java' on PATH
        REAL=$(readlink -f "$(which java)")
        echo "${REAL%/bin/java}"
    fi
}

create_glassfish_user() {
    if id "$GF_USER" &>/dev/null; then
        warn "User '$GF_USER' already exists. Skipping creation."
    else
        log "Creating system user '$GF_USER'..."
        groupadd -r "$GF_GROUP" 2>/dev/null || true
        useradd -r -g "$GF_GROUP" -d "$INSTALL_DIR" -s /usr/sbin/nologin \
            -c "GlassFish Application Server" "$GF_USER"
    fi
}

download_glassfish() {
    if [ -d "$INSTALL_DIR" ]; then
        warn "GlassFish installation directory '$INSTALL_DIR' already exists."
        warn "Skipping download and extraction. Remove '$INSTALL_DIR' to force reinstall."
        return 0
    fi

    log "Downloading GlassFish ${GLASSFISH_VERSION}..."
    wget -q --show-progress -O "/tmp/${GLASSFISH_ZIP}" "$GLASSFISH_URL" \
        || die "Download failed. Check connectivity or URL: $GLASSFISH_URL"

    log "Verifying archive integrity..."
    file "/tmp/${GLASSFISH_ZIP}" | grep -q "Zip archive" \
        || die "Downloaded file does not appear to be a valid ZIP archive."

    log "Extracting GlassFish to ${INSTALL_BASE}..."
    unzip -q "/tmp/${GLASSFISH_ZIP}" -d "$INSTALL_BASE" \
        || die "Extraction failed."

    # Confirm expected directory exists post-extraction
    [ -d "$INSTALL_DIR" ] \
        || die "Expected directory '$INSTALL_DIR' not found after extraction."

    rm -f "/tmp/${GLASSFISH_ZIP}"
    log "Cleaned up temporary archive."
}

configure_glassfish() {
    log "Setting ownership on installation directory..."
    chown -R "${GF_USER}:${GF_GROUP}" "$INSTALL_DIR"

    log "Setting executable permissions..."
    chmod +x "${INSTALL_DIR}/bin/asadmin"
    find "${INSTALL_DIR}/glassfish/bin/" -type f -exec chmod +x {} \;

    # Disable the update center notifier (noisy, unnecessary)
    UC_FILE="${INSTALL_DIR}/glassfish/domains/${DOMAIN_NAME}/config/domain.xml"
    if [ -f "$UC_FILE" ]; then
        sed -i 's/enabled="true" name="UC"/enabled="false" name="UC"/g' "$UC_FILE" 2>/dev/null || true
    fi

    # Disable autodeploy polling log noise (keep autodeploy enabled)
    log "Domain '${DOMAIN_NAME}' configuration retained with defaults (ports: HTTP=${HTTP_PORT}, Admin=${ADMIN_PORT})."
}

create_systemd_service() {
    JAVA_HOME_PATH=$(resolve_java_home)
    log "Resolved JAVA_HOME: ${JAVA_HOME_PATH}"

    log "Creating systemd service unit: ${SERVICE_NAME}.service"
    cat > "/etc/systemd/system/${SERVICE_NAME}.service" << EOF
[Unit]
Description=GlassFish Application Server ${GLASSFISH_VERSION}
Documentation=https://javaee.github.io/glassfish/
After=network.target network-online.target
Wants=network-online.target

[Service]
Type=forking
User=${GF_USER}
Group=${GF_GROUP}
Environment=JAVA_HOME=${JAVA_HOME_PATH}
Environment=PATH=${JAVA_HOME_PATH}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
WorkingDirectory=${INSTALL_DIR}
ExecStart=${INSTALL_DIR}/bin/asadmin start-domain ${DOMAIN_NAME}
ExecStop=${INSTALL_DIR}/bin/asadmin stop-domain ${DOMAIN_NAME}
ExecReload=${INSTALL_DIR}/bin/asadmin restart-domain ${DOMAIN_NAME}
PIDFile=${INSTALL_DIR}/glassfish/domains/${DOMAIN_NAME}/config/pid
TimeoutStartSec=90
TimeoutStopSec=60
Restart=on-failure
RestartSec=15
StandardOutput=journal
StandardError=journal
SyslogIdentifier=${SERVICE_NAME}

[Install]
WantedBy=multi-user.target
EOF

    log "Reloading systemd daemon..."
    systemctl daemon-reload

    log "Enabling service to start on boot..."
    systemctl enable "${SERVICE_NAME}"

    log "Starting GlassFish service..."
    systemctl start "${SERVICE_NAME}"

    # Wait for GlassFish to fully initialize
    log "Waiting for GlassFish to initialize (up to 60 seconds)..."
    for i in $(seq 1 12); do
        sleep 5
        HTTP_STATUS=$(curl -s -o /dev/null -w "%{http_code}" \
            "http://localhost:${HTTP_PORT}/" 2>/dev/null || echo "000")
        if [ "$HTTP_STATUS" = "200" ] || [ "$HTTP_STATUS" = "302" ] || [ "$HTTP_STATUS" = "404" ]; then
            log "GlassFish HTTP listener responded (status: ${HTTP_STATUS})."
            break
        fi
        log "  Attempt ${i}/12 - waiting..."
    done
}

print_service_info() {
    echo ""
    echo "╔══════════════════════════════════════════════════════╗"
    echo "║        GlassFish Server ${GLASSFISH_VERSION} — Service Info        ║"
    echo "╠══════════════════════════════════════════════════════╣"
    printf "║  %-20s : %-30s ║\n" "Service Name"   "${SERVICE_NAME}"
    printf "║  %-20s : %-30s ║\n" "HTTP Port"      "${HTTP_PORT}"
    printf "║  %-20s : %-30s ║\n" "HTTPS Port"     "${HTTPS_PORT}"
    printf "║  %-20s : %-30s ║\n" "Admin Port"     "${ADMIN_PORT}"
    printf "║  %-20s : %-30s ║\n" "Install Dir"    "${INSTALL_DIR}"
    printf "║  %-20s : %-30s ║\n" "Domain"         "${DOMAIN_NAME}"
    printf "║  %-20s : %-30s ║\n" "Run As User"    "${GF_USER}"
    printf "║  %-20s : %-30s ║\n" "Service Status" "$(systemctl is-active ${SERVICE_NAME} 2>/dev/null)"
    echo "╚══════════════════════════════════════════════════════╝"
    echo ""
}

# ─── Main ─────────────────────────────────────────────────────────────────────
require_root
install_dependencies
create_glassfish_user
download_glassfish
configure_glassfish
create_systemd_service
print_service_info
