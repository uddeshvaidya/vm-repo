#!/usr/bin/env bash
# =============================================================================
# Application Portal Runtime — Main Application Setup
# Target runtime : JBoss AS 7.1.1.Final
# Target OS      : Ubuntu 22.04
# Default Ports  : HTTP 8080 | Management 9990
#
# NOTE:
# This intentionally keeps JBoss AS at 7.1.1.Final for lab compatibility.
# The jboss-modules.jar compatibility patch below only fixes the Java startup
# crash on modern Java 8 builds; it does NOT upgrade the JBoss AS server version.
# =============================================================================

set -Eeuo pipefail

# ─── Configuration ────────────────────────────────────────────────────────────
JBOSS_VERSION="${JBOSS_VERSION:-7.1.1.Final}"
JBOSS_TARBALL="jboss-as-${JBOSS_VERSION}.tar.gz"
JBOSS_URL="${JBOSS_URL:-https://download.jboss.org/jbossas/7.1/jboss-as-${JBOSS_VERSION}/${JBOSS_TARBALL}}"
INSTALL_DIR="${INSTALL_DIR:-/opt/jboss-as-${JBOSS_VERSION}}"

# Neutral service/user names for range machines.
# Override with SERVICE_NAME=jboss if you specifically want the old unit name.
SERVICE_NAME="${SERVICE_NAME:-portal-web}"
SERVICE_DESC="${SERVICE_DESC:-Application Portal Runtime}"
JBOSS_USER="${JBOSS_USER:-portalweb}"
JBOSS_GROUP="${JBOSS_GROUP:-portalweb}"

HTTP_PORT="${HTTP_PORT:-8080}"
MGMT_PORT="${MGMT_PORT:-9990}"
BIND_ADDR="${BIND_ADDR:-0.0.0.0}"

# Compatibility patch for the __redirected.__SAXParserFactory NPE on newer Java 8.
PATCH_JBOSS_MODULES="${PATCH_JBOSS_MODULES:-yes}"
JBOSS_MODULES_VERSION="${JBOSS_MODULES_VERSION:-1.1.5.GA}"
JBOSS_MODULES_URL="${JBOSS_MODULES_URL:-https://repo1.maven.org/maven2/org/jboss/modules/jboss-modules/${JBOSS_MODULES_VERSION}/jboss-modules-${JBOSS_MODULES_VERSION}.jar}"

LOG_FILE="${LOG_FILE:-/var/log/mainappsetup-portal-web.log}"
# ──────────────────────────────────────────────────────────────────────────────

log()  { echo "[*] $1"; }
warn() { echo "[!] $1"; }
die()  { echo "[✗] $1" >&2; exit 1; }

require_root() {
    [ "$(id -u)" -eq 0 ] || die "This script must be run as root."
}

init_logging() {
    touch "$LOG_FILE" 2>/dev/null || true
    exec > >(tee -a "$LOG_FILE") 2>&1
    echo "[$(date '+%F %T')] ===== mainappsetup started ====="
}

install_dependencies() {
    export DEBIAN_FRONTEND=noninteractive

    log "Updating package lists..."
    apt-get update -y -q

    log "Installing Java 8 and required utilities..."
    # Ubuntu 22.04 images vary. If Java 8 is already present, this keeps it.
    # If the apt package is available in your configured repos, this installs it.
    apt-get install -y -q \
        openjdk-8-jdk \
        wget \
        curl \
        unzip \
        file \
        ca-certificates \
        net-tools 2>/dev/null || true

    JAVA_BIN="$(update-alternatives --list java 2>/dev/null | grep 'java-8' | head -1 || true)"
    [ -n "$JAVA_BIN" ] || JAVA_BIN="$(command -v java 2>/dev/null || true)"
    [ -n "$JAVA_BIN" ] || die "Java was not found. Install Java 8 first, then re-run this script."

    JAVA_VERSION_OUTPUT="$($JAVA_BIN -version 2>&1 | head -1 || true)"
    echo "$JAVA_VERSION_OUTPUT" | grep -Eq '"1\.8\.|"8\.' \
        || die "Detected Java is not Java 8: ${JAVA_VERSION_OUTPUT}. This setup expects Java 8 for this legacy runtime."

    log "Java located at: $JAVA_BIN"
    log "Java version: ${JAVA_VERSION_OUTPUT}"
}

