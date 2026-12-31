#!/usr/bin/env bash
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE=""
BASE_SHA=""
MODULE_DIR=""
DTB=""
KERNEL_COMMIT=""
KERNEL_RELEASE="6.18.18-trim"
OFFICIAL_DEB_DIR=""
LAYOUT="p1-p2"
OUTDIR="$REPO/dist/firmware"
WORKDIR="$REPO/work/build"
PRIVATE_LOADER=""
KEEP_WORK=0
DRY_RUN=0
SKIP_FN_OS_OTA=0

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
    --official-deb-dir) OFFICIAL_DEB_DIR="${2:?}"; shift 2 ;;
    --layout) LAYOUT="${2:?}"; shift 2 ;;
    --outdir) OUTDIR="${2:?}"; shift 2 ;;
    --workdir) WORKDIR="${2:?}"; shift 2 ;;
    --private-loader) PRIVATE_LOADER="${2:?}"; shift 2 ;;
    --keep-work) KEEP_WORK=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --skip-fn-os-ota) SKIP_FN_OS_OTA=1; shift ;;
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
  if [[ -n "${LOOP:-}" ]]; then
    awk -v root="${RUN:-/nonexistent}/p2/" 'index($2, root) == 1 {print $2}' /proc/mounts | sort -r | \
      while read -r mnt; do umount "$mnt" 2>/dev/null || umount -l "$mnt" 2>/dev/null || true; done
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

