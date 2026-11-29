#!/system/bin/sh
# LOVE 模块 - UIboots（已移入 scripts/uiboost/）

SCRIPT_DIR=${0%/*}
MODDIR=${SCRIPT_DIR%/*/*}
CONF="$SCRIPT_DIR/uiboost.conf"
DESKTOP_LIST="$SCRIPT_DIR/uiboost_desktop.txt"
LOG_DIR="$MODDIR/log"
LOG="$LOG_DIR/uiboost.log"

log() {
  mkdir -p "$LOG_DIR" 2>/dev/null || true
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG" 2>/dev/null || true
}

# 读取开关，缺省 1(开启)
uiboost_enabled() {
  local v="1"
  if [ -f "$CONF" ]; then
    v=$(grep '^uiboost_switch=' "$CONF" 2>/dev/null | cut -d'=' -f2)
    [ -z "$v" ] && v="1"
  fi
  [ "$v" = "1" ]
}

# 内置默认桌面包名（可被 uiboost_desktop.txt 覆盖）
DEFAULT_DESKTOP="com.miui.home
com.mi.android.globallauncher
com.android.launcher3
com.google.android.apps.nexuslauncher
com.oppo.launcher
com.sec.android.app.launcher
com.huawei.android.launcher
com.meizu.flyme.launcher"

get_desktop_list() {
  if [ -s "$DESKTOP_LIST" ]; then
    grep -v '^[[:space:]]*#' "$DESKTOP_LIST" 2>/dev/null | grep -v '^[[:space:]]*$'
  else
    echo "$DEFAULT_DESKTOP"
  fi
}

# 提升单个包名到 top-app + 大核
boost_pkg() {
  local pkg="$1"
  [ -z "$pkg" ] && return
  local pid
  for pid in $(pidof "$pkg" 2>/dev/null); do
    [ -z "$pid" ] && continue
    # 移入 top-app 最高优先级 cpuset
    if [ -d /dev/cpuset/top-app ]; then
      echo "$pid" > /dev/cpuset/top-app/tasks 2>/dev/null
    fi
    # 绑定大核（与原模块一致：0x80 = CPU7）
    taskset -p 0x80 "$pid" >/dev/null 2>&1
  done
}

log "UIboots 守护启动"
while true; do
  if ! uiboost_enabled; then
    log "开关关闭，UIboots 退出"
    exit 0
  fi
  for pkg in $(get_desktop_list); do
    boost_pkg "$pkg"
  done
  sleep 3
done
