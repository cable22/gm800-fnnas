#!/usr/bin/env bash
# Offline official fnOS OTA upgrade inside a mounted P2 rootfs (ARM64 runner, chroot).
# Replays fnOS liveupdate's official sequence: preupdate.sh -> dpkg trim deb -> postupdate.sh,
# preserving the clean mother image's uninitialized state (no admin account, official apt sources).
set -euo pipefail

ROOT=""
KERNEL_RELEASE="6.18.18.c1276-trim"
WORK=""

while (($#)); do
  case "$1" in
    --root) ROOT="${2:?}"; shift 2 ;;
    --kernel-release) KERNEL_RELEASE="${2:?}"; shift 2 ;;
    --work) WORK="${2:?}"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 64 ;;
  esac
done

log() { printf '\n[ota] %s\n' "$*"; }
die() { printf 'OTA ERROR: %s\n' "$*" >&2; exit 1; }

[[ -n "$ROOT" && -d "$ROOT/usr/trim" ]] || die "--root must point to a mounted FnNAS P2 rootfs"
[[ "$KERNEL_RELEASE" =~ ^[A-Za-z0-9._+-]+$ ]] || die "invalid --kernel-release"
[[ -n "$WORK" ]] || WORK="$(mktemp -d /tmp/fnos-ota-XXXXXX)"
mkdir -p "$WORK"
ROOT="$(readlink -f "$ROOT")"
WORK="$(readlink -f "$WORK")"

for c in curl python3 mount umount chroot sha256sum; do
  command -v "$c" >/dev/null || die "missing host command: $c"
done

log "Query official OTA feed for current rootfs"
read -r BASE_TV EDITION PLATFORM BOOT_MODE BOOT_BRAND BOOT_FAMILY BOOT_BOARD < <(python3 - "$ROOT" <<'PY'
import sys
from pathlib import Path
root = Path(sys.argv[1])
def read_small(p, default):
    f = root / p.lstrip("/")
    try:
        v = f.read_text(encoding="utf-8", errors="ignore").strip()
        return v if v else default
    except OSError:
        return default
tv = read_small("/usr/trim/etc/version", "1.1.31")
print(
    tv,
    read_small("/etc/device_info/edition", "Mainland-PE"),
    read_small("/etc/device_info/platform", "arm"),
    read_small("/etc/device_info/boot_mode", "uboot"),
    read_small("/etc/device_info/boot_brand", "rockchip"),
    read_small("/etc/device_info/boot_family", "rk35xx"),
    read_small("/etc/device_info/boot_board", "onethingcloud-oec"),
)
PY
)

python3 - "$WORK" "$BASE_TV" "$KERNEL_RELEASE" "$EDITION" "$PLATFORM" "$BOOT_MODE" "$BOOT_BRAND" "$BOOT_FAMILY" "$BOOT_BOARD" <<'PY'
import json, sys, urllib.request, urllib.parse
work, tv, kv, edition, plat, bmode, bbrand, bfamily, bboard = sys.argv[1:10]
params = {
    "rid": "gm800build0123456789abcdef01",
    "kv": kv, "tv": tv, "dv": "12.12", "mi": "00000000000000000000000000000000",
    "arch": "aarch64", "edition": edition, "platform": plat,
    "boot_mode": bmode, "boot_brand": bbrand, "boot_family": bfamily, "boot_board": bboard,
}
url = "https://apiv2-liveupdate.fnnas.com/?" + urllib.parse.urlencode(params)
req = urllib.request.Request(url, headers={"User-Agent": "apt/2.6.1 (linux arm64)"})
raw = urllib.request.urlopen(req, timeout=60).read()
d, _ = json.JSONDecoder().raw_decode(raw.decode("latin1"))
pkgs = d.get("packages") or []
trim = next((p for p in pkgs if p.get("packageName") == "trim"), None)
if not trim:
    raise SystemExit(f"OTA feed returned no trim package: {raw[:300]!r}")
out = {
    "baseVersion": tv,
    "targetVersion": trim["version"],
    "preupdate": {k: d["preupdate"][k] for k in ("url", "sign", "dlkey")},
    "postupdate": {k: d["postupdate"][k] for k in ("url", "sign", "dlkey")},
    "trim": {k: trim[k] for k in ("url", "sign", "dlkey", "version", "size")},
}
open(work + "/ota-selection.json", "w").write(json.dumps(out, indent=2))
print(f"[ota] fnOS {tv} -> {out['targetVersion']} (trim size {trim['size']})")
PY

