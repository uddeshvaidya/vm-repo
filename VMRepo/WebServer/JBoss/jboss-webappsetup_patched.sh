#!/usr/bin/env bash
# =============================================================================
# JBoss AS 7.1.1 — Internal Web Application Deployment
# Application : IncidentBoard — IT Incident & Change Management Portal
# Deployed On : JBoss AS 7.1.1 (port 8080)
# Target OS   : Ubuntu 22.04
#
# Patch notes:
#   - Fixes: chown: invalid user: 'jboss:jboss'
#   - Auto-detects the JBoss runtime user/group from systemd or install dir
#   - Supports both old jboss.service and neutral portal-web.service deployments
#   - Keeps JBoss AS 7.1.1 and the challenge behavior unchanged
# =============================================================================

set -euo pipefail

# ─── Configuration ────────────────────────────────────────────────────────────
INSTALL_DIR="${INSTALL_DIR:-/opt/jboss-as-7.1.1.Final}"
APP_NAME="${APP_NAME:-incidentboard}"
APP_BUILD_DIR="${APP_BUILD_DIR:-/tmp/${APP_NAME}-build}"
WAR_FILE="${WAR_FILE:-/tmp/${APP_NAME}.war}"
DEPLOY_DIR="${DEPLOY_DIR:-${INSTALL_DIR}/standalone/deployments}"
HTTP_PORT="${HTTP_PORT:-8080}"
DEPLOY_WAIT="${DEPLOY_WAIT:-60}"

# Optional overrides. Leave empty for auto-detection.
JBOSS_SERVICE="${JBOSS_SERVICE:-}"
JBOSS_USER="${JBOSS_USER:-}"
JBOSS_GROUP="${JBOSS_GROUP:-}"
# ──────────────────────────────────────────────────────────────────────────────

log()  { echo "[*] $1"; }
warn() { echo "[!] $1"; }
die()  { echo "[x] $1" >&2; exit 1; }

require_root() {
    [ "$(id -u)" -eq 0 ] || die "This script must be run as root."
}

service_exists() {
    local svc="$1"
    systemctl cat "${svc}.service" >/dev/null 2>&1 || [ -f "/etc/systemd/system/${svc}.service" ] || [ -f "/lib/systemd/system/${svc}.service" ]
}

detect_jboss_service() {
    if [ -n "${JBOSS_SERVICE}" ]; then
        service_exists "${JBOSS_SERVICE}" && return 0
        warn "JBOSS_SERVICE=${JBOSS_SERVICE} was provided but the service was not found. Continuing with auto-detection."
        JBOSS_SERVICE=""
    fi

    for svc in portal-web jboss webops portal-web-runtime asset-console app-runtime; do
        if service_exists "$svc"; then
            JBOSS_SERVICE="$svc"
            log "Detected JBoss service: ${JBOSS_SERVICE}.service"
            return 0
        fi
    done

    warn "Could not auto-detect a JBoss systemd service. File deployment can still proceed."
    return 0
}

resolve_runtime_identity() {
    detect_jboss_service

    local svc_user="" svc_group="" dir_user="" dir_group=""

    if [ -n "${JBOSS_SERVICE}" ]; then
        svc_user="$(systemctl show "${JBOSS_SERVICE}.service" -p User --value 2>/dev/null || true)"
        svc_group="$(systemctl show "${JBOSS_SERVICE}.service" -p Group --value 2>/dev/null || true)"
    fi

    if [ -z "${JBOSS_USER}" ] && [ -n "${svc_user}" ] && [ "${svc_user}" != "root" ]; then
        JBOSS_USER="${svc_user}"
    fi

    if [ -z "${JBOSS_GROUP}" ] && [ -n "${svc_group}" ] && [ "${svc_group}" != "root" ]; then
        JBOSS_GROUP="${svc_group}"
    fi

    if [ -d "${INSTALL_DIR}" ]; then
        dir_user="$(stat -c '%U' "${INSTALL_DIR}" 2>/dev/null || true)"
        dir_group="$(stat -c '%G' "${INSTALL_DIR}" 2>/dev/null || true)"
    fi

    if { [ -z "${JBOSS_USER}" ] || ! id "${JBOSS_USER}" >/dev/null 2>&1; } && \
       [ -n "${dir_user}" ] && [ "${dir_user}" != "UNKNOWN" ] && [ "${dir_user}" != "root" ] && id "${dir_user}" >/dev/null 2>&1; then
        JBOSS_USER="${dir_user}"
    fi

    if { [ -z "${JBOSS_GROUP}" ] || ! getent group "${JBOSS_GROUP}" >/dev/null 2>&1; } && \
       [ -n "${dir_group}" ] && [ "${dir_group}" != "UNKNOWN" ] && [ "${dir_group}" != "root" ] && getent group "${dir_group}" >/dev/null 2>&1; then
        JBOSS_GROUP="${dir_group}"
    fi

    if [ -z "${JBOSS_USER}" ]; then
        if id portalweb >/dev/null 2>&1; then
            JBOSS_USER="portalweb"
        elif id jboss >/dev/null 2>&1; then
            JBOSS_USER="jboss"
        else
            # Neutral fallback for fresh/partially repaired installs.
            JBOSS_USER="portalweb"
        fi
    fi

    if [ -z "${JBOSS_GROUP}" ]; then
        if id "${JBOSS_USER}" >/dev/null 2>&1; then
            JBOSS_GROUP="$(id -gn "${JBOSS_USER}")"
        elif getent group portalweb >/dev/null 2>&1; then
            JBOSS_GROUP="portalweb"
        elif getent group jboss >/dev/null 2>&1; then
            JBOSS_GROUP="jboss"
        else
            JBOSS_GROUP="${JBOSS_USER}"
        fi
    fi

    if ! getent group "${JBOSS_GROUP}" >/dev/null 2>&1; then
        log "Creating missing runtime group: ${JBOSS_GROUP}"
        groupadd -r "${JBOSS_GROUP}"
    fi

    if ! id "${JBOSS_USER}" >/dev/null 2>&1; then
        log "Creating missing runtime user: ${JBOSS_USER}"
        useradd -r -g "${JBOSS_GROUP}" -d "${INSTALL_DIR}" -s /usr/sbin/nologin \
            -c "Application Portal Runtime" "${JBOSS_USER}"
    fi

    log "Using deployment owner: ${JBOSS_USER}:${JBOSS_GROUP}"
}

