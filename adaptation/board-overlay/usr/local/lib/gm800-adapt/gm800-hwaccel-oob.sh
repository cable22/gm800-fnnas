#!/usr/bin/env bash
# GM800 硬件加速即开即用（首次自动配置一次，完成后写 done 标记不再干预用户手动开关）。
# - 视频硬件转码：写飞牛官方 /usr/trim/etc/mediasrv.conf 的 gpu.enable / cpu.allowDecoding。
# - AI 推理加速：当官方 rknpu procfs 与官方运行环境就绪后，写 ai_manager 库 kv 表的 setting-hardware-id。
# - 运行环境包：优先通过飞牛官方 appcenter-cli install 在线安装（官方签名与最新版本），
#   libxcb-dri2-0 依赖优先使用组包预置的官方 Debian deb 离线安装，失败再走 apt。
# 未就绪（如存储池 /vol1 未建、未联网）时退出 0，由 gm800-hwaccel-oob.timer 定时重试。
set -uo pipefail

DONE=/var/lib/gm800-adapt/hwaccel-oob.done
LOG=/var/log/gm800-hwaccel-oob.log
LOCK=/run/gm800-hwaccel-oob.lock
ADAPT_LIB=/usr/local/lib/gm800-adapt
CLI=/usr/trim/bin/appcenter-cli

[ -f "$DONE" ] && exit 0
mkdir -p /var/lib/gm800-adapt
exec 9>"$LOCK"
flock -n 9 || exit 0
log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG" 2>/dev/null; }

log "=== OOB pass start ==="

# 1. libxcb-dri2-0（mali-driver 前置依赖）
if ! dpkg -s libxcb-dri2-0 >/dev/null 2>&1; then
    log "installing libxcb-dri2-0"
    deb=$(ls "$ADAPT_LIB"/debs/libxcb-dri2-0_*_arm64.deb 2>/dev/null | head -1 || true)
    if [ -n "$deb" ]; then
        dpkg -i "$deb" >>"$LOG" 2>&1 || true
    fi
    if ! dpkg -s libxcb-dri2-0 >/dev/null 2>&1; then
        timeout 90 apt-get update -qq >>"$LOG" 2>&1 || true
        timeout 90 apt-get install -y -qq libxcb-dri2-0 >>"$LOG" 2>&1 || true
    fi
    dpkg -s libxcb-dri2-0 >/dev/null 2>&1 && log "libxcb-dri2-0 OK" || log "libxcb-dri2-0 still missing"
fi

# 2. 视频硬件转码开关（RGA 驱动就绪即可，不依赖 appcenter）
# 注意：mediasrv 退出时会把内存配置回写 mediasrv.conf，必须先 stop 再写文件再 start。
tc_changed=0
if [ -f /usr/trim/bin/mediasrv ] || [ -e /usr/trim/etc/mediasrv.conf ]; then
    tc_cur=$(python3 -c 'import json; print(1 if json.load(open("/usr/trim/etc/mediasrv.conf")).get("gpu",{}).get("enable") else 0)' 2>/dev/null || echo 0)
    if [ "$tc_cur" != "1" ]; then
        log "stopping mediasrv to enable hardware transcode"
        systemctl stop mediasrv.service >>"$LOG" 2>&1 || true
        python3 - <<'PY' >>"$LOG" 2>&1
import json, os
p = '/usr/trim/etc/mediasrv.conf'
d = {}
if os.path.exists(p):
    try:
        d = json.load(open(p)) or {}
    except Exception:
        d = {}
d.setdefault('cpu', {})['allowDecoding'] = True
d.setdefault('cache', '/tmp/mediasrv.transcode')
g = d.setdefault('gpu', {})
g['enable'] = True
g['selectedGpuSequence'] = 1
g['selectedGpuList'] = [{'sequence': 1, 'vendorId': 7559, 'deviceId': 0}]
json.dump(d, open(p, 'w'), separators=(',', ':'))
PY
        systemctl start mediasrv.service >>"$LOG" 2>&1 || true
        tc_changed=1
        log "enabled transcode in mediasrv.conf"
    fi
