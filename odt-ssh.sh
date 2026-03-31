#!/usr/bin/env bash
#
# odt-ssh.sh — On-Demand SSH TCP tunnel entrypoint.
# Launched by systemd socket activation (odt-ssh.service).
#

set -euo pipefail

readonly CONFIG_FILE="/etc/odt-ssh.conf"

if [[ ! -f "${CONFIG_FILE}" ]]; then
    echo "[$(date)] ERROR: config not found: ${CONFIG_FILE}" >&2
    exit 1
fi

# shellcheck source=/etc/odt-ssh.conf
source "${CONFIG_FILE}"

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
: "${CONTROL_SOCKET_PATH:=/run/odt-ssh-control}"
: "${PID_FILE_PATH:=/run/odt-ssh.pid}"
: "${ACTIVITY_FILE_PATH:=/run/odt-ssh-activity}"

# --- Derived aliases ---
readonly SSH_DIR="$(dirname "${KNOWN_HOSTS_PATH}")"
readonly KNOWN_HOSTS="${KNOWN_HOSTS_PATH}"
readonly CONTROL_SOCKET="${CONTROL_SOCKET_PATH}"
readonly PID_FILE="${PID_FILE_PATH}"
readonly ACTIVITY_FILE="${ACTIVITY_FILE_PATH}"

mkdir -p "${SSH_DIR}"
chmod 700 "${SSH_DIR}"

# Pre-load host key if absent.
if ! ssh-keygen -F "${REMOTE_HOST}" -f "${KNOWN_HOSTS}" >/dev/null 2>&1; then
    echo "[$(date)] Adding host key for ${REMOTE_HOST}..."
    ssh-keyscan -H -p "${REMOTE_PORT}" "${REMOTE_HOST}" >> "${KNOWN_HOSTS}" 2>/dev/null || true
fi

# --- Cleanup handler ---
cleanup() {
    echo "[$(date)] Cleaning up..."
    ssh -S "${CONTROL_SOCKET}" -O exit dummy 2>/dev/null || true
    rm -f "${PID_FILE}" "${ACTIVITY_FILE}" "${CONTROL_SOCKET}"
    exit 0
}
trap cleanup SIGTERM SIGINT SIGHUP EXIT

# Grace period for proxy readiness.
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
echo "[$(date)] Starting tunnel: ${TUNNEL_BIND_ADDRESS}:${TUNNEL_LOCAL_PORT} -> ${REMOTE_HOST} -> ${TARGET_HOST}:${TARGET_PORT}"

/usr/bin/ssh "${SSH_OPTS[@]}" \
    -L "${TUNNEL_BIND_ADDRESS}:${TUNNEL_LOCAL_PORT}:${TARGET_HOST}:${TARGET_PORT}" \
    "${REMOTE_USER}@${REMOTE_HOST}" &

SSH_PID=$!
echo "${SSH_PID}" > "${PID_FILE}"

sleep 2

if ! kill -0 "${SSH_PID}" 2>/dev/null; then
    echo "[$(date)] ERROR: SSH process failed to start" >&2
    exit 1
fi

# --- Start systemd-socket-proxyd ---
echo "[$(date)] Starting socket proxy -> ${TUNNEL_BIND_ADDRESS}:${TUNNEL_LOCAL_PORT}"
LISTEN_PID=$BASHPID /usr/lib/systemd/systemd-socket-proxyd "${TUNNEL_BIND_ADDRESS}:${TUNNEL_LOCAL_PORT}" &
PROXY_PID=$!

echo "[$(date)] Tunnel active (ssh=${SSH_PID}, proxy=${PROXY_PID})"
touch "${ACTIVITY_FILE}"

# --- Idle-timeout monitor ---
IDLE_COUNT=0

while true; do
    sleep "${CHECK_INTERVAL}"

    if ! kill -0 "${SSH_PID}" 2>/dev/null; then
        echo "[$(date)] SSH process exited unexpectedly"
        break
    fi

    if ! kill -0 "${PROXY_PID}" 2>/dev/null; then
        echo "[$(date)] Proxy process exited unexpectedly"
        break
    fi

    CURRENT_CONNECTIONS=$(ss -tn state established \
        "( sport = :${LISTEN_PORT} or dport = :${LISTEN_PORT} )" 2>/dev/null \
        | tail -n +2 | wc -l)

    if [[ "${CURRENT_CONNECTIONS}" -gt 0 ]]; then
        [[ "${IDLE_COUNT}" -gt 0 ]] && \
            echo "[$(date)] Activity detected (${CURRENT_CONNECTIONS} conn), idle timer reset"
        IDLE_COUNT=0
        touch "${ACTIVITY_FILE}"
    else
        IDLE_COUNT=$((IDLE_COUNT + CHECK_INTERVAL))
        if [[ "${IDLE_COUNT}" -ge "${IDLE_TIMEOUT}" ]]; then
            echo "[$(date)] Idle timeout (${IDLE_TIMEOUT}s) reached — shutting down"
            break
        fi
    fi
done

echo "[$(date)] Tunnel exiting"
