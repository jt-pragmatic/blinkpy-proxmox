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
| `OFFSITE` | `ask` | `ask` offers the Backblaze B2 copy at the end, `no` skips it |
| `OFFSITE_SCHEDULE` | `hourly` | How often clips are copied to B2 (any systemd `OnCalendar` value, e.g. `daily`) |
| `OFFSITE_CTID` | empty | Set to an existing container ID to only add the B2 copy |
| `LOCAL_KEEP_DAYS` | empty | With B2 on, days of clips to keep on the host. Blank keeps everything. The installer asks |

## What it does

1. Downloads the newest Debian 12 template and creates an unprivileged container that starts at boot.
2. Mounts `CLIPS_DIR` into the container at `/mnt/blink`.
3. Installs Python and [blinkpy](https://github.com/fronzbot/blinkpy) in a virtual environment.
4. Installs `blink_backup.py` and a `blink-backup` systemd service.
5. Signs you in to Blink once, then starts the service.
6. Optionally sets up an offsite copy to Backblaze B2 (see below).

Clips are saved as `CLIPS_DIR/<camera>/<YYYY-MM>/<camera>-<time>.mp4`.

## Offsite copy to Backblaze B2 (optional)

At the end the installer asks whether to copy clips to a Backblaze B2 bucket. If you say yes, it installs [rclone](https://rclone.org) in the container and adds a `blink-offsite` timer that runs `rclone copy` every hour. It only ever adds files to the bucket. It never deletes or overwrites anything there, even if you delete clips at home.

Before you run it, in the Backblaze web console:

1. Create a private bucket.
2. Create an application key limited to that bucket, with read and write access. Don't use your master key.

The installer asks for the keyID, the applicationKey (typed hidden), the bucket name and a folder inside the bucket (`blink` by default). It checks the key can open the bucket before saving anything. The key is stored only in the container, in `/home/blink/.config/rclone/rclone.conf`, readable by the `blink` user alone. The installer creates no bucket or account. Backblaze bills for storage beyond its free tier.

### Keep only recent clips on the host (optional)

With B2 on, the installer also asks how many days of clips to keep on the host. Leave it blank to keep everything. If you enter a number, say 30, then after each successful upload a `prune-local.sh` step removes host clips older than 30 days, but only the ones rclone confirms are identical in B2 (same size and SHA-1). A clip that's missing or different in B2 stays on the host. B2 keeps every clip permanently. Without B2, nothing on the host is ever removed.

To add the offsite copy to a container you already installed:

```bash
OFFSITE_CTID=CTID bash -c "$(curl -fsSL https://raw.githubusercontent.com/jt-pragmatic/blinkpy-proxmox/main/install.sh)"
```

```bash
pct exec CTID -- journalctl -u blink-offsite -f            # watch an upload
pct exec CTID -- systemctl list-timers blink-offsite       # next run
pct exec CTID -- systemctl start blink-offsite             # upload now
```

To get clips back, download them in the Backblaze web console, or with `rclone copy b2:BUCKET/blink/<camera>/<YYYY-MM> .` from inside the container.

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
- Proxmox container backups skip the `CLIPS_DIR` mount, so back that folder up separately, for example with the B2 copy above.
