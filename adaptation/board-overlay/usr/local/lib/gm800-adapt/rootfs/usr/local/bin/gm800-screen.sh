#!/bin/sh
# GM800 熄屏/亮屏；源自 U 盘备份中 2026-11-07 已验证的 gm800-screen.sh。
# 飞牛没有 XFCE/xset，只把原 xset DPMS 动作换成现有背光 unit，接口不变。
#
# 用法: gm800-screen.sh off|on|toggle|status

is_off() {
    # 飞牛关屏同时写 blank/bl_power/brightness；任一证据表明无可见输出即算灭。
    [ "$(cat /sys/class/graphics/fb0/blank 2>/dev/null)" = "0" ] || return 0
    for level in /sys/class/backlight/*/actual_brightness; do
        [ -r "$level" ] || continue
        [ "$(cat "$level" 2>/dev/null)" -gt 0 ] 2>/dev/null && return 1
    done
    return 0
}

# DTS 里 gpio-keys-polled 带 autorepeat，按住电源键会连发 KEY_POWER。
# 沿用 U 盘实现：1 秒内只认一次。
LAST=/var/run/gm800-screen.last
debounced() {
    now=$(date +%s)
    prev=$(cat "$LAST" 2>/dev/null || echo 0)
    [ $((now - prev)) -lt 1 ] && return 1
    echo "$now" > "$LAST"
    return 0
}

case "$1" in
  off)    systemctl start gm800-screen-off.service ;;
  on)     systemctl restart gm800-screen-on.service ;;
  toggle) debounced || exit 0
          if is_off; then
              systemctl restart gm800-screen-on.service
          else
              systemctl start gm800-screen-off.service
          fi ;;
  status) if is_off; then echo 灭; else echo 亮; fi ;;
  *)      echo "用法: $0 off|on|toggle|status"; exit 1 ;;
esac
