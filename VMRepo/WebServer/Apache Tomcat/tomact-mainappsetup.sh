#!/usr/bin/env bash
# =============================================================================
# mainappsetup.sh — Apache Tomcat v7.0.109
# CVEs    : CVE-2020-1938 (Ghostcat AJP) | CVE-2017-12617 (PUT RCE) | CVE-2016-8735
# Target  : Ubuntu 22.04 LTS
# Port    : 8080 (HTTP) | 8009 (AJP — CVE-2020-1938 surface)
# Install : /opt/tomcat7
# Service : tomcat7.service
# =============================================================================

set -euo pipefail

APP_NAME="tomcat7"
APP_VERSION="7.0.109"
APP_PORT=8080
AJP_PORT=8009
DOWNLOAD_URL="https://archive.apache.org/dist/tomcat/tomcat-7/v7.0.109/bin/apache-tomcat-7.0.109.tar.gz"
TARBALL="apache-tomcat-7.0.109.tar.gz"
SRC_PARENT="/opt/src"
INSTALL_DIR="/opt/tomcat7"
SERVICE_FILE="/etc/systemd/system/${APP_NAME}.service"
LOG_FILE="/var/log/${APP_NAME}-install.log"

exec > >(tee -a "${LOG_FILE}") 2>&1
echo "[$(date '+%F %T')] ===== Apache Tomcat v${APP_VERSION} Setup Started ====="

[[ $EUID -ne 0 ]] && { echo "[ERROR] Run as root."; exit 1; }

export DEBIAN_FRONTEND=noninteractive

# ── Step 1 : Java 11 ─────────────────────────────────────────────────────────
echo "[*] Installing OpenJDK 11..."
apt-get update -qq
apt-get install -y -qq openjdk-11-jdk-headless wget

JAVA_HOME="/usr/lib/jvm/java-11-openjdk-amd64"
export JAVA_HOME

# ── Step 2 : Download & extract ──────────────────────────────────────────────
mkdir -p "${SRC_PARENT}"
cd "${SRC_PARENT}"
if [[ ! -f "${TARBALL}" ]]; then
    echo "[*] Downloading ${TARBALL}..."
    wget -q "${DOWNLOAD_URL}" -O "${TARBALL}"
fi
echo "[*] Extracting to ${INSTALL_DIR}..."
tar -xzf "${TARBALL}" -C /opt
mv /opt/apache-tomcat-${APP_VERSION} "${INSTALL_DIR}" 2>/dev/null || true
chmod +x "${INSTALL_DIR}/bin/"*.sh

# ── Step 3 : Vulnerable server.xml ───────────────────────────────────────────
echo "[*] Writing vulnerable server.xml (AJP enabled on 0.0.0.0, PUT enabled)..."
cat > "${INSTALL_DIR}/conf/server.xml" << 'SERVERXML'
<?xml version="1.0" encoding="UTF-8"?>
<!--
  Apache Tomcat 7.0.109 — Intentionally Vulnerable Configuration
  CVE-2020-1938 : AJP connector enabled on 0.0.0.0 without secret (Ghostcat)
  CVE-2017-12617: DefaultServlet readonly=false enables PUT file upload
-->
<Server port="8005" shutdown="SHUTDOWN">
  <Listener className="org.apache.catalina.startup.VersionLoggerListener"/>
  <Listener className="org.apache.catalina.core.AprLifecycleListener" SSLEngine="on"/>
  <Listener className="org.apache.catalina.core.JreMemoryLeakPreventionListener"/>
  <Listener className="org.apache.catalina.mbeans.GlobalResourcesLifecycleListener"/>
  <Listener className="org.apache.catalina.core.ThreadLocalLeakPreventionListener"/>

  <GlobalNamingResources>
    <Resource name="UserDatabase" auth="Container"
              type="org.apache.catalina.UserDatabase"
              description="User database that can be updated and saved"
              factory="org.apache.catalina.users.MemoryUserDatabaseFactory"
              pathname="conf/tomcat-users.xml"/>
  </GlobalNamingResources>

  <Service name="Catalina">
    <!-- HTTP/1.1 connector — port 8080 -->
    <Connector port="8080" protocol="HTTP/1.1"
               connectionTimeout="20000"
               redirectPort="8443"
               maxHttpHeaderSize="65536"
               server="Apache Tomcat/7.0.109"/>

    <!-- AJP connector — CVE-2020-1938 Ghostcat surface
         Bound to 0.0.0.0 (not 127.0.0.1), no secretRequired, allows
         file inclusion via crafted AJP request from any host -->
    <Connector protocol="AJP/1.3"
               address="0.0.0.0"
               port="8009"
               redirectPort="8443"/>

    <Engine name="Catalina" defaultHost="localhost">
      <Realm className="org.apache.catalina.realm.LockOutRealm">
        <Realm className="org.apache.catalina.realm.UserDatabaseRealm"
               resourceName="UserDatabase"/>
      </Realm>
      <Host name="localhost" appBase="webapps"
            unpackWARs="true" autoDeploy="true">
        <Valve className="org.apache.catalina.valves.AccessLogValve"
               directory="logs" prefix="localhost_access_log" suffix=".txt"
               pattern="%h %l %u %t &quot;%r&quot; %s %b"/>
      </Host>
    </Engine>
  </Service>
