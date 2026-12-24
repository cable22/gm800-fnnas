#!/usr/bin/env bash
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE=""
BASE_SHA=""
MODULE_DIR=""
DTB=""
KERNEL_COMMIT=""
KERNEL_RELEASE="6.18.18-trim"
LAYOUT="p1-p2"
OUTDIR="$REPO/dist/firmware"
WORKDIR="$REPO/work/build"
PRIVATE_LOADER=""
KEEP_WORK=0
DRY_RUN=0

THREE_P3_UUID="358b16e4-3667-40e6-b332-5703bdd4adcb"
THREE_BOOT_UUID="1a704d6e-ab6d-4d1a-8642-6d94b0eacc49"
THREE_ROOT_UUID="3aa9d59d-ad0a-471b-9c85-d08f3236b7a6"
EMMC_SECTORS="244277248"

usage() {
  sed -n '1,28p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while (($#)); do
  case "$1" in
    --base) BASE="${2:?}"; shift 2 ;;
    --base-sha256) BASE_SHA="${2:?}"; shift 2 ;;
    --module-dir) MODULE_DIR="${2:?}"; shift 2 ;;
    --dtb) DTB="${2:?}"; shift 2 ;;
    --kernel-commit) KERNEL_COMMIT="${2:?}"; shift 2 ;;
    --kernel-release) KERNEL_RELEASE="${2:?}"; shift 2 ;;
    --layout) LAYOUT="${2:?}"; shift 2 ;;
    --outdir) OUTDIR="${2:?}"; shift 2 ;;
    --workdir) WORKDIR="${2:?}"; shift 2 ;;
    --private-loader) PRIVATE_LOADER="${2:?}"; shift 2 ;;
    --keep-work) KEEP_WORK=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 64 ;;
  esac
done

log() { printf '\n== %s ==\n' "$*"; }
info() { printf '   %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ "$LAYOUT" == "p1-p2" || "$LAYOUT" == "p1-p2-p3" ]] || die "invalid --layout: $LAYOUT (expected p1-p2 or p1-p2-p3)"

for cmd in sfdisk losetup blkid mount umount sha256sum gzip xz e2fsck btrfs depmod mkimage sync python3; do
  command -v "$cmd" >/dev/null || die "missing command: $cmd"
done
if [[ "$LAYOUT" == "p1-p2-p3" ]]; then
  for cmd in sgdisk btrfstune tune2fs mkfs.ext4; do
    command -v "$cmd" >/dev/null || die "missing command: $cmd"
  done
fi

if [[ -z "$BASE" ]]; then
  BASE="$REPO/work/base.img.gz"
fi
[[ -f "$BASE" ]] || die "base image not found: $BASE"

if [[ -n "$BASE_SHA" ]]; then
  [[ "$BASE_SHA" =~ ^[0-9a-f]{64}$ ]] || die "invalid base SHA-256"
  echo "$BASE_SHA  $BASE" | sha256sum -c -
fi

if [[ -n "$KERNEL_COMMIT" ]]; then
  [[ "$KERNEL_COMMIT" =~ ^[0-9a-f]{40}$ ]] || die "kernel commit must be a 40-character lowercase SHA"
fi

mkdir -p "$WORKDIR" "$OUTDIR"
WORKDIR="$(readlink -f "$WORKDIR")"
OUTDIR="$(readlink -f "$OUTDIR")"
RUN="$WORKDIR/build.$$"
mkdir "$RUN"
PARTIAL=""
LOOP=""

cleanup() {
  local rc=$?
  if [[ -n "$LOOP" ]]; then
    mountpoint -q "$RUN/p2" 2>/dev/null && umount "$RUN/p2" 2>/dev/null || true
    mountpoint -q "$RUN/p1" 2>/dev/null && umount "$RUN/p1" 2>/dev/null || true
    losetup -d "$LOOP" 2>/dev/null || true
  fi
  if [[ $KEEP_WORK -eq 0 && $rc -eq 0 && $DRY_RUN -eq 1 ]]; then
    rm -rf "$RUN"
  fi
  [[ -z "$PARTIAL" ]] || rm -f "$PARTIAL"
  exit "$rc"
}
trap cleanup EXIT

log "Prepare official FnNAS image"
IMG="$RUN/base.img"
case "$BASE" in
  *.img.gz)
    gzip -dc -- "$BASE" > "$IMG"
    ;;
  *.img.xz)
    xz -dc -- "$BASE" > "$IMG"
    ;;
  *.img)
    cp --reflink=auto -- "$BASE" "$IMG"
    ;;
  *) die "unsupported base format: $BASE" ;;
