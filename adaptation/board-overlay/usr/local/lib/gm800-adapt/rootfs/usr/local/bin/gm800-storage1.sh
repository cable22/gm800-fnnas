#!/usr/bin/env bash
# GM800 存储空间1：把内置 eMMC p17 装成 fnOS 的 /vol01。
#
# 为什么需要它
# ------------
# fnOS 的 /vol00 是「外置盘」命名空间（U 盘 GM800DATA 用它）。
# 存储空间用 /vol01、/vol02...（从 filestor_service 二进制里挖出来的惯例）。
# p17 出厂时已经是 md0(RAID1 单盘) → LVM → ext4，但没有任何挂载配置，
# 所以重启后不会自动出现。本脚本把它固化成可重复的一步。
#
# 分区链
# ------
#   /dev/mmcblk2p17  linux_raid_member  (PARTLABEL=primary)
#     └─ /dev/md0    RAID1 单盘
#         └─ /dev/mapper/trim_<vg>-0   LVM LV, ext4
#             └─ /vol01
#
# 用法
# ----
#   gm800-storage1.sh check      只读检查现状
#   gm800-storage1.sh apply      写 fstab + 挂载（幂等）
#   gm800-storage1.sh verify     断言挂载成立且可写
#
# 边界
# ----
# · 只碰 /etc/fstab 与挂载动作，**不碰 p17 上的数据、不重建 RAID/LVM**。
# · 若卷里已有非 lost+found 内容，apply 会拒绝执行（防止误挂到有数据的卷）。
set -euo pipefail

MOUNT=${MOUNT:-/vol1}
FSTAB=${FSTAB:-/etc/fstab}

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { printf '%s\n' "$*"; }

# 找出 primary 分区：新布局直接用 ext4；旧布局兼容 md0 → LVM LV。
find_volume() {
    local part
    part=$(readlink -f /dev/disk/by-partlabel/primary 2>/dev/null || true)
    [ -n "$part" ] && [ -b "$part" ] || die "找不到 PARTLABEL=primary 的 eMMC 分区"
    local partname
    partname=$(basename "$part")

    # 新布局：P3 为直接 ext4 分区。
    local direct_type
    direct_type=$(blkid -p -s TYPE -o value "$part" 2>/dev/null || true)
    if [ "$direct_type" = "ext4" ]; then
        echo "$part"
        return
    fi

    # 旧布局：primary → md0 → LVM LV。
    local md lv dm
    md=$(basename "$(readlink -f "/sys/class/block/$partname/holders/"* 2>/dev/null | head -1)") || true
    [ -n "${md:-}" ] && [ "$md" != "" ] || die "primary 是 $direct_type，没有可识别的 md/LVM holder"

    dm=$(basename "$(readlink -f "/sys/class/block/$md/holders/"* 2>/dev/null | head -1)") || true
    [ -n "${dm:-}" ] || die "$md 上没有 LVM 卷"
    lv=$(dmsetup info -c --noheadings -o name 2>/dev/null \
         | grep -E '^trim_[0-9a-f_]+-[0-9]+$' | head -1 | tr -d ' ') || true
    [ -n "${lv:-}" ] || die "dmsetup 查不到 LVM 卷名"
    echo "/dev/mapper/$lv"
}

mode_check() {
    info "=== 存储空间1 现状 ==="
    lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT /dev/mmcblk2 2>/dev/null | tail -4
    local vol
    vol=$(find_volume)
    info "卷设备: $vol"
    info "卷 UUID: $(blkid -s UUID -o value "$vol")"
    info "卷类型: $(blkid -s TYPE -o value "$vol")"
    if findmnt -no TARGET "$vol" >/dev/null 2>&1; then
        info "已挂载: $(findmnt -no TARGET "$vol")"
    else
        info "未挂载"
    fi
    if [ -d "$MOUNT" ]; then
        info "挂载点 $MOUNT 存在，内容: $(ls -A "$MOUNT" 2>/dev/null | tr '\n' ' ')"
    else
        info "挂载点 $MOUNT 不存在"
    fi
    info "fstab 中: $(grep -c "/vol01" "$FSTAB" 2>/dev/null || echo 0) 条"
}

mode_apply() {
    local vol uuid
    vol=$(find_volume)
    uuid=$(blkid -s UUID -o value "$vol")
    [ -n "$uuid" ] || die "卷没有 UUID"

    # 安全闸：卷里若有用户数据，拒绝自动挂载配置
    local staging=/mnt/.gm800-storage1-check
    mkdir -p "$staging"
    mount -o ro "$vol" "$staging" 2>/dev/null || die "只读挂载失败"
    local foreign
    foreign=$(find "$staging" -mindepth 1 -maxdepth 1 ! -name lost+found | wc -l)
    umount "$staging"
    rmdir "$staging" 2>/dev/null || true
    if [ "$foreign" -gt 0 ]; then
        die "卷里已有 $foreign 个非 lost+found 条目，拒绝自动配置（避免误挂有数据的卷）"
    fi

    # 飞牛原生池由 trim_init 挂到 /vol1，禁止写死 /etc/fstab（旧 /vol01 项会与飞牛建池冲突）
    MOUNT=/vol1
    info "=== apply: $vol → $MOUNT（不写 fstab） ==="
    if grep -qE '[[:space:]]/vol01[[:space:]]' "$FSTAB"; then
        cp -a "$FSTAB" "$FSTAB.bak-$(date +%Y%m%d-%H%M%S)"
        sed -i -E '\|[[:space:]]/vol01[[:space:]]|d' "$FSTAB"
        info "已清理 fstab 旧的 /vol01 固定挂载项"
    fi
    mkdir -p "$MOUNT"
    systemctl daemon-reload

    if ! findmnt -no SOURCE /vol1 >/dev/null 2>&1; then
        case "$vol" in
            /dev/mapper/trim_*|/dev/dm-*)
                systemctl restart trim_init.service || true
                ;;
        esac
    fi
    if findmnt -no SOURCE /vol1 >/dev/null 2>&1; then
        info "飞牛原生挂载已就绪: $(findmnt -no SOURCE /vol1) → /vol1"
    elif ! findmnt -no SOURCE "$MOUNT" >/dev/null 2>&1; then
        mount "$vol" "$MOUNT"
        info "已直接挂载到 $MOUNT（未写 fstab）"
    fi
    mode_verify
}

mode_verify() {
    local vol rc=0
    vol=$(find_volume)
    info "=== verify ==="

    if findmnt -no TARGET "$vol" >/dev/null 2>&1; then
        info "PASS  挂载点: $(findmnt -no TARGET "$vol")"
        MOUNT=$(findmnt -no TARGET "$vol")
    else
        info "FAIL  卷未挂载"; rc=1
    fi

    if ! grep -qE '[[:space:]]/vol01[[:space:]]' "$FSTAB"; then
        info "PASS  fstab 无冲突 /vol01 固定项"
    else
        info "FAIL  fstab 仍有 /vol01 固定项"; rc=1
    fi

    if touch "$MOUNT/.gm800-write-test" 2>/dev/null; then
        rm -f "$MOUNT/.gm800-write-test"
        info "PASS  可写"
    else
        info "FAIL  不可写"; rc=1
    fi

    local size
    size=$(findmnt -no SIZE "$MOUNT" 2>/dev/null || echo "?")
    info "容量: $size"
    return $rc
}

case ${1:-check} in
    check)  mode_check ;;
    apply)  mode_apply ;;
    verify) mode_verify ;;
    -h|--help) sed -n '2,28p' "$0" ;;
    *) die "用法: $0 check|apply|verify" ;;
esac
