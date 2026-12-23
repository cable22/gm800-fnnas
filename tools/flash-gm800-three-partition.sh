#!/usr/bin/env bash
# GM800 FnNAS three-partition flash script (runs ON the device).
#
# Target eMMC GPT layout (total 244277248 sectors = 125069950976 bytes):
#   P1 BOOT     LBA 32768..1079295      511 MiB  ext4
#   P2 ROOTFS   LBA 1081344..13664255   6 GiB    btrfs
#   P3 primary  LBA 13664256..147881983 64 GiB   wiped clean (no pre-made ext4;
#                                                FnNAS native pool mounts at /vol1)
#   tail free   after LBA 147881983     ~46 GiB  reserved for future Android/dev
#
# P3 / storage model:
#   - Fresh flash wipes P3 signatures (wipefs + zero first/last 16 MiB) so FnNAS
#     creates its native pool (md + LVM + ext4/btrfs) in the web UI.
#   - FnNAS manages pool mounts itself via trim_init.service at /vol1 (from its
#     PostgreSQL mount table), NOT via /etc/fstab. Never write /vol01 to fstab.
#   - --keep-p3 (upgrades) never touches P3 bytes or signatures.
#
# Loader safety:
#   - Never writes sectors 34..32767 (the 16 MiB head16 loader / U-Boot area).
#   - Never writes sectors after P3 (LBA 147881984..end).
#   - Never writes a 100+ GiB full-disk image; only GPT head/tail + P1 + P2 are dd'd.
#   - Never overwrites the eMMC that is currently mounted as root ().
#   - --archive mode streams p1/p2 straight from the .tar.gz, needing almost zero
#     free space on the device rootfs (only 34 KiB of small GPT files in /tmp).
#
# Usage on GM800:
#   bash flash-three-partition.sh                       # unpacked dry-run
#   bash flash-three-partition.sh --write               # unpacked write
#   bash flash-three-partition.sh --archive bundle.tar.gz          # archive dry-run
#   bash flash-three-partition.sh --archive bundle.tar.gz --write  # archive write
#   # optional: --emmc /dev/mmcblk0 (auto-detected by 244277248 sectors otherwise)
set -euo pipefail
set -o pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCHIVE=""
EMMC=""
WRITE=0
KEEP_P3=0

while (($#)); do
  case "$1" in
    --write) WRITE=1; shift ;;
    --keep-p3) KEEP_P3=1; shift ;;
    --emmc) EMMC="${2:?}"; shift 2 ;;
    --archive) ARCHIVE="${2:?}"; shift 2 ;;
    -h|--help) sed -n '2,31p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 64 ;;
  esac
done

TOTAL_SECTORS=244277248
P1_SECTOR=32768
P1_SECTORS=1046528
P2_SECTOR=1081344
P2_SECTORS=12582912
P3_SECTOR=13664256
P3_SECTORS=134217728

TMP="$(mktemp -d /tmp/gm800-3part.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

M_P1="" M_P2="" M_HEAD="" M_TAIL="" M_SUMS=""
read_member() { # map_var fallback_disk_file
  if [[ -n "$ARCHIVE" ]]; then
    tar -xOzf "$ARCHIVE" "${!1}"
  else
    cat "$HERE/$2"
  fi
}

if [[ -n "$ARCHIVE" ]]; then
  [[ -f "$ARCHIVE" ]] || { echo "missing archive: $ARCHIVE" >&2; exit 1; }
  while IFS= read -r line; do
    case "$line" in
      ./p1-boot.img|p1-boot.img|*/p1-boot.img) M_P1="$line" ;;
      ./p2-rootfs.img|p2-rootfs.img|*/p2-rootfs.img) M_P2="$line" ;;
      ./gpt-head34.bin|gpt-head34.bin|*/gpt-head34.bin) M_HEAD="$line" ;;
      ./gpt-tail33.bin|gpt-tail33.bin|*/gpt-tail33.bin) M_TAIL="$line" ;;
      ./SHA256SUMS|SHA256SUMS|*/SHA256SUMS) M_SUMS="$line" ;;
    esac
  done < <(tar -tzf "$ARCHIVE")
  [[ -n "$M_P1" && -n "$M_P2" && -n "$M_HEAD" && -n "$M_TAIL" && -n "$M_SUMS" ]] || {
    echo "archive missing required members" >&2; exit 1; }
  echo "Archive mode (streamed, no 6.5G unpack on device): $ARCHIVE"
