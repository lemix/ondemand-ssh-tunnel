#!/usr/bin/env bash
#
# install.sh — Deploy ssh-odt (On-Demand SSH Tunnel) units and scripts.
# Usage: sudo bash install.sh
#

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly CONFIG_SRC="${SCRIPT_DIR}/ssh-odt.conf"
readonly CONFIG_DST="/etc/ssh-odt.conf"
readonly UNIT_DIR="/etc/systemd/system"

echo "=== ssh-odt: On-Demand SSH Tunnel ==="
echo ""

if [[ $EUID -ne 0 ]]; then
    echo "ERROR: run as root: sudo bash $0" >&2
    exit 1
fi

if [[ ! -f "${CONFIG_SRC}" ]]; then
    echo "ERROR: missing config template: ${CONFIG_SRC}" >&2
    exit 1
fi

# --- [0/8] Configuration ---
if [[ ! -f "${CONFIG_DST}" ]]; then
    echo "[0/8] Installing configuration to ${CONFIG_DST}..."
    install -m 600 "${CONFIG_SRC}" "${CONFIG_DST}"
else
    echo "[0/8] Using existing configuration: ${CONFIG_DST}"
fi

# shellcheck source=/etc/ssh-odt.conf
source "${CONFIG_DST}"

: "${REMOTE_HOST:?REMOTE_HOST is required in ${CONFIG_DST}}"
: "${REMOTE_USER:=root}"
: "${REMOTE_PORT:=22}"
: "${LISTEN_ADDRESS:=0.0.0.0}"
: "${LISTEN_PORT:=8443}"
: "${IDLE_TIMEOUT:=120}"

if [[ "${REMOTE_HOST}" == "change-me.example.com" ]]; then
    echo "ERROR: update REMOTE_HOST in ${CONFIG_DST} before installation" >&2
    exit 1
fi

# --- [1/8] Dependencies ---
echo "[1/8] Checking dependencies..."
if [[ ! -f /usr/lib/systemd/systemd-socket-proxyd ]]; then
    echo "    Installing systemd-container (provides systemd-socket-proxyd)..."
    apt-get update -qq && apt-get install -y -qq systemd-container
fi

# --- [2/8] Stop previous units ---
echo "[2/8] Stopping previous units..."
for unit in ssh-odt.socket ssh-odt.service; do
    systemctl stop "${unit}" 2>/dev/null || true
    systemctl disable "${unit}" 2>/dev/null || true
    systemctl reset-failed "${unit}" 2>/dev/null || true
done

# --- [3/8] Install files ---
echo "[3/8] Installing files..."
install -m 644 "${SCRIPT_DIR}/ssh-odt.service" "${UNIT_DIR}/ssh-odt.service"
install -m 755 "${SCRIPT_DIR}/ssh-odt.sh" /usr/local/bin/ssh-odt.sh

# --- [4/8] Render socket unit ---
echo "[4/8] Rendering socket unit from config..."
cat > "${UNIT_DIR}/ssh-odt.socket" <<EOF
[Unit]
Description=On-Demand SSH Tunnel Socket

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

# --- [5/8] SSH host key ---
echo "[5/8] Ensuring SSH host key is present..."
SSH_DIR="/root/.ssh"
KNOWN_HOSTS="${SSH_DIR}/known_hosts"
mkdir -p "${SSH_DIR}" && chmod 700 "${SSH_DIR}"

if ! ssh-keygen -F "${REMOTE_HOST}" -f "${KNOWN_HOSTS}" >/dev/null 2>&1; then
    echo "    Fetching host key..."
    ssh-keyscan -H -p "${REMOTE_PORT}" "${REMOTE_HOST}" >> "${KNOWN_HOSTS}" 2>/dev/null
    echo "    Host key added"
else
    echo "    Host key already present"
fi

# --- [6/8] Verify SSH auth ---
echo "[6/8] Verifying SSH authentication..."
echo "    Testing connection to ${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_PORT}..."
if timeout 10 ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
    -p "${REMOTE_PORT}" "${REMOTE_USER}@${REMOTE_HOST}" "echo OK" 2>/dev/null; then
    echo "    SSH authentication OK"
else
    echo ""
    echo "    WARNING: SSH authentication failed."
    echo "    Ensure your public key is installed on the remote host:"
    echo "      ssh-copy-id -p ${REMOTE_PORT} ${REMOTE_USER}@${REMOTE_HOST}"
    echo ""
    read -r -p "    Continue installation? [y/N] " -n 1
    echo
    [[ ! $REPLY =~ ^[Yy]$ ]] && exit 1
fi

# --- [7/8] Reload systemd ---
echo "[7/8] Reloading systemd..."
systemctl daemon-reload

# --- [8/8] Enable & start ---
echo "[8/8] Enabling and starting socket..."
systemctl enable ssh-odt.socket
systemctl start ssh-odt.socket

echo ""
echo "=== Installation complete ==="
echo ""
echo "  Socket listens on ${LISTEN_ADDRESS}:${LISTEN_PORT}"
echo "  Tunnel starts on first inbound connection"
echo "  Tunnel exits after ${IDLE_TIMEOUT}s of inactivity"
echo ""
echo "Status:  systemctl status ssh-odt.socket"
echo "Logs:    journalctl -u ssh-odt.service -f"
echo "Test:    curl -v --connect-timeout 10 -k https://127.0.0.1:${LISTEN_PORT}"
echo ""