log "Download official OTA scripts and trim package with signed CDN URLs"
python3 - "$WORK" <<'PY'
import base64, hashlib, json, sys, time, urllib.parse, urllib.request
from pathlib import Path

work = Path(sys.argv[1])
sel = json.loads((work / "ota-selection.json").read_text())

def fetch(item, dest_name):
    url = item["url"]
    if not url.startswith("https://download.liveupdate.fnnas.com/"):
        raise SystemExit(f"unexpected OTA host: {url}")
    key = bytes(b ^ 0x5E for b in base64.b64decode(item["dlkey"])).decode()
    path = urllib.parse.urlparse(url).path
    dest = work / dest_name
    expected = item["sign"]
    for attempt in range(1, 4):
        t = int(time.time())
        sig = hashlib.md5(f"{key}{path}{t}".encode()).hexdigest()
        dl = f"{url}?sign={sig}&t={t}"
        req = urllib.request.Request(dl, headers={"User-Agent": "apt/2.6.1 (linux arm64)"})
        try:
            with urllib.request.urlopen(req, timeout=600) as r, open(dest, "wb") as f:
                while True:
                    chunk = r.read(1024 * 1024)
                    if not chunk:
                        break
                    f.write(chunk)
            got = hashlib.sha256(dest.read_bytes()).hexdigest()
            if got == expected:
                print(f"[ota] downloaded {dest_name} ({dest.stat().st_size} bytes, sha256 OK)")
                return
            print(f"[ota] sha256 mismatch on {dest_name}: {got} != {expected}")
        except Exception as e:
            print(f"[ota] download attempt {attempt} failed for {dest_name}: {e}")
        time.sleep(2)
    raise SystemExit(f"failed to download/verify {dest_name}")

fetch(sel["preupdate"], "preupdate.sh")
fetch(sel["postupdate"], "postupdate.sh")
fetch(sel["trim"], "trim.deb")
PY

chmod 0755 "$WORK/preupdate.sh" "$WORK/postupdate.sh"
TARGET_VER="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["targetVersion"])' "$WORK/ota-selection.json")"

# Record pre-OTA state for post-checks (custom modules, P2 /boot content).
GM800_KO_BEFORE="$(find "$ROOT/lib/modules/$KERNEL_RELEASE/updates/gm800" -name '*.ko' 2>/dev/null | wc -l || true)"
find "$ROOT/boot" -mindepth 1 -maxdepth 3 2>/dev/null | sort > "$WORK/boot-before.txt" || true

# Backup host-visible config files we temporarily adjust for chroot.
cp -a "$ROOT/etc/resolv.conf" "$WORK/resolv.conf.bak" 2>/dev/null || true
if [[ -L "$ROOT/etc/resolv.conf" ]]; then
  readlink "$ROOT/etc/resolv.conf" > "$WORK/resolv.link"
fi
if [[ -e "$ROOT/usr/sbin/policy-rc.d" || -L "$ROOT/usr/sbin/policy-rc.d" ]]; then
  touch "$WORK/had-policy-rc"
  cp -a "$ROOT/usr/sbin/policy-rc.d" "$WORK/policy-rc.d.bak"
fi
cp -a "$ROOT/etc/apt/sources.list" "$WORK/sources.list.bak" 2>/dev/null || true

MOUNTS_DONE=0
unmount_chroot() {
  # Kill any leftover processes whose root is inside our mounted P2 (e.g. postgres).
  local proot pid
  for proot in /proc/[0-9]*/root; do
    pid="${proot#/proc/}"; pid="${pid%/root}"
    if [[ "$(readlink "$proot" 2>/dev/null || true)" == "$ROOT" ]]; then
      kill -9 "$pid" 2>/dev/null || true
    fi
  done
  for m in "$ROOT/mnt/ota" "$ROOT/dev/pts" "$ROOT/dev" "$ROOT/sys" "$ROOT/proc"; do
    if grep -qs "[[:space:]]$m[[:space:]]" /proc/mounts; then
      umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null || true
    fi
  done
}

restore_root_files() {
  if [[ -s "$WORK/resolv.link" ]]; then
    rm -f "$ROOT/etc/resolv.conf"
    ln -s "$(cat "$WORK/resolv.link")" "$ROOT/etc/resolv.conf"
  elif [[ -e "$WORK/resolv.conf.bak" || -L "$WORK/resolv.conf.bak" ]]; then
    rm -f "$ROOT/etc/resolv.conf"
    cp -a "$WORK/resolv.conf.bak" "$ROOT/etc/resolv.conf"
  fi
  if [[ -f "$WORK/had-policy-rc" ]]; then
    cp -a "$WORK/policy-rc.d.bak" "$ROOT/usr/sbin/policy-rc.d"
  else
    rm -f "$ROOT/usr/sbin/policy-rc.d"
  fi
  if [[ -f "$WORK/sources.list.bak" ]]; then
    cp -a "$WORK/sources.list.bak" "$ROOT/etc/apt/sources.list"
  fi
}

