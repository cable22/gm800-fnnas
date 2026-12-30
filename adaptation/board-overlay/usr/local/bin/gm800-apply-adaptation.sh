#!/usr/bin/env bash
# GM800 板级适配：官方内核 deb 安装后由 /etc/kernel/postinst.d/zzz-gm800-board 自动触发。
# 按 ophub/fnnas 的板型注册做法，把 GM800 层（DTB / 模块 / uInitrd 冷启补丁 /
# 服务 / storage1 / 启动链接）回装到目标内核，并根据模块 vermagic 决定能否切换内核。
set -uo pipefail

LIB=/usr/local/lib/gm800-adapt
LOG=/var/log/gm800-adapt.log
DTB_REL=rockchip/rk3566-gm800.dtb

KREL=""
WRITE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --kernel) KREL="${2:-}"; shift 2 ;;
        --write) WRITE=1; shift ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) shift ;;
    esac
done
[ -d "$LIB" ] || exit 0

MOD_SRC="$LIB/modules"
PATCH_SRC="$LIB/patch/patch_uinitrd_skip_btrfs_scan.sh"
DTB_SRC="$LIB/dtb/rk3566-gm800.dtb"
CURRENT_UNAME=$(uname -r)
TARGET=${KREL:-$CURRENT_UNAME}
[ -n "$TARGET" ] || exit 0
log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG" 2>/dev/null; }

# 目标内核 vermagic：从已装模块的 modinfo，或从 vmlinuz 字符串读取
expect_vermagic() {
    local k="$1" f img
    f=$(find "/lib/modules/$k" -name '*.ko' -type f 2>/dev/null | head -1)
    if [ -n "$f" ]; then modinfo -F vermagic "$f" 2>/dev/null | head -1; return; fi
    img=/boot/vmlinuz-$k
    [ -f "$img" ] || return 0
    strings "$img" 2>/dev/null | grep -m1 -E "^${k//./\\.} .*mod_unload aarch64"
}
TARGET_VERMAGIC=$(expect_vermagic "$TARGET")

