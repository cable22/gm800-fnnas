#!/usr/bin/env bash
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMMIT="${1:?kernel commit required}"
OUT="${2:?DTB output path required}"
WORK="${3:-$REPO/work/dtb-build}"

[[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || { echo "invalid kernel commit: $COMMIT" >&2; exit 64; }
for cmd in git dtc sha256sum; do
  command -v "$cmd" >/dev/null || { echo "missing command: $cmd" >&2; exit 69; }
 done

mkdir -p "$WORK" "$(dirname "$OUT")"
SOURCE="$WORK/linux"
if [[ ! -d "$SOURCE/.git" ]]; then
  git clone --quiet --depth 1 --filter=blob:none --no-checkout "https://github.com/ophub/linux-6.18.y.git" "$SOURCE"
fi
git -C "$SOURCE" fetch --quiet --depth 1 origin "$COMMIT"
git -C "$SOURCE" cat-file -e "$COMMIT^{commit}"
git -C "$SOURCE" archive "$COMMIT" arch/arm64/boot/dts/rockchip include scripts/dtc | tar -x -C "$SOURCE"

cp -f "$REPO/adaptation/dts/rk3566-gm800.dts" "$SOURCE/arch/arm64/boot/dts/rockchip/rk3566-gm800.dts"
cp -f "$REPO/adaptation/dts/rk3566-box.dtsi" "$SOURCE/arch/arm64/boot/dts/rockchip/rk3566-box.dtsi"
cp -f "$REPO/adaptation/dts/rk3566-box-demo-v10.dtsi" "$SOURCE/arch/arm64/boot/dts/rockchip/rk3566-box-demo-v10.dtsi"
mkdir -p "$SOURCE/include/dt-bindings/display"
cp -f "$REPO/adaptation/dts/dt-bindings/display/drm_mipi_dsi.h" "$SOURCE/include/dt-bindings/display/drm_mipi_dsi.h"

TMP_DTS="$WORK/rk3566-gm800.dts"
cp -f "$SOURCE/arch/arm64/boot/dts/rockchip/rk3566-gm800.dts" "$TMP_DTS"

CPP_FLAGS=(
  -nostdinc
  -I "$SOURCE/include"
  -I "$SOURCE/arch/arm64/boot/dts"
  -I "$SOURCE/arch/arm64/boot/dts/rockchip"
  -I "$SOURCE/scripts/dtc/include-prefixes"
)
cpp "${CPP_FLAGS[@]}" -x assembler-with-cpp -E -P -undef -D__DTS__ "$TMP_DTS" > "$WORK/rk3566-gm800.preprocessed.dts"
dtc -I dts -O dtb -o "$OUT" "$WORK/rk3566-gm800.preprocessed.dts"

printf 'GM800 DTB compiled: %s\n' "$OUT"
sha256sum "$OUT"