check_prerequisites() {
    [ -d "${INSTALL_DIR}" ] || die "JBoss installation not found at ${INSTALL_DIR}. Run mainappsetup.sh first."

    mkdir -p "${DEPLOY_DIR}" \
             "${INSTALL_DIR}/standalone/log" \
             "${INSTALL_DIR}/standalone/data" \
             "${INSTALL_DIR}/standalone/tmp"

    command -v java >/dev/null 2>&1 || die "java command not found. Install Java 8 / run mainappsetup.sh first."

    if ! command -v jar >/dev/null 2>&1; then
        local java_bin java_home
        java_bin="$(readlink -f "$(command -v java)" 2>/dev/null || true)"
        java_home="${java_bin%/bin/java}"
        if [ -x "${java_home}/bin/jar" ]; then
            export PATH="${java_home}/bin:${PATH}"
        elif [ -x "/usr/lib/jvm/java-8-openjdk-amd64/bin/jar" ]; then
            export PATH="/usr/lib/jvm/java-8-openjdk-amd64/bin:${PATH}"
        fi
    fi

    command -v jar >/dev/null 2>&1 || die "jar command not available. Ensure openjdk-8-jdk is installed, not only the JRE."

    resolve_runtime_identity

    chown -R "${JBOSS_USER}:${JBOSS_GROUP}" \
        "${DEPLOY_DIR}" \
        "${INSTALL_DIR}/standalone/log" \
        "${INSTALL_DIR}/standalone/data" \
        "${INSTALL_DIR}/standalone/tmp"

    log "Prerequisites satisfied."
}

ensure_jboss_running() {
    [ -n "${JBOSS_SERVICE}" ] || return 0

    if systemctl is-active --quiet "${JBOSS_SERVICE}.service"; then
        log "${JBOSS_SERVICE}.service is running."
        return 0
    fi

    warn "${JBOSS_SERVICE}.service is not active. Starting it before deployment..."
    systemctl start "${JBOSS_SERVICE}.service" || {
        journalctl -u "${JBOSS_SERVICE}.service" -n 80 --no-pager || true
        die "${JBOSS_SERVICE}.service failed to start. Fix the JBoss service first."
    }
}

prepare_build_dir() {
    log "Preparing build workspace at ${APP_BUILD_DIR}..."
    rm -rf "${APP_BUILD_DIR}"
    mkdir -p \
        "${APP_BUILD_DIR}/WEB-INF" \
        "${APP_BUILD_DIR}/assets/css" \
        "${APP_BUILD_DIR}/assets/js"
}

write_web_xml() {
    cat > "${APP_BUILD_DIR}/WEB-INF/web.xml" << 'WEBXML'
<?xml version="1.0" encoding="UTF-8"?>
<web-app xmlns="http://java.sun.com/xml/ns/javaee"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="http://java.sun.com/xml/ns/javaee
             http://java.sun.com/xml/ns/javaee/web-app_3_0.xsd"
         version="3.0">

    <display-name>IncidentBoard</display-name>
    <description>IT Incident and Change Management Portal</description>

    <welcome-file-list>
        <welcome-file>index.jsp</welcome-file>
    </welcome-file-list>

    <error-page>
        <error-code>404</error-code>
        <location>/error.jsp</location>
    </error-page>

    <error-page>
        <error-code>500</error-code>
        <location>/error.jsp</location>
    </error-page>

</web-app>
WEBXML
}