if [[ -n "$OFFICIAL_DEB_DIR" ]]; then
  # 官方内核 deb + extlinux.conf 模式（与 GM800 真机已验证方案一致）：
  # 1) 把官方 linux-image deb 的 vmlinuz 放入 P1；
  # 2) uInitrd-$KERNEL_RELEASE 复用母本 P1 的 uInitrd 并打跳过 btrfs 全局扫描补丁；
  # 3) 写 P1 /extlinux/extlinux.conf（U-Boot sysboot 原生读取，fdt 固定 GM800 DTB）；
  # 4) boot.scr 改名备份，避免误入 boot.scr/armbianEnv.txt 路线。
  [[ -d "$OFFICIAL_DEB_DIR" ]] || die "official deb dir not found: $OFFICIAL_DEB_DIR"
  DEB_IMG="$RUN/deb-img"
  DEB_MOD="$RUN/deb-mod"
  mkdir -p "$DEB_IMG" "$DEB_MOD"
  found_img_deb=0
  for d in "$OFFICIAL_DEB_DIR"/*.deb; do
    [[ -f "$d" ]] || continue
    case "$(basename "$d")" in
      linux-image-*) dpkg-deb -x "$d" "$DEB_IMG"; found_img_deb=1 ;;
      *) dpkg-deb -x "$d" "$DEB_MOD" ;;
    esac
  done
  [[ $found_img_deb -eq 1 ]] || die "no linux-image-*.deb found in $OFFICIAL_DEB_DIR"
  [[ -f "$DEB_IMG/boot/vmlinuz-$KERNEL_RELEASE" ]] || die "vmlinuz-$KERNEL_RELEASE missing in linux-image deb"
  cp -f "$DEB_IMG/boot/vmlinuz-$KERNEL_RELEASE" "$RUN/p1/vmlinuz-$KERNEL_RELEASE"

  if [[ ! -f "$RUN/p1/uInitrd-$KERNEL_RELEASE" ]]; then
    SRC_UI=""
    if [[ -f "$RUN/p1/uInitrd" ]]; then SRC_UI="$RUN/p1/uInitrd";
    else SRC_UI=$(ls "$RUN/p1"/uInitrd-* 2>/dev/null | head -1 || true); fi
    [[ -n "$SRC_UI" && -f "$SRC_UI" ]] || die "no base uInitrd found on P1 to seed uInitrd-$KERNEL_RELEASE"
    cp -f "$SRC_UI" "$RUN/p1/uInitrd-$KERNEL_RELEASE"
  fi

  ln -sfn "vmlinuz-$KERNEL_RELEASE" "$RUN/p1/Image"
  ln -sfn "uInitrd-$KERNEL_RELEASE" "$RUN/p1/uInitrd"
  mkdir -p "$RUN/p1/extlinux"
  cat > "$RUN/p1/extlinux/extlinux.conf" <<EOF
default GM800

label GM800
    kernel /vmlinuz-$KERNEL_RELEASE
    initrd /uInitrd-$KERNEL_RELEASE
    fdt /dtb/rockchip/rk3566-gm800.dtb
    append root=UUID=$ROOT_UUID rootwait rootfstype=btrfs console=tty1 console=ttyS2,1500000 loglevel=4 consoleblank=0 cma=256M net.ifnames=0 panic=20
EOF
  [[ -f "$RUN/p1/boot.scr" ]] && mv -f "$RUN/p1/boot.scr" "$RUN/p1/boot.scr.gm800-bak"
else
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
fi

log "Overlay GM800 modules and services"
P2_MODLIB="$RUN/p2/usr/lib/modules"
[[ -L "$RUN/p2/lib" ]] || { [[ ! -d "$RUN/p2/usr/lib/modules" ]] && P2_MODLIB="$RUN/p2/lib/modules"; }

if [[ -n "$OFFICIAL_DEB_DIR" ]]; then
  # 安装官方 deb 自带的内核模块树（gslx6801-ts.ko、videobuf2-dma-sg.ko 等都在其中）
  for src in "$DEB_IMG/usr/lib/modules/$KERNEL_RELEASE" "$DEB_IMG/lib/modules/$KERNEL_RELEASE" \
             "$DEB_MOD/usr/lib/modules/$KERNEL_RELEASE" "$DEB_MOD/lib/modules/$KERNEL_RELEASE"; do
    if [[ -d "$src" ]]; then
      mkdir -p "$P2_MODLIB/$KERNEL_RELEASE"
      cp -a "$src/." "$P2_MODLIB/$KERNEL_RELEASE/"
    fi
  done
fi

if [[ -n "$MODULE_DIR" ]]; then
  # 优先支持 Release tar.gz 解包出的完整目录结构（usr/lib/modules/...），
  # 保留模块原相对路径覆盖/补充到目标内核目录；兼容旧的平铺 .ko 目录。
  if [[ -d "$MODULE_DIR/usr/lib/modules" ]]; then
    mkdir -p "$P2_MODLIB"
    cp -a "$MODULE_DIR/usr/lib/modules/." "$P2_MODLIB/"
  elif [[ -d "$MODULE_DIR/lib/modules" ]]; then
    mkdir -p "$P2_MODLIB"
    cp -a "$MODULE_DIR/lib/modules/." "$P2_MODLIB/"
  else
    MODDIR="$P2_MODLIB/$KERNEL_RELEASE/updates/gm800"
    mkdir -p "$MODDIR"
    find "$MODULE_DIR" -type f -name '*.ko' -exec cp -f {} "$MODDIR/" \;
  fi
  [[ $(find "$P2_MODLIB/$KERNEL_RELEASE" -type f -name '*.ko' | wc -l) -gt 0 ]] || die "target kernel dir has no .ko files"
  MODULE_STATE="fixed-bundle-overlay"
else
  MODULE_STATE="official-modules-retained-no-gm800-ko-bundle"
fi

if [[ -n "$OFFICIAL_DEB_DIR" ]]; then
  # 触摸 gslx6801-ts 官方 .ko 无 of 别名，必须开机自启
  mkdir -p "$RUN/p2/etc/modules-load.d"
  echo "gslx6801-ts" > "$RUN/p2/etc/modules-load.d/gslx6801-ts.conf"
  [[ -f "$RUN/p2/etc/ophub-release" ]] && \
    sed -i "s|^KERNEL_VERSION=.*|KERNEL_VERSION='$KERNEL_RELEASE'|" "$RUN/p2/etc/ophub-release"

  # Register the official kernel debs in the rootfs dpkg database offline.
  # Extracting only vmlinuz/.ko leaves dpkg without linux-image-$KERNEL_RELEASE;
  # official liveupdate then aborts mid-upgrade on dependency checks.
  log "Register official kernel packages in rootfs dpkg database"
  REG_DEBS=()
  for d in "$OFFICIAL_DEB_DIR"/*.deb; do
    [[ -f "$d" ]] || continue
    case "$(dpkg-deb -f "$d" Package 2>/dev/null || true)" in
      "linux-image-$KERNEL_RELEASE"|"linux-modules-trim-$KERNEL_RELEASE")
        REG_DEBS+=("$d") ;;
      linux-modules-trim-extra)
        if [[ "$(dpkg-deb -f "$d" Version)" == "$KERNEL_RELEASE"* || "$d" == *"$KERNEL_RELEASE"* ]]; then
          REG_DEBS+=("$d")
        fi ;;
    esac
  done
  [[ ${#REG_DEBS[@]} -gt 0 ]] || die "no matching official kernel debs to register"

  python3 - "$RUN/p2" "${REG_DEBS[@]}" <<'PY'
import io
import subprocess
import sys
import tarfile
from pathlib import Path

root = Path(sys.argv[1])
dpkg_dir = root / "var/lib/dpkg"
info_dir = dpkg_dir / "info"
status_path = dpkg_dir / "status"
if not status_path.is_file():
    raise SystemExit(f"rootfs dpkg status not found: {status_path}")
info_dir.mkdir(parents=True, exist_ok=True)

def parse_paragraphs(text):
    blocks, cur = [], []
    for line in text.splitlines():
        if line.strip() == "":
            if cur:
                blocks.append("\n".join(cur) + "\n\n")
                cur = []
        else:
            cur.append(line)
    if cur:
        blocks.append("\n".join(cur) + "\n\n")
    return blocks

def block_pkg(block):
    for line in block.splitlines():
        if line.startswith("Package:"):
            return line.split(":", 1)[1].strip()
    return None

blocks = parse_paragraphs(status_path.read_text(encoding="utf-8"))

for deb in sys.argv[2:]:
    ctrl = subprocess.check_output(["dpkg-deb", "-f", deb], text=True)
    fields = []
    pkg = None
    for line in ctrl.splitlines():
        if line.startswith("Package:"):
            pkg = line.split(":", 1)[1].strip()
        if line.startswith("Status:"):
            continue
        fields.append(line)
        if line.startswith("Package:"):
            fields.append("Status: install ok installed")
    if not pkg:
        raise SystemExit(f"missing Package field in {deb}")
    blocks = [b for b in blocks if block_pkg(b) != pkg]
    blocks.append("\n".join(fields) + "\n\n")

    # native arm64 dpkg uses <pkg>.list and <pkg>.md5sums (no :arm64 suffix)
    for old in info_dir.glob(f"{pkg}*.list"):
        old.unlink()
    for old in info_dir.glob(f"{pkg}*.md5sums"):
        old.unlink()

    paths = []
    raw_fsys = subprocess.check_output(["dpkg-deb", "--fsys-tarfile", deb])
    with tarfile.open(fileobj=io.BytesIO(raw_fsys)) as tf:
        for m in tf:
            if m.isdir():
                continue
            name = m.name
            while name.startswith("./"):
                name = name[2:]
            if name and not name.startswith("/"):
                paths.append("/" + name)
    (info_dir / f"{pkg}.list").write_text("\n".join(sorted(set(paths))) + "\n", encoding="utf-8")

    raw_ctrl = subprocess.check_output(["dpkg-deb", "--ctrl-tarfile", deb])
    md5s = b""
    with tarfile.open(fileobj=io.BytesIO(raw_ctrl)) as tf:
        for m in tf:
            if m.name.lstrip("./") == "md5sums":
                md5s = tf.extractfile(m).read()
                break
    if md5s:
        (info_dir / f"{pkg}.md5sums").write_bytes(md5s)
    print(f"registered dpkg package: {pkg} ({len(set(paths))} paths)")

status_path.write_text("".join(blocks), encoding="utf-8")
PY
fi

if [[ "$SKIP_FN_OS_OTA" == "0" ]]; then
  log "Upgrade FnNAS system firmware in rootfs to latest official OTA (incl. ACL upgrade)"
  bash "$REPO/tools/offline-ota-upgrade.sh" \
    --root "$RUN/p2" \
    --kernel-release "$KERNEL_RELEASE" \
    --work "$RUN/ota-work"

  log "Install official liveupdate offered delta packages (headers/firmware/extra configs)"
  bash "$REPO/tools/apply-liveupdate-pkgs.sh" \
    --root "$RUN/p2" \
    --kernel-release "$KERNEL_RELEASE" \
    --work "$RUN/lu-pkgs-work"
else
  log "Skipping FnNAS OTA firmware upgrade and liveupdate delta (--skip-fn-os-ota)"
fi

if [[ -d "$REPO/adaptation/board-overlay" ]]; then
  cp -a "$REPO/adaptation/board-overlay/." "$RUN/p2/"

  log "Deploy full GM800 rootfs adaptation assets (services, hwcheck, offline deps)"
  ADAPT_ROOTFS="$REPO/adaptation/board-overlay/usr/local/lib/gm800-adapt/rootfs"
  if [[ -d "$ADAPT_ROOTFS" ]]; then
    cp -a "$ADAPT_ROOTFS/." "$RUN/p2/"
    # 不启用已废弃的红外配置；旧 6.18.18-trim 模块目录对 c1276 无效，删除省空间防误用
    rm -f "$RUN/p2/etc/modules-load.d/gm800-ir.conf"
    rm -f "$RUN/p2/etc/fstab.gm800-storage1"
    rm -rf "$RUN/p2/usr/local/lib/gm800-adapt/modules"
  fi

  # 供 gm800-apply-adaptation.sh 在官方内核 postinst 后回装板级 DTB（带 rockchip,rga2 compatible）
  mkdir -p "$RUN/p2/usr/local/lib/gm800-adapt/dtb"
  cp -f "$DTB" "$RUN/p2/usr/local/lib/gm800-adapt/dtb/rk3566-gm800.dtb"

  # 硬件加速即开即用：预置官方 Debian libxcb-dri2-0（mali-driver 依赖）并启用首次自配置 timer
  mkdir -p "$RUN/p2/usr/local/lib/gm800-adapt/debs"
  XCB_DEB="$RUN/p2/usr/local/lib/gm800-adapt/debs/libxcb-dri2-0_1.15-1_arm64.deb"
  if curl -fsSL --connect-timeout 10 --max-time 60 \
      "https://deb.debian.org/debian/pool/main/libx/libxcb/libxcb-dri2-0_1.15-1_arm64.deb" -o "$XCB_DEB" && \
     echo "ec012de2f5945a5662b32ab1eb59be944e4b5b5ddae89ae28765819df62817f6  $XCB_DEB" | sha256sum -c - >/dev/null; then
    log "Staged offline libxcb-dri2-0 deb for mali-driver"
  else
    rm -f "$XCB_DEB"
    log "WARN: offline libxcb-dri2-0 deb download failed; OOB script will fall back to apt"
  fi
  chmod 0755 "$RUN/p2/usr/local/lib/gm800-adapt/gm800-hwaccel-oob.sh" 2>/dev/null || true
  mkdir -p "$RUN/p2/etc/systemd/system/timers.target.wants"
  ln -sfn ../gm800-hwaccel-oob.timer "$RUN/p2/etc/systemd/system/timers.target.wants/gm800-hwaccel-oob.timer"

  chmod 0755 "$RUN/p2/usr/local/sbin/gm800-camera-power.sh" \
             "$RUN/p2/usr/local/sbin/gm800-bt-up.sh" \
             "$RUN/p2/usr/local/sbin/gm800-firstboot.sh" \
             "$RUN/p2/usr/local/sbin/gm800-install-offline-packages" \
             "$RUN/p2/usr/local/sbin/gm800-audio-init" \
             "$RUN/p2/usr/local/sbin/gm800-cam-init" \
             "$RUN/p2/usr/local/sbin/gm800-cam-setfmt" \
             "$RUN/p2/usr/local/bin/gm800-hwcheck.sh" \
             "$RUN/p2/usr/local/bin/gm800-powerkey.py" \
             "$RUN/p2/usr/local/bin/gm800-screen-idle" \
             "$RUN/p2/usr/local/bin/gm800-screen.sh" \
             "$RUN/p2/usr/local/bin/gm800-storage1.sh" 2>/dev/null || true

  # Hostname GM800 + consistent /etc/hosts (mismatch breaks nmbd / make-ssl-cert)
  echo "GM800" > "$RUN/p2/etc/hostname"
  if [[ -f "$RUN/p2/etc/hosts" ]]; then
    sed -i -e 's|^127\.0\.1\.1.*|127.0.1.1 GM800 fnnas|' -e 's/cx3566-z/GM800/g' "$RUN/p2/etc/hosts"
    grep -q '^127\.0\.1\.1' "$RUN/p2/etc/hosts" || echo '127.0.1.1 GM800 fnnas' >> "$RUN/p2/etc/hosts"
  else
    printf '127.0.0.1\tlocalhost\n127.0.1.1\tGM800 fnnas\n' > "$RUN/p2/etc/hosts"
  fi

  # DTB 已将 RGA compatible 设为 rockchip,rga2，官方 rga3 模块可正常绑定并提供 RGA 加速，
  # 保留 trim-rk_vcodec.conf 中的 rga3 开机自启（gm800-apply-adaptation.sh 亦会兜底保护）。

  # Fix CX3566-Z base AIC loader: official trim aic8800_fdrv works natively on GM800 SDIO
  # (provides both wlan0 and btsdio hci0); base load-aic.sh pointed to incompatible
  # /usr/local/lib/aic8800/*.ko built for a different kernel struct module layout.
  rm -f "$RUN/p2/usr/local/lib/aic8800/aic8800_bsp.ko" "$RUN/p2/usr/local/lib/aic8800/aic8800_fdrv.ko"
  mkdir -p "$RUN/p2/usr/local/lib/aic8800"
  cat > "$RUN/p2/usr/local/lib/aic8800/load-aic.sh" <<'AIC_EOF'
#!/bin/sh
# GM800 AIC8800 SDIO loader using official c1276 linux-modules-trim modules.
set -u
ln -sf /lib/firmware/regulatory.db-upstream /etc/alternatives/regulatory.db 2>/dev/null || true
ln -sf /lib/firmware/regulatory.db.p7s-upstream /etc/alternatives/regulatory.db.p7s 2>/dev/null || true
modprobe cfg80211 2>/dev/null || true
[ -e /sys/class/net/wlan0 ] || modprobe aic8800_fdrv 2>/dev/null || true
if [ ! -e /sys/class/net/wlan0 ] && [ ! -d /sys/bus/sdio/devices/mmc1:390b:1 ]; then
    echo fe2c0000.mmc > /sys/bus/platform/drivers/dwmmc_rockchip/unbind 2>/dev/null || true
    sleep 1
    echo fe2c0000.mmc > /sys/bus/platform/drivers/dwmmc_rockchip/bind 2>/dev/null || true
    sleep 3
    modprobe aic8800_fdrv 2>/dev/null || true
fi
modprobe btsdio 2>/dev/null || true
exit 0
AIC_EOF
  chmod 0755 "$RUN/p2/usr/local/lib/aic8800/load-aic.sh"

  mkdir -p "$RUN/p2/etc/systemd/system"
  cat > "$RUN/p2/etc/systemd/system/aic-late-load.service" <<'AICSVC_EOF'
[Unit]
Description=GM800 AIC8800 SDIO WiFi and BT driver loader
After=systemd-modules-load.service

[Service]
Type=oneshot
ExecStart=/usr/local/lib/aic8800/load-aic.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
AICSVC_EOF

  # Fixed 3-partition geometry: P2 stays 6 GiB and P3 is a separate 64 GiB partition.
  # Mask resize-rootfs.service so fnnas-tf never tries to expand P2 into P3 on first boot.
  rm -f "$RUN/p2/etc/systemd/system/multi-user.target.wants/resize-rootfs.service"
  ln -sfn /dev/null "$RUN/p2/etc/systemd/system/resize-rootfs.service"

  # Mask non-GM800 services at IMAGE BUILD time (not later at boot) so systemd never
  # attempts to start them and leaves them in 'masked failed' state:
  # - led-set / set_gpio-init / trim_raid_check: require CX3566-Z /boot/board.json (absent)
  # - wsdd2: /usr/trim/bin/wsdd2 missing -> 203/EXEC
  # - smartmontools: no SATA/NVMe SMART disks on eMMC-only tablet -> exit 17
  # - exim4 / nut-*: mail / UPS daemons unused on this board
  for unit in exim4 nut-monitor nut-server smartmontools led-set set_gpio-init trim_raid_check wsdd2; do
    rm -f "$RUN/p2/etc/systemd/system/multi-user.target.wants/$unit.service"
    ln -sfn /dev/null "$RUN/p2/etc/systemd/system/$unit.service"
  done

  # Keep /etc/ophub-release FDTFILE consistent with our DTB so ophub start_service.sh
  # does not run its CX3566-Z-only branch at boot (late mask / init.d ssh restart).
  if [[ -f "$RUN/p2/etc/ophub-release" ]]; then
    sed -i "s/^FDTFILE=.*/FDTFILE='rk3566-gm800.dtb'/" "$RUN/p2/etc/ophub-release"
  fi

  # Ensure snakeoil cert exists BEFORE postgresql starts on first boot.
  # SSH follows official fnOS policy: disabled by default, user enables it in Web UI.
  for d in postgresql.service.d postgresql@.service.d; do
    mkdir -p "$RUN/p2/etc/systemd/system/$d"
    printf '[Unit]\nAfter=gm800-firstboot.service\nWants=gm800-firstboot.service\n' > "$RUN/p2/etc/systemd/system/$d/10-gm800-firstboot.conf"
  done

  # Enable units via .wants symlinks (do not create symlinks inside git repo)
  WANTSDIR="$RUN/p2/etc/systemd/system/multi-user.target.wants"
  mkdir -p "$WANTSDIR"
  for unit in gm800-firstboot.service gm800-camera-power.service gm800-bt-up.service \
              gm800-screen-on.service gm800-screen-idle.service gm800-powerkey.service \
              gm800-dmc.service gm800-offline-packages.service aic-late-load.service \
              gm800-audio-init.service gm800-cam-quality.service; do
    if [[ -f "$RUN/p2/etc/systemd/system/$unit" ]]; then
      ln -sfn "../$unit" "$WANTSDIR/$unit"
    fi
  done
  # Do NOT force-enable ssh.service here (official fnOS leaves SSH off until enabled
  # in the Web UI). Remove any inherited ssh enablement so official default is kept.
  rm -f "$WANTSDIR/ssh.service" "$RUN/p2/etc/systemd/system/sshd.service"

  # Base start_service.sh unconditionally runs '/etc/init.d/ssh restart' at boot,
  # bypassing the official Web UI SSH switch (leaves sshd listening despite disabled).
  # Strip only that block so official SshMgr / Web UI remains the sole controller.
  if [[ -f "$RUN/p2/etc/custom_service/start_service.sh" ]]; then
    python3 - "$RUN/p2/etc/custom_service/start_service.sh" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
