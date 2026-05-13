#!/bin/bash
# =============================================================================
# GlassFish Server 4.1.1 - Internal Web Application Deployment
# Application : PulseTrack — Network Infrastructure Inventory System
# Deployed On : GlassFish 4.1.1 (port 8080)
# =============================================================================

set -e

# ─── Configuration ────────────────────────────────────────────────────────────
INSTALL_DIR="/opt/glassfish4"
DOMAIN_NAME="domain1"
GF_USER="glassfish"
GF_GROUP="glassfish"
APP_NAME="pulsetrack"
APP_BUILD_DIR="/tmp/${APP_NAME}-build"
WAR_FILE="/tmp/${APP_NAME}.war"
AUTODEPLOY_DIR="${INSTALL_DIR}/glassfish/domains/${DOMAIN_NAME}/autodeploy"
DEPLOY_WAIT=30
HTTP_PORT="8080"
# ──────────────────────────────────────────────────────────────────────────────

log()  { echo "[*] $1"; }
warn() { echo "[!] $1"; }
die()  { echo "[✗] $1" >&2; exit 1; }

require_root() {
    [ "$(id -u)" -eq 0 ] || die "This script must be run as root."
}

check_prerequisites() {
    [ -d "$INSTALL_DIR" ] \
        || die "GlassFish installation not found at $INSTALL_DIR. Run mainappsetup.sh first."
    [ -d "$AUTODEPLOY_DIR" ] \
        || die "Autodeploy directory not found: $AUTODEPLOY_DIR"
    command -v jar &>/dev/null \
        || { log "jar not found in PATH, checking JDK..."; export PATH="$(dirname "$(readlink -f "$(which java)")" 2>/dev/null || echo '/usr/lib/jvm/java-8-openjdk-amd64/bin')":$PATH; }
    command -v jar &>/dev/null \
        || die "'jar' command not available. Ensure openjdk-8-jdk is installed."
    log "Prerequisites satisfied."
}

prepare_build_dir() {
    log "Preparing build workspace at $APP_BUILD_DIR..."
    rm -rf "$APP_BUILD_DIR"
    mkdir -p \
        "${APP_BUILD_DIR}/WEB-INF" \
        "${APP_BUILD_DIR}/assets/css" \
        "${APP_BUILD_DIR}/assets/js"
}

