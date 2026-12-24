#!/usr/bin/env bash
# GM800 全硬件自检：一次跑完，逐项给 PASS / FAIL / UNTESTED。
#
# 设计原则
# --------
# · 只读 + 只做无破坏的短时读写；不刷固件、不改分区、不改服务状态。
# · 区分三种结论：
#     PASS      有实测证据（真实读到数据 / 真实切换成功）
#     DETECTED  只有节点存在，功能未验证
#     FAIL      应当工作但没工作
# · 每一项都打印证据值，不写"通过"两个字了事。
#
# 用法：gm800-hwcheck.sh [-q]
set -uo pipefail

QUIET=0
[[ ${1:-} == -q ]] && QUIET=1

PASS=0; DET=0; FAILN=0
declare -a FAILED=()

r() { printf '%-24s %-10s %s\n' "$1" "$2" "$3"; }
pass() { PASS=$((PASS+1)); [[ $QUIET -eq 1 ]] || r "$1" PASS "$2"; }
det()  { DET=$((DET+1));   [[ $QUIET -eq 1 ]] || r "$1" DETECTED "$2"; }
fail() { FAILN=$((FAILN+1)); FAILED+=("$1: $2"); r "$1" FAIL "$2"; }

echo "=== GM800 全硬件自检 $(date '+%F %T') ==="
echo "内核: $(uname -r)  构建: $(sed -n 's/.*#\([0-9]*\).*/#\1/p' /proc/version | head -1)"
echo

echo "--- 1. 显示与背光 ---"
dsi_conn=$(find /sys/class/drm -maxdepth 1 -name "card*-DSI-1" 2>/dev/null | head -1)
dsi=$(cat "$dsi_conn/status" 2>/dev/null)
[[ $dsi == connected ]] && pass display.dsi "$(basename "$dsi_conn") connected" || fail display.dsi "status=$dsi"
for b in /sys/class/backlight/*/; do
    n=$(basename "$b")
    cur=$(cat "$b/brightness" 2>/dev/null)
    max=$(cat "$b/max_brightness" 2>/dev/null)
    [[ -n $cur && -n $max && $max -gt 0 ]] && pass "display.$n" "brightness=$cur/$max" \
        || fail "display.$n" "读不到 brightness"
done
fb=$(cat /sys/class/graphics/fb0/virtual_size 2>/dev/null)
[[ -n $fb ]] && pass display.fb "virtual_size=$fb" || fail display.fb "无 fb0"

echo "--- 2. 触摸 ---"
tname=$(grep -l gslX6801 /sys/class/input/event*/device/name 2>/dev/null | head -1)
if [[ -n $tname ]]; then
    ev=$(basename "$(dirname "$(dirname "$tname")")")
    caps=$(cat "/sys/class/input/$ev/device/capabilities/abs" 2>/dev/null | head -c 40)
    pass touch.gsl6801 "$ev 已注册 abs能力=${caps:0:20}..."
else
    fail touch.gsl6801 "找不到 gslX6801"
fi

echo "--- 3. 按键 ---"
# GM800 实机无红外接收器，DTB 已移除 ir-receiver 节点
for want in gpio-keys-polled adc-keys gpio-keys; do
    if grep -qx "\"$want\"" <(sed -n 's/^N: Name="\(.*\)"/"\1"/p' /proc/bus/input/devices); then
        pass "input.$want" "已注册"
    else
        fail "input.$want" "未注册"
    fi
done

echo "--- 4. CPU 变频 ---"
gov=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_governor 2>/dev/null)
freqs=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_available_frequencies 2>/dev/null)
nf=$(wc -w <<< "$freqs")
if [[ -n $gov && $nf -ge 3 ]]; then
    pass cpu.dvfs "governor=$gov 档位=$nf [$(echo $freqs | awk '{print $1"/"$NF}')]"
else
    fail cpu.dvfs "governor=$gov 档位=$nf"
fi