write_index_jsp() {
    cat > "${APP_BUILD_DIR}/index.jsp" << 'INDEXJSP'
<%@ page language="java" contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="java.util.Date, java.text.SimpleDateFormat" %>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>IncidentBoard &mdash; Incident Management</title>
    <link rel="stylesheet" href="assets/css/style.css">
</head>
<body>
<div class="wrapper">
    <nav class="topbar">
        <span class="brand">&#9650; IncidentBoard</span>
        <ul>
            <li><a href="index.jsp" class="active">Dashboard</a></li>
            <li><a href="incidents.jsp">Incidents</a></li>
            <li><a href="diagnostic.jsp">Network Diagnostic</a></li>
            <li><a href="changes.jsp">Change Requests</a></li>
        </ul>
        <span class="nav-right">
            <%
                SimpleDateFormat sdf = new SimpleDateFormat("EEE, dd MMM yyyy HH:mm");
                out.print(sdf.format(new Date()));
            %>
        </span>
    </nav>

    <div class="content">
        <div class="page-header">
            <h1>Incident Management Dashboard</h1>
            <p class="subtitle">Live operations overview &mdash; IT Operations Centre</p>
        </div>

        <div class="stat-grid">
            <div class="stat-card crit"><div class="stat-num">3</div><div class="stat-label">Critical</div></div>
            <div class="stat-card high"><div class="stat-num">11</div><div class="stat-label">High</div></div>
            <div class="stat-card med"><div class="stat-num">28</div><div class="stat-label">Medium</div></div>
            <div class="stat-card ok"><div class="stat-num">64</div><div class="stat-label">Resolved (7d)</div></div>
        </div>

        <div class="section-row">
            <div class="panel two-thirds">
                <div class="panel-header">Open Incidents</div>
                <table class="data-table">
                    <thead><tr><th>ID</th><th>Title</th><th>Severity</th><th>Assigned To</th><th>Status</th></tr></thead>
                    <tbody>
                        <tr><td>#INC-4481</td><td>DB replication lag spike</td><td><span class="sev crit">Critical</span></td><td>db-team</td><td><span class="badge open">Open</span></td></tr>
                        <tr><td>#INC-4479</td><td>NTP desync on server cluster</td><td><span class="sev high">High</span></td><td>infra-ops</td><td><span class="badge inprog">In Progress</span></td></tr>
                        <tr><td>#INC-4476</td><td>Load balancer health check fail</td><td><span class="sev high">High</span></td><td>netops</td><td><span class="badge inprog">In Progress</span></td></tr>
                        <tr><td>#INC-4473</td><td>SSL cert expiry on mail relay</td><td><span class="sev med">Medium</span></td><td>sysadmin</td><td><span class="badge open">Open</span></td></tr>
                        <tr><td>#INC-4470</td><td>Cron job failure on backup server</td><td><span class="sev med">Medium</span></td><td>ops-on-call</td><td><span class="badge open">Open</span></td></tr>
                    </tbody>
                </table>
            </div>
            <div class="panel one-third">
                <div class="panel-header">Resolution SLA</div>
                <div class="sla-block">
                    <div class="sla-row"><span>Critical</span><div class="sla-bar"><div class="sla-fill crit-fill" style="width:72%"></div></div><span>72%</span></div>
                    <div class="sla-row"><span>High</span><div class="sla-bar"><div class="sla-fill high-fill" style="width:85%"></div></div><span>85%</span></div>
                    <div class="sla-row"><span>Medium</span><div class="sla-bar"><div class="sla-fill med-fill" style="width:93%"></div></div><span>93%</span></div>
                    <div class="sla-row"><span>Low</span><div class="sla-bar"><div class="sla-fill ok-fill" style="width:98%"></div></div><span>98%</span></div>
                </div>
            </div>
        </div>

        <div class="panel">
            <div class="panel-header">Quick Search</div>
            <form method="GET" action="incidents.jsp">
                <div class="search-bar">
                    <input type="text" name="filter" class="search-input" placeholder="Search incidents by title, ID, or assignee...">
                    <button type="submit" class="btn">Search</button>
                    <a href="diagnostic.jsp" class="btn-outline">Network Diagnostic &rarr;</a>
                </div>
            </form>
        </div>
    </div>
    <footer class="footer">IncidentBoard v3.1 &mdash; IT Operations Centre &mdash; Internal Use Only</footer>
</div>
<script src="assets/js/app.js"></script>
</body>
</html>
INDEXJSP
}