resolve_java_home() {
    local java_bin=""
    java_bin="$(update-alternatives --list java 2>/dev/null | grep 'java-8' | head -1 || true)"
    [ -n "$java_bin" ] || java_bin="$(command -v java 2>/dev/null || true)"
    [ -n "$java_bin" ] || return 1

    local real_java java_home
    real_java="$(readlink -f "$java_bin")"
    java_home="${real_java%/bin/java}"
    java_home="${java_home%/jre}"
    echo "$java_home"
}

cleanup_legacy_unit() {
    # If an older jboss.service was created by a previous version of this script,
    # disable it when using the neutral default service name. This prevents two
    # units from racing for the same 8080/9990 ports after the compatibility patch.
    if [ "$SERVICE_NAME" != "jboss" ] && systemctl list-unit-files 2>/dev/null | grep -q '^jboss\.service'; then
        warn "Found older jboss.service. Disabling it to avoid duplicate port binding."
        systemctl stop jboss.service 2>/dev/null || true
        systemctl disable jboss.service 2>/dev/null || true
        if [ -f /etc/systemd/system/jboss.service ]; then
            mv /etc/systemd/system/jboss.service "/etc/systemd/system/jboss.service.disabled.$(date +%s)" 2>/dev/null || true
        fi
        systemctl daemon-reload 2>/dev/null || true
    fi
}

create_runtime_user() {
    if getent group "$JBOSS_GROUP" >/dev/null 2>&1; then
        warn "Group '$JBOSS_GROUP' already exists. Skipping group creation."
    else
        log "Creating system group '$JBOSS_GROUP'..."
        groupadd -r "$JBOSS_GROUP"
    fi

    if id "$JBOSS_USER" &>/dev/null; then
        warn "User '$JBOSS_USER' already exists. Skipping user creation."
        usermod -d "$INSTALL_DIR" -s /usr/sbin/nologin "$JBOSS_USER" 2>/dev/null || true
    else
        log "Creating system user '$JBOSS_USER'..."
        useradd -r -g "$JBOSS_GROUP" -d "$INSTALL_DIR" -s /usr/sbin/nologin \
            -c "Application Portal Runtime" "$JBOSS_USER"
    fi
}

download_jboss() {
    if [ -d "$INSTALL_DIR" ] && [ -f "$INSTALL_DIR/bin/standalone.sh" ]; then
        warn "Runtime directory '$INSTALL_DIR' already exists. Skipping download."
        return 0
    fi

    log "Downloading runtime archive ${JBOSS_TARBALL}..."
    rm -f "/tmp/${JBOSS_TARBALL}"
    wget -q --show-progress -O "/tmp/${JBOSS_TARBALL}" "$JBOSS_URL" \
        || die "Download failed. Check connectivity or URL: $JBOSS_URL"

    log "Verifying archive..."
    file "/tmp/${JBOSS_TARBALL}" | grep -qiE 'gzip|tar' \
        || die "Downloaded file does not appear to be a valid tar.gz archive."

    log "Extracting runtime to /opt/..."
    tar -xzf "/tmp/${JBOSS_TARBALL}" -C /opt/ \
        || die "Extraction failed."

    [ -d "$INSTALL_DIR" ] \
        || die "Expected directory '$INSTALL_DIR' not found after extraction."

    rm -f "/tmp/${JBOSS_TARBALL}"
    log "Cleaned up temporary archive."
}

