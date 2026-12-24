#!/bin/sh
# GM800 蓝牙启用：确保官方 aic8800_fdrv / btsdio 已加载，再把 hci0 拉起。
modprobe btsdio 2>/dev/null || true
i=0
while [ $i -lt 15 ]; do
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
HCICONFIG=/usr/local/bin/hciconfig
[ -x "$HCICONFIG" ] || HCICONFIG=hciconfig
i=0
while [ $i -lt 5 ]; do
    "$HCICONFIG" hci0 up 2>/dev/null && exit 0
    sleep 1
    i=$((i + 1))
done
exit 0
