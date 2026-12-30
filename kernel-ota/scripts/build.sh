#!/usr/bin/env bash
# Build GM800 external modules against official FnNAS kernel headers.
# Must run on native ARM64 Linux (e.g. GitHub runner ubuntu-24.04-arm).
set -euo pipefail
cd "$(dirname "$0")/.."
SRC=$PWD
WORK=${WORK:-/tmp/gm800-ota-build}
OUT=${OUT:-$SRC/dist}
KREL=${KREL:?KREL env var is required, e.g. 6.18.18.c1276-trim}

rm -rf "$WORK" "$OUT"
mkdir -p "$WORK" "$OUT"

python3 scripts/fetch_official.py --out "$WORK/debs" --kernel-release "$KREL"
mkdir -p "$WORK/root"
for d in "$WORK/debs"/*.deb; do dpkg-deb -x "$d" "$WORK/root"; done

HDR="$WORK/root/usr/src/linux-headers-$KREL"
test -f "$HDR/Makefile"
MODROOT="$OUT/rootfs/usr/lib/modules/$KREL"
SYMS_FILE="$WORK/extra.symvers"
: > "$SYMS_FILE"

REF_KO="$WORK/root/lib/modules/$KREL/kernel/drivers/input/keyboard/gpio_keys.ko"
[ -f "$REF_KO" ] || REF_KO=$(find "$WORK/root/lib/modules/$KREL" -name '*.ko' | head -1)
VMLINUX="$WORK/root/boot/vmlinuz-$KREL"
VMLINUX_SHA=$(sha256sum "$VMLINUX" | awk '{print $1}')

# build_mod <stage_dir> <makefile_content|KEEP> <kcflags> [extra_make_args]
build_mod() {
    local sdir="$1" mk="$2" kcf="$3" margs="${4:-}"
    [ "$mk" = "KEEP" ] || printf '%s\n' "$mk" > "$sdir/Makefile"
    make -C "$HDR" M="$sdir" ARCH=arm64 CC=gcc-12 HOSTCC=gcc-12 -j"$(nproc)" clean >/dev/null 2>&1 || true
    local sym_args=""
    [ -s "$SYMS_FILE" ] && sym_args="KBUILD_EXTRA_SYMBOLS=$SYMS_FILE"
    # shellcheck disable=SC2086
    make -C "$HDR" M="$sdir" ARCH=arm64 CC=gcc-12 HOSTCC=gcc-12 -j"$(nproc)" \
        KCFLAGS="$kcf -Wno-error" $sym_args $margs modules
    if [ -f "$sdir/Module.symvers" ]; then cat "$sdir/Module.symvers" >> "$SYMS_FILE"; fi
}

install_ko() { # stage_dir built_name.ko target_rel_under_modroot
    local sdir="$1" base="$2" rel="$3"
    test -f "$sdir/$base"
    mkdir -p "$MODROOT/$(dirname "$rel")"
    cp "$sdir/$base" "$MODROOT/$rel"
    echo "OK $rel"
}

st() { # create stage dir and copy files: st name file...
    local d="$WORK/stage/$1"; shift
    rm -rf "$d"; mkdir -p "$d"
    for f in "$@"; do cp "$f" "$d/"; done
    echo "$d"
}

INC="-I$SRC/vendor-rebuild/inc -I$SRC/vendor-rebuild/inc/internal -I$SRC/vendor-rebuild/src"

echo "== 1. touch =="
D="$WORK/stage/touch"; mkdir -p "$D"; cp "$SRC/vendor-rebuild/src/touch/"*.[ch] "$D/"
build_mod "$D" $'obj-m := gslx6801-ts.o\ngslx6801-ts-y := gslx6801.o gsl_point_id.o' "$INC"
install_ko "$D" gslx6801-ts.ko kernel/drivers/input/touchscreen/gslx6801-ts.ko

echo "== 2. panel-simple =="
D=$(st panel "$SRC/panel/panel-simple.c")
build_mod "$D" 'obj-m := panel-simple.o' ""
install_ko "$D" panel-simple.ko kernel/drivers/gpu/drm/panel/panel-simple.ko

echo "== 3. wiegand =="
D=$(st wiegand "$SRC"/vendor-rebuild/src/wiegand/*.[ch])
build_mod "$D" 'obj-m := zed-wiegand.o' "$INC"
install_ko "$D" zed-wiegand.ko updates/trim/zed-wiegand.ko

echo "== 4. rga =="
D=$(st rga "$SRC"/vendor-rebuild/src/rga/*.[ch])
build_mod "$D" $'obj-m := rockchip-rga.o\nrockchip-rga-y := rga.o rga-hw.o rga-buf.o' "$INC"
install_ko "$D" rockchip-rga.ko kernel/drivers/media/platform/rockchip/rga/rockchip-rga.ko

echo "== 5. audio stack =="
AR="$SRC/audio/rockchip"
D=$(st a_utils "$AR/rockchip_utils.c")
build_mod "$D" $'obj-m := snd-soc-rockchip-utils.o\nsnd-soc-rockchip-utils-y := rockchip_utils.o' "$INC -I$AR -DCONFIG_SND_SOC_ROCKCHIP_TRCM=1 -DCONFIG_SND_SOC_ROCKCHIP_DLP=1"
install_ko "$D" snd-soc-rockchip-utils.ko kernel/sound/soc/rockchip/snd-soc-rockchip-utils.ko

D=$(st a_dlp "$AR/rockchip_dlp.c")
build_mod "$D" $'obj-m := snd-soc-rockchip-dlp.o\nsnd-soc-rockchip-dlp-y := rockchip_dlp.o' "$INC -I$AR -DCONFIG_SND_SOC_ROCKCHIP_TRCM=1 -DCONFIG_SND_SOC_ROCKCHIP_DLP=1"
install_ko "$D" snd-soc-rockchip-dlp.ko kernel/sound/soc/rockchip/snd-soc-rockchip-dlp.ko

D=$(st a_trcm "$AR/rockchip_trcm.c")
build_mod "$D" $'obj-m := snd-soc-rockchip-trcm.o\nsnd-soc-rockchip-trcm-y := rockchip_trcm.o' "$INC -I$AR -DCONFIG_SND_SOC_ROCKCHIP_TRCM=1 -DCONFIG_SND_SOC_ROCKCHIP_DLP=1"
install_ko "$D" snd-soc-rockchip-trcm.ko kernel/sound/soc/rockchip/snd-soc-rockchip-trcm.ko

D=$(st a_pdm "$AR/rockchip_pdm.c" "$AR/rockchip_pdm.h")
build_mod "$D" $'obj-m := snd-soc-rockchip-pdm.o\nsnd-soc-rockchip-pdm-y := rockchip_pdm.o' "$INC -I$AR -DCONFIG_SND_SOC_ROCKCHIP_TRCM=1 -DCONFIG_SND_SOC_ROCKCHIP_DLP=1"
install_ko "$D" snd-soc-rockchip-pdm.ko kernel/sound/soc/rockchip/snd-soc-rockchip-pdm.ko

D=$(st a_i2s "$AR/rockchip_i2s_tdm.c" "$AR/rockchip_i2s_tdm.h")
build_mod "$D" $'obj-m := snd-soc-rockchip-i2s-tdm.o\nsnd-soc-rockchip-i2s-tdm-y := rockchip_i2s_tdm.o' "$INC -I$AR -DCONFIG_SND_SOC_ROCKCHIP_TRCM=1 -DCONFIG_SND_SOC_ROCKCHIP_DLP=1"
install_ko "$D" snd-soc-rockchip-i2s-tdm.ko kernel/sound/soc/rockchip/snd-soc-rockchip-i2s-tdm.ko

D=$(st a_dummy "$SRC/audio/codecs/dummy-codec.c")
build_mod "$D" $'obj-m := snd-soc-dummy-codec.o\nsnd-soc-dummy-codec-y := dummy-codec.o' "$INC -DCONFIG_SND_SOC_ROCKCHIP_TRCM=1"
install_ko "$D" snd-soc-dummy-codec.ko kernel/sound/soc/codecs/snd-soc-dummy-codec.ko

D=$(st a_multi "$AR/rockchip_multi_dais.c" "$AR/rockchip_multi_dais_pcm.c" "$AR/rockchip_multi_dais.h")
build_mod "$D" $'obj-m := snd-soc-rockchip-multi-dais.o\nsnd-soc-rockchip-multi-dais-y := rockchip_multi_dais.o rockchip_multi_dais_pcm.o' "$INC -I$AR -DCONFIG_SND_SOC_ROCKCHIP_TRCM=1 -DCONFIG_SND_SOC_ROCKCHIP_DLP=1"
install_ko "$D" snd-soc-rockchip-multi-dais.ko kernel/sound/soc/rockchip/snd-soc-rockchip-multi-dais.ko

echo "== 6. dmc =="
mkdir -p "$WORK/dmc-root/drivers/devfreq" "$WORK/dmc-root/drivers/opp" "$WORK/dmc-root/drivers/clk/rockchip" "$WORK/dmc-root/drivers/gpu/drm/rockchip"
cp "$SRC"/vendor-rebuild/src/dmc/*.[ch] "$WORK/dmc-root/drivers/devfreq/"
cp "$SRC/vendor-rebuild/inc/internal/governor.h" "$SRC/vendor-rebuild/inc/internal/rockchip_dmc_timing.h" "$WORK/dmc-root/drivers/devfreq/"
cp "$SRC/vendor-rebuild/inc/internal/opp/opp.h" "$WORK/dmc-root/drivers/opp/opp.h"
cp "$SRC/vendor-rebuild/inc/internal/clk/clk.h" "$WORK/dmc-root/drivers/clk/rockchip/clk.h"
cp "$SRC/vendor-rebuild/inc/internal/gpu/drm/rockchip/rockchip_drm_drv.h" "$WORK/dmc-root/drivers/gpu/drm/rockchip/rockchip_drm_drv.h"
D="$WORK/dmc-root/drivers/devfreq"
# Official rockchip_opp_select.ko exports (T) + SIP symbols for DMC (CONFIG_MODVERSIONS is off).
for _s in rockchip_adjust_opp_table rockchip_get_opp_data rockchip_get_read_margin \
    rockchip_init_opp_info rockchip_init_opp_table rockchip_nvmem_cell_read_u16 \
    rockchip_nvmem_cell_read_u8 rockchip_of_get_leakage rockchip_opp_check_rate_volt \
    rockchip_opp_config_clks rockchip_opp_config_regulators rockchip_opp_dvfs_lock \
    rockchip_opp_dvfs_unlock rockchip_opp_set_low_length rockchip_set_intermediate_rate \
    rockchip_set_read_margin rockchip_uninit_opp_info rockchip_uninit_opp_table; do
    printf "0x00000000\t%s\trockchip_opp_select\tEXPORT_SYMBOL_GPL\t\n" "$_s"
done > "$WORK/opp.symvers"
printf "0x00000000\tsip_smc_dram\trockchip_sip\tEXPORT_SYMBOL_GPL\t\n0x00000000\tsip_smc_request_share_mem\trockchip_sip\tEXPORT_SYMBOL_GPL\t\n" >> "$WORK/opp.symvers"
DMC_KCF="$INC -I$WORK/dmc-root/inc -include $SRC/vendor-rebuild/inc/soc/rockchip/rockchip_sip.h -DMODULE -DCONFIG_ARM_ROCKCHIP_DMC_DEVFREQ_MODULE=1 -DCONFIG_ROCKCHIP_SIP=1"
printf 'obj-m := rockchip_dmc_bsp.o rockchip_dmc_common.o\n' > "$D/Makefile"
make -C "$HDR" M="$D" ARCH=arm64 CC=gcc-12 HOSTCC=gcc-12 -j"$(nproc)" clean >/dev/null 2>&1 || true
make -C "$HDR" M="$D" ARCH=arm64 CC=gcc-12 HOSTCC=gcc-12 -j"$(nproc)" KCFLAGS="$DMC_KCF -Wno-error" KBUILD_EXTRA_SYMBOLS="$WORK/opp.symvers" modules
install_ko "$D" rockchip_dmc_bsp.ko kernel/drivers/devfreq/rockchip_dmc_bsp.ko
install_ko "$D" rockchip_dmc_common.ko kernel/drivers/devfreq/rockchip_dmc_common.ko

echo "== 7. rknpu (cookie ABI + procfs/debugfs monitor) =="
D=$(st rknpu "$SRC"/vendor-rebuild/src/rknpu/*.[ch])
cp -a "$SRC/vendor-rebuild/src/rknpu/include" "$D/include"
# keep original rknpu Makefile rules, only switch to obj-m and force key objs (per rebuild_all.sh)
cp "$SRC/vendor-rebuild/src/rknpu/Makefile" "$D/Makefile"
sed -i -e 's|^obj-$(CONFIG_ROCKCHIP_RKNPU)|obj-m|' -e 's|-Werror|-Werror -Wno-error|' "$D/Makefile"
sed -i -E 's#^rknpu-\$\(CONFIG_ROCKCHIP_RKNPU_(SRAM|FENCE|DRM_GEM)\) \+#rknpu-y +#' "$D/Makefile"
printf "0x00000000\trockchip_monitor_check_rate_volt\trockchip_system_monitor\tEXPORT_SYMBOL\t\n0x00000000\trockchip_monitor_dev_high_temp_adjust\trockchip_system_monitor\tEXPORT_SYMBOL\t\n0x00000000\trockchip_monitor_dev_low_temp_adjust\trockchip_system_monitor\tEXPORT_SYMBOL\t\n0x00000000\trockchip_system_monitor_register\trockchip_system_monitor\tEXPORT_SYMBOL\t\n0x00000000\trockchip_system_monitor_unregister\trockchip_system_monitor\tEXPORT_SYMBOL\t\n" > "$D/monitor.symvers"
make -C "$HDR" M="$D" ARCH=arm64 CC=gcc-12 HOSTCC=gcc-12 -j"$(nproc)" clean >/dev/null 2>&1 || true
mkdir -p "$WORK/rknpu-root/inc" "$WORK/rknpu-root/drivers/devfreq"
cp "$SRC/vendor-rebuild/inc/internal/governor.h" "$WORK/rknpu-root/drivers/devfreq/governor.h"
# 2026-12-29 GM800 real-machine findings:
# - Do NOT define CONFIG_ARM_ROCKCHIP_DMC_DEVFREQ_MODULE: linking real rockchip_opp_select
#   makes rockchip_init_opp_table fail ("failed to set opp config") on GM800 DTB. Without it,
#   rockchip_init_opp_table is an -EOPNOTSUPP stub and driver runs NPU steadily.
# - MUST enable CONFIG_ROCKCHIP_RKNPU_PROC_FS / DEBUG_FS so rknpu_debugger_init creates
#   /proc/rknpu/load (otherwise libhwinfo finds no NPU and fnOS SAC ai.devices stays empty).
make -C "$HDR" M="$D" ARCH=arm64 CC=gcc-12 HOSTCC=gcc-12 -j"$(nproc)" \
    KCFLAGS="$INC -I$WORK/rknpu-root/inc -DCONFIG_ROCKCHIP_SYSTEM_MONITOR_MODULE=1 -DCONFIG_ROCKCHIP_RKNPU_DRM_GEM=1 -DCONFIG_ROCKCHIP_RKNPU_PROC_FS=1 -DCONFIG_ROCKCHIP_RKNPU_DEBUG_FS=1 -Wno-error" \
    KBUILD_EXTRA_SYMBOLS="$D/monitor.symvers" modules
install_ko "$D" rknpu.ko updates/trim/rk_vcodec/rknpu.ko

echo "== 8. rc-gm800 =="
D=$(st ir "$SRC/ir/rc-gm800.c")
build_mod "$D" 'obj-m := rc-gm800.o' ""
install_ko "$D" rc-gm800.ko kernel/drivers/media/rc/keymaps/rc-gm800.ko

echo "== 9. panfrost GPU =="
D=$(st panfrost "$SRC"/panfrost/*.c "$SRC"/panfrost/*.h)
rm -f "$D"/*.mod.c
sed -e 's/^obj-\$(CONFIG_DRM_PANFROST)/obj-m/' "$SRC/panfrost/Makefile" > "$D/Makefile"
make -C "$HDR" M="$D" ARCH=arm64 CC=gcc-12 HOSTCC=gcc-12 -j"$(nproc)" \
    KCFLAGS="$INC -DCONFIG_DRM_PANFROST_MODULE=1 -DCONFIG_DRM_PANFROST=1 -Wno-error" modules
install_ko "$D" panfrost.ko kernel/drivers/gpu/drm/panfrost/panfrost.ko

# 10. video_rkisp (official c1276 lacks CONFIG_VIDEO_ROCKCHIP_ISP; RK3568 = ISP_V21)
# Adapted for mainline-derived 6.18 headers:
#  - drop unexported v4l2_async_notifier_clr_unready_dev call (debug param only)
#  - 2-arg devm_reset_control_array_get(dev, 0)
#  - quoted MODULE_IMPORT_NS("...")
#  - vb2_cma_sg_memops -> exported vb2_dma_sg_memops (CONFIG_VIDEOBUF2_CMA_SG is off)
echo "== 10. video_rkisp =="
D="$WORK/stage/isp"
mkdir -p "$D/shim/linux"
cp "$SRC"/vendor-rebuild/src/isp/*.[ch] "$D/"
printf '#include <generated/uapi/linux/version.h>\n' > "$D/shim/linux/version.h"
build_mod "$D" $'obj-m := video_rkisp.o\nvideo_rkisp-y := hw.o dev.o rkisp.o regs.o common.o isp_stats.o isp_params.o capture.o dmarx.o csi.o procfs.o isp_stats_v21.o isp_params_v21.o capture_v21.o' \
    "$INC -I$D -I$D/shim -DCONFIG_CPU_RK3568=1 -DCONFIG_VIDEO_ROCKCHIP_ISP=1 -DCONFIG_VIDEO_ROCKCHIP_ISP_VERSION_V21=1"
install_ko "$D" video_rkisp.ko kernel/drivers/media/platform/rockchip/isp/video_rkisp.ko

# 11. hi846 (mainline v6.18 + GM800 bring-up fixes, verified live image capture on c1276):
#  - 20ms power-on settling delay (stock 30us causes cold-start I2C NACK -6)
#  - .get_mbus_config for BSP csi2-dphy link (stock returns -ENOIOCTLCMD / -515)
#  - clk_set_rate(clock, 25MHz) to match sensor external clock
#  - treat non-negative __v4l2_ctrl_handler_setup / pm_runtime_resume_and_get
#    results as success: __v4l2_ctrl_handler_setup returns positive count (1),
#    stock 'if (ret)' aborted before mode_select and called stop_streaming.
echo "== 11. hi846 =="
D=$(st hi846 "$SRC/vendor-rebuild/src/hi846/hi846.c")
build_mod "$D" 'obj-m := hi846.o' "$INC"
install_ko "$D" hi846.ko kernel/drivers/media/i2c/hi846.ko

# 12. Rockchip CSI2 DPHY (BSP driver rebuilt for official headers; official kernel
#     config does not build CONFIG_PHY_ROCKCHIP_CSI2_DPHY)
echo "== 12. csi2-dphy =="
D=$(st dphy "$SRC"/vendor-rebuild/src/dphy/*.[ch])
mkdir -p "$D/shim/linux"
printf '#include <generated/uapi/linux/version.h>\n' > "$D/shim/linux/version.h"
build_mod "$D" 'obj-m := phy-rockchip-csi2-dphy.o phy-rockchip-csi2-dphy-hw.o' "$INC -I$D/shim"
install_ko "$D" phy-rockchip-csi2-dphy.ko kernel/drivers/phy/rockchip/phy-rockchip-csi2-dphy.ko
install_ko "$D" phy-rockchip-csi2-dphy-hw.ko kernel/drivers/phy/rockchip/phy-rockchip-csi2-dphy-hw.ko

python3 scripts/verify_modules.py --modules-root "$OUT/rootfs" --headers "$HDR" \
    --reference-ko "$REF_KO" --vmlinuz-sha256 "$VMLINUX_SHA" \
    --out-json "$OUT/manifest.json" \
    --official-modules-root "$WORK/root/lib/modules/$KREL" --official-modules-root "$WORK/root/usr/lib/modules/$KREL" --official-modules-root "$WORK/root/usr/lib/modules_trim/$KREL"
cp "$OUT/manifest.json" "$OUT/rootfs/manifest.json"
tar -czf "$OUT/gm800-ota-modules-$KREL.tar.gz" -C "$OUT/rootfs" usr manifest.json
( cd "$OUT" && sha256sum "gm800-ota-modules-$KREL.tar.gz" ) > "$OUT/gm800-ota-modules-$KREL.tar.gz.sha256"
cat "$OUT/gm800-ota-modules-$KREL.tar.gz.sha256"
echo "Build complete: $OUT/gm800-ota-modules-$KREL.tar.gz"