on_exit() {
  local rc=$?
  unmount_chroot
  restore_root_files
  exit "$rc"
}
trap on_exit EXIT

log "Prepare chroot network, policy-rc.d and bind mounts"
rm -f "$ROOT/etc/resolv.conf"
printf 'nameserver 223.5.5.5\nnameserver 119.29.29.29\nnameserver 8.8.8.8\n' > "$ROOT/etc/resolv.conf"
cat > "$ROOT/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
exit 101
EOF
chmod 0755 "$ROOT/usr/sbin/policy-rc.d"

# If aliyun mirror is unreachable from the CI runner, temporarily point debian lines to deb.debian.org.
if ! curl -fsSI --max-time 6 http://mirrors.aliyun.com/debian/dists/bookworm/Release >/dev/null 2>&1; then
  info_apt() { printf '[ota] %s\n' "$*"; }
  info_apt "aliyun mirror unreachable, temporarily switching debian mirror to deb.debian.org"
  sed -i 's|http://mirrors.aliyun.com/debian-security|http://deb.debian.org/debian-security|g; s|http://mirrors.aliyun.com/debian|http://deb.debian.org/debian|g' "$ROOT/etc/apt/sources.list"
fi

mkdir -p "$ROOT/dev" "$ROOT/proc" "$ROOT/sys" "$ROOT/mnt/ota"
mount --bind /dev "$ROOT/dev"
mount --bind /dev/pts "$ROOT/dev/pts"
mount -t proc proc "$ROOT/proc"
mount --bind /sys "$ROOT/sys"
mount --bind "$WORK" "$ROOT/mnt/ota"
MOUNTS_DONE=1

cat > "$WORK/inside-ota.sh" <<'INSIDE_EOF'
#!/usr/bin/env bash
export DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
KREL="$1"
EXPECTED_VER="$2"

apt-mark hold 'linux-image*' || true

echo "[inside] starting postgresql for preupdate DB migrations"
mkdir -p /var/run/postgresql
chown "$(stat -c '%u' /var/lib/postgresql):$(stat -c '%g' /var/lib/postgresql)" /var/run/postgresql
su -s /bin/bash postgres -c "/usr/lib/postgresql/15/bin/pg_ctl start -D /var/lib/postgresql/15/main -o '-c config_file=/etc/postgresql/15/main/postgresql.conf -c unix_socket_directories=/var/run/postgresql' -l /var/lib/postgresql/pg-ota.log -w -t 60" || {
    cat /var/lib/postgresql/pg-ota.log >&2 || true
    exit 10
}
pg_isready -q || { echo "[inside] postgres not ready"; exit 11; }

echo "[inside] running apt-get update"
apt-get update || { echo "[inside] apt-get update failed"; exit 12; }

dump_users() {
    echo "[users] $1:"
    awk -F: '$3>=1000 {print "  user="$1" uid="$3" shell="$7}' /etc/passwd
}
dump_users "before preupdate"

echo "[inside] running official preupdate.sh"
bash /mnt/ota/preupdate.sh || echo "[inside] WARN: preupdate.sh rc=$?"
dump_users "after preupdate"

# Ensure pinned docker-ce from preupdate.sh really landed.
CUR_DOCKER="$(dpkg-query -W -f='${Version}' docker-ce 2>/dev/null || true)"
if [ "$CUR_DOCKER" != "5:28.5.2-1~debian.12~bookworm" ]; then
    echo "[inside] docker-ce is '$CUR_DOCKER', installing pinned target explicitly"
    apt-get update || true
    apt-get install -y \
        docker-ce=5:28.5.2-1~debian.12~bookworm \
        docker-ce-cli=5:28.5.2-1~debian.12~bookworm \
        containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras || exit 13
    apt-mark hold docker-ce docker-ce-cli || true
fi

# Ensure the 5 databases created by preupdate.sh exist (replay official SQL for any missing one).
psql -U postgres -v ON_ERROR_STOP=1 <<'SQL' || exit 14
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'share') THEN
        CREATE USER share WITH PASSWORD 'VJvBDYpwpInozHz2ah';
    END IF;