apply_jboss_modules_compat_patch() {
    [ "$PATCH_JBOSS_MODULES" = "yes" ] || {
        warn "JBoss Modules compatibility patch disabled by PATCH_JBOSS_MODULES=${PATCH_JBOSS_MODULES}."
        return 0
    }

    [ -f "${INSTALL_DIR}/jboss-modules.jar" ] \
        || die "${INSTALL_DIR}/jboss-modules.jar not found. Cannot apply compatibility patch."

    log "Applying Java 8 compatibility patch for JAXP/SAXParserFactory startup crash..."
    log "Downloading jboss-modules-${JBOSS_MODULES_VERSION}.jar..."

    local tmp_jar="/tmp/jboss-modules-${JBOSS_MODULES_VERSION}.jar"
    rm -f "$tmp_jar"

    if ! curl -fsSL "$JBOSS_MODULES_URL" -o "$tmp_jar"; then
        wget -q -O "$tmp_jar" "$JBOSS_MODULES_URL" \
            || die "Could not download compatibility jar: ${JBOSS_MODULES_URL}"
    fi

    [ -s "$tmp_jar" ] || die "Downloaded compatibility jar is empty."
    file "$tmp_jar" | grep -qiE 'Java archive|Zip archive|jar' \
        || die "Downloaded compatibility file is not a valid jar."

    if [ ! -f "${INSTALL_DIR}/jboss-modules.jar.orig" ]; then
        cp -a "${INSTALL_DIR}/jboss-modules.jar" "${INSTALL_DIR}/jboss-modules.jar.orig"
        log "Original jboss-modules.jar backed up to ${INSTALL_DIR}/jboss-modules.jar.orig"
    fi

    cp -f "$tmp_jar" "${INSTALL_DIR}/jboss-modules.jar"
    chown "${JBOSS_USER}:${JBOSS_GROUP}" "${INSTALL_DIR}/jboss-modules.jar" "${INSTALL_DIR}/jboss-modules.jar.orig" 2>/dev/null || true
    chmod 0644 "${INSTALL_DIR}/jboss-modules.jar"

    log "Compatibility patch applied. JBoss AS version remains ${JBOSS_VERSION}."
}

configure_runtime() {
    log "Setting ownership on installation directory..."
    chown -R "${JBOSS_USER}:${JBOSS_GROUP}" "$INSTALL_DIR"

    log "Setting executable permissions on runtime scripts..."
    find "${INSTALL_DIR}/bin/" -name "*.sh" -exec chmod +x {} \;

    local standalone_xml="${INSTALL_DIR}/standalone/configuration/standalone.xml"
    if [ -f "$standalone_xml" ]; then
        log "Keeping management interface externally reachable for the lab scenario."
        sed -i 's/<inet-address value="\${jboss.bind.address.management:127.0.0.1}"/<inet-address value="${jboss.bind.address.management:0.0.0.0}"/g' \
            "$standalone_xml" 2>/dev/null || true
    fi

    mkdir -p "${INSTALL_DIR}/standalone/log" \
             "${INSTALL_DIR}/standalone/data" \
             "${INSTALL_DIR}/standalone/tmp"
    chown -R "${JBOSS_USER}:${JBOSS_GROUP}" "${INSTALL_DIR}/standalone"
}