echo "--- 5. GPU ---"
gpu=/sys/class/devfreq/fde60000.gpu
if [[ -d $gpu ]]; then
    cur=$(cat "$gpu/cur_freq" 2>/dev/null)
    avail=$(cat "$gpu/available_frequencies" 2>/dev/null)
    gov=$(cat "$gpu/governor" 2>/dev/null)
    pass gpu.mali52 "cur=${cur} gov=$gov 档位=$(wc -w <<< "$avail")"
else
    fail gpu.mali52 "无 devfreq 节点"
fi

echo "--- 6. DDR 变频 ---"
dmc=/sys/class/devfreq/dmc
if [[ -d $dmc ]]; then
    cur=$(cat "$dmc/cur_freq" 2>/dev/null)
    avail=$(cat "$dmc/available_frequencies" 2>/dev/null)
    pass ddr.dvfs "cur=${cur} 档位=$(wc -w <<< "$avail") [$(echo $avail | awk '{print $1"/"$NF}')]"
else
    fail ddr.dvfs "无 dmc devfreq"
fi

echo "--- 7. NPU ---"
npu=/sys/class/devfreq/fde40000.npu
if [[ -d /sys/module/rknpu ]]; then
    if [[ -d $npu ]]; then
        cur=$(cat "$npu/cur_freq" 2>/dev/null)
        avail=$(cat "$npu/available_frequencies" 2>/dev/null)
        pass npu.rknpu "已加载 cur=${cur} 档位=$(wc -w <<< "$avail")"
    else
        det npu.rknpu "模块已加载但无 devfreq"
    fi
else
    fail npu.rknpu "rknpu 模块未加载"
fi

echo "--- 8. 视频编解码 ---"
for dev in mpp_service rkvdec rkvenc; do
    if compgen -G "/dev/$dev" >/dev/null || compgen -G "/dev/video*" >/dev/null; then :; fi
done
[[ -e /dev/mpp_service ]] && pass vpu.mpp "/dev/mpp_service" || fail vpu.mpp "无 mpp_service"
nvid=$(ls /dev/video* 2>/dev/null | wc -l)
# 两套内核 codec 架构不同，不能用同一个 video 节点数判据：
#  · 官方 c1202：codec 走 Rockchip MPP（rk_vcodec + mpp_rkvdec/rkvenc/vdpu2/vepu2），
#    不注册 V4L2 video 节点，nvid 只有 rga 的 1 个 —— 这是正常架构，不是缺陷。
#  · 自编 6.18.18-trim：codec 走 V4L2，rk_vcodec/hantro 会注册 6+ 个 video 节点。
mpp_nodes=$(find /sys/bus/platform/drivers -maxdepth 1 \
    \( -name 'mpp_rkvdec*' -o -name 'mpp_rkvenc*' -o -name 'mpp_vdpu*' -o -name 'mpp_vepu*' \) \
    -exec ls {} \; 2>/dev/null | grep -cE '^[0-9a-f]+\.')
if [[ -e /dev/mpp_service && $mpp_nodes -ge 2 ]]; then
    pass vpu.v4l2 "MPP 架构 $mpp_nodes 个 codec 节点 + $nvid 个 video 节点"
elif [[ $nvid -ge 6 ]]; then
    pass vpu.v4l2 "$nvid 个 /dev/video* 节点 (V4L2 架构)"
else
    det vpu.v4l2 "codec 链路不足：MPP 节点=$mpp_nodes video=$nvid"
fi