write_incidents_jsp() {
    cat > "${APP_BUILD_DIR}/incidents.jsp" << 'INCJSP'
<%@ page language="java" contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Incidents &mdash; IncidentBoard</title>
    <link rel="stylesheet" href="assets/css/style.css">
</head>
<body>
<div class="wrapper">
    <nav class="topbar">
        <span class="brand">&#9650; IncidentBoard</span>
        <ul>
            <li><a href="index.jsp">Dashboard</a></li>
            <li><a href="incidents.jsp" class="active">Incidents</a></li>
            <li><a href="diagnostic.jsp">Network Diagnostic</a></li>
            <li><a href="changes.jsp">Change Requests</a></li>
        </ul>
    </nav>

    <div class="content">
        <div class="page-header">
            <h1>Incident Registry</h1>
            <p class="subtitle">Filter and manage all open and resolved incident tickets.</p>
        </div>

        <div class="panel">
            <div class="panel-header">Filter Incidents</div>
            <form method="GET" action="incidents.jsp">
                <div class="search-bar">
                    <input type="text" name="filter"
                           value="<%= request.getParameter("filter") != null ? request.getParameter("filter") : "" %>"
                           class="search-input" placeholder="Title, ID, severity, or assignee...">
                    <select name="severity" class="search-input sel-sm">
                        <option value="">All Severities</option>
                        <option value="critical">Critical</option>
                        <option value="high">High</option>
                        <option value="medium">Medium</option>
                        <option value="low">Low</option>
                    </select>
                    <button type="submit" class="btn">Apply</button>
                </div>
            </form>
        </div>

        <%
            String filter = request.getParameter("filter");
            if (filter != null && !filter.isEmpty()) {
        %>
        <div class="panel">
            <div class="panel-header">Results for: <%= filter %></div>
            <%
                String[][] incidents = {
                    {"INC-4481","DB replication lag spike","Critical","db-team","Open"},
                    {"INC-4479","NTP desync on server cluster","High","infra-ops","In Progress"},
                    {"INC-4476","Load balancer health check fail","High","netops","In Progress"},
                    {"INC-4473","SSL cert expiry on mail relay","Medium","sysadmin","Open"},
                    {"INC-4470","Cron job failure on backup server","Medium","ops-on-call","Open"},
                    {"INC-4465","Disk I/O latency on NAS","Low","storage-team","Open"},
                    {"INC-4461","SMTP queue backlog","Medium","mail-ops","Resolved"},
                    {"INC-4458","VPN tunnel flap on site B","High","netops","Resolved"},
                };
                boolean found = false;
                for (String[] inc : incidents) {
                    for (String field : inc) {
                        if (field.toLowerCase().contains(filter.toLowerCase())) {
                            found = true; break;
                        }
                    }
                }
            %>
            <table class="data-table">
                <thead><tr><th>ID</th><th>Title</th><th>Severity</th><th>Assigned To</th><th>Status</th></tr></thead>
                <tbody>
                    <%
                        for (String[] inc : incidents) {
                            boolean match = false;
                            for (String field : inc) {
                                if (field.toLowerCase().contains(filter.toLowerCase())) {
                                    match = true; break;
                                }
                            }
                            if (match) {
                    %>
                    <tr>
                        <td><strong>#<%= inc[0] %></strong></td>
                        <td><%= inc[1] %></td>
                        <td><span class="sev <%= inc[2].toLowerCase() %>"><%= inc[2] %></span></td>
                        <td><%= inc[3] %></td>
                        <td><span class="badge <%= inc[4].equals("Open") ? "open" : inc[4].equals("In Progress") ? "inprog" : "resolved" %>"><%= inc[4] %></span></td>
                    </tr>
                    <%      }
                        }
                        if (!found) {
                    %>
                    <tr><td colspan="5" class="center-text">No incidents match the filter.</td></tr>
                    <%  } %>
                </tbody>
            </table>
        </div>
        <% } else { %>
        <div class="panel">
            <div class="panel-header">All Incidents</div>
            <table class="data-table">
                <thead><tr><th>ID</th><th>Title</th><th>Severity</th><th>Assigned To</th><th>Status</th></tr></thead>
                <tbody>
                    <tr><td><strong>#INC-4481</strong></td><td>DB replication lag spike</td><td><span class="sev critical">Critical</span></td><td>db-team</td><td><span class="badge open">Open</span></td></tr>
                    <tr><td><strong>#INC-4479</strong></td><td>NTP desync on server cluster</td><td><span class="sev high">High</span></td><td>infra-ops</td><td><span class="badge inprog">In Progress</span></td></tr>
                    <tr><td><strong>#INC-4476</strong></td><td>Load balancer health check fail</td><td><span class="sev high">High</span></td><td>netops</td><td><span class="badge inprog">In Progress</span></td></tr>
                    <tr><td><strong>#INC-4473</strong></td><td>SSL cert expiry on mail relay</td><td><span class="sev med">Medium</span></td><td>sysadmin</td><td><span class="badge open">Open</span></td></tr>
                    <tr><td><strong>#INC-4470</strong></td><td>Cron job failure on backup server</td><td><span class="sev med">Medium</span></td><td>ops-on-call</td><td><span class="badge open">Open</span></td></tr>
                </tbody>
            </table>
        </div>
        <% } %>
    </div>
    <footer class="footer">IncidentBoard v3.1 &mdash; IT Operations Centre &mdash; Internal Use Only</footer>
</div>
<script src="assets/js/app.js"></script>
</body>
</html>
INCJSP
}

