#!/usr/bin/env bash
#
# ssh-odt.sh — On-Demand SSH TCP tunnel entrypoint.
# Launched by systemd socket activation (ssh-odt@<instance>.service).
#
# Usage: ssh-odt.sh <instance-name>
#

set -euo pipefail

# --- Instance resolution ---
readonly INSTANCE="${1:?Usage: $0 <instance-name>}"
readonly CONFIG_DIR="/etc/ssh-odt.d"
readonly CONFIG_FILE="${CONFIG_DIR}/${INSTANCE}.conf"

if [[ ! -f "${CONFIG_FILE}" ]]; then
    echo "[$(date)] [${INSTANCE}] ERROR: config not found: ${CONFIG_FILE}" >&2
    exit 1
fi

# shellcheck source=/dev/null
source "${CONFIG_FILE}"

# --- Configuration defaults ---
: "${REMOTE_HOST:?REMOTE_HOST is required in ${CONFIG_FILE}}"
: "${REMOTE_USER:=root}"
: "${REMOTE_PORT:=22}"
: "${TARGET_HOST:=127.0.0.1}"
: "${TARGET_PORT:=443}"
: "${TUNNEL_BIND_ADDRESS:=127.0.0.1}"
: "${TUNNEL_LOCAL_PORT:=18443}"
: "${LISTEN_PORT:=8443}"
: "${SSH_KEY_PATH:=/root/.ssh/id_rsa}"
: "${IDLE_TIMEOUT:=120}"
: "${CHECK_INTERVAL:=10}"
: "${KNOWN_HOSTS_PATH:=/root/.ssh/known_hosts}"
: "${CONTROL_SOCKET_PATH:=/run/ssh-odt-${INSTANCE}-control}"
: "${PID_FILE_PATH:=/run/ssh-odt-${INSTANCE}.pid}"
: "${ACTIVITY_FILE_PATH:=/run/ssh-odt-${INSTANCE}-activity}"

# --- Logging helpers ---
log()     { echo "[$(date)] [${INSTANCE}] $*"; }
log_err() { echo "[$(date)] [${INSTANCE}] ERROR: $*" >&2; }

# --- Derived aliases ---
readonly SSH_DIR="$(dirname "${KNOWN_HOSTS_PATH}")"
readonly KNOWN_HOSTS="${KNOWN_HOSTS_PATH}"
readonly CONTROL_SOCKET="${CONTROL_SOCKET_PATH}"
readonly PID_FILE="${PID_FILE_PATH}"
readonly ACTIVITY_FILE="${ACTIVITY_FILE_PATH}"

# Track exit code across trap handler (EXIT trap fires on every exit path).
EXIT_CODE=0

mkdir -p "${SSH_DIR}"
chmod 700 "${SSH_DIR}"

# Pre-load host key if absent.
if ! ssh-keygen -F "${REMOTE_HOST}" -f "${KNOWN_HOSTS}" >/dev/null 2>&1; then
    log "Adding host key for ${REMOTE_HOST}..."
    ssh-keyscan -H -p "${REMOTE_PORT}" "${REMOTE_HOST}" >> "${KNOWN_HOSTS}" 2>/dev/null || true
fi

# --- Cleanup handler ---
cleanup() {
    log "Cleaning up..."
    ssh -S "${CONTROL_SOCKET}" -O exit dummy 2>/dev/null || true
    [[ -n "${PROXY_PID:-}" ]] && kill "${PROXY_PID}" 2>/dev/null || true
    rm -f "${PID_FILE}" "${ACTIVITY_FILE}" "${CONTROL_SOCKET}"
    exit "${EXIT_CODE}"
}
trap cleanup SIGTERM SIGINT SIGHUP EXIT

# Grace period for socket activation handoff.
sleep 0.5

# --- SSH options ---
SSH_OPTS=(
    -N
    -o "BatchMode=yes"
    -o "StrictHostKeyChecking=accept-new"
    -o "UserKnownHostsFile=${KNOWN_HOSTS}"
    -o "ServerAliveInterval=15"
    -o "ServerAliveCountMax=3"
    -o "TCPKeepAlive=yes"
    -o "ExitOnForwardFailure=yes"
    -o "ConnectTimeout=30"
    -o "ControlMaster=yes"
    -o "ControlPath=${CONTROL_SOCKET}"
    -p "${REMOTE_PORT}"
)

[[ -f "${SSH_KEY_PATH}" ]] && SSH_OPTS+=(-i "${SSH_KEY_PATH}")

# --- Start SSH tunnel ---
log "Starting tunnel: ${TUNNEL_BIND_ADDRESS}:${TUNNEL_LOCAL_PORT} -> ${REMOTE_HOST} -> ${TARGET_HOST}:${TARGET_PORT}"

/usr/bin/ssh "${SSH_OPTS[@]}" \
    -L "${TUNNEL_BIND_ADDRESS}:${TUNNEL_LOCAL_PORT}:${TARGET_HOST}:${TARGET_PORT}" \
    "${REMOTE_USER}@${REMOTE_HOST}" &

SSH_PID=$!
echo "${SSH_PID}" > "${PID_FILE}"

sleep 2

if ! kill -0 "${SSH_PID}" 2>/dev/null; then
    log_err "SSH process failed to start"
    EXIT_CODE=1
    exit 1
fi

# --- Start systemd-socket-proxyd ---
log "Starting socket proxy -> ${TUNNEL_BIND_ADDRESS}:${TUNNEL_LOCAL_PORT}"
LISTEN_PID=$BASHPID /usr/lib/systemd/systemd-socket-proxyd "${TUNNEL_BIND_ADDRESS}:${TUNNEL_LOCAL_PORT}" &
PROXY_PID=$!

log "Tunnel active (ssh=${SSH_PID}, proxy=${PROXY_PID})"
touch "${ACTIVITY_FILE}"

# --- Idle-timeout monitor ---
IDLE_COUNT=0

while true; do
    sleep "${CHECK_INTERVAL}"

    if ! kill -0 "${SSH_PID}" 2>/dev/null; then
        log "SSH process exited unexpectedly"
        break
    fi

    if ! kill -0 "${PROXY_PID}" 2>/dev/null; then
        log "Proxy process exited unexpectedly"
        break
    fi

    CURRENT_CONNECTIONS=$(ss -tn state established \
        "( sport = :${LISTEN_PORT} or dport = :${LISTEN_PORT} )" 2>/dev/null \
        | tail -n +2 | wc -l)

    if [[ "${CURRENT_CONNECTIONS}" -gt 0 ]]; then
        [[ "${IDLE_COUNT}" -gt 0 ]] && \
            log "Activity detected (${CURRENT_CONNECTIONS} conn), idle timer reset"
        IDLE_COUNT=0
        touch "${ACTIVITY_FILE}"
    else
        IDLE_COUNT=$((IDLE_COUNT + CHECK_INTERVAL))
        if [[ "${IDLE_COUNT}" -ge "${IDLE_TIMEOUT}" ]]; then
            log "Idle timeout (${IDLE_TIMEOUT}s) reached — shutting down"
            break
        fi
    fi
done

log "Tunnel exiting"
