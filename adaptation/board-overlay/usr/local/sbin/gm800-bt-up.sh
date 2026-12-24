#!/bin/sh
# GM800 蓝牙启用：AIC8800 的 btsdio 驱动默认把 hci0 注册为 DOWN，需要 up 并解除软阻塞
i=0
while [ $i -lt 30 ]; do
    [ -d /sys/class/bluetooth/hci0 ] && break
    sleep 1
    i=$((i + 1))
done
[ -d /sys/class/bluetooth/hci0 ] || exit 0
for r in /sys/class/rfkill/rfkill*; do
    if [ -f "$r/type" ] && [ "$(cat "$r/type")" = "bluetooth" ]; then
        echo 0 > "$r/soft" 2>/dev/null || true
    fi
done
i=0
while [ $i -lt 5 ]; do
    hciconfig hci0 up 2>/dev/null && exit 0
    sleep 1
    i=$((i + 1))
done
exit 0
