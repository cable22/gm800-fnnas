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
    exit 0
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
for u in gm800-screen-idle gm800-powerkey gm800-dmc gm800-offline-packages; do
    systemctl enable "$u" >/dev/null 2>&1 || true
done

# 启动链接（仅 ABI 允许时切到目标内核）
if [ "$ABI_OK" -eq 1 ]; then
    [ -f "/boot/vmlinuz-$LINK_TARGET" ] && ln -sfn "vmlinuz-$LINK_TARGET" /boot/Image
    [ -f "/boot/uInitrd-$LINK_TARGET" ] && ln -sfn "uInitrd-$LINK_TARGET" /boot/uInitrd
fi

# 板型注册：fdtfile 始终 GM800；内核版本同步
[ -f /boot/armbianEnv.txt ] && \
    sed -i 's|^fdtfile=.*|fdtfile=rockchip/rk3566-gm800.dtb|' /boot/armbianEnv.txt
[ -f /etc/ophub-release ] && \
    sed -i "s|^KERNEL_VERSION=.*|KERNEL_VERSION='$LINK_TARGET'|" /etc/ophub-release
sync
exit 0
