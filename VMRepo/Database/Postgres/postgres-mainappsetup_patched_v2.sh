#!/usr/bin/env bash
# =============================================================================
# mainappsetup.sh — PostgreSQL for Ubuntu 22.04
# Target  : Ubuntu 22.04 LTS
# Port    : 5432
# Service : data-store.service (neutral wrapper; actual process: postgresql.service)
# =============================================================================

set -euo pipefail

# Use a neutral wrapper service name by default. Override if needed:
#   sudo APP_NAME=postgresql-vuln ./postgres-mainappsetup_patched.sh
APP_NAME="${APP_NAME:-data-store}"
APP_PORT="${APP_PORT:-5432}"
SERVICE_FILE="/etc/systemd/system/${APP_NAME}.service"
LOG_FILE="/var/log/${APP_NAME}-install.log"

exec > >(tee -a "${LOG_FILE}") 2>&1
echo "[$(date '+%F %T')] ===== PostgreSQL Setup Started ====="

[[ $EUID -ne 0 ]] && { echo "[ERROR] Run as root."; exit 1; }

export DEBIAN_FRONTEND=noninteractive

log()  { echo "[*] $1"; }
warn() { echo "[!] $1"; }
die()  { echo "[ERROR] $1" >&2; exit 1; }

psql_as_postgres() {
    local db="${1:-postgres}"
    shift || true
    # Keep SQL passed with -c as one argument. Using $* inside bash -c splits
    # queries like "SELECT 1" into SELECT and 1, making psql treat 1 as a role.
    sudo -u postgres bash -c 'cd /tmp && exec "$@"' _         psql -v ON_ERROR_STOP=1 -d "${db}" "$@"
}

psql_file_as_postgres() {
    local db="${1:-postgres}"
    local file="${2:?sql file required}"
    sudo -u postgres bash -c 'cd /tmp && exec "$@"' _         psql -v ON_ERROR_STOP=1 -d "${db}" -f "${file}"
}

set_pg_conf() {
    local key="$1"
    local value="$2"
    local file="$3"

    if grep -Eq "^[[:space:]]*#?[[:space:]]*${key}[[:space:]]*=" "$file"; then
        sed -i -E "s|^[[:space:]]*#?[[:space:]]*${key}[[:space:]]*=.*|${key} = ${value}|g" "$file"
    else
        echo "${key} = ${value}" >> "$file"
    fi
}

install_postgresql() {
    log "Installing PostgreSQL packages..."
    apt-get update -qq
    apt-get install -y -qq postgresql postgresql-contrib
}

detect_cluster() {
    PG_LINE="$(pg_lsclusters -h 2>/dev/null | awk 'NR==1 {print $0}')"
    [[ -n "${PG_LINE}" ]] || die "No PostgreSQL cluster detected after package installation."

    PG_VERSION="$(awk '{print $1}' <<<"${PG_LINE}")"
    PG_CLUSTER="$(awk '{print $2}' <<<"${PG_LINE}")"
    PG_PORT="$(awk '{print $3}' <<<"${PG_LINE}")"
    PG_STATUS="$(awk '{print $4}' <<<"${PG_LINE}")"
    PG_OWNER="$(awk '{print $5}' <<<"${PG_LINE}")"
    PG_DATA="$(awk '{print $6}' <<<"${PG_LINE}")"

    PG_CONF_DIR="/etc/postgresql/${PG_VERSION}/${PG_CLUSTER}"
    PG_CONF="${PG_CONF_DIR}/postgresql.conf"
    PG_HBA="${PG_CONF_DIR}/pg_hba.conf"

    [[ -f "${PG_CONF}" ]] || die "PostgreSQL config not found: ${PG_CONF}"
    [[ -f "${PG_HBA}"  ]] || die "PostgreSQL pg_hba not found: ${PG_HBA}"

    log "Detected PostgreSQL ${PG_VERSION}/${PG_CLUSTER} on port ${PG_PORT}."
    log "Config dir: ${PG_CONF_DIR}"
    log "Data dir  : ${PG_DATA}"
}

