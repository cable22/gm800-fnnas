#!/usr/bin/env bash
# Install official liveupdate offered packages into a mounted P2 rootfs (chroot dpkg).
# Closes the residual delta reported by `liveupdate.check` (headers, libc-dev, firmware,
# trim-modules-extra firmware, official apt repo package, etc.) so a freshly flashed
# image does not immediately pop the "FnOS update" notification for those packages.
# Custom kernel image / modules packages and /boot on P1 are never touched.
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

log() { printf '\n[lu-pkgs] %s\n' "$*"; }
die() { printf 'LU-PKGS ERROR: %s\n' "$*" >&2; exit 1; }

[[ -n "$ROOT" && -d "$ROOT/usr/trim" ]] || die "--root must point to a mounted FnNAS P2 rootfs"
[[ "$(readlink -f "$ROOT")" != "/" ]] || die "refusing to run against live root '/'"
[[ "$KERNEL_RELEASE" =~ ^[A-Za-z0-9._+-]+$ ]] || die "invalid --kernel-release"
[[ -n "$WORK" ]] || WORK="$(mktemp -d /tmp/fnos-lu-pkgs-XXXXXX)"
mkdir -p "$WORK"
ROOT="$(readlink -f "$ROOT")"
WORK="$(readlink -f "$WORK")"

for c in curl python3 mount umount chroot sha256sum dpkg-query; do
  command -v "$c" >/dev/null || die "missing host command: $c"
done

# Protected packages: installed/managed by our custom kernel build and offline-ota steps.

compute_pending() {
  python3 - "$ROOT" "$KERNEL_RELEASE" "$WORK" <<'PY'
import base64, hashlib, json, sys, time, urllib.parse, urllib.request
from pathlib import Path
import re, subprocess

root = Path(sys.argv[1])
krel, work = sys.argv[2], Path(sys.argv[3])
def read_small(p, default):
    f = root / p.lstrip("/")
    try:
        v = f.read_text(encoding="utf-8", errors="ignore").strip()
        return v if v else default
    except OSError:
        return default

tv = read_small("/usr/trim/etc/version", "1.2.1202")
edition = read_small("/etc/device_info/edition", "Mainland-PE")
plat = read_small("/etc/device_info/platform", "arm")
bmode = read_small("/etc/device_info/boot_mode", "uboot")
bbrand = read_small("/etc/device_info/boot_brand", "rockchip")
bfamily = read_small("/etc/device_info/boot_family", "rk35xx")
bboard = read_small("/etc/device_info/boot_board", "rock-3c") or "rock-3c"
if bboard == "onethingcloud-oec":
    bboard = "rock-3c"

params = {
    "kv": krel, "tv": tv, "dv": "12.12", "mi": "0" * 32,
    "arch": "aarch64", "edition": edition, "platform": plat,
    "boot_mode": bmode, "boot_brand": bbrand, "boot_family": bfamily, "boot_board": bboard,
}
url = "https://apiv2-liveupdate.fnnas.com/?" + urllib.parse.urlencode(params)
req = urllib.request.Request(url, headers={"User-Agent": "liveupdate"})
raw = urllib.request.urlopen(req, timeout=60).read().decode("latin1")
d, _ = json.JSONDecoder().raw_decode(raw)
pkgs = d.get("packages") or []

protected = re.compile(r"^trim$|^linux-image-" + re.escape(krel) + r"$|^linux-modules-trim-" + re.escape(krel) + r"$")
pending = []
for p in pkgs:
    name = p.get("packageName") or ""
    ver = p.get("version") or ""
    url_p = p.get("url") or ""
    if not name or not ver or not url_p.startswith("https://download.liveupdate.fnnas.com/"):
        continue
    if protected.match(name):
        continue
    r = subprocess.run(
        ["dpkg-query", f"--admindir={root}/var/lib/dpkg", "-W", "-f=${db:Status-Status}\n${Version}", name],
        capture_output=True, text=True,
    )
    lines = r.stdout.splitlines()
    if len(lines) >= 2 and lines[0].strip() == "installed" and lines[1].strip() == ver:
        continue
    pending.append({"packageName": name, "version": ver, "url": url_p, "dlkey": p["dlkey"], "sign": p["sign"]})

(work / "lu-selection.json").write_text(json.dumps(pending, indent=2))
print(f"[lu-pkgs] feed branchId={d.get('branchId')} offered={len(pkgs)} pending={len(pending)}")
for p in pending:
    print(f"[lu-pkgs]   pending: {p['packageName']} {p['version']}")
PY
}

log "Query official liveupdate feed and compute package delta"
compute_pending

PENDING_COUNT="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$WORK/lu-selection.json")"
if [[ "$PENDING_COUNT" == "0" ]]; then
  log "No pending official liveupdate packages; nothing to do"
  exit 0
fi

log "Download pending debs with official CDN signature and verify sha256"
python3 - "$WORK" <<'PY'
import base64, hashlib, json, sys, time, urllib.parse, urllib.request
from pathlib import Path