fi

# 3. 官方运行环境包（通过官方 appcenter-cli 在线安装）
mali_ok=0
ai_rt_ok=0
if [ -x "$CLI" ]; then
    if "$CLI" check mali-driver >/dev/null 2>&1; then
        mali_ok=1
    else
        log "installing official mali-driver via appcenter-cli"
        args=()
        if findmnt -no TARGET /vol1 >/dev/null 2>&1 || mountpoint -q /vol1 2>/dev/null; then
            args=(-v 1)
        fi
        timeout 180 "$CLI" install mali-driver "${args[@]}" >>"$LOG" 2>&1 || true
        "$CLI" check mali-driver >/dev/null 2>&1 && mali_ok=1
    fi

    if "$CLI" check trim.ai-runtime-rk3568 >/dev/null 2>&1; then
        ai_rt_ok=1
    else
        log "installing official trim.ai-runtime-rk3568 via appcenter-cli"
        args=()
        if findmnt -no TARGET /vol1 >/dev/null 2>&1 || mountpoint -q /vol1 2>/dev/null; then
            args=(-v 1)
        fi
        timeout 180 "$CLI" install trim.ai-runtime-rk3568 "${args[@]}" >>"$LOG" 2>&1 || true
        "$CLI" check trim.ai-runtime-rk3568 >/dev/null 2>&1 && ai_rt_ok=1
    fi
else
    # 无 appcenter-cli（非飞牛环境）时视为不需要安装运行包
    mali_ok=1; ai_rt_ok=1
fi
log "runtime status: mali-driver=$mali_ok ai-runtime=$ai_rt_ok"

# 4. AI 推理加速开关（需要 rknpu procfs 与官方 AI 运行包均已就绪）
ai_done=0
if [ -e /proc/rknpu/load ] && [ "$ai_rt_ok" = "1" ] && command -v psql >/dev/null 2>&1; then
    cur_raw=$(su -s /bin/sh postgres -c "psql -d ai_manager -tAc \"SELECT v FROM kv WHERE k='setting-hardware-id';\"" 2>/dev/null | sed 's/[[:space:]]*$//')
    if [ "$cur_raw" != "npu-1-Rockchip RKNPU" ]; then
        log "enabling AI accelerator via ai_manager kv (was: $cur_raw)"
        su -s /bin/sh postgres -c "psql -d ai_manager -c \"INSERT INTO kv (k, v, created_at, updated_at) VALUES ('setting-hardware-id', 'npu-1-Rockchip RKNPU', now(), now()) ON CONFLICT (k) DO UPDATE SET v = EXCLUDED.v, updated_at = now();\"" >>"$LOG" 2>&1 || true
        systemctl try-restart ai_manager.service >>"$LOG" 2>&1 || true
        sleep 2
        systemctl try-restart trim_sac.service >>"$LOG" 2>&1 || true
    fi
    final_ai=$(su -s /bin/sh postgres -c "psql -d ai_manager -tAc \"SELECT v FROM kv WHERE k='setting-hardware-id';\"" 2>/dev/null | sed 's/[[:space:]]*$//')
    [ "$final_ai" = "npu-1-Rockchip RKNPU" ] && ai_done=1
elif [ ! -e /proc/rknpu/load ]; then
    log "waiting for /proc/rknpu/load (rknpu procfs module)"
fi

if [ "$tc_changed" = "1" ]; then
    systemctl try-restart trim_sac.service >>"$LOG" 2>&1 || true
fi

tc_final=$(python3 -c 'import json; print(1 if json.load(open("/usr/trim/etc/mediasrv.conf")).get("gpu",{}).get("enable") else 0)' 2>/dev/null || echo 0)
log "done check: transcode=$tc_final ai=$ai_done"

if [ "$tc_final" = "1" ] && [ "$ai_done" = "1" ] && [ "$mali_ok" = "1" ] && [ "$ai_rt_ok" = "1" ]; then
    touch "$DONE"
    log "OOB setup completed; will not touch user settings again"
fi
exit 0