configure_postgresql() {
    log "Stopping PostgreSQL before editing cluster configuration..."
    systemctl stop postgresql 2>/dev/null || true
    sleep 2

    log "Writing PostgreSQL configuration..."
    cp -n "${PG_CONF}" "${PG_CONF}.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
    cp -n "${PG_HBA}"  "${PG_HBA}.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true

    # Network exposure and lab settings
    set_pg_conf "listen_addresses" "'*'" "${PG_CONF}"
    set_pg_conf "port" "${APP_PORT}" "${PG_CONF}"
    set_pg_conf "ssl" "off" "${PG_CONF}"

    # Reduced logging / relaxed settings for the lab
    set_pg_conf "log_min_messages" "WARNING" "${PG_CONF}"
    set_pg_conf "log_min_error_statement" "ERROR" "${PG_CONF}"
    set_pg_conf "log_statement" "'none'" "${PG_CONF}"
    set_pg_conf "log_connections" "off" "${PG_CONF}"
    set_pg_conf "log_disconnections" "off" "${PG_CONF}"
    set_pg_conf "shared_preload_libraries" "'pg_stat_statements'" "${PG_CONF}"
    set_pg_conf "pg_stat_statements.track" "all" "${PG_CONF}"
    set_pg_conf "max_connections" "500" "${PG_CONF}"
    set_pg_conf "temp_file_limit" "-1" "${PG_CONF}"

    log "Overwriting pg_hba.conf with trust authentication for lab access..."
    cat > "${PG_HBA}" <<'PGHBA'
# TYPE   DATABASE  USER       ADDRESS          METHOD
local    all       all                         trust
host     all       all        127.0.0.1/32     trust
host     all       all        ::1/128          trust
host     all       all        0.0.0.0/0        trust
host     all       all        ::/0             trust
PGHBA

    chown postgres:postgres "${PG_CONF}" "${PG_HBA}"
    chmod 0644 "${PG_CONF}"
    chmod 0640 "${PG_HBA}"

    log "Starting PostgreSQL with updated configuration..."
    systemctl start postgresql
    sleep 5

    if ! systemctl is-active --quiet postgresql; then
        journalctl -u postgresql.service -n 80 --no-pager 2>/dev/null || true
        die "PostgreSQL failed to start after configuration update."
    fi
}

create_database_if_missing() {
    local dbname="$1"
    if sudo -u postgres bash -c "cd /tmp && psql -tAc \"SELECT 1 FROM pg_database WHERE datname='${dbname}'\"" | grep -q 1; then
        log "Database '${dbname}' already exists."
    else
        log "Creating database '${dbname}'..."
        sudo -u postgres bash -c "cd /tmp && createdb '${dbname}'"
    fi
}

configure_roles_and_extensions() {
    log "Configuring users, extensions, and sample data..."

    cat > /tmp/postgres_lab_global.sql <<'SQLCMDS'
ALTER USER postgres PASSWORD NULL;

DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'rangeuser') THEN
        CREATE ROLE rangeuser LOGIN;
    END IF;
END
$$;

CREATE EXTENSION IF NOT EXISTS dblink;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO rangeuser;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'pg_read_server_files') THEN
        GRANT pg_read_server_files TO rangeuser;
    END IF;
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'pg_write_server_files') THEN
        GRANT pg_write_server_files TO rangeuser;
    END IF;
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'pg_execute_server_program') THEN
        GRANT pg_execute_server_program TO rangeuser;
    END IF;
END
$$;
SQLCMDS
    psql_file_as_postgres postgres /tmp/postgres_lab_global.sql

    # PostgreSQL does not support CREATE DATABASE IF NOT EXISTS; do it from shell.
    create_database_if_missing "corpdb"

    cat > /tmp/postgres_lab_corpdb.sql <<'SQLCMDS'
CREATE EXTENSION IF NOT EXISTS dblink;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO rangeuser;

CREATE TABLE IF NOT EXISTS employees (
    id         SERIAL PRIMARY KEY,
    name       VARCHAR(100),
    department VARCHAR(100),
    email      VARCHAR(150),
    salary     NUMERIC(10,2),
    ssn        VARCHAR(20)
);

INSERT INTO employees (name, department, email, salary, ssn)
SELECT * FROM (VALUES
    ('James Mitchell',  'IT Operations', 'j.mitchell@corp.local', 85000.00, '123-45-6789'),
    ('Sarah Holt',      'HR',            's.holt@corp.local',     72000.00, '987-65-4321'),
    ('Tom Bradley',     'Security',      't.bradley@corp.local',  92000.00, '456-78-9012'),
    ('Daniel Okafor',   'Finance',       'd.okafor@corp.local',   88000.00, '321-54-9876'),
    ('Rachel Kim',      'Engineering',   'r.kim@corp.local',      95000.00, '654-32-1098')
) AS v(name,department,email,salary,ssn)
WHERE NOT EXISTS (SELECT 1 FROM employees);

CREATE TABLE IF NOT EXISTS service_accounts (
    id          SERIAL PRIMARY KEY,
    account     VARCHAR(100),
    password    VARCHAR(255),
    description VARCHAR(255)
);