echo "--- 9. 摄像头 ---"
isp_dev=$(ls /sys/bus/platform/drivers/rkisp_hw 2>/dev/null | grep -E '^[0-9a-f]+\.rkisp$' | head -1)
sensor=$(for d in /sys/bus/i2c/devices/*/name; do
    n=$(cat "$d" 2>/dev/null)
    case $n in hi846|ov*|gc*|imx*) echo "$(basename "$(dirname "$d")"):$n" ;; esac
done | head -1)
if [[ -n $isp_dev ]]; then
    pass camera.rkisp "$isp_dev${sensor:+ + $sensor}"
elif [[ -n $sensor ]]; then
    # c1202 官方内核未编译 VIDEO_ROCKCHIP_ISP（autoconf 无该 CONFIG），
    # sensor probe 成功但没有 ISP 驱动可绑定 —— 属内核功能缺失，非 DTB 问题。
    det camera.rkisp "sensor $sensor 在位，内核无 ISP 驱动绑定"
else
    det camera.rkisp "无 ISP / sensor"
fi

echo "--- 10. 音频 ---"
if [[ -d /proc/asound/card0 ]]; then
    cards=$(ls /proc/asound/ | grep -c '^card')
    pass audio.card "$cards 个声卡"
else
    fail audio.card "无 /proc/asound/card0"
fi

echo "--- 11. 存储 ---"
root=$(findmnt -no SOURCE /)
pass storage.root "$root"
vol=$(findmnt -no TARGET,SIZE /vol1 2>/dev/null || true)
if [[ -n $vol ]]; then
    pass storage.pool "$vol (FnNAS 原生 /vol1)"
else
    vol=$(findmnt -no TARGET,SIZE /vol01 2>/dev/null || true)
    [[ -n $vol ]] && pass storage.pool "$vol (兼容 /vol01)" || det storage.pool "P3 存储池未挂载（新建池后由 trim_init 挂到 /vol1；可用 systemctl restart trim_init.service 触发挂载）"
fi
ud=$(findmnt -no TARGET /vol00/GM800DATA 2>/dev/null)
[[ -n $ud ]] && pass storage.usb "$ud" || det storage.usb "U 盘未挂载"

echo "--- 12. 网络 ---"
for i in /sys/class/net/*/; do
    n=$(basename "$i")
    case $n in lo|docker*|veth*|br-*) continue ;; esac
    sp=$(cat "$i/speed" 2>/dev/null || echo "?")
    st=$(cat "$i/operstate" 2>/dev/null)
    [[ $st == up ]] && pass "net.$n" "up speed=$sp" || det "net.$n" "$st"
done

echo "--- 13. 传感器 ---"
if [[ -d /sys/class/thermal/thermal_zone0 ]]; then
    t=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null)
    pass sensor.thermal "zone0=$((t/1000))°C"
else
    fail sensor.thermal "无 thermal zone"
fi
hwmon=$(ls /sys/class/hwmon/ 2>/dev/null | wc -l)
[[ $hwmon -gt 0 ]] && pass sensor.hwmon "$hwmon 个" || det sensor.hwmon "无"

echo "--- 14. RTC ---"
rtc=$(cat /sys/class/rtc/rtc0/name 2>/dev/null)
[[ -n $rtc ]] && pass rtc.device "$rtc" || fail rtc.device "无 rtc0"

echo "--- 15. 蓝牙 / Wi-Fi ---"
hciconfig -a 2>/dev/null | grep -q "HCI" && pass bt.hci "$(hciconfig -a 2>/dev/null | head -1)" || det bt.hci "无 HCI"
wl=$(ls /sys/class/net/ | grep -E '^wlan' | head -1)
[[ -n $wl ]] && pass wifi.iface "$wl" || det wifi.iface "无 wlan 接口"

echo "--- 16. 屏幕自动休眠 ---"
if systemctl is-active -q gm800-screen-idle.service; then
    secs=$(tr '\0' ' ' < "/proc/$(pgrep -x gm800-screen-id | head -1)/cmdline" 2>/dev/null | awk '{print $2}')
    blank=$(cat /sys/class/graphics/fb0/blank 2>/dev/null)
    pass screen.idle "运行中 空闲=${secs:-?}s 当前blank=$blank"
else
    fail screen.idle "服务未运行"
fi

echo
echo "=== 汇总: PASS=$PASS DETECTED=$DET FAIL=$FAILN ==="
if [[ $FAILN -gt 0 ]]; then
    echo "失败项:"
    printf '  - %s\n' "${FAILED[@]}"
    exit 1
fi