else
  for f in p1-boot.img p2-rootfs.img gpt-head34.bin gpt-tail33.bin SHA256SUMS; do
    [[ -f "$HERE/$f" ]] || { echo "missing $HERE/$f" >&2; exit 1; }
  done
  [[ "$(stat -c %s "$HERE/p1-boot.img")" == "$((P1_SECTORS * 512))" ]] || { echo 'p1 size mismatch' >&2; exit 1; }
  [[ "$(stat -c %s "$HERE/p2-rootfs.img")" == "$((P2_SECTORS * 512))" ]] || { echo 'p2 size mismatch' >&2; exit 1; }
fi

read_member M_HEAD gpt-head34.bin > "$TMP/gpt-head34.bin"
read_member M_TAIL gpt-tail33.bin > "$TMP/gpt-tail33.bin"
read_member M_SUMS SHA256SUMS > "$TMP/SHA256SUMS"

[[ "$(stat -c %s "$TMP/gpt-head34.bin")" == '17408' ]] || { echo 'gpt head size mismatch' >&2; exit 1; }
[[ "$(stat -c %s "$TMP/gpt-tail33.bin")" == '16896' ]] || { echo 'gpt tail size mismatch' >&2; exit 1; }
P1_SHA_EXPECT="$(awk '$2 == "p1-boot.img" || $2 == "*p1-boot.img" {print $1}' "$TMP/SHA256SUMS")"
P2_SHA_EXPECT="$(awk '$2 == "p2-rootfs.img" || $2 == "*p2-rootfs.img" {print $1}' "$TMP/SHA256SUMS")"
[[ "$P1_SHA_EXPECT" =~ ^[0-9a-f]{64}$ && "$P2_SHA_EXPECT" =~ ^[0-9a-f]{64}$ ]] || { echo 'SHA256SUMS missing P1/P2 entries' >&2; exit 1; }

if [[ -z "$ARCHIVE" ]]; then
  (cd "$HERE" && sha256sum -c SHA256SUMS)
fi

if [[ -z "$EMMC" ]]; then
  for sys in /sys/class/block/mmcblk*; do
    name="$(basename "$sys")"
    [[ "$name" =~ ^mmcblk[0-9]+$ ]] || continue
    [[ "$(cat "$sys/size")" == "$TOTAL_SECTORS" ]] && EMMC="/dev/$name" && break
  done
fi
ROOT_SRC="$(findmnt -no SOURCE / 2>/dev/null || echo unknown)"
if [[ -n "$EMMC" && -b "$EMMC" ]]; then
  echo "Detected eMMC: $EMMC (sectors=$(cat "/sys/class/block/$(basename "$EMMC")/size")), current root: $ROOT_SRC"
else
  echo "Note: GM800 eMMC (244277248 sectors) not detected on this machine; write mode requires eMMC."
fi
if ((KEEP_P3)); then
  P3_PLAN='KEEP existing P3 data unchanged (no wipe/mkfs, --keep-p3)'
else
  P3_PLAN='wipe P3 clean (wipefs + zero first/last 16MiB, unformatted for FnNAS native pool)'
fi
echo "Plan: GPT head/tail + P1(511MiB, LBA 32768) + P2(6GiB, LBA 1081344) + $P3_PLAN"
echo "Preserved: LBA 34..32767 (head16 loader/U-Boot), sectors after P3 (~46GiB unallocated), non-eMMC boot disk"

if ((WRITE == 0)); then
  echo 'DRY-RUN PASS (read-only, no writes). Add --write to flash.'
  exit 0
fi

[[ -n "$EMMC" && -b "$EMMC" ]] || { echo "invalid eMMC block device: ${EMMC:-unset}" >&2; exit 1; }
[[ "$(cat "/sys/class/block/$(basename "$EMMC")/size")" == "$TOTAL_SECTORS" ]] || { echo "$EMMC is not 244277248 sectors" >&2; exit 1; }
case "$ROOT_SRC" in
  "$EMMC"p*) echo "refusing to overwrite running root eMMC ($EMMC, root=$ROOT_SRC); boot from U-Disk or other media first" >&2; exit 1 ;;
esac

BK="/var/tmp/gm800-3part-gpt-backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BK" 2>/dev/null || { BK="$TMP/gpt-backup"; mkdir -p "$BK"; }
dd if="$EMMC" of="$BK/head34.bin" bs=512 count=34 status=none
dd if="$EMMC" of="$BK/tail33.bin" bs=512 skip=$((TOTAL_SECTORS - 33)) count=33 status=none
sync
echo "GPT backup saved to $BK"

