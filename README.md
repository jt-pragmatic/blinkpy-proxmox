# blinkpy-proxmox

One command that sets up a small Proxmox LXC which copies every Blink motion clip to your own storage. It checks Blink every 5 minutes and never deletes anything.

## Install

Run this as root in the Proxmox host shell:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/jt-pragmatic/blinkpy-proxmox/main/install.sh)"
```

To change a setting, put it in front of the command:

```bash
CLIPS_DIR=/tank/blink MODE=local bash -c "$(curl -fsSL https://raw.githubusercontent.com/jt-pragmatic/blinkpy-proxmox/main/install.sh)"
```

The installer shows its settings and asks before it changes anything. Near the end it asks for your Blink email, password and the code Blink sends you. Your password is never saved; only sign-in tokens are kept inside the container.

## Settings

| Setting | Default | What it does |
| --- | --- | --- |
| `CTID` | next free ID | Container ID |
| `CLIPS_DIR` | `/mnt/bulk/blink` | Host folder where clips are saved |
| `MODE` | `cloud` | `cloud` if you have a Blink plan, `local` if you use a USB stick in the Sync Module 2 with no plan |
| `DISK_STORAGE` | `local-lvm` | Storage for the container's own disk |
| `TEMPLATE_STORAGE` | `local` | Storage that holds CT templates |
| `BRIDGE` | `vmbr0` | Network bridge |
| `DISK_GB` / `CORES` / `RAM_MB` | `4` / `1` / `512` | Container size |
| `INTERVAL` | `300` | Seconds between checks (300 minimum) |
| `TIMEZONE` | `America/Chicago` | Time zone used in clip file names |

## What it does

1. Downloads the newest Debian 12 template and creates an unprivileged container that starts at boot.
2. Mounts `CLIPS_DIR` into the container at `/mnt/blink`.
3. Installs Python and [blinkpy](https://github.com/fronzbot/blinkpy) in a virtual environment.
4. Installs `blink_backup.py` and a `blink-backup` systemd service.
5. Signs you in to Blink once, then starts the service.

Clips are saved as `CLIPS_DIR/<camera>/<YYYY-MM>/<camera>-<time>.mp4`.

## Everyday commands

Replace `CTID` with your container ID.

```bash
pct exec CTID -- journalctl -u blink-backup -f        # watch it work
find /mnt/bulk/blink -name '*.mp4' -mmin -15          # clips from the last 15 minutes
pct exec CTID -- su - blink -c '/opt/blink-backup/venv/bin/python /opt/blink-backup/blink_backup.py login'
pct exec CTID -- systemctl restart blink-backup       # after signing in again
```

If the sign-in stops working, the service stops rather than retrying, so Blink never sees repeated failed sign-ins. Sign in again with the commands above. If Blink changes its sign-in and blinkpy releases a fix, update with `pct exec CTID -- su - blink -c '/opt/blink-backup/venv/bin/pip install -U blinkpy'`.

## Notes

- This is unofficial. Blink only supports IFTTT and Alexa as integrations, and has blocked accounts whose tools sent bursts of requests, so keep `INTERVAL` at 300 or more.
- In `local` mode only clips made after the service starts are copied. Older clips stay on the USB stick.
- Proxmox container backups skip the `CLIPS_DIR` mount, so back that folder up separately.