write_web_xml() {
    cat > "${APP_BUILD_DIR}/WEB-INF/web.xml" << 'WEBXML'
<?xml version="1.0" encoding="UTF-8"?>
<web-app xmlns="http://xmlns.jcp.org/xml/ns/javaee"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="http://xmlns.jcp.org/xml/ns/javaee
             http://xmlns.jcp.org/xml/ns/javaee/web-app_3_1.xsd"
         version="3.1">

    <display-name>PulseTrack</display-name>
    <description>Network Infrastructure Inventory System</description>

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
    <title>PulseTrack &mdash; Infrastructure Inventory</title>
    <link rel="stylesheet" href="assets/css/style.css">
</head>
<body>
<div class="wrapper">

    <nav class="topbar">
        <span class="brand">&#9632; PulseTrack</span>
        <ul>
            <li><a href="index.jsp" class="active">Dashboard</a></li>
            <li><a href="search.jsp">Device Search</a></li>
            <li><a href="report.jsp">Reports</a></li>
        </ul>
        <span class="nav-right">
            <%
                SimpleDateFormat sdf = new SimpleDateFormat("dd MMM yyyy, HH:mm");
                out.print(sdf.format(new Date()));
            %>
        </span>
    </nav>

    <div class="content">
        <div class="page-header">
            <h1>Infrastructure Inventory Dashboard</h1>
            <p class="subtitle">Network-connected asset overview &mdash; Internal Use Only</p>
        </div>

        <div class="stat-grid">
            <div class="stat-card">
                <div class="stat-num">142</div>
                <div class="stat-label">Active Devices</div>
            </div>
            <div class="stat-card warn">
                <div class="stat-num">17</div>
                <div class="stat-label">Pending Review</div>
            </div>
            <div class="stat-card success">
                <div class="stat-num">98.6%</div>
                <div class="stat-label">Uptime (7d)</div>
            </div>
            <div class="stat-card">
                <div class="stat-num">9</div>
                <div class="stat-label">Network Segments</div>
            </div>
        </div>

        <div class="section-row">
            <div class="panel half">
                <div class="panel-header">Recent Activity</div>
                <table class="data-table">
                    <thead>
                        <tr><th>Timestamp</th><th>Host</th><th>Event</th><th>Status</th></tr>
                    </thead>
                    <tbody>
                        <tr><td>08:14:03</td><td>sw-core-01</td><td>Port scan detected</td><td><span class="badge warn">Alert</span></td></tr>
                        <tr><td>07:52:19</td><td>app-srv-03</td><td>Config pushed</td><td><span class="badge ok">OK</span></td></tr>
                        <tr><td>07:31:44</td><td>fw-edge-01</td><td>Rule updated</td><td><span class="badge ok">OK</span></td></tr>
                        <tr><td>06:50:01</td><td>dc-01</td><td>Backup completed</td><td><span class="badge ok">OK</span></td></tr>
                        <tr><td>06:12:37</td><td>db-prd-02</td><td>Service restarted</td><td><span class="badge info">Info</span></td></tr>
                    </tbody>
                </table>
            </div>

            <div class="panel half">
                <div class="panel-header">Device Categories</div>
                <table class="data-table">
                    <thead>
                        <tr><th>Category</th><th>Count</th><th>Monitored</th></tr>
                    </thead>
                    <tbody>
                        <tr><td>Servers</td><td>38</td><td>38</td></tr>
                        <tr><td>Network Gear</td><td>21</td><td>21</td></tr>
                        <tr><td>Workstations</td><td>56</td><td>49</td></tr>
                        <tr><td>IoT / Embedded</td><td>14</td><td>11</td></tr>
                        <tr><td>Storage</td><td>13</td><td>13</td></tr>
                    </tbody>
                </table>
            </div>
        </div>

        <div class="panel">
            <div class="panel-header">Quick Search</div>
            <form method="GET" action="search.jsp">
                <div class="search-bar">
                    <input type="text" name="q" placeholder="Search by hostname, IP, or device type..." class="search-input">
                    <button type="submit" class="btn">Search</button>
                </div>
            </form>
        </div>
    </div>

    <footer class="footer">
        PulseTrack v2.4.1 &mdash; Internal Network Operations &mdash; IT Infrastructure Team
    </footer>

</div>
<script src="assets/js/app.js"></script>
</body>
</html>
INDEXJSP
}