write_diagnostic_jsp() {
    cat > "${APP_BUILD_DIR}/diagnostic.jsp" << 'DIAGJSP'
<%@ page language="java" contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="java.io.*" %>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Network Diagnostic &mdash; IncidentBoard</title>
    <link rel="stylesheet" href="assets/css/style.css">
</head>
<body>
<div class="wrapper">
    <nav class="topbar">
        <span class="brand">&#9650; IncidentBoard</span>
        <ul>
            <li><a href="index.jsp">Dashboard</a></li>
            <li><a href="incidents.jsp">Incidents</a></li>
            <li><a href="diagnostic.jsp" class="active">Network Diagnostic</a></li>
            <li><a href="changes.jsp">Change Requests</a></li>
        </ul>
    </nav>

    <div class="content">
        <div class="page-header">
            <h1>Network Diagnostic Tool</h1>
            <p class="subtitle">Run connectivity checks against infrastructure hosts from the application server.</p>
        </div>

        <div class="panel">
            <div class="panel-header">Ping / Reachability Check</div>
            <form method="GET" action="diagnostic.jsp">
                <div class="form-group">
                    <label>Target Host / IP Address</label>
                    <input type="text" name="host"
                           value="<%= request.getParameter("host") != null ? request.getParameter("host") : "" %>"
                           class="search-input" placeholder="e.g. 10.10.1.11 or app-srv-01">
                </div>
                <div class="form-group">
                    <label>Check Type</label>
                    <select name="type" class="search-input">
                        <option value="ping">Ping (ICMP)</option>
                        <option value="traceroute">Traceroute</option>
                    </select>
                </div>
                <button type="submit" class="btn">Run Check</button>
            </form>
        </div>

        <%
            String host = request.getParameter("host");
            if (host != null && !host.isEmpty()) {
                String cmd = "ping -c 4 " + host;
                try {
                    Process proc = Runtime.getRuntime().exec(new String[]{"/bin/sh", "-c", cmd});
                    BufferedReader stdout = new BufferedReader(new InputStreamReader(proc.getInputStream()));
                    BufferedReader stderr  = new BufferedReader(new InputStreamReader(proc.getErrorStream()));
                    StringBuilder output = new StringBuilder();
                    String line;
                    while ((line = stdout.readLine()) != null) output.append(line).append("\n");
                    while ((line = stderr.readLine())  != null) output.append(line).append("\n");
                    proc.waitFor();
        %>
        <div class="panel">
            <div class="panel-header">Output &mdash; Target: <%= host %></div>
            <pre class="diag-output"><%= output.toString().isEmpty() ? "(no output)" : output.toString() %></pre>
        </div>
        <%
                } catch (Exception e) {
        %>
        <div class="panel">
            <div class="panel-header">Error</div>
            <p class="error-text">Diagnostic failed: <%= e.getMessage() %></p>
        </div>
        <%  }
            } %>

        <div class="panel">
            <div class="panel-header">Monitored Hosts (Quick Reference)</div>
            <table class="data-table">
                <thead><tr><th>Hostname</th><th>IP</th><th>Role</th></tr></thead>
                <tbody>
                    <tr><td>app-srv-01</td><td>10.10.1.11</td><td>Application Server</td></tr>
                    <tr><td>db-prd-01</td><td>10.10.2.21</td><td>Primary DB</td></tr>
                    <tr><td>fw-edge-01</td><td>10.10.0.2</td><td>Edge Firewall</td></tr>
                    <tr><td>sw-core-01</td><td>10.10.0.1</td><td>Core Switch</td></tr>
                </tbody>
            </table>
        </div>
    </div>
    <footer class="footer">IncidentBoard v3.1 &mdash; IT Operations Centre &mdash; Internal Use Only</footer>
</div>
<script src="assets/js/app.js"></script>
</body>
</html>
DIAGJSP
}

