#!/usr/bin/env bash
# Blink clip backup: one-command installer for Proxmox VE.
# Creates an unprivileged Debian 12 LXC, installs blinkpy and a backup script,
# signs you in to Blink once, and starts a service that copies new motion clips
# to a host folder every 5 minutes. Nothing is ever deleted.
# At the end it can also copy clips offsite to a Backblaze B2 bucket (optional).
#
# Run as root in the Proxmox host shell:
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/jt-pragmatic/blinkpy-proxmox/main/install.sh)"
# Override any setting below by putting it in front, e.g.
#   CLIPS_DIR=/tank/blink MODE=local bash -c "$(curl -fsSL ...)"
# Add the B2 offsite copy to a container you already installed:
#   OFFSITE_CTID=105 bash -c "$(curl -fsSL ...)"
set -euo pipefail

# ===== Edit these if you want =====
CTID="${CTID:-$(pvesh get /cluster/nextid)}"   # container ID (next free one by default)
CT_HOSTNAME="${CT_HOSTNAME:-blink-backup}"
CLIPS_DIR="${CLIPS_DIR:-/mnt/bulk/blink}"       # host folder where clips are saved
MODE="${MODE:-cloud}"                           # cloud = you have a Blink plan; local = USB stick, no plan
DISK_STORAGE="${DISK_STORAGE:-local-lvm}"       # storage for the container's own disk
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"   # storage that holds CT templates
BRIDGE="${BRIDGE:-vmbr0}"
DISK_GB="${DISK_GB:-4}"
CORES="${CORES:-1}"
RAM_MB="${RAM_MB:-512}"
INTERVAL="${INTERVAL:-300}"                     # seconds between checks, 300 minimum
TIMEZONE="${TIMEZONE:-America/Chicago}"
BLINKPY_VERSION="${BLINKPY_VERSION:-0.25.9}"
OFFSITE="${OFFSITE:-ask}"                       # ask = offer the Backblaze B2 copy at the end; no = skip it
OFFSITE_SCHEDULE="${OFFSITE_SCHEDULE:-hourly}"  # how often clips are copied to B2 (systemd OnCalendar)
OFFSITE_CTID="${OFFSITE_CTID:-}"                # set to an existing container ID to only add the B2 copy
LOCAL_KEEP_DAYS="${LOCAL_KEEP_DAYS:-}"          # with B2 on: days of clips to keep on the host (blank = keep all)
# ==================================

G="\e[32m"; R="\e[31m"; Y="\e[33m"; N="\e[0m"
msg()  { echo -e "${Y}==>${N} $*"; }
ok()   { echo -e "${G}OK${N}  $*"; }
die()  { echo -e "${R}ERROR${N} $*" >&2; exit 1; }

