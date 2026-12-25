#!/usr/bin/env bash
# Package an already-built, offline-verified 3-partition full-size image into a
# small partition-level flash bundle (.tar.gz). Never packages LBA 34..32767
# (head16 loader/U-Boot) and never requires writing 100+ GiB to eMMC.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE=""
OUTDIR=""
STEM="fnnas_rockchip_gm800_k6.18.18-three-partition"
TOTAL_SECTORS=244277248
P1_SECTORS=1046528
P2_SECTORS=12582912

while (($#)); do
  case "$1" in
    --image) IMAGE="${2:?}"; shift 2 ;;
    --outdir) OUTDIR="${2:?}"; shift 2 ;;
    --stem) STEM="${2:?}"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 64 ;;
  esac
done

[[ -f "$IMAGE" ]] || { echo "missing image: $IMAGE" >&2; exit 1; }
[[ -n "$OUTDIR" ]] || { echo '--outdir is required' >&2; exit 64; }
mkdir -p "$OUTDIR"
OUTDIR="$(readlink -f "$OUTDIR")"
IMAGE="$(readlink -f "$IMAGE")"
[[ "$(stat -c %s "$IMAGE")" == "$((TOTAL_SECTORS * 512))" ]] || { echo 'image logical size must equal full eMMC size (125069950976)' >&2; exit 1; }

RUN="$(mktemp -d "${OUTDIR}/bundle.XXXXXX")"
trap 'rm -rf "$RUN"' EXIT
mkdir -p "$RUN/bundle"

dd if="$IMAGE" of="$RUN/bundle/gpt-head34.bin" bs=512 count=34 status=none
dd if="$IMAGE" of="$RUN/bundle/gpt-tail33.bin" bs=512 skip=$((TOTAL_SECTORS - 33)) count=33 status=none
dd if="$IMAGE" of="$RUN/bundle/p1-boot.img" bs=512 skip=32768 count="$P1_SECTORS" conv=sparse status=none
dd if="$IMAGE" of="$RUN/bundle/p2-rootfs.img" bs=512 skip=1081344 count="$P2_SECTORS" conv=sparse status=none

cp -f "$REPO/tools/flash-gm800-three-partition.sh" "$RUN/bundle/flash-three-partition.sh"
chmod 0755 "$RUN/bundle/flash-three-partition.sh"

cat > "$RUN/bundle/manifest.txt" <<EOF
# GM800 FnNAS three-partition flash bundle
Target total sectors: $TOTAL_SECTORS (125069950976 bytes, 116.5 GiB eMMC)
P1 BOOT:    LBA 32768..1079295 (511 MiB, ext4, UUID 1a704d6e-ab6d-4d1a-8642-6d94b0eacc49)
P2 ROOTFS:  LBA 1081344..13664255 (6 GiB, btrfs, UUID 3aa9d59d-ad0a-471b-9c85-d08f3236b7a6)
P3 primary: LBA 13664256..147881983 (64 GiB, wiped clean/unformatted on fresh flash; --keep-p3 preserves bytes)
P3 mount:   managed natively by FnNAS (md+LVM -> /vol1 via trim_init.service), never via /etc/fstab or fixed /vol01
Tail free:  sectors after 147881983 (~46 GiB unallocated, reserved for future Android/dev)
Loader:     LBA 34..32767 (head16 / U-Boot) NOT included and NOT written by flash script
Private keys / SSH host keys / head16: excluded
EOF

(cd "$RUN/bundle" && sha256sum gpt-head34.bin gpt-tail33.bin p1-boot.img p2-rootfs.img flash-three-partition.sh manifest.txt > SHA256SUMS)

OUT="$OUTDIR/${STEM}.tar.gz"
PARTIAL="$OUT.partial.$$"
# GitHub Releases hard limit is 2147483648 bytes per asset; gzip -1 overflows 2 GiB on 1.2.x.
tar -C "$RUN/bundle" -cf - . | gzip -6 > "$PARTIAL"
gzip -t "$PARTIAL"
mv -f "$PARTIAL" "$OUT"
rm -f "$PARTIAL"

SHA="$(sha256sum "$OUT" | awk '{print $1}')"
printf '%s  %s\n' "$SHA" "$(basename "$OUT")" > "$OUT.sha256"
cp -f "$RUN/bundle/manifest.txt" "$OUTDIR/${STEM}.manifest.txt"
printf 'Bundle SHA-256: %s\nBundle size: %s\n' "$SHA" "$(stat -c %s "$OUT")" >> "$OUTDIR/${STEM}.manifest.txt"

printf 'Three-partition bundle ready: %s\nSHA-256: %s\n' "$OUT" "$SHA"