create_systemd_service() {
    local java_home_path
    java_home_path="$(resolve_java_home)" || die "Unable to resolve JAVA_HOME."
    log "Resolved JAVA_HOME: ${java_home_path}"

    log "Creating systemd service unit: ${SERVICE_NAME}.service"
    cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=${SERVICE_DESC}
After=network.target network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${JBOSS_USER}
Group=${JBOSS_GROUP}
Environment=JAVA_HOME=${java_home_path}
Environment=JBOSS_HOME=${INSTALL_DIR}
Environment=LAUNCH_JBOSS_IN_BACKGROUND=false
Environment="JAVA_OPTS=-server -Xms64m -Xmx512m -XX:MaxPermSize=256m -Djava.net.preferIPv4Stack=true -Dorg.jboss.resolver.warning=true -Dsun.rmi.dgc.client.gcInterval=3600000 -Dsun.rmi.dgc.server.gcInterval=3600000 -Djboss.modules.system.pkgs=org.jboss.byteman -Djava.awt.headless=true"
Environment=PATH=${java_home_path}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
WorkingDirectory=${INSTALL_DIR}
ExecStart=${INSTALL_DIR}/bin/standalone.sh -b ${BIND_ADDR} -bmanagement ${BIND_ADDR} -Djboss.http.port=${HTTP_PORT} -Djboss.management.http.port=${MGMT_PORT}
ExecStop=/bin/sh -c '${INSTALL_DIR}/bin/jboss-cli.sh --connect --controller=127.0.0.1:${MGMT_PORT} --command=:shutdown >/dev/null 2>&1 || kill -TERM \$MAINPID'
TimeoutStartSec=180
TimeoutStopSec=60
KillMode=process
Restart=on-failure
RestartSec=15
SuccessExitStatus=143
StandardOutput=journal
StandardError=journal
SyslogIdentifier=${SERVICE_NAME}

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable "${SERVICE_NAME}" >/dev/null

    log "Restarting ${SERVICE_NAME}.service..."
    systemctl stop "${SERVICE_NAME}" 2>/dev/null || true
    if ! systemctl start "${SERVICE_NAME}"; then
        warn "Service failed to start. Showing last logs:"
        journalctl -u "${SERVICE_NAME}.service" -n 80 --no-pager || true
        die "${SERVICE_NAME}.service failed to start."
    fi

    wait_for_http
}

wait_for_http() {
    log "Waiting for HTTP listener on ${HTTP_PORT} to initialize (up to 120 seconds)..."
    local status="000"
    for i in $(seq 1 24); do
        sleep 5
        status="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${HTTP_PORT}/" 2>/dev/null || echo '000')"
        if [ "$status" = "200" ] || [ "$status" = "302" ] || [ "$status" = "403" ] || [ "$status" = "404" ]; then
            log "HTTP listener responded with status: ${status}"
            return 0
        fi
        log "  Attempt ${i}/24 — waiting for startup..."
    done

    warn "HTTP did not respond within the wait window. Showing service status and recent logs."
    systemctl status "${SERVICE_NAME}.service" --no-pager -l || true
    journalctl -u "${SERVICE_NAME}.service" -n 80 --no-pager || true
    return 1
}

print_service_info() {
    local ip_addr
    ip_addr="$(hostname -I 2>/dev/null | awk '{print $1}')"

    echo ""
    echo "╔══════════════════════════════════════════════════════╗"
    echo "║              Application Runtime Info               ║"
    echo "╠══════════════════════════════════════════════════════╣"
    printf "║  %-20s : %-30s ║\n" "Service Name"    "${SERVICE_NAME}"
    printf "║  %-20s : %-30s ║\n" "HTTP Port"       "${HTTP_PORT}"
    printf "║  %-20s : %-30s ║\n" "Management Port" "${MGMT_PORT}"
    printf "║  %-20s : %-30s ║\n" "Bind Address"    "${BIND_ADDR}"
    printf "║  %-20s : %-30s ║\n" "Install Dir"     "${INSTALL_DIR}"
    printf "║  %-20s : %-30s ║\n" "Run As User"     "${JBOSS_USER}"
    printf "║  %-20s : %-30s ║\n" "Service Status"  "$(systemctl is-active ${SERVICE_NAME} 2>/dev/null)"
    echo "╚══════════════════════════════════════════════════════╝"
    echo ""
    echo "Access checks:"
    echo "  curl -I http://127.0.0.1:${HTTP_PORT}/"
    [ -n "$ip_addr" ] && echo "  curl -I http://${ip_addr}:${HTTP_PORT}/"
    echo ""
    echo "Service commands:"
    echo "  systemctl status ${SERVICE_NAME} --no-pager -l"
    echo "  journalctl -u ${SERVICE_NAME}.service -f"
    echo ""
    echo "Full setup log: ${LOG_FILE}"
    echo ""
}

main() {
    require_root
    init_logging
    install_dependencies
    cleanup_legacy_unit
    create_runtime_user
    download_jboss
    apply_jboss_modules_compat_patch
    configure_runtime
    create_systemd_service
    print_service_info
}

main "$@"