block = (
    "# Restart SSH service\n"
    "mkdir -p -m0755 /var/run/sshd >/dev/null 2>&1 || true\n"
    "if [[ -f \"/etc/init.d/ssh\" ]]; then\n"
    "    (sleep 5 && /etc/init.d/ssh restart >/dev/null 2>&1) &\n"
    "    log_message \"SSH service restart scheduled.\"\n"
    "fi\n"
)
if block in s:
    p.write_text(s.replace(block, ""), encoding="utf-8")
    print("removed unconditional ssh restart from start_service.sh")
PY
  fi

  # docker.service (fnOS override) uses -H unix:///var/run/docker.sock rather than
  # -H fd://. Keeping docker.socket active creates a second listener on the same
  # path and hangs first-boot dockerd until TimeoutStartSec. docker.service manages
  # its own socket once docker.socket is disabled and not wanted by sockets.target.
  rm -f "$RUN/p2/etc/systemd/system/sockets.target.wants/docker.socket"
  if [[ -f "$RUN/p2/etc/systemd/system/phy-led.service" ]]; then
    ln -sfn "/etc/systemd/system/phy-led.service" "$WANTSDIR/phy-led.service"
  fi

  # Vendor unit quirks verified on real cold boot:
  # - nmbd uses Type=notify but ExecStart has -D (daemonizes); sd_notify from child PID is
  #   ignored by systemd and unit times out after 90s. Use Type=forking with PIDFile.
  # - docker ExecStop runs docker stop with empty args when no containers exist -> failed.
  mkdir -p "$RUN/p2/etc/systemd/system/nmbd.service.d" "$RUN/p2/etc/systemd/system/docker.service.d"
  printf '[Service]\nType=forking\nPIDFile=/run/samba/nmbd.pid\n' > "$RUN/p2/etc/systemd/system/nmbd.service.d/gm800-type.conf"
  printf '[Service]\nExecStop=\nExecStop=/bin/sh -c "/usr/bin/docker ps -aq | xargs -r /usr/bin/docker stop --time 3 || true"\n' > "$RUN/p2/etc/systemd/system/docker.service.d/gm800-execstop.conf"
  # Cold-boot dockerd's first attempt can stall in NSS/winbind init; with the
  # vendor 300s TimeoutStartSec it sits 'activating' for 5 minutes before the
  # vendor Restart=on-failure kicks in (second start completes in ~35s, verified
  # repeatedly on real hardware). Bound first-start timeout to 60s so native
  # systemd auto-restart recovers unattended within ~110s instead of 5+ min.
  rm -f "$RUN/p2/etc/systemd/system/docker.service.d/10-wait-nss-ready.conf"
  printf '[Service]\nTimeoutStartSec=60\n' > "$RUN/p2/etc/systemd/system/docker.service.d/60-boot-timeout.conf"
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
for ui_target in "$RUN/p1/uInitrd" "$RUN/p1/uInitrd-$KERNEL_RELEASE"; do
  # 跳过软链接（ln -sfn 已指向同一实体，避免重复打补丁）
  if [[ -f "$ui_target" && ! -L "$ui_target" ]]; then
    PATCH_OUT="$RUN/uInitrd-$(basename "$ui_target").patched"
    bash "$REPO/adaptation/boot/patch-uinitrd.sh" "$ui_target" "$PATCH_OUT" >/dev/null
    cp -f "$PATCH_OUT" "$ui_target"
  fi
done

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
