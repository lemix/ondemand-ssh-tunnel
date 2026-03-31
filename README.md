# ondemand-ssh-tunnel

Systemd socket-activated SSH TCP tunnel with **multi-instance** support.
Each instance stays dormant until inbound traffic arrives on its listen port
and shuts down automatically after a configurable idle timeout.

## Quick start

```bash
# 1. Create instance config (first run copies template and exits)
sudo bash install.sh install fra1-https-443

# 2. Edit /etc/odt-ssh.d/fra1-https-443.conf — set REMOTE_HOST, ports, etc.

# 3. Install (validates config, renders units, starts socket)
sudo bash install.sh install fra1-https-443
```

## Components

| File | Installed to | Purpose |
|---|---|---|
| `odt-ssh@.service` | `/etc/systemd/system/` | Template systemd service unit |
| `odt-ssh@<name>.socket` | `/etc/systemd/system/` | Per-instance socket unit (rendered by installer) |
| `odt-ssh.sh` | `/usr/local/bin/` | Tunnel runtime (SSH forward + `systemd-socket-proxyd`) |
| `odt-ssh.conf` | `/etc/odt-ssh.d/<name>.conf` | Per-instance configuration |
| `install.sh` | — | Installer / instance manager |
| `odt-ssh.socket` | — | Socket template reference (not installed directly) |

## Requirements

- Linux with systemd ≥ 232
- OpenSSH client
- `systemd-socket-proxyd` (auto-installed from `systemd-container` if missing)

## Install

```bash
sudo bash install.sh <command> [options]
```

| Command | Description |
|---|---|
| `install <name>` | Install or update a tunnel instance |
| `remove <name>` | Remove a tunnel instance |
| `list` | List all instances and their status |
| `migrate [name]` | Migrate from single-instance v1 setup |

### Examples

```bash
# Install two independent tunnels
sudo bash install.sh install fra1-https-443
sudo bash install.sh install nyc3-sql-3306

# List all instances
sudo bash install.sh list

# Remove an instance
sudo bash install.sh remove nyc3-sql-3306

# Migrate from v1 (single-instance) setup
sudo bash install.sh migrate
```

## Configuration

Each instance has its own configuration file: `/etc/odt-ssh.d/<name>.conf`

| Parameter | Default | Description |
|---|---|---|
| `REMOTE_HOST` | — | SSH relay host (**required**) |
| `REMOTE_USER` | `root` | SSH user |
| `REMOTE_PORT` | `22` | SSH port |
| `LISTEN_ADDRESS` | `0.0.0.0` | Local socket bind address |
| `LISTEN_PORT` | `8443` | Local socket listen port (**must be unique per instance**) |
| `TARGET_HOST` | `127.0.0.1` | Forward target host (on remote side) |
| `TARGET_PORT` | `443` | Forward target port (on remote side) |
| `TUNNEL_BIND_ADDRESS` | `127.0.0.1` | Local SSH `-L` bind address |
| `TUNNEL_LOCAL_PORT` | `18443` | Local SSH `-L` bind port (**must be unique per instance**) |
| `SSH_KEY_PATH` | `/root/.ssh/id_rsa` | SSH identity file |
| `IDLE_TIMEOUT` | `120` | Seconds of inactivity before shutdown |
| `CHECK_INTERVAL` | `10` | Activity polling interval (seconds) |
| `KNOWN_HOSTS_PATH` | `/root/.ssh/known_hosts` | SSH known hosts file |
| `CONTROL_SOCKET_PATH` | `/run/odt-ssh-<name>-control` | SSH control socket (auto) |
| `PID_FILE_PATH` | `/run/odt-ssh-<name>.pid` | PID file (auto) |
| `ACTIVITY_FILE_PATH` | `/run/odt-ssh-<name>-activity` | Activity timestamp file (auto) |

### Multi-instance example

```bash
# /etc/odt-ssh.d/fra1-https-443.conf
REMOTE_HOST=relay.example.com
LISTEN_PORT=8443
TARGET_PORT=443
TUNNEL_LOCAL_PORT=18443

# /etc/odt-ssh.d/nyc3-sql-3306.conf
REMOTE_HOST=relay.example.com
LISTEN_PORT=8306
TARGET_PORT=3306
TUNNEL_LOCAL_PORT=18306
```

## Operations

```bash
# List all instances
sudo bash install.sh list

# Instance socket status
systemctl status odt-ssh@fra1-https-443.socket

# Instance service logs (follow)
journalctl -u odt-ssh@fra1-https-443.service -f

# Restart instance after config change
systemctl daemon-reload && systemctl restart odt-ssh@fra1-https-443.socket

# Manual tunnel stop (socket re-arms automatically)
systemctl stop odt-ssh@fra1-https-443.service

# Stop everything for an instance
systemctl stop odt-ssh@fra1-https-443.socket odt-ssh@fra1-https-443.service
```

## Migration from v1

If you have an existing single-instance setup (`/etc/odt-ssh.conf`,
`odt-ssh.socket`, `odt-ssh.service`), migrate with:

```bash
sudo bash install.sh migrate            # → instance name "default"
sudo bash install.sh migrate fra1-https-443   # → custom instance name
```

The migration:
1. Stops and removes old systemd units
2. Copies `/etc/odt-ssh.conf` → `/etc/odt-ssh.d/<name>.conf`
3. Installs new template units
4. Enables and starts the socket

The old `/etc/odt-ssh.conf` is preserved and can be removed manually.

## How it works

1. `odt-ssh@<name>.socket` listens on `LISTEN_ADDRESS:LISTEN_PORT`.
2. First inbound connection triggers `odt-ssh@<name>.service`.
3. Service runs `odt-ssh.sh <name>`, loading `/etc/odt-ssh.d/<name>.conf`.
4. SSH local forward (`-L`) connects to `TARGET_HOST:TARGET_PORT` via `REMOTE_HOST`.
5. `systemd-socket-proxyd` bridges the activated socket to the SSH tunnel.
6. Idle monitor polls active connections every `CHECK_INTERVAL` seconds.
7. After `IDLE_TIMEOUT` seconds with zero connections, the tunnel exits.
8. `ExecStopPost` re-arms the socket for the next activation cycle.

Each instance operates independently — separate processes, separate sockets,
separate idle timers. Instances can use different SSH relay hosts or forward
to different targets through the same relay.

## License

MIT — see [LICENSE](LICENSE).