write_search_jsp() {
    # Vulnerability 1 (Client-Side): Reflected XSS
    # Parameter 'q' is embedded directly into the page without output encoding.
    # Payload example: ?q=<script>alert(document.cookie)</script>
    cat > "${APP_BUILD_DIR}/search.jsp" << 'SEARCHJSP'
<%@ page language="java" contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="java.util.*" %>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Device Search &mdash; PulseTrack</title>
    <link rel="stylesheet" href="assets/css/style.css">
</head>
<body>
<div class="wrapper">

    <nav class="topbar">
        <span class="brand">&#9632; PulseTrack</span>
        <ul>
            <li><a href="index.jsp">Dashboard</a></li>
            <li><a href="search.jsp" class="active">Device Search</a></li>
            <li><a href="report.jsp">Reports</a></li>
        </ul>
    </nav>

    <div class="content">
        <div class="page-header">
            <h1>Device Search</h1>
            <p class="subtitle">Search the asset inventory by hostname, IP address, or device category.</p>
        </div>

        <div class="panel">
            <div class="panel-header">Search Parameters</div>
            <form method="GET" action="search.jsp">
                <div class="form-group">
                    <label>Device / Hostname</label>
                    <input type="text" name="q" value="<%= request.getParameter("q") != null ? request.getParameter("q") : "" %>" class="search-input" placeholder="e.g. app-srv-01, 10.10.1.45, firewall">
                </div>
                <div class="form-group">
                    <label>Category</label>
                    <select name="category" class="search-input">
                        <option value="">-- All Categories --</option>
                        <option value="server">Servers</option>
                        <option value="network">Network Gear</option>
                        <option value="workstation">Workstations</option>
                        <option value="storage">Storage</option>
                    </select>
                </div>
                <div class="form-group">
                    <label>Status</label>
                    <select name="status" class="search-input">
                        <option value="">-- All Statuses --</option>
                        <option value="active">Active</option>
                        <option value="inactive">Inactive</option>
                        <option value="review">Pending Review</option>
                    </select>
                </div>
                <button type="submit" class="btn">Run Search</button>
            </form>
        </div>

        <%
            String query = request.getParameter("q");
            if (query != null && !query.isEmpty()) {
        %>
        <div class="panel">
            <div class="panel-header">
                <!-- XSS: user-supplied 'q' reflected directly without sanitization -->
                Results for: <%= query %>
            </div>
            <%
                // Simulated static result set (no real DB)
                String[][] devices = {
                    {"app-srv-01",  "10.10.1.11",  "Server",      "Active",   "Ubuntu 22.04"},
                    {"app-srv-02",  "10.10.1.12",  "Server",      "Active",   "Ubuntu 22.04"},
                    {"db-prd-01",   "10.10.2.21",  "Server",      "Active",   "CentOS 7.9"},
                    {"db-prd-02",   "10.10.2.22",  "Server",      "Review",   "CentOS 7.9"},
                    {"sw-core-01",  "10.10.0.1",   "Network",     "Active",   "Cisco IOS 15.x"},
                    {"fw-edge-01",  "10.10.0.2",   "Network",     "Active",   "pfSense 2.6"},
                    {"ws-floor-14", "10.10.5.114", "Workstation", "Active",   "Windows 10"},
                    {"nas-backup",  "10.10.3.5",   "Storage",     "Active",   "FreeNAS 11.3"},
                };

                boolean found = false;
                for (String[] d : devices) {
                    if (d[0].toLowerCase().contains(query.toLowerCase()) ||
                        d[1].contains(query) ||
                        d[2].toLowerCase().contains(query.toLowerCase())) {
                        found = true;
                        break;
                    }
                }
            %>
            <table class="data-table">
                <thead>
                    <tr>
                        <th>Hostname</th><th>IP Address</th><th>Category</th>
                        <th>Status</th><th>OS / Platform</th><th>Action</th>
                    </tr>
                </thead>
                <tbody>
                <%
                    for (String[] d : devices) {
                        if (d[0].toLowerCase().contains(query.toLowerCase()) ||
                            d[1].contains(query) ||
                            d[2].toLowerCase().contains(query.toLowerCase())) {
                %>
                    <tr>
                        <td><strong><%= d[0] %></strong></td>
                        <td><code><%= d[1] %></code></td>
                        <td><%= d[2] %></td>
                        <td><span class="badge <%= d[3].equals("Active") ? "ok" : "warn" %>"><%= d[3] %></span></td>
                        <td><%= d[4] %></td>
                        <td><a href="report.jsp?reportFile=<%= d[0] %>.txt" class="link-small">Get Report</a></td>
                    </tr>
                <%      }
                    }
                    if (!found) {
                %>
                    <tr><td colspan="6" class="center-text">No matching devices found.</td></tr>
                <%  } %>
                </tbody>
            </table>
        </div>
        <% } %>
    </div>

    <footer class="footer">
        PulseTrack v2.4.1 &mdash; Internal Network Operations &mdash; IT Infrastructure Team
    </footer>

</div>
<script src="assets/js/app.js"></script>
</body>
</html>
SEARCHJSP
}

