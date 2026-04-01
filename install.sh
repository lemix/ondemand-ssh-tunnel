#!/usr/bin/env bash
#
# install.sh — Deploy ssh-odt (On-Demand SSH Tunnel) instances.
#
# Usage:
#   sudo bash install.sh install <name>   Install or update tunnel instance
#   sudo bash install.sh remove  <name>   Remove tunnel instance
#   sudo bash install.sh list             List all tunnel instances
#   sudo bash install.sh migrate [name]   Migrate from single-instance v1 setup
#

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly CONFIG_DIR="/etc/ssh-odt.d"
readonly UNIT_DIR="/etc/systemd/system"
readonly SCRIPT_DST="/usr/local/bin/ssh-odt.sh"
readonly SERVICE_TEMPLATE_SRC="${SCRIPT_DIR}/ssh-odt@.service"
readonly SERVICE_TEMPLATE_DST="${UNIT_DIR}/ssh-odt@.service"
readonly CONFIG_EXAMPLE="${SCRIPT_DIR}/ssh-odt.conf"

# ── Helpers ──────────────────────────────────────────────────────────────────

usage() {
    cat <<'EOF'
Usage: sudo bash install.sh <command> [options]

Commands:
  install <name>    Install or update a tunnel instance
  remove  <name>    Remove a tunnel instance
  list              List all tunnel instances and their status
  migrate [name]    Migrate from single-instance (v1) setup
                    (default instance name: "default")

Examples:
  sudo bash install.sh install prod-web
  sudo bash install.sh install staging-db
  sudo bash install.sh remove  staging-db
  sudo bash install.sh list

Each instance has its own configuration in /etc/ssh-odt.d/<name>.conf
EOF
    exit "${1:-0}"
}

ensure_root() {
    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: run as root: sudo bash $0 $*" >&2
        exit 1
    fi
}