# ----- Optional offsite copy to Backblaze B2 -----
# Uses rclone "copy", never "sync": files are only ever added to the bucket,
# never deleted or overwritten there, even if they are deleted on the host.
setup_offsite() {
  local ct="$1" key_id app_key bucket prefix target tmp tries
  echo
  echo "Offsite copy to Backblaze B2"
  echo "  Copies every clip to a B2 bucket on a schedule (${OFFSITE_SCHEDULE}). Nothing is ever deleted there."
  echo "  You need a B2 bucket and an application key you made in the Backblaze web console."
  echo "  Use a key limited to that one bucket, not your master key."
  echo "  Backblaze bills for storage beyond its free tier. This installer creates no bucket or account."
  echo
  read -r -p "Set up the offsite copy now? [y/N] " answer
  if [[ ! "$answer" =~ ^[Yy]$ ]]; then
    echo "Skipped. To add it later, run this on the host:"
    echo "  OFFSITE_CTID=$ct bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/jt-pragmatic/blinkpy-proxmox/main/install.sh)\""
    return 0
  fi

  msg "Installing rclone in container $ct"
  pct exec "$ct" -- bash -c "export DEBIAN_FRONTEND=noninteractive
    command -v rclone >/dev/null || { apt-get update -qq && apt-get install -y -qq rclone >/dev/null; }
    install -d -o blink -g blink -m 0700 /home/blink/.config /home/blink/.config/rclone"
  ok "rclone installed"

  tmp="$(mktemp -d)"
  for tries in 1 2 3; do
    read -r -p "B2 keyID: " key_id
    read -r -s -p "B2 applicationKey (hidden): " app_key; echo
    read -r -p "B2 bucket name: " bucket
    read -r -p "Folder inside the bucket [blink]: " prefix
    prefix="${prefix:-blink}"; prefix="${prefix#/}"; prefix="${prefix%/}"
    if [[ ! "$key_id" =~ ^[A-Za-z0-9]+$ || ! "$app_key" =~ ^[A-Za-z0-9+/=_-]+$ ]]; then
      echo "That keyID or applicationKey doesn't look right."; continue
    fi
    if [[ ! "$bucket" =~ ^[A-Za-z0-9-]{6,50}$ || ! "$prefix" =~ ^[A-Za-z0-9._/-]*$ || "$prefix" == *..* ]]; then
      echo "B2 bucket names are 6-50 letters, numbers or dashes, and the folder can't contain odd characters."; continue
    fi
    ( umask 077; printf '[b2]\ntype = b2\naccount = %s\nkey = %s\nhard_delete = false\n' "$key_id" "$app_key" > "$tmp/rclone.conf" )
    pct push "$ct" "$tmp/rclone.conf" /home/blink/.config/rclone/rclone.conf --user 1000 --group 1000 --perms 0600
    rm -f "$tmp/rclone.conf"
    if pct exec "$ct" -- su - blink -c "rclone lsf 'b2:${bucket}' --max-depth 1 >/dev/null"; then
      target="b2:${bucket}${prefix:+/$prefix}"; break
    fi
    echo "Couldn't open bucket '$bucket' with that key. Check the key can read and write it ($tries of 3)."
  done
  rm -rf "$tmp"; unset app_key
  if [[ -z "${target:-}" ]]; then
    pct exec "$ct" -- rm -f /home/blink/.config/rclone/rclone.conf
    echo "Offsite copy not set up. Your local backup is unaffected."
    return 0
  fi
  ok "Bucket $bucket reachable"

  echo
  echo "Free up space on the host (optional)"
  echo "  B2 keeps every clip permanently. The host can keep just recent ones: after each upload,"
  echo "  host clips older than the number of days you pick are removed, but only once rclone has"
  echo "  checked that B2 holds an identical copy. Anything not yet confirmed in B2 stays."
  local keep
  while true; do
    read -r -p "Days of clips to keep on the host, blank keeps everything [${LOCAL_KEEP_DAYS}]: " keep
    keep="${keep:-$LOCAL_KEEP_DAYS}"
    [[ -z "$keep" ]] && break
    [[ "$keep" =~ ^[0-9]+$ ]] && (( keep >= 1 && keep <= 3650 )) && break
    echo "Enter a whole number of days from 1 to 3650, or leave it blank."
  done

  tmp="$(mktemp -d)"
  cat > "$tmp/prune-local.sh" <<'PRUNEEOF'
#!/usr/bin/env bash
# Remove host clips older than KEEP_DAYS, but only the ones rclone confirms are
# identical (same size and SHA-1) in the B2 copy. Anything missing or different
# in B2 is kept. Usage: prune-local.sh <clips folder> <rclone target> <keep days>
set -euo pipefail
SRC="$1"; TARGET="$2"; KEEP_DAYS="$3"
[[ "$KEEP_DAYS" =~ ^[0-9]+$ ]] && (( KEEP_DAYS >= 1 )) || { echo "keep days must be 1 or more" >&2; exit 2; }
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cd "$SRC"
find . -type f -name '*.mp4' -mmin +$(( KEEP_DAYS * 1440 )) -printf '%P\n' | LC_ALL=C sort > "$work/old"
total=$(wc -l < "$work/old")
if (( total == 0 )); then echo "No host clips older than $KEEP_DAYS days."; exit 0; fi
# Exit code is non-zero whenever any file is missing or different; that's expected.
rclone check "$SRC" "$TARGET" --one-way --files-from "$work/old" --match "$work/match" -q || true
touch "$work/match"
LC_ALL=C sort "$work/match" | LC_ALL=C comm -12 "$work/old" - > "$work/safe"
removed=0
while IFS= read -r f; do
  [[ -n "$f" && "$f" != /* && "$f" != *..* && -f "$SRC/$f" ]] || continue
  rm -f -- "$SRC/$f"; removed=$(( removed + 1 ))
done < "$work/safe"
find "$SRC" -mindepth 1 -type d -empty -mmin +1440 -delete
echo "Removed $removed host clips older than $KEEP_DAYS days that are safely in B2; kept $(( total - removed )) not yet confirmed there."
PRUNEEOF
  cat > "$tmp/blink-offsite.service" <<OFFEOF
[Unit]
Description=Copy Blink clips to Backblaze B2 (adds only, never deletes)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=blink
Nice=10
ExecStart=/usr/bin/rclone copy /mnt/blink ${target} --min-age 2m --immutable --fast-list --transfers 4 --stats-one-line --stats 0 -v
OFFEOF
  # Pruning runs only after a successful upload (oneshot runs ExecStart lines in order).
  [[ -n "$keep" ]] && echo "ExecStart=/opt/blink-backup/prune-local.sh /mnt/blink ${target} ${keep}" >> "$tmp/blink-offsite.service"
  cat > "$tmp/blink-offsite.timer" <<OFFEOF
[Unit]
Description=Copy Blink clips to Backblaze B2 on a schedule

[Timer]
OnCalendar=${OFFSITE_SCHEDULE}
RandomizedDelaySec=300
Persistent=true

[Install]
WantedBy=timers.target
OFFEOF
  pct push "$ct" "$tmp/prune-local.sh" /opt/blink-backup/prune-local.sh --user 1000 --group 1000 --perms 0755
  pct push "$ct" "$tmp/blink-offsite.service" /etc/systemd/system/blink-offsite.service --perms 0644
  pct push "$ct" "$tmp/blink-offsite.timer" /etc/systemd/system/blink-offsite.timer --perms 0644
  rm -rf "$tmp"
  pct exec "$ct" -- systemctl daemon-reload
  pct exec "$ct" -- systemctl enable --now blink-offsite.timer >/dev/null 2>&1
  pct exec "$ct" -- systemctl start --no-block blink-offsite.service
  ok "Offsite copy to $target runs ${OFFSITE_SCHEDULE}; the first copy has started"
  if [[ -n "$keep" ]]; then
    ok "Host keeps the last $keep days; older clips are removed only once B2 has them"
  else
    ok "Host keeps every clip"
  fi
  echo "  Watch it      : pct exec $ct -- journalctl -u blink-offsite -f"
  echo "  Next run      : pct exec $ct -- systemctl list-timers blink-offsite"
}

[[ $EUID -eq 0 ]] || die "Run this as root on the Proxmox host."
command -v pct >/dev/null || die "pct not found. Run this on the Proxmox host, not inside a container."
[[ "$OFFSITE" == ask || "$OFFSITE" == no ]] || die "OFFSITE must be ask or no."

if [[ -n "$OFFSITE_CTID" ]]; then
  pct status "$OFFSITE_CTID" 2>/dev/null | grep -q running || die "Container $OFFSITE_CTID isn't running. Start it first."
  pct exec "$OFFSITE_CTID" -- id blink >/dev/null 2>&1 || die "Container $OFFSITE_CTID doesn't look like a Blink backup container."
  setup_offsite "$OFFSITE_CTID"
  exit 0
fi

[[ "$MODE" == cloud || "$MODE" == local ]] || die "MODE must be cloud or local."
(( INTERVAL >= 300 )) || die "INTERVAL must be 300 seconds or more."
if pct status "$CTID" >/dev/null 2>&1; then die "Container $CTID already exists. Set CTID to a free ID."; fi

echo
echo "Blink clip backup installer"
echo "  Container ID : $CTID ($CT_HOSTNAME)"
echo "  Clips folder : $CLIPS_DIR (host)  ->  /mnt/blink (container)"
echo "  Mode         : $MODE, checking every ${INTERVAL}s"
echo "  Resources    : ${CORES} core, ${RAM_MB} MB RAM, ${DISK_GB} GB on $DISK_STORAGE"
[[ "$OFFSITE" == ask ]] && echo "  Offsite copy : offered at the end (Backblaze B2, optional)"
echo
read -r -p "Create this container? [y/N] " answer
[[ "$answer" =~ ^[Yy]$ ]] || die "Stopped. Nothing was changed."

msg "Finding the newest Debian 12 template"
pveam update >/dev/null
TEMPLATE="$(pveam available --section system | awk '/debian-12-standard/ {print $2}' | sort -V | tail -n1)"
[[ -n "$TEMPLATE" ]] || die "No Debian 12 template found in pveam."
if ! pveam list "$TEMPLATE_STORAGE" | grep -q "$TEMPLATE"; then
  msg "Downloading $TEMPLATE"
  pveam download "$TEMPLATE_STORAGE" "$TEMPLATE" >/dev/null
fi
ok "Template $TEMPLATE"

msg "Preparing $CLIPS_DIR"
mkdir -p "$CLIPS_DIR"
chown 101000:101000 "$CLIPS_DIR"   # user 1000 inside an unprivileged CT
ok "Clips folder ready"

msg "Creating container $CTID"
pct create "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}" \
  --hostname "$CT_HOSTNAME" --unprivileged 1 --features nesting=1 \
  --cores "$CORES" --memory "$RAM_MB" --swap 256 \
  --rootfs "${DISK_STORAGE}:${DISK_GB}" \
  --net0 "name=eth0,bridge=${BRIDGE},ip=dhcp" \
  --mp0 "${CLIPS_DIR},mp=/mnt/blink" \
  --timezone "$TIMEZONE" --onboot 1 >/dev/null
pct start "$CTID"
ok "Container $CTID started"

msg "Waiting for the network"
for _ in $(seq 1 30); do
  if pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1; then break; fi
  sleep 2
done
pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1 || die "Container $CTID has no network. Check DHCP on $BRIDGE."
ok "Network up"

msg "Installing Python and blinkpy $BLINKPY_VERSION (takes a minute)"
pct exec "$CTID" -- bash -c "export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq && apt-get install -y -qq python3-venv >/dev/null
  id blink >/dev/null 2>&1 || useradd -m -u 1000 -s /bin/bash blink
  mkdir -p /opt/blink-backup && chown blink:blink /opt/blink-backup
  su - blink -c 'python3 -m venv /opt/blink-backup/venv && /opt/blink-backup/venv/bin/pip install -q blinkpy==$BLINKPY_VERSION'"
ok "blinkpy installed"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/blink_backup.py" <<'PYEOF'
#!/usr/bin/env python3
"""Copy every Blink motion clip to your own storage. It never deletes anything.

  python3 blink_backup.py login   # one time: sign in, enter the code Blink sends you
  python3 blink_backup.py run     # keeps running and saves new clips every few minutes
"""
import argparse
import asyncio
import datetime
import getpass
import json
import logging
import os
import sys

from aiohttp import ClientSession
from blinkpy.auth import Auth, BlinkTwoFARequiredError
from blinkpy.blinkpy import Blink
from slugify import slugify

HOME = os.path.expanduser("~/blink-backup")
DEFAULT_CLIPS = os.path.join(HOME, "clips")
DEFAULT_CREDS = os.path.join(HOME, "blink-login.json")
MIN_INTERVAL = 300  # seconds; going faster risks Blink flagging the account
MAX_FAILED_ROUNDS = 6  # stop after about 30 minutes of failures
SIGNIN_EXPIRED = 3  # exit code that tells systemd not to restart

log = logging.getLogger("blink_backup")


def save_creds(blink, path):
    """Save sign-in tokens without the password, readable only by you."""
    data = dict(blink.auth.login_attributes)
    data.pop("password", None)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(data, f, indent=2)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def clip_path(root):
    """Build clips/<camera>/<YYYY-MM>/<camera>-<time>.mp4 for cloud clips."""
    def fmt(created_at, camera_name, _path):
        when = datetime.datetime.fromisoformat(created_at.replace("Z", "+00:00"))
        when = when.astimezone()
        folder = os.path.join(root, slugify(camera_name), when.strftime("%Y-%m"))
        os.makedirs(folder, exist_ok=True)
        name = f"{slugify(camera_name)}-{when.strftime('%Y%m%d-%H%M%S')}.mp4"
        return os.path.join(folder, name)
    return fmt


async def login(args):
    os.makedirs(os.path.dirname(args.creds), exist_ok=True)
    async with ClientSession() as session:
        blink = Blink(session=session)
        email = input("Blink email: ").strip()
        password = getpass.getpass("Blink password (not shown as you type): ")
        blink.auth = Auth({"username": email, "password": password},
                          no_prompt=True, session=session)
        try:
            ok = await blink.start()
        except BlinkTwoFARequiredError:
            code = input("Enter the code Blink just texted or emailed you: ").strip()
            ok = await blink.send_2fa_code(code)
        if not ok:
            print("Sign-in didn't work. Check your email and password and try again.")
            return 1
        save_creds(blink, args.creds)
        print(f"Signed in. Saved your sign-in to {args.creds}")
        for name, cam in blink.cameras.items():
            print(f"  camera: {name}")
        for name, sync in blink.sync.items():
            print(f"  sync module: {name}, USB local storage active: {sync.local_storage}")
    return 0


async def run(args):
    interval = max(args.interval, MIN_INTERVAL)
    os.makedirs(args.clips, exist_ok=True)
    if not os.path.exists(args.creds):
        log.error("No saved sign-in at %s. Run 'login' first.", args.creds)
        return SIGNIN_EXPIRED
    with open(args.creds) as f:
        data = json.load(f)

    async with ClientSession() as session:
        blink = Blink(session=session, refresh_rate=interval - 30,
                      motion_interval=max(interval // 60 * 2, 10))
        blink.auth = Auth(data, no_prompt=True, session=session)
        try:
            ok = await blink.start()
        except BlinkTwoFARequiredError:
            ok = False
        if not ok:
            log.error("Saved sign-in no longer works. Run 'login' again.")
            return SIGNIN_EXPIRED
        save_creds(blink, args.creds)
        log.info("Watching %d camera(s), mode=%s, every %ds, saving to %s",
                 len(blink.cameras), args.mode, interval, args.clips)

        failed = 0
        while True:
            try:
                await blink.refresh()
                if args.mode == "cloud":
                    since = (datetime.datetime.now()
                             - datetime.timedelta(days=args.days_back))
                    # Skips any clip already on disk, so re-checking is safe.
                    await blink.download_videos(
                        args.clips, since=since.strftime("%Y/%m/%d %H:%M"),
                        stop=args.pages, delay=2, filename_format=clip_path(args.clips))
                else:
                    for name, cam in blink.cameras.items():
                        folder = os.path.join(args.clips, slugify(name),
                                              datetime.datetime.now().strftime("%Y-%m"))
                        os.makedirs(folder, exist_ok=True)
                        await cam.save_recent_clips(
                            output_dir=folder,
                            file_pattern="${name}-${created}.mp4")
                save_creds(blink, args.creds)  # keep refreshed tokens
                failed = 0
            except Exception:  # keep going; one bad round shouldn't stop backups
                failed += 1
                log.exception("Round failed (%d in a row); trying again next round",
                              failed)
                if failed >= MAX_FAILED_ROUNDS:
                    log.error("Too many failed rounds. Run 'login' again, then "
                              "restart the service.")
                    return SIGNIN_EXPIRED
            await asyncio.sleep(interval)


def main():
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("command", choices=["login", "run"])
    p.add_argument("--clips", default=os.environ.get("BLINK_CLIPS", DEFAULT_CLIPS),
                   help="folder where clips are saved")
    p.add_argument("--creds", default=os.environ.get("BLINK_CREDS", DEFAULT_CREDS))
    p.add_argument("--mode", choices=["cloud", "local"],
                   default=os.environ.get("BLINK_MODE", "cloud"),
                   help="cloud = you have a Blink plan; local = USB drive, no plan")
    p.add_argument("--interval", type=int,
                   default=int(os.environ.get("BLINK_INTERVAL", "300")),
                   help="seconds between checks (300 minimum)")
    p.add_argument("--days-back", type=int, default=2,
                   help="cloud mode: how many days back to re-check each round")
    p.add_argument("--pages", type=int, default=5,
                   help="cloud mode: pages of clips to read each round (about 25 a page)")
    args = p.parse_args()
    logging.basicConfig(level=logging.INFO,
                        format="%(asctime)s %(levelname)s %(message)s")
    sys.exit(asyncio.run(login(args) if args.command == "login" else run(args)))


if __name__ == "__main__":
    main()
PYEOF

cat > "$TMP/blink-backup.service" <<SVCEOF
[Unit]
Description=Copy Blink clips to local storage
After=network-online.target
Wants=network-online.target

[Service]
User=blink
ExecStart=/opt/blink-backup/venv/bin/python /opt/blink-backup/blink_backup.py run --clips /mnt/blink --mode ${MODE} --interval ${INTERVAL}
Restart=on-failure
RestartSec=300
RestartPreventExitStatus=3

[Install]
WantedBy=multi-user.target
SVCEOF

pct push "$CTID" "$TMP/blink_backup.py" /opt/blink-backup/blink_backup.py --user 1000 --group 1000 --perms 0755
pct push "$CTID" "$TMP/blink-backup.service" /etc/systemd/system/blink-backup.service --perms 0644
pct exec "$CTID" -- systemctl daemon-reload
ok "Backup script and service installed"

LOGIN="/opt/blink-backup/venv/bin/python /opt/blink-backup/blink_backup.py login"
echo
echo "Now sign in to Blink. Type your Blink email and password, then the code Blink sends you."
echo "Your password is not saved; only sign-in tokens are kept inside the container."
signed_in=no
for attempt in 1 2 3; do
  if pct exec "$CTID" -- su - blink -c "$LOGIN"; then signed_in=yes; break; fi
  [[ $attempt -lt 3 ]] && echo "Sign-in didn't work. Try again ($attempt of 3)."
done

if [[ "$signed_in" != yes ]]; then
  echo
  echo "Container $CTID is set up, but you're not signed in yet. To finish later, run:"
  echo "  pct exec $CTID -- su - blink -c '$LOGIN'"
  echo "  pct exec $CTID -- systemctl enable --now blink-backup"
  exit 1
fi

pct exec "$CTID" -- systemctl enable --now blink-backup >/dev/null 2>&1
ok "Backup service running"

[[ "$OFFSITE" == ask ]] && setup_offsite "$CTID"

echo
echo -e "${G}All set.${N} New motion clips will appear in $CLIPS_DIR within about 10 minutes."
echo "  Watch it work : pct exec $CTID -- journalctl -u blink-backup -f"
echo "  See new clips : find $CLIPS_DIR -name '*.mp4' -mmin -15"
echo "  Sign in again : pct exec $CTID -- su - blink -c '$LOGIN'"
echo "                  then: pct exec $CTID -- systemctl restart blink-backup"