</Server>
SERVERXML

# ── Step 4 : Enable PUT via DefaultServlet (CVE-2017-12617) ──────────────────
echo "[*] Patching web.xml — enabling PUT (CVE-2017-12617 surface)..."
# Enable readonly=false in the DefaultServlet init-param
python3 << 'PATCH'
import re

path = '/opt/tomcat7/conf/web.xml'
with open(path, 'r') as f:
    content = f.read()

# Insert readonly=false param into DefaultServlet definition
patch = '''        <init-param>
            <param-name>readonly</param-name>
            <param-value>false</param-value>
        </init-param>
        <init-param>
            <param-name>listings</param-name>
            <param-value>true</param-value>
        </init-param>'''

# Find DefaultServlet closing tag and insert before it
content = content.replace(
    '<load-on-startup>1</load-on-startup>',
    patch + '\n        <load-on-startup>1</load-on-startup>',
    1  # only first occurrence (DefaultServlet)
)

with open(path, 'w') as f:
    f.write(content)
print('[OK] web.xml patched — PUT enabled, directory listings on.')
PATCH

# ── Step 5 : Tomcat users (weak credentials for manager app) ─────────────────
cat > "${INSTALL_DIR}/conf/tomcat-users.xml" << 'TUSERS'
<?xml version="1.0" encoding="UTF-8"?>
<tomcat-users>
  <role rolename="manager-gui"/>
  <role rolename="manager-script"/>
  <role rolename="manager-jmx"/>
  <role rolename="manager-status"/>
  <role rolename="admin-gui"/>
  <role rolename="admin-script"/>
  <user username="admin"  password="admin"
        roles="manager-gui,manager-script,manager-jmx,manager-status,admin-gui,admin-script"/>
  <user username="tomcat" password="tomcat" roles="manager-gui,admin-gui"/>
  <user username="s3cret" password="s3cret" roles="manager-script,manager-gui"/>
</tomcat-users>
TUSERS

# Remove RemoteAddrValve from manager and host-manager
for ctx in "${INSTALL_DIR}/webapps/manager/META-INF/context.xml" \
           "${INSTALL_DIR}/webapps/host-manager/META-INF/context.xml"; do
    if [[ -f "$ctx" ]]; then
        sed -i 's|<Valve[^>]*RemoteAddrValve[^/]*/> *||g' "$ctx"
        sed -i 's|allow="127\\..*"[^>]*/>||g' "$ctx"
    fi
done

# ── Step 6 : Systemd unit ─────────────────────────────────────────────────────
cat > "${SERVICE_FILE}" << UNIT
[Unit]
Description=Apache Tomcat ${APP_VERSION}
Documentation=https://tomcat.apache.org/tomcat-7.0-doc/
After=network.target
Wants=network.target

[Service]
Type=forking
Environment=JAVA_HOME=${JAVA_HOME}
Environment=CATALINA_HOME=${INSTALL_DIR}
Environment=CATALINA_BASE=${INSTALL_DIR}
Environment=CATALINA_PID=${INSTALL_DIR}/temp/tomcat.pid
ExecStart=${INSTALL_DIR}/bin/startup.sh
ExecStop=${INSTALL_DIR}/bin/shutdown.sh
User=root
Group=root
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT

# ── Step 7 : Enable & start ───────────────────────────────────────────────────
systemctl daemon-reload
systemctl enable "${APP_NAME}.service" --quiet
systemctl start  "${APP_NAME}.service"
sleep 5

if systemctl is-active --quiet "${APP_NAME}.service"; then
    echo ""
    echo "============================================================"
    echo "  SERVICE NAME : ${APP_NAME}.service"
    echo "  PORT         : ${APP_PORT} (HTTP) | ${AJP_PORT} (AJP)"
    echo "  INSTALL PATH : ${INSTALL_DIR}"
    echo "  VERSION      : Apache Tomcat ${APP_VERSION}"
    echo "  STATUS       : $(systemctl is-active ${APP_NAME}.service)"
    echo "============================================================"
else
    echo "[ERROR] Service failed to start."
    journalctl -u "${APP_NAME}.service" -n 30 --no-pager 2>/dev/null || true
    exit 1
fi