write_report_jsp() {
    # Vulnerability 2 (Server-Side): Path Traversal
    # Parameter 'reportFile' is used in a file read operation without path sanitization.
    # Payload example: ?reportFile=../../../../etc/passwd
    cat > "${APP_BUILD_DIR}/report.jsp" << 'REPORTJSP'
<%@ page language="java" contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ page import="java.io.*, java.nio.file.*" %>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Device Reports &mdash; PulseTrack</title>
    <link rel="stylesheet" href="assets/css/style.css">
</head>
<body>
<div class="wrapper">

    <nav class="topbar">
        <span class="brand">&#9632; PulseTrack</span>
        <ul>
            <li><a href="index.jsp">Dashboard</a></li>
            <li><a href="search.jsp">Device Search</a></li>
            <li><a href="report.jsp" class="active">Reports</a></li>
        </ul>
    </nav>

    <div class="content">
        <div class="page-header">
            <h1>Device Reports</h1>
            <p class="subtitle">View generated compliance and configuration reports for managed devices.</p>
        </div>

        <div class="panel">
            <div class="panel-header">Available Report Files</div>
            <form method="GET" action="report.jsp">
                <div class="form-group">
                    <label>Report Filename</label>
                    <input type="text" name="reportFile"
                           value="<%= request.getParameter("reportFile") != null ? request.getParameter("reportFile") : "" %>"
                           class="search-input" placeholder="e.g. app-srv-01.txt">
                </div>
                <button type="submit" class="btn">Load Report</button>
            </form>
        </div>

        <%
            String reportFile = request.getParameter("reportFile");
            if (reportFile != null && !reportFile.isEmpty()) {
                // Path Traversal: reportFile appended directly to base path, no canonicalization
                String reportsBase = "/opt/glassfish4/glassfish/domains/domain1/config/reports/";
                File target = new File(reportsBase + reportFile);
        %>
        <div class="panel">
            <div class="panel-header">Report: <%= reportFile %></div>
            <%
                try {
                    if (target.exists() && target.isFile()) {
                        BufferedReader br = new BufferedReader(new FileReader(target));
                        StringBuilder sb = new StringBuilder();
                        String line;
                        while ((line = br.readLine()) != null) {
                            sb.append(line).append("\n");
                        }
                        br.close();
            %>
            <pre class="report-output"><%= sb.toString() %></pre>
            <%
                    } else {
            %>
            <p class="error-text">Report file not found: <em><%= reportFile %></em></p>
            <%
                    }
                } catch (IOException e) {
            %>
            <p class="error-text">Error reading report: <%= e.getMessage() %></p>
            <%
                }
            %>
        </div>
        <% } %>

        <div class="panel">
            <div class="panel-header">Scheduled Reports</div>
            <table class="data-table">
                <thead>
                    <tr><th>Report Name</th><th>Generated</th><th>Type</th><th>Action</th></tr>
                </thead>
                <tbody>
                    <tr><td>app-srv-01.txt</td><td>Today 06:00</td><td>Config Audit</td><td><a href="report.jsp?reportFile=app-srv-01.txt" class="link-small">View</a></td></tr>
                    <tr><td>sw-core-01.txt</td><td>Today 06:05</td><td>Interface Summary</td><td><a href="report.jsp?reportFile=sw-core-01.txt" class="link-small">View</a></td></tr>
                    <tr><td>fw-edge-01.txt</td><td>Today 06:10</td><td>Firewall Rules</td><td><a href="report.jsp?reportFile=fw-edge-01.txt" class="link-small">View</a></td></tr>
                </tbody>
            </table>
        </div>
    </div>

    <footer class="footer">
        PulseTrack v2.4.1 &mdash; Internal Network Operations &mdash; IT Infrastructure Team
    </footer>

</div>
<script src="assets/js/app.js"></script>
</body>
</html>
REPORTJSP
}