# 从资产库挑与目标 vermagic 匹配的目录；无匹配则退回当前运行内核对应的资产
pick_asset() {
    local want="$1" d v
    for d in "$MOD_SRC"/*; do
        [ -d "$d" ] || continue
        v=$(modinfo -F vermagic "$(find "$d" -name '*.ko' | head -1)" 2>/dev/null | head -1)
        [ -n "$want" ] && [ "$v" = "$want" ] && { echo "$(basename "$d")|$v"; return 0; }
    done
    return 1
}
ASSET_KREL=""; ASSET_VERMAGIC=""
if picked=$(pick_asset "$TARGET_VERMAGIC"); then
    ASSET_KREL=${picked%%|*}; ASSET_VERMAGIC=${picked#*|}
elif picked=$(pick_asset "$(expect_vermagic "$CURRENT_UNAME")"); then
    ASSET_KREL=${picked%%|*}; ASSET_VERMAGIC=${picked#*|}
else
    # 无本地预编模块资产时直接跟随目标内核已安装的官方模块（如官方 linux-modules-trim），
    # 仍继续执行 DTB 回装、uInitrd 补丁、rga3 自启保护与 extlinux 保护，不退出。
    ASSET_KREL="$TARGET"; ASSET_VERMAGIC="$TARGET_VERMAGIC"
fi

LINK_TARGET=$TARGET
ABI_OK=1
if [ -n "$TARGET_VERMAGIC" ] && [ -n "$ASSET_VERMAGIC" ] && [ "$TARGET_VERMAGIC" != "$ASSET_VERMAGIC" ]; then
    ABI_OK=0
    LINK_TARGET=$ASSET_KREL
    log "ABI mismatch target=$TARGET ($TARGET_VERMAGIC) asset=$ASSET_KREL ($ASSET_VERMAGIC); keep $LINK_TARGET"
fi
log "target=$TARGET asset=$ASSET_KREL abi_ok=$ABI_OK link=$LINK_TARGET"

[ "$WRITE" -eq 1 ] || exit 0

# OTA 模块补齐：若本地资产库没有与目标内核 ABI 匹配的模块，
# 先尝试从 GitHub Release 拉取对应版本的预编模块包（CI build-kernel-ota 产物）。
# 拉到且 vermagic 匹配才允许切到新内核；否则保持保底内核（ABI_OK=0）。
if [ "$ABI_OK" -eq 0 ] && [ "$TARGET" != "$ASSET_KREL" ]; then
    dl_dir=$(mktemp -d /tmp/gm800-ota-mod.XXXXXX 2>/dev/null || true)
    if [ -n "$dl_dir" ] && command -v curl >/dev/null 2>&1; then
        url="https://github.com/cable22/gm800-fnnas/releases/download/gm800-ota-modules-${TARGET}/gm800-ota-modules-${TARGET}.tar.gz"
        log "trying module bundle from release: $url"
        if curl -fsSL --connect-timeout 15 --max-time 180 "$url" -o "$dl_dir/mod.tar.gz" 2>/dev/null && \
           tar -xzf "$dl_dir/mod.tar.gz" -C "$dl_dir" usr/lib/modules/"$TARGET" 2>/dev/null; then
            # 校验包里模块 vermagic 与目标内核匹配
            probe_ko=$(find "$dl_dir/usr/lib/modules/$TARGET" -name '*.ko' | head -1)
            pv=$(modinfo -F vermagic "$probe_ko" 2>/dev/null | head -1)
            if [ -n "$pv" ] && { [ -z "$TARGET_VERMAGIC" ] || [ "$pv" = "$TARGET_VERMAGIC" ]; }; then
                mkdir -p "/usr/lib/modules/$TARGET"
                ( cd "$dl_dir/usr/lib/modules/$TARGET" && tar cf - . ) | tar xf - -C "/usr/lib/modules/$TARGET"
                depmod -a "$TARGET" 2>/dev/null || true
                ASSET_KREL=$TARGET
                ASSET_VERMAGIC=$pv
                ABI_OK=1
                LINK_TARGET=$TARGET
                log "installed release modules for $TARGET, ABI now OK"
            else
                log "release modules vermagic mismatch ($pv != $TARGET_VERMAGIC); keep fallback"
            fi
        else
            log "no matching release module bundle for $TARGET; keep fallback kernel $LINK_TARGET"
        fi
    fi
    rm -rf "$dl_dir"
fi

# DTB（主线通用，不依赖 vermagic）
mkdir -p "/boot/dtb/rockchip" "/usr/lib/linux-image-$TARGET/rockchip" 2>/dev/null || true
[ -f "$DTB_SRC" ] && install -m 0644 "$DTB_SRC" "/boot/dtb/$DTB_REL"
[ -f "$DTB_SRC" ] && [ -d "/usr/lib/linux-image-$TARGET/rockchip" ] && \
    install -m 0644 "$DTB_SRC" "/usr/lib/linux-image-$TARGET/rockchip/rk3566-gm800.dtb"

# 模块（按资产内核安装）
for d in "$MOD_SRC"/*; do
    [ -d "$d" ] || continue
    k=$(basename "$d")
    if [ "$k" = "$TARGET" ] || [ "$ABI_OK" -eq 1 ]; then
        mkdir -p "/lib/modules/$k"
        ( cd "$d" && tar cf - . ) | tar xf - -C "/lib/modules/$k"
    fi
done
depmod -a "$ASSET_KREL" 2>/dev/null || true
[ "$ABI_OK" -eq 1 ] && depmod -a "$TARGET" 2>/dev/null || true

# uInitrd 冷启动补丁：只给实际启动的内核打；解压后判定幂等
ui=/boot/uInitrd-$LINK_TARGET
if [ -f "$ui" ] && [ -x "$PATCH_SRC" ]; then
    probe=$(mktemp)
    tail -c +65 "$ui" 2>/dev/null | zstd -d -c 2>/dev/null > "$probe" || true
    if grep -aq 'skipping global btrfs device scan' "$probe"; then
        :
    else
        out=/tmp/gm800-uinitrd.$$
        if bash "$PATCH_SRC" "$ui" "$out" >/dev/null 2>&1; then install -m 0644 "$out" "$ui"; fi
        rm -f "$out"
    fi
    rm -f "$probe"
fi

# 服务 enable
systemctl daemon-reload 2>/dev/null || true
for u in gm800-screen-idle gm800-powerkey gm800-dmc gm800-offline-packages gm800-camera-power gm800-bt-up gm800-hwaccel-oob.timer; do
    systemctl enable "$u" >/dev/null 2>&1 || true
done

# 视频硬件转码保护：确保官方 rga3 开机加载且绑定到 RGA（DTB compatible 已为 rockchip,rga2）。
# 旧版打包脚本曾把 rga3 从 trim-rk_vcodec.conf 删掉；若缺失则补回。
VC_CODEC_CONF=/etc/modules-load.d/trim-rk_vcodec.conf
if [ -f "$VC_CODEC_CONF" ] && ! grep -qx 'rga3' "$VC_CODEC_CONF"; then
    printf 'rga3\n' >> "$VC_CODEC_CONF"
    log "restored rga3 in $VC_CODEC_CONF"
fi
# DTB_SRC 由 CI 组包脚本同步自本次构建的 DTB（内置 rockchip,rga2 compatible），
# extlinux fdt 统一指向 /dtb/rockchip/rk3566-gm800.dtb，与 CI 组包路径保持一致。


# 启动链接（仅 ABI 允许时切到目标内核）
if [ "$ABI_OK" -eq 1 ]; then
    [ -f "/boot/vmlinuz-$LINK_TARGET" ] && ln -sfn "vmlinuz-$LINK_TARGET" /boot/Image
    [ -f "/boot/uInitrd-$LINK_TARGET" ] && ln -sfn "uInitrd-$LINK_TARGET" /boot/uInitrd
fi

# extlinux.conf 保护：本板 U-Boot sysboot 优先读 extlinux.conf。
# 官方 zzz-fnnas-boot-setup 只更新 kernel/initrd 版本号、不管模块是否齐；
# 这里强制让 kernel/initrd 指向经过模块 ABI 校验的 LINK_TARGET（保底内核），
# fdt 指向 GM800 正式 DTB，防止 OTA 后重启进缺外挂驱动的新内核导致丢屏/丢触摸。
if [ -f /boot/extlinux/extlinux.conf ] && [ -f "/boot/vmlinuz-$LINK_TARGET" ]; then
    EX=/boot/extlinux/extlinux.conf
    cp -n "$EX" "${EX}.gm800-bak" 2>/dev/null || true
    sed -i \
        -e "s|^[[:space:]]*kernel .*|    kernel /vmlinuz-$LINK_TARGET|" \
        -e "s|^[[:space:]]*initrd .*|    initrd /uInitrd-$LINK_TARGET|" \
        -e "s|^[[:space:]]*fdt .*|    fdt /dtb/rockchip/rk3566-gm800.dtb|" \
        "$EX"
    # 保证 GM800 用的 root/append 参数不被冲掉：不动 append 行其余参数
    log "updated extlinux.conf -> kernel/uInitrd $LINK_TARGET, fdt rk3566-gm800.dtb"
fi

# 板型注册：fdtfile 始终 GM800；内核版本同步
[ -f /boot/armbianEnv.txt ] && \
    sed -i 's|^fdtfile=.*|fdtfile=rockchip/rk3566-gm800.dtb|' /boot/armbianEnv.txt
[ -f /etc/ophub-release ] && \
    sed -i "s|^KERNEL_VERSION=.*|KERNEL_VERSION='$LINK_TARGET'|" /etc/ophub-release
sync
exit 0
