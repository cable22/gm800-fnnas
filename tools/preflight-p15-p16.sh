#!/usr/bin/env bash
set -euo pipefail

HOST="root@192.168.123.120"
P1=""
P2=""
P15_BACKUP=""
P16_BACKUP=""
HEAD16_BACKUP=""

while (($#)); do
  case "$1" in
    --host) HOST="${2:?}"; shift 2 ;;
    --p1) P1="${2:?}"; shift 2 ;;
    --p2) P2="${2:?}"; shift 2 ;;
    --p15-backup) P15_BACKUP="${2:?}"; shift 2 ;;
    --p16-backup) P16_BACKUP="${2:?}"; shift 2 ;;
    --head16-backup) HEAD16_BACKUP="${2:?}"; shift 2 ;;
    -h|--help) sed -n '1,60p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 64 ;;
  esac
done

for cmd in ssh sha256sum; do
  command -v "$cmd" >/dev/null || exit 69
done

printf '== Read-only GM800 P15/P16 preflight ==\n'
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5)
REMOTE_ID="$(ssh "${SSH_OPTS[@]}" "$HOST" 'cat /sys/firmware/devicetree/base/serial-number 2>/dev/null | tr -d "\000"; uname -r; cat /proc/cmdline')"
printf '设备读回:\n%s\n' "$REMOTE_ID"

printf '\n分区大小:\n'
ssh "${SSH_OPTS[@]}" "$HOST" 'cat /sys/class/block/mmcblk0p15/size; cat /sys/class/block/mmcblk0p16/size; cat /sys/class/block/mmcblk0p15/start; cat /sys/class/block/mmcblk0p16/start'

for item in P1 P2 P15_BACKUP P16_BACKUP HEAD16_BACKUP; do
  eval "path=\${$item}"
  if [[ -n "$path" ]]; then
    [[ -f "$path" ]] || { echo "missing $item: $path" >&2; exit 1; }
    printf '%s %s %s\n' "$item" "$(stat -c %s "$path")" "$(sha256sum "$path" | awk '{print $1}')"
  fi
done

if [[ -n "$P1" ]]; then
  [[ $(stat -c %s "$P1") -eq 535822336 ]] || { echo 'P1 image size mismatch' >&2; exit 1; }
fi
if [[ -n "$P2" ]]; then
  [[ $(stat -c %s "$P2") -eq 6441402368 ]] || { echo 'P2 image size mismatch' >&2; exit 1; }
fi

printf '\n现机 P15/P16 回读哈希（只读，不写入）:\n'
ssh "${SSH_OPTS[@]}" "$HOST" 'dd if=/dev/mmcblk0p15 bs=1M count=512 status=none | sha256sum'
ssh "${SSH_OPTS[@]}" "$HOST" 'dd if=/dev/mmcblk0p16 bs=1M count=32768 status=none | sha256sum'

printf '\n预检通过：未执行任何 dd of=设备或重启。\n'
