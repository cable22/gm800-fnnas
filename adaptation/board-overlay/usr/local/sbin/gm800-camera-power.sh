#!/bin/sh
# GM800 摄像头启动顺序保障：
# 1) 等主线 hi846 probe 成功（已打 20ms 上电延时补丁）
# 2) 先确保 csi2-dphy-hw probe 完成，再加载 csi2-dphy，避免 dphy 抢跑 probe -EINVAL 不重试
# 3) 最后确保 video_rkisp 已加载（async notifier 自动连链路）
# 4) hi846 常上电避免 runtime suspend 重新冷唤醒
for i in $(seq 1 40); do
    [ -L /sys/bus/i2c/devices/2-0020/driver ] && break
    sleep 0.5
done

modprobe phy_rockchip_csi2_dphy_hw 2>/dev/null || true
for i in $(seq 1 30); do
    [ -L /sys/bus/platform/devices/fe870000.csi2-dphy-hw/driver ] && break
    sleep 0.2
done

modprobe phy_rockchip_csi2_dphy 2>/dev/null || true
if [ ! -L /sys/bus/platform/devices/csi2-dphy0/driver ]; then
    echo csi2-dphy0 > /sys/bus/platform/drivers/rockchip-csi2-dphy/bind 2>/dev/null || true
fi

modprobe video_rkisp 2>/dev/null || true

[ -e /sys/bus/i2c/devices/2-0020/power/control ] || exit 0
echo on > /sys/bus/i2c/devices/2-0020/power/control
exit 0