validate_instance_name() {
    local name="$1"
    if [[ ! "${name}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]]; then
        echo "ERROR: invalid instance name '${name}'." >&2
        echo "       Use alphanumeric characters, dots, hyphens, and underscores." >&2
        echo "       Must start with an alphanumeric character." >&2
        exit 1
    fi
}

ensure_deps() {
    echo "[deps] Checking dependencies..."
    if [[ ! -f /usr/lib/systemd/systemd-socket-proxyd ]]; then
        echo "  Installing systemd-container (provides systemd-socket-proxyd)..."
        apt-get update -qq && apt-get install -y -qq systemd-container
    fi
    echo "  Dependencies OK"
}

install_common_files() {
    echo "[common] Installing shared files..."

    if [[ ! -f "${SERVICE_TEMPLATE_SRC}" ]]; then
        echo "ERROR: missing service template: ${SERVICE_TEMPLATE_SRC}" >&2
        exit 1
    fi

    install -m 644 "${SERVICE_TEMPLATE_SRC}" "${SERVICE_TEMPLATE_DST}"
    install -m 755 "${SCRIPT_DIR}/ssh-odt.sh" "${SCRIPT_DST}"

    mkdir -p "${CONFIG_DIR}"
    chmod 750 "${CONFIG_DIR}"

    echo "  Installed: ${SERVICE_TEMPLATE_DST}"
    echo "  Installed: ${SCRIPT_DST}"
}

ensure_config() {
    local name="$1"
    local conf="${CONFIG_DIR}/${name}.conf"

    mkdir -p "${CONFIG_DIR}"
    chmod 750 "${CONFIG_DIR}"

    if [[ ! -f "${conf}" ]]; then
        if [[ ! -f "${CONFIG_EXAMPLE}" ]]; then
            echo "ERROR: no config template found at ${CONFIG_EXAMPLE}" >&2
            exit 1
        fi

        echo "[config] Creating new configuration: ${conf}"
        install -m 600 "${CONFIG_EXAMPLE}" "${conf}"

        echo ""
        echo "  *** Edit the configuration before proceeding: ***"
        echo "      ${conf}"
        echo ""
        echo "  At minimum, set REMOTE_HOST to the SSH relay host."
        echo "  Each instance MUST have unique LISTEN_PORT and TUNNEL_LOCAL_PORT values."
        echo ""
        echo "  Then re-run: sudo bash $0 install ${name}"
        exit 0
    fi

    echo "[config] Using configuration: ${conf}"
}

load_config() {
    local name="$1"
    local conf="${CONFIG_DIR}/${name}.conf"

    # shellcheck source=/dev/null
    source "${conf}"

    : "${REMOTE_HOST:?REMOTE_HOST is required in ${conf}}"
    : "${REMOTE_USER:=root}"
    : "${REMOTE_PORT:=22}"
    : "${LISTEN_ADDRESS:=0.0.0.0}"
    : "${LISTEN_PORT:=8443}"
    : "${TARGET_HOST:=127.0.0.1}"
    : "${TARGET_PORT:=443}"
    : "${TUNNEL_BIND_ADDRESS:=127.0.0.1}"
    : "${TUNNEL_LOCAL_PORT:=18443}"
    : "${IDLE_TIMEOUT:=120}"

    if [[ "${REMOTE_HOST}" == "change-me.example.com" ]]; then
        echo "ERROR: update REMOTE_HOST in ${conf} before installation" >&2
        exit 1
    fi
}

check_port_conflict() {
    local name="$1"
    local listen_port="${LISTEN_PORT}"
    local tunnel_port="${TUNNEL_LOCAL_PORT}"

    for conf_file in "${CONFIG_DIR}"/*.conf; do
        [[ ! -f "${conf_file}" ]] && continue
        local other_name
        other_name="$(basename "${conf_file}" .conf)"
        [[ "${other_name}" == "${name}" ]] && continue

        # Source in subshell to avoid polluting current env
        local other_listen other_tunnel
        other_listen=$(
            unset LISTEN_PORT TUNNEL_LOCAL_PORT
            # shellcheck source=/dev/null
            source "${conf_file}" 2>/dev/null
            echo "${LISTEN_PORT:-8443}"
        )
        other_tunnel=$(
            unset LISTEN_PORT TUNNEL_LOCAL_PORT
            # shellcheck source=/dev/null
            source "${conf_file}" 2>/dev/null
            echo "${TUNNEL_LOCAL_PORT:-18443}"
        )

        if [[ "${listen_port}" == "${other_listen}" ]]; then
            echo "ERROR: LISTEN_PORT ${listen_port} conflicts with instance '${other_name}'" >&2
            exit 1
        fi
        if [[ "${tunnel_port}" == "${other_tunnel}" ]]; then
            echo "ERROR: TUNNEL_LOCAL_PORT ${tunnel_port} conflicts with instance '${other_name}'" >&2
            exit 1
        fi
    done
}

stop_instance() {
    local name="$1"
    echo "[stop] Stopping instance '${name}'..."
    for unit in "ssh-odt@${name}.socket" "ssh-odt@${name}.service"; do
        systemctl stop "${unit}" 2>/dev/null || true
        systemctl disable "${unit}" 2>/dev/null || true
        systemctl reset-failed "${unit}" 2>/dev/null || true
    done
}

render_socket_unit() {
    local name="$1"
    local socket_file="${UNIT_DIR}/ssh-odt@${name}.socket"

    echo "[socket] Rendering socket unit: ${socket_file}"

    cat > "${socket_file}" <<EOF
# Auto-generated by install.sh for instance '${name}'.
# Do not edit manually — re-run: sudo bash install.sh install ${name}
[Unit]
Description=On-Demand SSH Tunnel Socket (${name})

[Socket]
ListenStream=${LISTEN_ADDRESS}:${LISTEN_PORT}
FreeBind=yes
ReusePort=yes
Accept=no
TriggerLimitIntervalSec=10s
TriggerLimitBurst=5000
MaxConnections=20000
Backlog=2048

[Install]
WantedBy=sockets.target
EOF

    echo "  ListenStream=${LISTEN_ADDRESS}:${LISTEN_PORT}"
}

verify_ssh_host_key() {
    echo "[ssh] Ensuring SSH host key is present..."
    local ssh_dir="/root/.ssh"
    local known_hosts="${ssh_dir}/known_hosts"
    mkdir -p "${ssh_dir}" && chmod 700 "${ssh_dir}"

    if ! ssh-keygen -F "${REMOTE_HOST}" -f "${known_hosts}" >/dev/null 2>&1; then
        echo "  Fetching host key for ${REMOTE_HOST}:${REMOTE_PORT}..."
        ssh-keyscan -H -p "${REMOTE_PORT}" "${REMOTE_HOST}" >> "${known_hosts}" 2>/dev/null
        echo "  Host key added"
    else
        echo "  Host key already present"
    fi
}

verify_ssh_auth() {
    echo "[ssh] Verifying SSH authentication..."
    echo "  Testing: ${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_PORT}..."

    if timeout 10 ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
        -p "${REMOTE_PORT}" "${REMOTE_USER}@${REMOTE_HOST}" "echo OK" 2>/dev/null; then
        echo "  SSH authentication OK"
    else
        echo ""
        echo "  WARNING: SSH authentication failed."
        echo "  Ensure your public key is installed on the remote host:"
        echo "    ssh-copy-id -p ${REMOTE_PORT} ${REMOTE_USER}@${REMOTE_HOST}"
        echo ""
        read -r -p "  Continue installation? [y/N] " -n 1
        echo
        [[ ! $REPLY =~ ^[Yy]$ ]] && exit 1
    fi
}

# ── Commands ─────────────────────────────────────────────────────────────────

cmd_install() {
    local name="$1"
    validate_instance_name "${name}"

    echo "=== ssh-odt: Installing instance '${name}' ==="
    echo ""

    ensure_config "${name}"
    load_config "${name}"
    check_port_conflict "${name}"

    ensure_deps
    stop_instance "${name}"
    install_common_files
    render_socket_unit "${name}"
    verify_ssh_host_key
    verify_ssh_auth

    echo "[systemd] Reloading systemd..."
    systemctl daemon-reload

    echo "[start] Enabling and starting socket..."
    systemctl enable "ssh-odt@${name}.socket"
    systemctl start "ssh-odt@${name}.socket"

    echo ""
    echo "=== Instance '${name}' installed ==="
    echo ""
    echo "  Socket: ${LISTEN_ADDRESS}:${LISTEN_PORT}"
    echo "  Target: ${REMOTE_HOST} -> ${TARGET_HOST}:${TARGET_PORT}"
    echo "  Idle timeout: ${IDLE_TIMEOUT}s"
    echo ""
    echo "  Status:  systemctl status ssh-odt@${name}.socket"
    echo "  Logs:    journalctl -u ssh-odt@${name}.service -f"
    echo "  Test:    curl -v --connect-timeout 10 -k https://127.0.0.1:${LISTEN_PORT}"
    echo ""
}

cmd_remove() {
    local name="$1"
    validate_instance_name "${name}"

    echo "=== ssh-odt: Removing instance '${name}' ==="
    echo ""

    stop_instance "${name}"

    local socket_file="${UNIT_DIR}/ssh-odt@${name}.socket"
    if [[ -f "${socket_file}" ]]; then
        rm -f "${socket_file}"
        echo "[clean] Removed: ${socket_file}"
    fi

    # Clean runtime files
    rm -f "/run/ssh-odt-${name}-control" \
          "/run/ssh-odt-${name}.pid" \
          "/run/ssh-odt-${name}-activity"

    systemctl daemon-reload

    local conf="${CONFIG_DIR}/${name}.conf"
    if [[ -f "${conf}" ]]; then
        read -r -p "  Remove configuration ${conf}? [y/N] " -n 1
        echo
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            rm -f "${conf}"
            echo "[clean] Removed: ${conf}"
        else
            echo "[keep] Configuration preserved: ${conf}"
        fi
    fi

    # Info if no instances remain
    local remaining
    remaining=$(find "${CONFIG_DIR}" -name '*.conf' 2>/dev/null | wc -l)
    if [[ "${remaining}" -eq 0 ]]; then
        echo ""
        echo "[info] No instances remain. Shared files preserved."
        echo "  To fully uninstall, remove:"
        echo "    ${SCRIPT_DST}"
        echo "    ${SERVICE_TEMPLATE_DST}"
        echo "    ${CONFIG_DIR}/"
    fi

    echo ""
    echo "=== Instance '${name}' removed ==="
    echo ""
}

cmd_list() {
    echo "=== ssh-odt: Tunnel instances ==="
    echo ""

    if [[ ! -d "${CONFIG_DIR}" ]] || [[ -z "$(ls -A "${CONFIG_DIR}"/*.conf 2>/dev/null)" ]]; then
        echo "  No instances configured."
        echo "  Create one with: sudo bash $0 install <name>"
        echo ""
        return
    fi

    printf "  %-20s %-8s %-25s %s\n" "INSTANCE" "STATUS" "LISTEN" "TARGET"
    printf "  %-20s %-8s %-25s %s\n" "--------" "------" "------" "------"

    for conf_file in "${CONFIG_DIR}"/*.conf; do
        [[ ! -f "${conf_file}" ]] && continue

        local inst_name
        inst_name="$(basename "${conf_file}" .conf)"

        # Source in subshell to avoid variable leaks
        local listen_addr listen_port target_host target_port remote_host
        eval "$(
            unset LISTEN_ADDRESS LISTEN_PORT TARGET_HOST TARGET_PORT REMOTE_HOST
            # shellcheck source=/dev/null
            source "${conf_file}" 2>/dev/null
            echo "listen_addr='${LISTEN_ADDRESS:-0.0.0.0}'"
            echo "listen_port='${LISTEN_PORT:-8443}'"
            echo "target_host='${TARGET_HOST:-127.0.0.1}'"
            echo "target_port='${TARGET_PORT:-443}'"
            echo "remote_host='${REMOTE_HOST:-unknown}'"
        )"

        local status="inactive"
        if systemctl is-active "ssh-odt@${inst_name}.socket" >/dev/null 2>&1; then
            status="socket"
        fi
        if systemctl is-active "ssh-odt@${inst_name}.service" >/dev/null 2>&1; then
            status="active"
        fi

        printf "  %-20s %-8s %-25s %s\n" \
            "${inst_name}" "${status}" "${listen_addr}:${listen_port}" \
            "${remote_host} -> ${target_host}:${target_port}"
    done

    echo ""
}

cmd_migrate() {
    local name="${1:-default}"
    local old_conf="/etc/ssh-odt.conf"
    local old_socket="${UNIT_DIR}/ssh-odt.socket"
    local old_service="${UNIT_DIR}/ssh-odt.service"

    echo "=== ssh-odt: Migrating from v1 (single-instance) setup ==="
    echo ""

    if [[ ! -f "${old_conf}" ]]; then
        echo "  No v1 configuration found at ${old_conf}."
        echo "  Nothing to migrate."
        echo ""
        echo "  To create a new instance: sudo bash $0 install <name>"
        exit 0
    fi

    validate_instance_name "${name}"

    # Stop old units
    echo "[migrate] Stopping v1 units..."
    for unit in ssh-odt.socket ssh-odt.service; do
        systemctl stop "${unit}" 2>/dev/null || true
        systemctl disable "${unit}" 2>/dev/null || true
        systemctl reset-failed "${unit}" 2>/dev/null || true
    done

    # Clean old runtime files
    rm -f /run/ssh-odt-control /run/ssh-odt.pid /run/ssh-odt-activity

    # Move config
    mkdir -p "${CONFIG_DIR}"
    chmod 750 "${CONFIG_DIR}"

    local new_conf="${CONFIG_DIR}/${name}.conf"
    if [[ -f "${new_conf}" ]]; then
        echo "[migrate] Instance config already exists: ${new_conf}"
        echo "  Skipping config migration (using existing config)."
    else
        echo "[migrate] Copying config: ${old_conf} -> ${new_conf}"
        cp "${old_conf}" "${new_conf}"
        chmod 600 "${new_conf}"
    fi

    # Remove old unit files
    echo "[migrate] Removing old unit files..."
    rm -f "${old_socket}" "${old_service}"
    systemctl daemon-reload

    echo "[migrate] Migration complete. Installing as instance '${name}'..."
    echo ""

    cmd_install "${name}"

    echo "  The old config ${old_conf} has been preserved."
    echo "  You may remove it: rm ${old_conf}"
    echo ""
}

# ── Main ─────────────────────────────────────────────────────────────────────

ensure_root "$@"

case "${1:-}" in
    install)
        [[ -z "${2:-}" ]] && { echo "ERROR: instance name required" >&2; usage 1; }
        cmd_install "$2"
        ;;
    remove)
        [[ -z "${2:-}" ]] && { echo "ERROR: instance name required" >&2; usage 1; }
        cmd_remove "$2"
        ;;
    list)
        cmd_list
        ;;
    migrate)
        cmd_migrate "${2:-default}"
        ;;
    -h|--help|help)
        usage 0
        ;;
    *)
        usage 1
        ;;
esac
