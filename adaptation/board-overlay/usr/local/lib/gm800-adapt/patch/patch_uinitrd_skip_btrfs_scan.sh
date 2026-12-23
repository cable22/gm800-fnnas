#!/usr/bin/env bash
# 对 GM800 飞牛的 uInitrd 做「跳过全局 btrfs device scan」补丁。
#
# ═══ 为什么需要这个补丁 ═══════════════════════════════════════════════════
# 2026-11-19 冷启动实测：飞牛刷进 eMMC 后，U-Boot 菜单选 2 会在
#     Scanning for Btrfs filesystems
# 永久卡死，永远到不了 "Begin: Mounting root file system"。
#
# 根因：Debian initramfs 的 /scripts/local-premount/btrfs 无条件执行
#   /bin/btrfs device scan
# 而它要遍历**每一个**块设备并读超级块。当 GM800 **从 eMMC 自身启动**时，
# 这么早去碰 eMMC 的 boot0/boot1/rpmb 伪分区会把 mmc 控制器卡在
# uninterruptible (D) 状态 —— 连 `timeout` 都杀不掉，所以只能永久等。
#
# 同一份 uInitrd 从 U 盘启动就完全正常，因为那时 eMMC 只是一个已经
# 完整初始化的普通设备。这也解释了为什么之前所有「验收通过」其实都是
# U 盘启动的结果（U-Boot env 里 gm800_lastsel=udisk）。
#
# `btrfs device scan` 只用于组装**多设备**（RAID）btrfs。本机两个 btrfs
# 都是单设备：
#   /    p16  Total devices 1  uuid 3aa9d59d-ad0a-471b-9c85-d08f3236b7a6
#   DATA p17  Total devices 1  uuid fe39fafe-23bd-4c0e-b605-c321d5b54088
# 而 scripts/local::local_mount_root() 是按 UUID 直接 mount root 设备的，
# 单设备 btrfs 不需要任何预先 scan。所以跳过它是安全的。
#
# ═══ 用法 ═════════════════════════════════════════════════════════════════
#   patch_uinitrd_skip_btrfs_scan.sh <输入 uInitrd> <输出 uInitrd>
#
# 例：重建完 uInitrd 后跑一遍
#   bash debug/build/fnnas-official/build_uinitrd_618.sh
#   bash debug/build/fnnas-official/patch_uinitrd_skip_btrfs_scan.sh \
#        debug/build/fnnas-official/uInitrd-6.18.18-gm800 \
#        debug/build/fnnas-official/uInitrd-6.18.18-gm800.coldbootfix
#
# 幂等：已经打过补丁的输入会直接复制到输出并说明。
# 全程只写主机文件，不碰设备。

set -euo pipefail

IN="${1:-}"
OUT="${2:-}"

if [ -z "$IN" ] || [ -z "$OUT" ]; then
	echo "用法: $0 <输入 uInitrd> <输出 uInitrd>" >&2
	exit 2
fi
[ -f "$IN" ] || { echo "缺输入文件: $IN" >&2; exit 1; }

for t in cpio zstd mkimage dd; do
	command -v "$t" >/dev/null || { echo "缺工具: $t" >&2; exit 1; }
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

HOOK=scripts/local-premount/btrfs

echo "=== 1. 拆 U-Boot 头（64 B）+ 解 zstd ==="
# uInitrd = 64 字节 legacy uImage 头 + zstd(newc cpio)
if [ "$(od -An -tx1 -N4 "$IN" | tr -d ' \n')" = "27051956" ]; then
	tail -c +65 "$IN" > "$WORK/initrd.zst"
else
	echo "⚠ 没看到 uImage 魔数 27051956，按裸 zstd 处理" >&2
	cp "$IN" "$WORK/initrd.zst"
fi
zstd -d --quiet -f "$WORK/initrd.zst" -o "$WORK/initrd.cpio"

echo "=== 2. 解 cpio ==="
mkdir -p "$WORK/root"
( cd "$WORK/root" && cpio -idm --quiet --no-absolute-filenames < "$WORK/initrd.cpio" )

if [ ! -f "$WORK/root/$HOOK" ]; then
	echo "❌ 输入里没有 $HOOK，不是预期的 Debian initramfs" >&2
	exit 1
fi

if ! grep -q 'btrfs device scan' "$WORK/root/$HOOK" 2>/dev/null; then
	echo "=== 已经打过补丁（没有 device scan 调用），直接输出 ==="
	cp "$IN" "$OUT"
	echo "✅ $OUT（未改动）"
	exit 0
fi

echo "=== 3. 改写 $HOOK ==="
cat > "$WORK/root/$HOOK" <<'HOOK_EOF'
#!/bin/sh
#
# GM800 (2026-11-19): global `btrfs device scan` removed.
#
# Why: this hook ran `btrfs device scan`, which walks *every* block device and
# reads its superblock. When the GM800 boots from eMMC itself, touching the
# eMMC boot0/boot1/rpmb pseudo-partitions this early hangs the mmc controller
# (uninterruptible D-state, so `timeout` cannot kill it): cold boot froze
# forever at "Scanning for Btrfs filesystems" before root was ever mounted.
# The exact same initramfs booted fine from USB, because there the eMMC is an
# ordinary, already fully initialised device.
#
# `btrfs device scan` is only needed to assemble *multi-device* (RAID) btrfs.
# Both btrfs filesystems on this board are single-device:
#   /    (p16) Total devices 1, uuid 3aa9d59d-ad0a-471b-9c85-d08f3236b7a6
#   DATA (p17) Total devices 1, uuid fe39fafe-23bd-4c0e-b605-c321d5b54088
# and scripts/local::local_mount_root() mounts the root device directly by
# UUID, which the btrfs driver resolves without any prior scan.
#
# modprobe btrfs is kept (btrfs is builtin here; `||:` guards that).

set -e

PREREQ=""

prereqs()
{
	echo "${PREREQ}"
}

case "${1}" in
	prereqs)
		prereqs
		exit 0
		;;
esac

if [ -x /bin/btrfs ] || [ -x /sbin/btrfs ]
then
	modprobe btrfs 2>/dev/null ||:
	# If asked to be quiet, show only errors
	[ "${quiet}" = "y" ] && exec >/dev/null
	echo "GM800: skipping global btrfs device scan (single-device root)"
fi

exit 0
HOOK_EOF
chmod 755 "$WORK/root/$HOOK"

echo "=== 4. 重新打包 cpio（newc，owner 0:0）==="
( cd "$WORK/root" && find . -print0 | cpio --null -o -H newc --quiet --owner=0:0 ) > "$WORK/initrd-new.cpio"

echo "=== 5. zstd 压缩 + 封 uImage 头 ==="
zstd -19 -T0 --quiet -f "$WORK/initrd-new.cpio" -o "$WORK/initrd-new.zst"
mkimage -A arm64 -O linux -T ramdisk -C none -n uInitrd \
	-d "$WORK/initrd-new.zst" "$OUT" >/dev/null

echo
echo "=== 完成 ==="
ls -la "$IN" "$OUT"
sha256sum "$IN" "$OUT"
echo
echo "部署到 eMMC p15 后必须核对 rootfstype=btrfs 与 rootdev UUID，见"
echo "debug/shared/docs/gm800-guides/gm800-guides/research/GM800_飞牛FnNAS_U盘适配_20261106.md §8.52"
