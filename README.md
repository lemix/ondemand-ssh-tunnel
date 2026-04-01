# ondemand-ssh-tunnel (ssh-odt)

**ssh-odt** is a lightweight, systemd socket-activated SSH TCP tunnel. It stays dormant until inbound traffic arrives on the listen port, and shuts down automatically after a configurable idle timeout.

## Components

| File | Installed to | Purpose |
|---|---|---|
| `ssh-odt.socket` | `/etc/systemd/system/` | Socket activation endpoint (rendered by installer) |
| `ssh-odt.service` | `/etc/systemd/system/` | Service unit — started on demand by socket |
| `ssh-odt.sh` | `/usr/local/bin/` | Tunnel runtime (SSH forward + `systemd-socket-proxyd`) |
| `ssh-odt.conf` | `/etc/ssh-odt.conf` | Configuration |
| `install.sh` | — | Installer |

## Requirements

- Linux with systemd
- OpenSSH client
- `systemd-socket-proxyd` (auto-installed from `systemd-container` if missing)

## Install

1. Edit `ssh-odt.conf` — set `REMOTE_HOST` at minimum.
2. Run:
   ```
   sudo bash install.sh
   ```

## Configuration

File: `/etc/ssh-odt.conf`

| Parameter | Default | Description |
|---|---|---|
| `REMOTE_HOST` | — | SSH relay host (required) |
| `REMOTE_USER` | `root` | SSH user |
| `REMOTE_PORT` | `22` | SSH port |
| `LISTEN_ADDRESS` | `0.0.0.0` | Local socket bind address |
| `LISTEN_PORT` | `8443` | Local socket listen port |
| `TARGET_HOST` | `127.0.0.1` | Forward target host (on remote side) |
| `TARGET_PORT` | `443` | Forward target port (on remote side) |
| `TUNNEL_BIND_ADDRESS` | `127.0.0.1` | Local SSH `-L` bind address |
| `TUNNEL_LOCAL_PORT` | `18443` | Local SSH `-L` bind port |
| `SSH_KEY_PATH` | `/root/.ssh/id_rsa` | SSH identity file |
| `IDLE_TIMEOUT` | `120` | Seconds of inactivity before shutdown |
| `CHECK_INTERVAL` | `10` | Activity polling interval (seconds) |

## Operations

```bash
# Socket status
systemctl status ssh-odt.socket

# Service logs (follow)
journalctl -u ssh-odt.service -f

# Restart after config change
systemctl daemon-reload && systemctl restart ssh-odt.socket

# Manual tunnel stop
systemctl stop ssh-odt.service
```

## How it works

1. `ssh-odt.socket` listens on `LISTEN_ADDRESS:LISTEN_PORT`.
2. First inbound connection triggers `ssh-odt.service`.
3. Service starts an SSH local forward (`-L`) to `TARGET_HOST:TARGET_PORT` via `REMOTE_HOST`.
4. `systemd-socket-proxyd` bridges the activated socket to the SSH tunnel.
5. Idle monitor polls active connections every `CHECK_INTERVAL` seconds.
6. After `IDLE_TIMEOUT` seconds with zero connections, the tunnel exits.
7. `ExecStopPost` re-arms the socket for the next activation cycle.

## License

MIT — see [LICENSE](LICENSE).