work = Path(sys.argv[1])
items = json.loads((work / "lu-selection.json").read_text())
for item in items:
    url = item["url"]
    key = bytes(b ^ 0x5E for b in base64.b64decode(item["dlkey"])).decode()
    path = urllib.parse.urlparse(url).path
    dest = work / (path.split("/")[-1])
    item["file"] = dest.name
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
            if got == item["sign"]:
                print(f"[lu-pkgs] downloaded {dest.name} ({dest.stat().st_size} B, sha256 OK)")
                break
            print(f"[lu-pkgs] sha256 mismatch on {dest.name}: {got} != {item['sign']}")
        except Exception as e:
            print(f"[lu-pkgs] download attempt {attempt} failed for {dest.name}: {e}")
        time.sleep(2)
    else:
        raise SystemExit(f"failed to download/verify {dest.name}")

(work / "lu-selection.json").write_text(json.dumps(items, indent=2))
PY

cp -a "$ROOT/etc/resolv.conf" "$WORK/resolv.conf.bak" 2>/dev/null || true
if [[ -L "$ROOT/etc/resolv.conf" ]]; then
  readlink "$ROOT/etc/resolv.conf" > "$WORK/resolv.link"
fi
if [[ -e "$ROOT/usr/sbin/policy-rc.d" || -L "$ROOT/usr/sbin/policy-rc.d" ]]; then
  touch "$WORK/had-policy-rc"
  cp -a "$ROOT/usr/sbin/policy-rc.d" "$WORK/policy-rc.d.bak"
fi

unmount_chroot() {
  local proot pid m
  for proot in /proc/[0-9]*/root; do
    pid="${proot#/proc/}"; pid="${pid%/root}"
    if [[ "$(readlink "$proot" 2>/dev/null || true)" == "$ROOT" ]]; then
      kill -9 "$pid" 2>/dev/null || true
    fi
  done
  # Unmount all nested mounts under $ROOT deepest-first (covers /dev/shm, /dev/pts, etc.)
  awk -v root="$ROOT" 'index($2, root "/") == 1 {print $2}' /proc/mounts | \
    awk '{print length($0), $0}' | sort -rn | cut -d' ' -f2- | \
    while IFS= read -r m; do umount "$m" 2>/dev/null || true; done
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
}

on_exit() {
  local rc=$?
  unmount_chroot
  restore_root_files
  exit "$rc"
}
trap on_exit EXIT

log "Install pending debs inside chroot"
rm -f "$ROOT/etc/resolv.conf"
printf 'nameserver 223.5.5.5\nnameserver 119.29.29.29\nnameserver 8.8.8.8\n' > "$ROOT/etc/resolv.conf"
cat > "$ROOT/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
exit 101
EOF
chmod 0755 "$ROOT/usr/sbin/policy-rc.d"

mkdir -p "$ROOT/dev" "$ROOT/proc" "$ROOT/sys" "$ROOT/mnt/lu_pkgs"
mount --bind /dev "$ROOT/dev"
mount --bind /dev/pts "$ROOT/dev/pts"
mount -t proc proc "$ROOT/proc"
mount --bind /sys "$ROOT/sys"
mount --bind "$WORK" "$ROOT/mnt/lu_pkgs"

cat > "$WORK/inside-lu.sh" <<'INSIDE_EOF'
#!/usr/bin/env bash
export DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
KREL="$1"
shift

mapfile -t FILES < <(python3 - <<'PY'
import json
for it in json.load(open("/mnt/lu_pkgs/lu-selection.json")):
    print("/mnt/lu_pkgs/" + it["file"])
PY
)

dpkg -i --force-confold --force-confdef "${FILES[@]}"
dpkg --configure -a
apt-mark hold 'linux-image*' >/dev/null || true
depmod -a "$KREL" || true

for it in $(python3 -c 'import json; print(" ".join(x["packageName"] for x in json.load(open("/mnt/lu_pkgs/lu-selection.json"))))'); do
  st="$(dpkg-query -W -f='${db:Status-Status}' "$it")"
  [[ "$st" == "installed" ]] || { echo "[inside] package $it not installed: $st" >&2; exit 20; }
done
echo "[inside] all installed liveupdate packages are in ii state"
INSIDE_EOF
chmod 0755 "$WORK/inside-lu.sh"
chroot "$ROOT" /bin/bash /mnt/lu_pkgs/inside-lu.sh "$KERNEL_RELEASE"

unmount_chroot
restore_root_files
trap - EXIT

log "Clean temporary caches and chroot-only /boot leftovers"
rm -f "$ROOT/var/cache/apt/archives/"*.deb 2>/dev/null || true
rm -rf "$ROOT/var/cache/apt/archives/partial/"* 2>/dev/null || true
rm -rf "$ROOT/var/lib/apt/lists/"* 2>/dev/null || true
rm -f "$ROOT/mnt/lu_pkgs/lu-selection.json.bak" 2>/dev/null || true

log "Verify package delta is now empty"
compute_pending
LEFT="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$WORK/lu-selection.json")"
[[ "$LEFT" == "0" ]] || die "still $LEFT pending liveupdate packages after install"
log "All official liveupdate packages aligned (residual delta = 0)"