END$$;
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'trim_sac_admin') THEN
        CREATE USER trim_sac_admin WITH PASSWORD '4f2f10ab275c';
    END IF;
END$$;
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'trim_license_admin') THEN
        CREATE USER trim_license_admin WITH PASSWORD '5NiZskHRrv6FZqijDgXm';
    END IF;
END$$;
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'trim_open_gateway') THEN
        CREATE USER trim_open_gateway WITH PASSWORD 'y4CTEv2YGA';
    END IF;
END$$;
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'ai_manager') THEN
        CREATE USER ai_manager WITH PASSWORD '16faP64!?U0:E)7yLqVo';
    END IF;
END$$;
SQL

for db_spec in "trim_sharelink:share" "trim_sac:trim_sac_admin" "ai_manager:ai_manager" "trim_license:trim_license_admin" "open_gateway:trim_open_gateway"; do
    db="${db_spec%%:*}"; owner="${db_spec#*:}"
    psql -U postgres -lqt | cut -d'|' -f1 | tr -d ' ' | grep -qx "$db" || \
        psql -U postgres -c "CREATE DATABASE $db OWNER $owner;" || exit 15
done
echo "[inside] all 5 OTA databases verified present"

# Stop postgres cleanly before dpkg/apt package churn.
su -s /bin/bash postgres -c "/usr/lib/postgresql/15/bin/pg_ctl stop -D /var/lib/postgresql/15/main -m fast -w -t 60" || true
rm -f /var/run/postgresql/*.pid

echo "[inside] official do_update sequence for trim deb (/usr/trim -> /usr/trim.old)"
rm -rf /usr/trim.old
mv /usr/trim /usr/trim.old
if ! dpkg -i --force-overwrite --force-confold --force-confdef /mnt/ota/trim.deb; then
    echo "[inside] dpkg trim returned non-zero, running dpkg --configure -a and apt -f install"
    dpkg --configure -a || true
    apt-get -f install -y || true
fi
if ! dpkg-query -W -f='${db:Status-Abbrev} ${Version}\n' trim | grep -q "^ii .*${EXPECTED_VER}"; then
    echo "[inside] trim package not in install ok state at $EXPECTED_VER" >&2
    exit 16
fi
if [ "$(tr -d '[:space:]' < /usr/trim/etc/version)" != "$EXPECTED_VER" ]; then
    echo "[inside] /usr/trim/etc/version mismatch" >&2
    exit 17
fi
rm -rf /usr/trim.old
echo "[inside] trim deb now $EXPECTED_VER"
dump_users "after trim deb"

echo "[inside] running official postupdate.sh"
bash /mnt/ota/postupdate.sh || echo "[inside] WARN: postupdate.sh rc=$?"

# Official postupdate lines are grouped: one unavailable package aborts the whole group.
# Reinstall available members of each group so network-manager/unbound/samba/openzfs match official hosts.
ensure_group() {
    local avail=() pkg cand
    for pkg in "$@"; do
        cand="$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/ {print $2}')"
        if [ -n "$cand" ] && [ "$cand" != "(none)" ]; then
            avail+=("$pkg")
        else
            echo "[inside] package $pkg has no candidate in configured repos, skip"
        fi
    done
    if [ "${#avail[@]}" -gt 0 ]; then
        apt-get -o Dpkg::Options::="--force-confold" -o Dpkg::Options::="--force-confdef" \
            -o Dpkg::Options::="--force-overwrite" install -y -f "${avail[@]}" || true
    fi
}
ensure_group ghostscript libgs-common libgs10-common libgs10
ensure_group samba samba-common samba-common-bin samba-libs python3-samba libsmbclient libwbclient0 winbind samba-dsdb-modules samba-vfs-modules samba-ad-provision libldb2 python3-ldb
ensure_group network-manager libnm0 avahi-daemon avahi-utils libavahi-client3 libavahi-common-data libavahi-common3 libavahi-core7
ensure_group network-manager libnm0 libunbound8 unbound-anchor unbound-dnsconfd unbound-host unbound
ensure_group openzfs-libnvpair3 openzfs-libuutil3 openzfs-libzfs7 openzfs-libzfsbootenv1 openzfs-libzfs-dev openzfs-libzpool7 openzfs-zfsutils openzfs-zfs-zed

dump_users "after postupdate"
dpkg --configure -a || true
apt-get -f install -y || true
depmod -a "$KREL" 2>/dev/null || true
ldconfig || true

# Re-check kernel hold & critical packages after all apt transactions.
apt-mark hold 'linux-image*' || true
echo "[inside] final dpkg audit:"
dpkg --audit || true
INSIDE_EOF
chmod 0755 "$WORK/inside-ota.sh"

log "Execute official OTA sequence inside chroot ($ROOT)"
chroot "$ROOT" /bin/bash /mnt/ota/inside-ota.sh "$KERNEL_RELEASE" "$TARGET_VER" 2>&1 | tee "$WORK/chroot-ota.log"

# Stop anything that may still be running inside chroot and unmount nested mounts.
unmount_chroot
restore_root_files

log "Clean temporary caches and chroot-only /boot leftovers"
# Remove files added under P2's /boot directory during chroot apt (P1 partition is NOT mounted here).
python3 - "$ROOT" "$WORK/boot-before.txt" <<'PY'
import sys
from pathlib import Path
root = Path(sys.argv[1])
before = set(Path(sys.argv[2]).read_text().splitlines())
boot = root / "boot"
if boot.is_dir():
    entries = sorted((p for p in boot.rglob("*")), key=lambda p: len(p.parts), reverse=True)
    for p in entries:
        if str(p) in before:
            continue
        try:
            if p.is_file() or p.is_symlink():
                p.unlink()
        except OSError:
            pass
PY
rm -f "$ROOT/var/cache/apt/archives/"*.deb 2>/dev/null || true
rm -rf "$ROOT/var/cache/apt/archives/partial/"* 2>/dev/null || true
rm -rf "$ROOT/var/lib/apt/lists/"* 2>/dev/null || true
rm -f "$ROOT/var/lib/postgresql/pg-ota.log" "$ROOT/var/run/postgresql/"*.pid 2>/dev/null || true
sync
fstrim -v "$ROOT" 2>&1 || true

log "Verify upgraded rootfs is fnOS $TARGET_VER, kernel $KERNEL_RELEASE intact, still uninitialized"
python3 - "$ROOT" "$KERNEL_RELEASE" "$TARGET_VER" "$GM800_KO_BEFORE" <<'PY'
import subprocess, sys
from pathlib import Path

root = Path(sys.argv[1])
krel, target, ko_before = sys.argv[2], sys.argv[3], int(sys.argv[4])

ver = (root / "usr/trim/etc/version").read_text().strip()
assert ver == target, f"version file is {ver!r}, expected {target!r}"

def dpkg_status(pkg):
    r = subprocess.run(
        ["dpkg-query", f"--admindir={root}/var/lib/dpkg", "-W", "-f=${db:Status-Abbrev} ${Version}", pkg],
        capture_output=True, text=True,
    )
    return r.stdout.strip()

ts = dpkg_status("trim")
assert ts.startswith("ii ") and ts.endswith(target), f"dpkg trim status: {ts}"

for p in (f"linux-image-{krel}", f"linux-modules-trim-{krel}"):
    st = dpkg_status(p)
    print(f"[ota] {p}: {st}")
    assert len(st.split()[0]) == 2 and st[1] == "i", f"{p} not installed: {st}"

ko_now = list(root.glob(f"lib/modules/{krel}/**/trimafs2.ko"))
assert ko_now, "trimafs2.ko missing after OTA"