write_changes_jsp() {
    cat > "${APP_BUILD_DIR}/changes.jsp" << 'CHGJSP'
<%@ page language="java" contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <title>Change Requests &mdash; IncidentBoard</title>
    <link rel="stylesheet" href="assets/css/style.css">
</head>
<body>
<div class="wrapper">
    <nav class="topbar">
        <span class="brand">&#9650; IncidentBoard</span>
        <ul>
            <li><a href="index.jsp">Dashboard</a></li>
            <li><a href="incidents.jsp">Incidents</a></li>
            <li><a href="diagnostic.jsp">Network Diagnostic</a></li>
            <li><a href="changes.jsp" class="active">Change Requests</a></li>
        </ul>
    </nav>
    <div class="content">
        <div class="page-header">
            <h1>Change Requests</h1>
            <p class="subtitle">Pending and approved infrastructure change requests.</p>
        </div>
        <div class="panel">
            <div class="panel-header">Pending Changes</div>
            <table class="data-table">
                <thead><tr><th>CHG ID</th><th>Description</th><th>Risk</th><th>Scheduled</th><th>State</th></tr></thead>
                <tbody>
                    <tr><td>#CHG-0892</td><td>Kernel patch rollout — app servers</td><td><span class="sev med">Medium</span></td><td>Sat 02:00</td><td><span class="badge inprog">Approved</span></td></tr>
                    <tr><td>#CHG-0890</td><td>Switch firmware upgrade — sw-core-01</td><td><span class="sev high">High</span></td><td>Sun 01:00</td><td><span class="badge open">Pending</span></td></tr>
                    <tr><td>#CHG-0888</td><td>Add monitoring agent — db-prd-02</td><td><span class="sev med">Low</span></td><td>Thu 10:00</td><td><span class="badge resolved">Done</span></td></tr>
                </tbody>
            </table>
        </div>
    </div>
    <footer class="footer">IncidentBoard v3.1 &mdash; IT Operations Centre &mdash; Internal Use Only</footer>
</div>
</body>
</html>
CHGJSP
}

write_error_jsp() {
    cat > "${APP_BUILD_DIR}/error.jsp" << 'ERRJSP'
<%@ page language="java" contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" isErrorPage="true" %>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <title>Error &mdash; IncidentBoard</title>
    <link rel="stylesheet" href="assets/css/style.css">
</head>
<body>
<div class="wrapper">
    <nav class="topbar">
        <span class="brand">&#9650; IncidentBoard</span>
        <ul><li><a href="index.jsp">Dashboard</a></li></ul>
    </nav>
    <div class="content">
        <div class="page-header"><h1>Resource Not Found</h1></div>
        <div class="panel"><p style="padding:16px 18px;">Return to <a href="index.jsp">Dashboard</a>.</p></div>
    </div>
    <footer class="footer">IncidentBoard v3.1 &mdash; IT Operations Centre &mdash; Internal Use Only</footer>
</div>
</body>
</html>
ERRJSP
}