esac
[[ -s "$IMG" ]] || die "official image is empty"

read -r P1 START SIZE < <(sfdisk --json "$IMG" | python3 -c '
import json,sys
parts=json.load(sys.stdin)["partitiontable"]["partitions"]
boot=[p for p in parts if p.get("name") == "BOOT"]
root=[p for p in parts if p.get("name") == "ROOTFS"]
if len(boot) != 1 or len(root) != 1:
    raise SystemExit("cannot uniquely identify BOOT and ROOTFS")
print(boot[0]["start"],root[0]["start"],root[0]["size"])
')
[[ "$P1" =~ ^[0-9]+$ && "$START" =~ ^[0-9]+$ && "$SIZE" =~ ^[0-9]+$ ]] || die "cannot parse partition table"

log "Verify official partition layout"
sgdisk -p "$IMG" | sed -n '1,20p'
sgdisk -v "$IMG" 2>&1 | grep -q 'No problems found' || die "official GPT check failed"

if [[ -n "$PRIVATE_LOADER" ]]; then
  [[ $DRY_RUN -eq 0 ]] || die "private loader is not allowed in dry-run"
  [[ -f "$PRIVATE_LOADER" ]] || die "private loader not found"
  [[ $(stat -c %s "$PRIVATE_LOADER") -eq 16777216 ]] || die "private loader must be exactly 16 MiB"
  dd if="$PRIVATE_LOADER" of="$IMG" bs=512 seek=64 count=32704 conv=notrunc status=none
  info "private head16 loader applied locally"
fi

LOOP="$(losetup --find --show --partscan "$IMG")"
[[ "$LOOP" == /dev/loop* ]] || die "unexpected loop device: $LOOP"
udevadm settle 2>/dev/null || true
mkdir -p "$RUN/p1" "$RUN/p2"

if [[ ! -b "${LOOP}p1" || ! -b "${LOOP}p2" ]]; then
  die "loop partition nodes are not available"
fi

log "Check official filesystems"
mount -t ext4 "${LOOP}p1" "$RUN/p1"
mount -t btrfs "${LOOP}p2" "$RUN/p2"
BOOT_UUID="$(blkid -s UUID -o value "${LOOP}p1")"
ROOT_UUID="$(blkid -s UUID -o value "${LOOP}p2")"
[[ -n "$BOOT_UUID" && -n "$ROOT_UUID" ]] || die "cannot read BOOT/ROOTFS UUID"
info "BOOT=$BOOT_UUID ROOTFS=$ROOT_UUID"

umount "$RUN/p2"
umount "$RUN/p1"

set +e
e2fsck -fn "${LOOP}p1" > "$RUN/e2fsck-p1.log" 2>&1
P1_RC=$?
set -e
[[ $P1_RC -le 1 ]] || die "p1 e2fsck failed; see $RUN/e2fsck-p1.log"

set +e
btrfs check --readonly "${LOOP}p2" > "$RUN/btrfs-check-p2.log" 2>&1
P2_RC=$?
set -e
[[ $P2_RC -eq 0 ]] || die "p2 btrfs check failed; see $RUN/btrfs-check-p2.log"

if [[ $DRY_RUN -eq 1 ]]; then
  info "dry-run passed; no image modification or release asset was created"
  exit 0
fi

BASE_BOOT_UUID="$BOOT_UUID"
BASE_ROOT_UUID="$ROOT_UUID"

if [[ "$LAYOUT" == "p1-p2-p3" ]]; then
  log "Convert GPT to three-partition layout: P1 511MiB + P2 6GiB + P3 64GiB + ~46GiB tail free"
  losetup -d "$LOOP"
  LOOP=""
  truncate -s "$((EMMC_SECTORS * 512))" "$IMG"
  sgdisk -e "$IMG" </dev/null >/dev/null
  sgdisk -d 2 -n 2:1081344:13664255 -c 2:ROOTFS -t 2:8300 \
         -n 3:13664256:147881983 -c 3:primary -t 3:8300 \
         -u "3:$THREE_P3_UUID" "$IMG" </dev/null >/dev/null
  sgdisk -v "$IMG" </dev/null | grep -q 'No problems found' || die 'three-partition GPT check failed'
  LOOP="$(losetup --find --show --partscan "$IMG")"
  udevadm settle 2>/dev/null || true
  tune2fs -U "$THREE_BOOT_UUID" "${LOOP}p1" </dev/null >/dev/null
  btrfstune -f -U "$THREE_ROOT_UUID" "${LOOP}p2" </dev/null >/dev/null
  BOOT_UUID="$THREE_BOOT_UUID"
  ROOT_UUID="$THREE_ROOT_UUID"
  info "Fixed BOOT=$BOOT_UUID ROOTFS=$ROOT_UUID P3=$THREE_P3_UUID"
fi

mount -t ext4 "${LOOP}p1" "$RUN/p1"
mount -t btrfs "${LOOP}p2" "$RUN/p2"

if [[ "$LAYOUT" == "p1-p2-p3" ]]; then
  sed -i "s|UUID=$BASE_ROOT_UUID|UUID=$ROOT_UUID|g; s|UUID=$BASE_BOOT_UUID|UUID=$BOOT_UUID|g" "$RUN/p2/etc/fstab"
  # FnNAS native storage pools are mounted by trim_init.service at /vol1 from its
  # own mount table; hardcoding P3 or /vol0N in /etc/fstab breaks pool creation/mount.
  sed -i -E '\|[[:space:]]/vol[0-9]+[[:space:]]|d; /358b16e4-3667-40e6-b332-5703bdd4adcb/d' "$RUN/p2/etc/fstab"
  grep -q "UUID=$ROOT_UUID" "$RUN/p2/etc/fstab" || die 'fstab root UUID update failed'
  ! grep -qE '/vol[0-9]+|358b16e4-3667-40e6-b332-5703bdd4adcb' "$RUN/p2/etc/fstab" || die 'stale P3 fstab entry survived'
fi

if [[ -n "$MODULE_DIR" ]]; then
  [[ -d "$MODULE_DIR" ]] || die "module directory not found: $MODULE_DIR"
fi
[[ -n "$DTB" ]] || die "--dtb is required for a full build"
[[ -f "$DTB" ]] || die "GM800 DTB not found: $DTB"

log "Overlay GM800 boot files"
mkdir -p "$RUN/p1/dtb/rockchip"
cp -f "$DTB" "$RUN/p1/dtb/rockchip/rk3566-gm800.dtb"
cp -f "$REPO/adaptation/boot/boot.gm800.cmd" "$RUN/p1/boot.gm800.cmd"

ENV="$RUN/p1/armbianEnv.txt"
if [[ -f "$ENV" ]]; then
  sed -i 's|^fdtfile=.*|fdtfile=rockchip/rk3566-gm800.dtb|' "$ENV"
  sed -i "s|^rootdev=.*|rootdev=UUID=$ROOT_UUID|" "$ENV"
  grep -q '^rootdev=' "$ENV" || echo "rootdev=UUID=$ROOT_UUID" >> "$ENV"
else
  cat > "$ENV" <<EOF
verbosity=4
bootlogo=false
console=both
earlycon=on
extraargs=cma=256M ignore_loglevel keep_bootcon
overlay_prefix=rk3566
fdtfile=rockchip/rk3566-gm800.dtb
rootdev=UUID=$ROOT_UUID
rootfstype=btrfs
extraboardargs=net.ifnames=0
EOF
fi
mkimage -C none -A arm -T script -d "$REPO/adaptation/boot/boot.gm800.cmd" "$RUN/p1/boot.scr"

log "Overlay GM800 modules and services"
if [[ -n "$MODULE_DIR" ]]; then
  MODDIR="$RUN/p2/usr/lib/modules/$KERNEL_RELEASE/updates/gm800"
  mkdir -p "$MODDIR"
  find "$MODULE_DIR" -type f -name '*.ko' -exec cp -f {} "$MODDIR/" \;
  [[ $(find "$MODDIR" -type f -name '*.ko' | wc -l) -gt 0 ]] || die "module directory has no .ko files"
  MODULE_STATE="fixed-bundle-overlay"
else
  MODULE_STATE="official-modules-retained-no-gm800-ko-bundle"
fi

if [[ -d "$REPO/adaptation/board-overlay" ]]; then
  cp -a "$REPO/adaptation/board-overlay/." "$RUN/p2/"
fi

# Remove machine-specific identity and private authorization material.
rm -rf "$RUN/p2/root/.ssh"
find "$RUN/p2" -type f \( -name authorized_keys -o -name id_rsa -o -name id_ed25519 -o -name id_ecdsa -o -name id_dsa \) -delete
# Delete both private host keys and stale .pub so first boot generates a clean pair.
find "$RUN/p2/etc/ssh" -type f -name 'ssh_host_*' -delete 2>/dev/null || true
rm -rf "$RUN/p2/etc/ssl/private"
# Drop upstream image-build editor / shell / SQL history leftovers.
rm -f "$RUN/p2/root/.bash_history" "$RUN/p2/root/.viminfo" "$RUN/p2/root/.psql_history" "$RUN/p2/root/.lesshst" \
      "$RUN/p2/var/lib/postgresql/.bash_history" "$RUN/p2/var/lib/postgresql/.psql_history"
python3 - "$RUN/p2" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
markers = (
    b"-----BEGIN PRIVATE KEY-----",
    b"-----BEGIN RSA PRIVATE KEY-----",
    b"-----BEGIN EC PRIVATE KEY-----",
    b"-----BEGIN OPENSSH PRIVATE KEY-----",
    b"-----BEGIN DSA PRIVATE KEY-----",
)
for path in root.rglob("*"):
    if not path.is_file():
        continue
    try:
        prefix = path.open("rb").read(4096)
    except (OSError, PermissionError):
        continue
    if any(marker in prefix for marker in markers):
        path.unlink(missing_ok=True)
PY

log "Rebuild module index"
depmod -b "$RUN/p2" "$KERNEL_RELEASE"

log "Patch uInitrd cold boot"
if [[ -f "$RUN/p1/uInitrd" ]]; then
  PATCH_OUT="$RUN/uInitrd.patched"
  bash "$REPO/adaptation/boot/patch-uinitrd.sh" "$RUN/p1/uInitrd" "$PATCH_OUT" >/dev/null
  cp -f "$PATCH_OUT" "$RUN/p1/uInitrd"
fi

sync
umount "$RUN/p2"
umount "$RUN/p1"
losetup -d "$LOOP"
LOOP=""

log "Verify final filesystems"
LOOP="$(losetup --find --show --partscan "$IMG")"
udevadm settle 2>/dev/null || true
set +e
e2fsck -fn "${LOOP}p1" > "$RUN/e2fsck-final-p1.log" 2>&1
P1_RC=$?
set -e
[[ $P1_RC -le 1 ]] || die "final p1 e2fsck failed"
set +e
btrfs check --readonly "${LOOP}p2" > "$RUN/btrfs-final-p2.log" 2>&1
P2_RC=$?
set -e
[[ $P2_RC -eq 0 ]] || die "final p2 btrfs check failed"

if [[ "$LAYOUT" == "p1-p2-p3" ]]; then
  log "Expand btrfs to exact 6 GiB, format P3 64 GiB and verify three-partition geometry"
  mount -t btrfs "${LOOP}p2" "$RUN/p2"
  btrfs filesystem resize max "$RUN/p2" >/dev/null
  umount "$RUN/p2"
  btrfs check --readonly "${LOOP}p2" > "$RUN/btrfs-final-p2-after-resize.log" 2>&1 || die "p2 btrfs check after resize failed"
  mkfs.ext4 -F -q -U "$THREE_P3_UUID" -L primary "${LOOP}p3"
  set +e
  e2fsck -fn "${LOOP}p3" > "$RUN/e2fsck-p3.log" 2>&1
  P3_RC=$?
  set -e
  [[ $P3_RC -le 1 ]] || die "p3 e2fsck failed"
  sfdisk --json "$IMG" | python3 -c '
import json, sys
parts = json.load(sys.stdin)["partitiontable"]["partitions"]
assert len(parts) == 3, parts
assert (parts[0]["start"], parts[0]["size"]) == (32768, 1046528), parts[0]
assert (parts[1]["start"], parts[1]["size"]) == (1081344, 12582912), parts[1]
assert (parts[2]["start"], parts[2]["size"]) == (13664256, 134217728), parts[2]
'
fi

losetup -d "$LOOP"
LOOP=""
sgdisk -v "$IMG" | grep -q 'No problems found' || die 'final sgdisk -v failed'

STEM="fnnas_rockchip_gm800_k${KERNEL_RELEASE%.trim}"
mkdir -p "$OUTDIR"

if [[ "$LAYOUT" == "p1-p2-p3" ]]; then
  log "Package three-partition flash bundle (partition-level, no head16, no 100G full-disk write)"
  bash "$REPO/tools/build-gm800-3part-bundle.sh" \
    --image "$IMG" --outdir "$OUTDIR" --stem "${STEM}-three-partition"
  info "Bundle layout: P1=511MiB BOOT + P2=6GiB ROOTFS + P3=64GiB primary + ~46GiB unallocated tail"
  info "Loader LBA 34..32767 excluded and untouched at flash time."
  exit 0
fi

OUT="$OUTDIR/${STEM}-test.img.gz"
PARTIAL="$OUT.partial.$$"
gzip -9 -n -c "$IMG" > "$PARTIAL"
gzip -t "$PARTIAL"
mv -f "$PARTIAL" "$OUT"
PARTIAL=""

SHA="$(sha256sum "$OUT" | awk '{print $1}')"
printf '%s  %s\n' "$SHA" "$(basename "$OUT")" > "$OUT.sha256"

MANIFEST="$OUTDIR/${STEM}-test.manifest.txt"
cat > "$MANIFEST" <<EOF
# GM800 FnNAS candidate manifest
Base image: $BASE
Base SHA-256: $(sha256sum "$BASE" | awk '{print $1}')
Kernel release: $KERNEL_RELEASE
Kernel commit: ${KERNEL_COMMIT:-unset-manual-build-required}
BOOT UUID: $BOOT_UUID
ROOTFS UUID: $ROOT_UUID
Layout: p1-BOOT+p2-ROOTFS only, Android excluded
Module state: ${MODULE_STATE:-not-built}
Output: $(basename "$OUT")
Output SHA-256: $SHA
Private head16 loader: $([[ -n "$PRIVATE_LOADER" ]] && echo 'local-only-used' || echo 'not-used')
Public repository/Release head16: excluded
Real device boot state: not-tested
EOF

log "Candidate complete"
info "$OUT"
info "SHA-256=$SHA"