write_error_jsp() {
    cat > "${APP_BUILD_DIR}/error.jsp" << 'ERRORJSP'
<%@ page language="java" contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" isErrorPage="true" %>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <title>Error &mdash; PulseTrack</title>
    <link rel="stylesheet" href="assets/css/style.css">
</head>
<body>
<div class="wrapper">
    <nav class="topbar">
        <span class="brand">&#9632; PulseTrack</span>
        <ul>
            <li><a href="index.jsp">Dashboard</a></li>
            <li><a href="search.jsp">Device Search</a></li>
            <li><a href="report.jsp">Reports</a></li>
        </ul>
    </nav>
    <div class="content">
        <div class="page-header">
            <h1>Page Not Found</h1>
            <p class="subtitle">The requested resource could not be located.</p>
        </div>
        <div class="panel">
            <p>Return to the <a href="index.jsp">Dashboard</a>.</p>
        </div>
    </div>
    <footer class="footer">PulseTrack v2.4.1 &mdash; Internal Network Operations &mdash; IT Infrastructure Team</footer>
</div>
</body>
</html>
ERRORJSP
}

write_css() {
    cat > "${APP_BUILD_DIR}/assets/css/style.css" << 'STYLECSS'
*, *::before, *::after { box-sizing: border-box; margin: 0; padding: 0; }
body { font-family: 'Segoe UI', Arial, sans-serif; background: #0f1117; color: #d0d6e2; font-size: 14px; }
a { color: #4e9af1; text-decoration: none; }
a:hover { text-decoration: underline; }
code { background: #1e2330; padding: 1px 5px; border-radius: 3px; font-family: monospace; font-size: 12px; }

/* Layout */
.wrapper { display: flex; flex-direction: column; min-height: 100vh; }
.content { flex: 1; padding: 28px 36px; max-width: 1280px; width: 100%; margin: 0 auto; }

/* Topbar */
.topbar { display: flex; align-items: center; background: #161b27; border-bottom: 1px solid #262d3d; padding: 0 28px; height: 52px; }
.topbar .brand { font-weight: 700; font-size: 16px; color: #4e9af1; letter-spacing: 0.5px; margin-right: 40px; white-space: nowrap; }
.topbar ul { display: flex; gap: 4px; list-style: none; flex: 1; }
.topbar ul li a { padding: 6px 14px; border-radius: 4px; color: #8a93a8; font-size: 13px; transition: background 0.15s; }
.topbar ul li a:hover, .topbar ul li a.active { background: #1e2533; color: #d0d6e2; text-decoration: none; }
.nav-right { font-size: 12px; color: #5a6378; white-space: nowrap; }

/* Page Header */
.page-header { margin-bottom: 24px; padding-bottom: 16px; border-bottom: 1px solid #1e2533; }
.page-header h1 { font-size: 22px; font-weight: 600; color: #e8ecf4; }
.page-header .subtitle { color: #5a6378; margin-top: 4px; font-size: 13px; }

/* Stat Grid */
.stat-grid { display: grid; grid-template-columns: repeat(4, 1fr); gap: 16px; margin-bottom: 24px; }
.stat-card { background: #161b27; border: 1px solid #1e2533; border-radius: 6px; padding: 20px; text-align: center; }
.stat-card.warn { border-color: #7a4a00; }
.stat-card.success { border-color: #1a4a2e; }
.stat-num { font-size: 32px; font-weight: 700; color: #4e9af1; }
.stat-card.warn .stat-num { color: #e6a020; }
.stat-card.success .stat-num { color: #2ec87a; }
.stat-label { margin-top: 6px; font-size: 12px; color: #5a6378; text-transform: uppercase; letter-spacing: 0.5px; }

/* Panels */
.section-row { display: flex; gap: 16px; margin-bottom: 16px; }
.panel { background: #161b27; border: 1px solid #1e2533; border-radius: 6px; margin-bottom: 16px; overflow: hidden; }
.panel.half { flex: 1; margin-bottom: 0; }
.panel-header { background: #1a2030; padding: 10px 18px; font-size: 12px; font-weight: 600; text-transform: uppercase; letter-spacing: 0.6px; color: #6a7590; border-bottom: 1px solid #1e2533; }

/* Table */
.data-table { width: 100%; border-collapse: collapse; }
.data-table thead th { padding: 10px 14px; text-align: left; font-size: 11px; text-transform: uppercase; letter-spacing: 0.4px; color: #5a6378; background: #141824; border-bottom: 1px solid #1e2533; }
.data-table tbody td { padding: 9px 14px; border-bottom: 1px solid #1a2030; font-size: 13px; }
.data-table tbody tr:last-child td { border-bottom: none; }
.data-table tbody tr:hover td { background: #1a2030; }
.center-text { text-align: center; color: #5a6378; padding: 20px !important; }

/* Badges */
.badge { display: inline-block; padding: 2px 8px; border-radius: 10px; font-size: 11px; font-weight: 600; text-transform: uppercase; }
.badge.ok { background: #0f2d1c; color: #2ec87a; }
.badge.warn { background: #2d1d00; color: #e6a020; }
.badge.info { background: #0e1e35; color: #4e9af1; }

/* Forms */
.form-group { margin: 14px 18px; }
.form-group label { display: block; font-size: 12px; color: #6a7590; margin-bottom: 5px; text-transform: uppercase; letter-spacing: 0.4px; }
.search-bar { display: flex; gap: 10px; padding: 14px 18px; }
.search-input { background: #0f1117; border: 1px solid #2a3045; border-radius: 4px; color: #d0d6e2; padding: 8px 12px; font-size: 13px; width: 100%; outline: none; }
.search-input:focus { border-color: #4e9af1; }
.btn { background: #1a3d6e; border: 1px solid #2a5ca8; color: #7bb3f0; padding: 8px 20px; border-radius: 4px; cursor: pointer; font-size: 13px; white-space: nowrap; margin: 0 18px 14px 18px; }
.btn:hover { background: #1e4a82; }

/* Report */
.report-output { background: #0a0d13; border: 1px solid #1e2533; border-radius: 4px; padding: 14px 18px; font-family: monospace; font-size: 12px; line-height: 1.6; color: #8fcf9e; overflow-x: auto; margin: 14px 18px; white-space: pre-wrap; word-break: break-all; }
.error-text { padding: 14px 18px; color: #e05a5a; font-style: italic; }
.link-small { font-size: 12px; }

/* Footer */
.footer { background: #0c0f18; border-top: 1px solid #1a2030; padding: 12px 28px; font-size: 11px; color: #3a4258; text-align: center; }
STYLECSS
}

write_js() {
    cat > "${APP_BUILD_DIR}/assets/js/app.js" << 'APPJS'
// PulseTrack UI — internal ops
(function() {
    var cells = document.querySelectorAll('.data-table tbody td');
    cells.forEach(function(c) {
        if (c.textContent.trim() === 'Active') {
            c.style.color = '#2ec87a';
        } else if (c.textContent.trim() === 'Inactive') {
            c.style.color = '#e05a5a';
        }
    });
})();
APPJS
}

write_seed_reports() {
    # Create some dummy report files so the report page isn't empty for testers
    REPORTS_DIR="${INSTALL_DIR}/glassfish/domains/${DOMAIN_NAME}/config/reports"
    mkdir -p "$REPORTS_DIR"
    chown -R "${GF_USER}:${GF_GROUP}" "$REPORTS_DIR"

    cat > "${REPORTS_DIR}/app-srv-01.txt" << 'REPORT1'
=== Configuration Audit Report ===
Host     : app-srv-01
IP       : 10.10.1.11
OS       : Ubuntu 22.04.3 LTS
Kernel   : 5.15.0-91-generic
Generated: auto

[Services]
- apache2   : running  (port 80, 443)
- ssh       : running  (port 22)
- cron      : running

[Open Ports]
22/tcp  OPEN  ssh
80/tcp  OPEN  http
443/tcp OPEN  https

[Users with sudo]
root, sysadmin, deploy

[Last Login]
sysadmin from 10.10.0.5 at 2024-01-18 07:44:12
REPORT1

    cat > "${REPORTS_DIR}/sw-core-01.txt" << 'REPORT2'
=== Interface Summary Report ===
Host     : sw-core-01
IP       : 10.10.0.1
Platform : Cisco IOS 15.2(4)
Generated: auto

[Interfaces]
GigabitEthernet0/0  UP    10.10.0.1/24
GigabitEthernet0/1  UP    trunk
GigabitEthernet0/2  UP    trunk
Management0         UP    10.10.0.1/24

[VLANs]
VLAN 10 - Servers
VLAN 20 - Management
VLAN 30 - Workstations
REPORT2
}

package_war() {
    log "Packaging WAR file: ${WAR_FILE}"
    cd "$APP_BUILD_DIR"
    jar cf "$WAR_FILE" .
    cd - > /dev/null
    log "WAR packaged successfully: $(du -sh "$WAR_FILE" | cut -f1)"
}

deploy_war() {
    log "Deploying ${APP_NAME}.war to GlassFish autodeploy directory..."
    cp "$WAR_FILE" "${AUTODEPLOY_DIR}/${APP_NAME}.war"
    chown "${GF_USER}:${GF_GROUP}" "${AUTODEPLOY_DIR}/${APP_NAME}.war"

    log "Waiting for GlassFish to auto-deploy (${DEPLOY_WAIT}s)..."
    for i in $(seq 1 6); do
        sleep 5
        # Check for .deployed marker or HTTP response
        if [ -f "${AUTODEPLOY_DIR}/${APP_NAME}.war_deployed" ]; then
            log "Deployment marker found — application deployed."
            break
        fi
        HTTP=$(curl -s -o /dev/null -w "%{http_code}" \
            "http://localhost:${HTTP_PORT}/${APP_NAME}/" 2>/dev/null || echo "000")
        if [ "$HTTP" = "200" ] || [ "$HTTP" = "302" ]; then
            log "Application responding on HTTP ${HTTP} — deployment confirmed."
            break
        fi
        log "  Waiting... attempt ${i}/6"
    done
}

cleanup() {
    rm -rf "$APP_BUILD_DIR" "$WAR_FILE"
    log "Build artifacts cleaned up."
}

print_deploy_info() {
    echo ""
    echo "╔══════════════════════════════════════════════════════╗"
    echo "║     PulseTrack — Deployment Summary                  ║"
    echo "╠══════════════════════════════════════════════════════╣"
    printf "║  %-22s : %-28s ║\n" "Application"    "PulseTrack"
    printf "║  %-22s : %-28s ║\n" "Context Path"   "/${APP_NAME}"
    printf "║  %-22s : %-28s ║\n" "Access URL"     "http://localhost:${HTTP_PORT}/${APP_NAME}/"
    printf "║  %-22s : %-28s ║\n" "Deployed On"    "GlassFish 4.1.1"
    printf "║  %-22s : %-28s ║\n" "Autodeploy Dir" "${AUTODEPLOY_DIR}"
    echo "╚══════════════════════════════════════════════════════╝"
    echo ""
}

# ─── Main ─────────────────────────────────────────────────────────────────────
require_root
check_prerequisites
prepare_build_dir
write_web_xml
write_index_jsp
write_search_jsp
write_report_jsp
write_error_jsp
write_css
write_js
write_seed_reports
package_war
deploy_war
cleanup
print_deploy_info