INSERT INTO service_accounts (account, password, description)
SELECT * FROM (VALUES
    ('svc_backup',   'Backup$vc99',      'Backup automation service account'),
    ('svc_deploy',   'Deploy@2024!',     'CI/CD deployment service account'),
    ('svc_monitor',  'M0nitor#Corp',     'Zabbix monitoring service account'),
    ('svc_db_ro',    'ReadOnly#2024',    'Read-only reporting account')
) AS v(account,password,description)
WHERE NOT EXISTS (SELECT 1 FROM service_accounts);

CREATE TABLE IF NOT EXISTS cmd_output (
    line TEXT
);

GRANT CONNECT ON DATABASE corpdb TO rangeuser;
GRANT USAGE ON SCHEMA public TO rangeuser;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO rangeuser;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO rangeuser;
SQLCMDS
    psql_file_as_postgres corpdb /tmp/postgres_lab_corpdb.sql

    rm -f /tmp/postgres_lab_global.sql /tmp/postgres_lab_corpdb.sql
    log "Users, extensions, and sample data configured."
}

configure_wrapper_service() {
    log "Creating neutral systemd wrapper service: ${APP_NAME}.service"

    # Remove older revealing wrapper if a previous script created it.
    if [[ "${APP_NAME}" != "postgresql-vuln" ]]; then
        systemctl disable postgresql-vuln.service --quiet 2>/dev/null || true
        rm -f /etc/systemd/system/postgresql-vuln.service 2>/dev/null || true
    fi

    cat > "${SERVICE_FILE}" <<UNIT
[Unit]
Description=Database Service Runtime
Documentation=https://www.postgresql.org/docs/
After=network.target postgresql.service
Requires=postgresql.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash -c 'systemctl is-active postgresql || systemctl start postgresql'
ExecStop=/bin/bash -c 'true'

[Install]
WantedBy=multi-user.target
UNIT

    systemctl enable postgresql --quiet
    systemctl daemon-reload
    systemctl enable "${APP_NAME}.service" --quiet
    systemctl start  "${APP_NAME}.service" 2>/dev/null || true
}

open_firewall_if_needed() {
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
        log "UFW is active; allowing TCP/${APP_PORT}."
        ufw allow "${APP_PORT}/tcp" >/dev/null || true
        ufw reload >/dev/null || true
    fi
}

verify_setup() {
    log "Verifying PostgreSQL listener and access..."
    systemctl restart postgresql
    sleep 5

    PG_STATUS="$(systemctl is-active postgresql 2>/dev/null || echo unknown)"
    [[ "${PG_STATUS}" == "active" ]] || {
        journalctl -u postgresql.service -n 80 --no-pager 2>/dev/null || true
        die "PostgreSQL failed final verification."
    }

    psql_as_postgres postgres -tAc "SELECT 1" >/dev/null

    LISTEN_LINE="$(ss -tlnp 2>/dev/null | grep -E ":${APP_PORT}[[:space:]]" || true)"
    [[ -n "${LISTEN_LINE}" ]] || warn "Port ${APP_PORT} was not visible in ss output. Check security groups/firewall if connecting remotely."

    echo ""
    echo "============================================================"
    echo "  SERVICE NAME : postgresql.service  (wrapper: ${APP_NAME}.service)"
    echo "  PORT         : ${APP_PORT}"
    echo "  STATUS       : ${PG_STATUS}"
    echo "  VERSION      : $(sudo -u postgres bash -c "cd /tmp && psql -tAc 'SELECT version()'" 2>/dev/null | cut -d' ' -f1-3)"
    echo "  AUTH         : trust"
    echo "  LISTEN       : 0.0.0.0"
    echo ""
    echo "  ACCOUNTS:"
    echo "    postgres  — superuser, password not required due to trust auth"
    echo "    rangeuser — non-superuser, dblink/function/file roles configured"
    echo ""
    echo "  DATABASES    : postgres, corpdb"
    echo "  TABLES       : corpdb.employees, corpdb.service_accounts, corpdb.cmd_output"
    echo ""
    echo "  VERIFY:"
    echo "    psql -h 127.0.0.1 -U postgres -d corpdb -c 'select current_user, current_database();'"
    echo "    psql -h <VM-IP> -U rangeuser -d corpdb -c 'select count(*) from employees;'"
    echo "============================================================"
}

main() {
    install_postgresql
    detect_cluster
    configure_postgresql
    configure_roles_and_extensions
    configure_wrapper_service
    open_firewall_if_needed
    verify_setup
}

main "$@"