# Re-read partition table without churning existing partition nodes.
# Prefer in-kernel BLKRRPART (blockdev --rereadpt); avoid partx -u unless needed
# because partx -u removes/re-adds partitions and changes minors asynchronously.
reload_partitions() {
  sync
  udevadm settle 2>/dev/null || true
  if blockdev --rereadpt "$EMMC" 2>/dev/null; then
    udevadm settle 2>/dev/null || true
    return 0
  fi
  if command -v partprobe >/dev/null 2>&1; then
    partprobe "$EMMC" 2>/dev/null || true
  elif command -v partx >/dev/null 2>&1; then
    partx -a "$EMMC" 2>/dev/null || true
  fi
  udevadm settle 2>/dev/null || true
}

dd if="$TMP/gpt-head34.bin" of="$EMMC" bs=512 conv=notrunc,fsync status=none
dd if="$TMP/gpt-tail33.bin" of="$EMMC" bs=512 seek=$((TOTAL_SECTORS - 33)) conv=notrunc,fsync status=none
reload_partitions

echo 'Writing P1 (511 MiB) at byte offset 16 MiB...'
if [[ -n "$ARCHIVE" ]]; then
  tar -xOzf "$ARCHIVE" "$M_P1" | dd of="$EMMC" bs=1M seek=16 conv=fsync status=none
else
  dd if="$HERE/p1-boot.img" of="$EMMC" bs=1M seek=16 conv=fsync status=none
fi
echo 'Writing P2 (6 GiB) at byte offset 528 MiB...'
if [[ -n "$ARCHIVE" ]]; then
  tar -xOzf "$ARCHIVE" "$M_P2" | dd of="$EMMC" bs=1M seek=528 conv=fsync status=none
else
  dd if="$HERE/p2-rootfs.img" of="$EMMC" bs=1M seek=528 conv=fsync status=none
fi
reload_partitions

P3_NODE="${EMMC}p3"
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if [[ -b "$P3_NODE" ]] && [[ -e "/sys/class/block/$(basename "$P3_NODE")/size" ]]; then
    break
  fi
  command -v partx >/dev/null 2>&1 && partx -a "$EMMC" >/dev/null 2>&1 || true
  udevadm settle 2>/dev/null || true
  sleep 1
done
[[ -b "$P3_NODE" ]] || { echo "missing $P3_NODE after partition reload" >&2; exit 1; }
[[ "$(cat "/sys/class/block/$(basename "$P3_NODE")/start")" == "$P3_SECTOR" ]] || { echo 'P3 start sector mismatch' >&2; exit 1; }
[[ "$(cat "/sys/class/block/$(basename "$P3_NODE")/size")" == "$P3_SECTORS" ]] || { echo 'P3 sector count mismatch' >&2; exit 1; }
if ((KEEP_P3)); then
  echo 'Keeping existing P3 data (skipped wipe via --keep-p3).'
  blkid "$P3_NODE" || echo 'Note: P3 currently has no blkid signature (unformatted).'
else
  P3_HOLDERS="$(ls -A "/sys/class/block/$(basename "$P3_NODE")/holders/" 2>/dev/null || true)"
  [[ -z "$P3_HOLDERS" ]] || { echo "P3 has active holders ($P3_HOLDERS); unmount/stop md/LVM on target eMMC P3 first" >&2; exit 1; }
  echo 'Wiping P3 signatures clean for native FnNAS storage pool (no pre-made ext4)...'
  wipefs -a "$P3_NODE" </dev/null || true
  dd if=/dev/zero of="$P3_NODE" bs=1M count=16 conv=fsync status=none
  dd if=/dev/zero of="$P3_NODE" bs=1M seek=$(( (P3_SECTORS * 512) / 1048576 - 16 )) count=16 conv=fsync status=none
  sync
  P3_TYPE="$(blkid -p -s TYPE -o value "$P3_NODE" 2>/dev/null || true)"
  [[ -z "$P3_TYPE" ]] || { echo "P3 still has signature TYPE=$P3_TYPE after wipe" >&2; exit 1; }
  echo 'P3 is clean/unformatted. Create storage pool in FnNAS UI; FnNAS mounts native pools at /vol1 (no fstab).'
fi

echo 'Verifying P1/P2 readback SHA-256 against build-time SHA256SUMS (exact 511MiB / 6GiB)...'
R1="$(dd if="$EMMC" bs=1M skip=16 count=511 status=none | sha256sum | awk '{print $1}')"
R2="$(dd if="$EMMC" bs=1M skip=528 count=6144 status=none | sha256sum | awk '{print $1}')"
[[ "$P1_SHA_EXPECT" == "$R1" && "$P2_SHA_EXPECT" == "$R2" ]] || { echo "readback mismatch: P1 $P1_SHA_EXPECT/$R1 P2 $P2_SHA_EXPECT/$R2" >&2; exit 1; }
echo "FLASH COMPLETE (P1/P2 verified, P3 plan: $P3_PLAN, head16 untouched). Device NOT rebooted."