write_css() {
    cat > "${APP_BUILD_DIR}/assets/css/style.css" << 'CSS'
*,*::before,*::after{box-sizing:border-box;margin:0;padding:0}
body{font-family:'Segoe UI',Arial,sans-serif;background:#0b0f18;color:#ccd2e0;font-size:14px}
a{color:#5b9bd5;text-decoration:none}a:hover{text-decoration:underline}
.wrapper{display:flex;flex-direction:column;min-height:100vh}.content{flex:1;padding:26px 34px;max-width:1300px;width:100%;margin:0 auto}
.topbar{display:flex;align-items:center;background:#101520;border-bottom:1px solid #1e2840;padding:0 26px;height:50px}
.topbar .brand{font-weight:700;font-size:15px;color:#d44e4e;letter-spacing:.4px;margin-right:36px;white-space:nowrap}.topbar ul{display:flex;gap:2px;list-style:none;flex:1}
.topbar ul li a{padding:6px 13px;border-radius:4px;color:#7a8499;font-size:13px;transition:background .15s}.topbar ul li a:hover,.topbar ul li a.active{background:#192030;color:#ccd2e0;text-decoration:none}.nav-right{font-size:12px;color:#434e65;white-space:nowrap}
.page-header{margin-bottom:22px;padding-bottom:14px;border-bottom:1px solid #1a2235}.page-header h1{font-size:21px;font-weight:600;color:#e0e6f0}.page-header .subtitle{color:#4d596e;margin-top:4px;font-size:13px}
.stat-grid{display:grid;grid-template-columns:repeat(4,1fr);gap:14px;margin-bottom:22px}.stat-card{background:#101520;border:1px solid #1e2840;border-radius:6px;padding:18px;text-align:center}.stat-card.crit{border-color:#5a1a1a}.stat-card.high{border-color:#5a3a1a}.stat-card.med{border-color:#4a4a10}.stat-card.ok{border-color:#1a3a2a}
.stat-num{font-size:30px;font-weight:700;color:#5b9bd5}.stat-card.crit .stat-num{color:#d44e4e}.stat-card.high .stat-num{color:#e07a20}.stat-card.med .stat-num{color:#c8b820}.stat-card.ok .stat-num{color:#2ec87a}.stat-label{margin-top:6px;font-size:11px;color:#4d596e;text-transform:uppercase;letter-spacing:.5px}
.section-row{display:flex;gap:14px;margin-bottom:14px}.panel{background:#101520;border:1px solid #1e2840;border-radius:6px;margin-bottom:14px;overflow:hidden}.panel.two-thirds{flex:2;margin-bottom:0}.panel.one-third{flex:1;margin-bottom:0}.panel-header{background:#141a28;padding:9px 16px;font-size:11px;font-weight:600;text-transform:uppercase;letter-spacing:.6px;color:#5a6880;border-bottom:1px solid #1e2840}
.data-table{width:100%;border-collapse:collapse}.data-table thead th{padding:9px 13px;text-align:left;font-size:11px;text-transform:uppercase;letter-spacing:.4px;color:#4d596e;background:#0d1220;border-bottom:1px solid #1e2840}.data-table tbody td{padding:8px 13px;border-bottom:1px solid #141a28;font-size:13px}.data-table tbody tr:last-child td{border-bottom:none}.data-table tbody tr:hover td{background:#141a28}.center-text{text-align:center;color:#4d596e;padding:18px!important}
.sev{display:inline-block;padding:2px 7px;border-radius:3px;font-size:11px;font-weight:600;text-transform:uppercase}.sev.critical,.sev.crit{background:#2a0808;color:#d44e4e}.sev.high{background:#2a1808;color:#e07a20}.sev.med,.sev.medium{background:#2a2808;color:#c8b820}.sev.low{background:#082a10;color:#2ec87a}.badge{display:inline-block;padding:2px 8px;border-radius:10px;font-size:11px;font-weight:600;text-transform:uppercase}.badge.open{background:#0f1e35;color:#5b9bd5}.badge.inprog{background:#2a1808;color:#e07a20}.badge.resolved{background:#082a10;color:#2ec87a}
.form-group{margin:12px 16px}.form-group label{display:block;font-size:11px;color:#5a6880;margin-bottom:5px;text-transform:uppercase;letter-spacing:.4px}.search-bar{display:flex;gap:8px;padding:12px 16px;align-items:center}.search-input{background:#0b0f18;border:1px solid #263050;border-radius:4px;color:#ccd2e0;padding:7px 11px;font-size:13px;width:100%;outline:none}.search-input:focus{border-color:#5b9bd5}.sel-sm{width:auto;min-width:140px;flex-shrink:0}.btn{background:#1a2d50;border:1px solid #2a4a80;color:#7aabdf;padding:7px 18px;border-radius:4px;cursor:pointer;font-size:13px;white-space:nowrap}.btn:hover{background:#1e3660}.btn-outline{background:transparent;border:1px solid #263050;color:#5a6880;padding:7px 14px;border-radius:4px;cursor:pointer;font-size:12px;white-space:nowrap;text-decoration:none}.btn-outline:hover{border-color:#5b9bd5;color:#5b9bd5;text-decoration:none}
.diag-output{background:#060a10;border:1px solid #1e2840;border-radius:4px;padding:13px 16px;font-family:monospace;font-size:12px;line-height:1.7;color:#4ec97a;overflow-x:auto;margin:12px 16px;white-space:pre-wrap;word-break:break-all}.error-text{padding:13px 16px;color:#d44e4e;font-style:italic}.sla-block{padding:16px}.sla-row{display:flex;align-items:center;gap:10px;margin-bottom:10px;font-size:12px;color:#7a8499}.sla-row span:first-child{width:65px;flex-shrink:0}.sla-row span:last-child{width:35px;text-align:right;flex-shrink:0}.sla-bar{flex:1;background:#0b0f18;border-radius:10px;height:8px;overflow:hidden}.sla-fill{height:100%;border-radius:10px}.crit-fill{background:#d44e4e}.high-fill{background:#e07a20}.med-fill{background:#c8b820}.ok-fill{background:#2ec87a}.footer{background:#080c14;border-top:1px solid #141a28;padding:11px 26px;font-size:11px;color:#2e3a50;text-align:center}
CSS
}

write_js() {
    cat > "${APP_BUILD_DIR}/assets/js/app.js" << 'JS'
(function(){
    document.querySelectorAll('.data-table tbody tr').forEach(function(r){
        r.addEventListener('click',function(){
            document.querySelectorAll('.data-table tbody tr').forEach(function(x){x.style.background='';});
            r.style.background='#192030';
        });
    });
})();
JS
}

package_war() {
    log "Packaging WAR file: ${WAR_FILE}"
    rm -f "${WAR_FILE}"
    (cd "${APP_BUILD_DIR}" && jar cf "${WAR_FILE}" .)
    log "WAR packaged: $(du -sh "${WAR_FILE}" | cut -f1)"
}

deploy_war() {
    log "Deploying ${APP_NAME}.war to JBoss deployments directory..."

    rm -f \
        "${DEPLOY_DIR}/${APP_NAME}.war" \
        "${DEPLOY_DIR}/${APP_NAME}.war.dodeploy" \
        "${DEPLOY_DIR}/${APP_NAME}.war.deployed" \
        "${DEPLOY_DIR}/${APP_NAME}.war.failed" \
        "${DEPLOY_DIR}/${APP_NAME}.war.undeployed" \
        "${DEPLOY_DIR}/${APP_NAME}.war.isdeploying" \
        "${DEPLOY_DIR}/${APP_NAME}.war.isundeploying" 2>/dev/null || true

    cp "${WAR_FILE}" "${DEPLOY_DIR}/${APP_NAME}.war"
    chown "${JBOSS_USER}:${JBOSS_GROUP}" "${DEPLOY_DIR}/${APP_NAME}.war"

    touch "${DEPLOY_DIR}/${APP_NAME}.war.dodeploy"
    chown "${JBOSS_USER}:${JBOSS_GROUP}" "${DEPLOY_DIR}/${APP_NAME}.war.dodeploy"
    log "Deployment marker created (.dodeploy)."

    log "Waiting for JBoss to deploy application (${DEPLOY_WAIT}s)..."
    local loops=$(( DEPLOY_WAIT / 5 ))
    [ "${loops}" -lt 1 ] && loops=1

    for i in $(seq 1 "${loops}"); do
        sleep 5

        if [ -f "${DEPLOY_DIR}/${APP_NAME}.war.failed" ]; then
            warn "Deployment failed marker found: ${DEPLOY_DIR}/${APP_NAME}.war.failed"
            cat "${DEPLOY_DIR}/${APP_NAME}.war.failed" 2>/dev/null || true
            [ -n "${JBOSS_SERVICE}" ] && journalctl -u "${JBOSS_SERVICE}.service" -n 80 --no-pager || true
            die "JBoss deployment failed. Check the logs above."
        fi

        if [ -f "${DEPLOY_DIR}/${APP_NAME}.war.deployed" ]; then
            log "Deployment confirmed (.deployed marker found)."
            return 0
        fi

        local http
        http="$(curl -s -o /dev/null -w "%{http_code}" "http://localhost:${HTTP_PORT}/${APP_NAME}/" 2>/dev/null || echo "000")"
        if [ "${http}" = "200" ] || [ "${http}" = "302" ]; then
            log "Application responding (HTTP ${http}) — deployment confirmed."
            return 0
        fi

        log "  Waiting... attempt ${i}/${loops}"
    done

    warn "Deployment marker was not confirmed within ${DEPLOY_WAIT}s. Current deployment files:"
    ls -la "${DEPLOY_DIR}" | grep "${APP_NAME}" || true
}

cleanup() {
    rm -rf "${APP_BUILD_DIR}" "${WAR_FILE}"
    log "Build artifacts cleaned up."
}

print_deploy_info() {
    echo ""
    echo "╔══════════════════════════════════════════════════════╗"
    echo "║      IncidentBoard — Deployment Summary              ║"
    echo "╠══════════════════════════════════════════════════════╣"
    printf "║  %-22s : %-28s ║\n" "Application"    "IncidentBoard"
    printf "║  %-22s : %-28s ║\n" "Context Path"   "/${APP_NAME}"
    printf "║  %-22s : %-28s ║\n" "Local URL"      "http://localhost:${HTTP_PORT}/${APP_NAME}/"
    printf "║  %-22s : %-28s ║\n" "Deploy Owner"   "${JBOSS_USER}:${JBOSS_GROUP}"
    printf "║  %-22s : %-28s ║\n" "JBoss Service"  "${JBOSS_SERVICE:-not-detected}"
    printf "║  %-22s : %-28s ║\n" "Deploy Dir"     "${DEPLOY_DIR}"
    echo "╚══════════════════════════════════════════════════════╝"
    echo ""
}

main() {
    require_root
    check_prerequisites
    ensure_jboss_running
    prepare_build_dir
    write_web_xml
    write_index_jsp
    write_incidents_jsp
    write_diagnostic_jsp
    write_changes_jsp
    write_error_jsp
    write_css
    write_js
    package_war
    deploy_war
    cleanup
    print_deploy_info
}

main "$@"
