#!/usr/bin/env bash
# GM800 FnNAS 首次刷机幂等初始化脚本（纯飞牛官方网页 API，无第三方应用、无 usermod、无裸 mount）。
#
# 所有系统变更全部由 gm800-fnnas-official-init-api.py 通过飞牛网页官方 API 完成：
#   1. 账号创建 user.add1000（直接用 GM800_ADMIN_PASSWORD 明文建号，密码即用户所设密码）
#   2. 主机名 appcgi.sysinfo.initHostName / setHostName（默认 GM800）
#   3. 开启 SSH appcgi.network.ssh.switch {enable:true}（幂等）
#   4. P3 存储挂载 stor.mount {name, uuid} 到 /vol1（保留原数据、自带 trimacl，绝不格式化）
#   5. Docker 目录指向 P3 并启动 appcgi.dockermgr.systemChangeRootDir + systemStart
#
# 密码安全约束：
#   - 密码明文只放在权限 600 的本地配置文件（默认 /etc/gm800-init/local.conf 中 GM800_ADMIN_PASSWORD），
#     不入 git、不写日志。由于全程走网页 API，必须提供明文密码（网页登录协议本身也不支持哈希登录）。
#
# 用法：
#   bash gm800-fnnas-init.sh [--config /path/to/local.conf] [--force]
#   成功后写 /var/lib/gm800-adapt/init-done 并 disable gm800-firstboot-init.service；
#   任何一步失败都不写标记，下次开机会自动重试。
set -euo pipefail

CONF="/etc/gm800-init/local.conf"
FORCE=0
while (($#)); do
  case "$1" in
    --config) CONF="${2:?}"; shift 2 ;;
    --force) FORCE=1; shift ;;
    -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 64 ;;
  esac
done

[[ -r "$CONF" ]] || { echo "ERROR: config not readable: $CONF" >&2; exit 1; }
# shellcheck disable=SC1090
source "$CONF"

MARK_DIR="/var/lib/gm800-adapt"
MARK_FILE="$MARK_DIR/init-done"
mkdir -p "$MARK_DIR" /etc/gm800-init
chmod 700 /etc/gm800-init
chmod 600 "$CONF"

log() { echo "[gm800-init] $*"; }

if [[ -e "$MARK_FILE" && "$FORCE" -eq 0 ]]; then
  log "init marker exists ($MARK_FILE), skipping (use --force to re-check)"
  exit 0
fi

if [[ -z "${GM800_ADMIN_PASSWORD:-}" ]]; then
  log "ERROR: GM800_ADMIN_PASSWORD is not set in $CONF"
  log "       纯网页 API 初始化需要明文密码完成 user.add1000 / user.login，请在 local.conf 中填入目标密码。"
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
API_SCRIPT="${GM800_INIT_API_SCRIPT:-$SCRIPT_DIR/gm800-fnnas-official-init-api.py}"
[[ -f "$API_SCRIPT" ]] || API_SCRIPT="/usr/local/sbin/gm800-fnnas-official-init-api.py"
[[ -f "$API_SCRIPT" ]] || { log "ERROR: $API_SCRIPT not found"; exit 1; }

log "running pure official Web API initialization via $API_SCRIPT"
export GM800_ADMIN_USER="${GM800_ADMIN_USER:-admin}"
export GM800_HOSTNAME="${GM800_HOSTNAME:-GM800}"
export GM800_ADMIN_PASSWORD
# Optional: restore pre-flash original password hashes after all official APIs succeed.
if [[ -z "${GM800_RESTORE_SHADOW_FILE:-}" && -f /etc/gm800-init/orig-shadow ]]; then
  export GM800_RESTORE_SHADOW_FILE=/etc/gm800-init/orig-shadow
else
  export GM800_RESTORE_SHADOW_FILE="${GM800_RESTORE_SHADOW_FILE:-}"
fi

if ! python3 "$API_SCRIPT"; then
  log "ERROR: official Web API initialization failed; marker NOT written, will retry on next boot"
  exit 1
fi

# 最终挂载状态核验（仅只读检查，不执行 mount）
if ! grep -qE '[[:space:]]/vol1[[:space:]]' /proc/mounts; then
  log "ERROR: /vol1 not mounted after API success; marker NOT written"
  exit 1
fi

date -Is > "$MARK_FILE"
systemctl disable gm800-firstboot-init.service >/dev/null 2>&1 || true
log "initialization complete via official Web APIs (marker: $MARK_FILE)"