gm_ko_after = len(list(root.glob(f"lib/modules/{krel}/updates/gm800/**/*.ko")))
assert gm_ko_after >= ko_before, f"GM800 custom modules lost: before={ko_before} after={gm_ko_after}"

interactive_users = []
uid1000_users = []
all_ge1000 = []
for line in (root / "etc/passwd").read_text().splitlines():
    parts = line.split(":")
    if len(parts) >= 7 and parts[2].isdigit():
        uid, shell = int(parts[2]), parts[6]
        if uid >= 1000:
            all_ge1000.append(f"{parts[0]}(uid={uid},shell={shell})")
        if 1000 <= uid < 65000 and shell not in ("/usr/sbin/nologin", "/sbin/nologin", "/usr/bin/nologin", "/bin/false", "/usr/sbin/false"):
            interactive_users.append(parts[0])
        if uid == 1000:
            uid1000_users.append(parts[0])
print(f"[ota] passwd accounts with uid>=1000: {all_ge1000}")
assert not interactive_users, f"rootfs gained interactive user accounts during build: {interactive_users}"
assert not uid1000_users, f"uid 1000 is occupied (would break init wizard): {uid1000_users}"

print(f"[ota] VERIFIED: fnOS {ver}, kernel {krel} intact ({gm_ko_after} custom .ko), no user accounts created.")
PY
