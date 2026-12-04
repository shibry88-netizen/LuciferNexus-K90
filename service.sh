#!/system/bin/sh
MODDIR=${0%/*}
MODULE_PROP="$MODDIR/module.prop"
LOG_DIR="$MODDIR/log"
SCENE_ENABLED="on"

# ── 外部数据目录 ──────────────────────────────────────────────
# 配置、状态、原始快照都放在模块目录之外，覆盖安装 / 升级不会丢。
DATA_DIR="/data/adb/LuciferNexus"
CONF_DIR="$DATA_DIR/config"
BACKUP_DIR="$DATA_DIR/backup"
SNAPSHOT="$BACKUP_DIR/orig_snapshot.conf"
mkdir -p "$CONF_DIR" "$BACKUP_DIR" 2>/dev/null

# 配置文件查找：外部用户配置 > 模块内默认
# 注意: applist_active.conf 只存配置名称（状态展示用），不是配置文件本身
pick_config() {
    local p n
    for p in "$CONF_DIR/applist.conf" "$MODDIR/applist.conf"; do
        [ -s "$p" ] || continue
        n=$(wc -l < "$p" 2>/dev/null | tr -dc '0-9')
        [ -n "$n" ] && [ "$n" -gt 5 ] 2>/dev/null && { echo "$p"; return; }
    done
    echo "$MODDIR/applist.conf"
}
CONFIG_FILE=$(pick_config)

# 状态文件：外部可写则用外部，否则退回模块内
FSTATE_FILE="$CONF_DIR/feature_state.conf"
if [ ! -d "$CONF_DIR" ] || [ ! -w "$CONF_DIR" ]; then
    FSTATE_FILE="$MODDIR/scripts/feature_state.conf"
elif [ ! -f "$FSTATE_FILE" ] && [ -f "$MODDIR/scripts/feature_state.conf" ]; then
    cp -f "$MODDIR/scripts/feature_state.conf" "$FSTATE_FILE" 2>/dev/null
fi

# ===================== 通用工具函数 =====================

# ── 模块功能管理：读取各功能状态 ──
# 状态文件: scripts/feature_state.conf  每行: feature_id=enabled|disabled|uninstalled
# 返回某功能状态（默认 enabled）
feature_state_of() {
    local fid="$1"
    local fstate="$FSTATE_FILE"
    if [ -f "$fstate" ]; then
        local v=$(grep "^${fid}=" "$fstate" 2>/dev/null | head -n1 | cut -d'=' -f2 | tr -d '\r')
        case "$v" in
            enabled|disabled|uninstalled) echo "$v"; return ;;
        esac
    fi
    echo "enabled"
}
# 功能是否处于活动状态（enabled 才视为活动，disabled/uninstalled 视为停用）
is_feature_active() {
    [ "$(feature_state_of "$1")" = "enabled" ]
}

wait_sys_boot_completed() {
    local i=9
    while [ "$i" -gt 0 ]; do
        local boot_completed=$(getprop sys.boot_completed 2>/dev/null)
        if [ "$boot_completed" = "1" ]; then
            break
        fi
        i=$((i-1))
        sleep 9
    done
}

# ── 原始参数快照 ──────────────────────────────────────────────
# 在模块改动任何系统参数之前调用，且只记录一次（保留出厂状态）。
# 供 WebUI「还原系统参数」使用。

# 判断 thermal-normal.conf 是不是模块自己写进去的。
# 背景：部分 ROM 出厂没有这个文件 —— 首次开机不生成 orig；模块写入后重启，
# snapshot_save 看到文件存在，会把模块自己的配置错当"原厂配置"存下来，
# 之后 restore 就把模块的宽松温控当厂商默认写回去（反向污染，关不掉）。
thermal_conf_is_ours() {
    local _tc="$1"
    local _m
    for _m in "$MODDIR"/scripts/thermal/*/thermal-scene.conf "$MODDIR"/scripts/thermal/t_bypass_1; do
        [ -f "$_m" ] || continue
        cmp -s "$_m" "$_tc" 2>/dev/null && return 0
    done
    return 1
}

snapshot_save() {
    mkdir -p "$BACKUP_DIR" 2>/dev/null || return 0

    # 温控配置原始文件
    local tconf="/data/vendor/thermal/config/thermal-normal.conf"
    if [ -f "$tconf" ] && [ ! -f "$BACKUP_DIR/thermal-normal.conf.orig" ]; then
        if thermal_conf_is_ours "$tconf"; then
            mkdir -p "$LOG_DIR" 2>/dev/null
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] 跳过温控快照：内容是模块自己写入的，不是原厂配置" \
                >> "$LOG_DIR/service.log" 2>/dev/null
        else
            # 先写临时文件再改名，防止开机早期被杀留下半截 orig
            if cp -f "$tconf" "$BACKUP_DIR/thermal-normal.conf.orig.tmp" 2>/dev/null &&
               mv -f "$BACKUP_DIR/thermal-normal.conf.orig.tmp" "$BACKUP_DIR/thermal-normal.conf.orig" 2>/dev/null; then
                :
            else
                rm -f "$BACKUP_DIR/thermal-normal.conf.orig.tmp" 2>/dev/null
            fi
        fi
    fi

    # governor / 频率：已存在则不再覆盖
    [ -s "$SNAPSHOT" ] && return 0
    : > "$SNAPSHOT.tmp" 2>/dev/null || return 0

    local p gov mn mx
    for p in /sys/devices/system/cpu/cpufreq/policy*; do
        [ -d "$p" ] || continue
        gov=$(cat "$p/scaling_governor" 2>/dev/null)
        mn=$(cat "$p/scaling_min_freq" 2>/dev/null)
        mx=$(cat "$p/scaling_max_freq" 2>/dev/null)
        [ -z "$gov" ] && continue
        echo "POL:${p##*/}|${gov}|${mn:-0}|${mx:-0}" >> "$SNAPSHOT.tmp"
    done

    if [ ! -s "$SNAPSHOT.tmp" ] && [ -d /sys/devices/system/cpu/cpu0/cpufreq ]; then
        p=/sys/devices/system/cpu/cpu0/cpufreq
        gov=$(cat "$p/scaling_governor" 2>/dev/null)
        mn=$(cat "$p/scaling_min_freq" 2>/dev/null)
        mx=$(cat "$p/scaling_max_freq" 2>/dev/null)
        [ -n "$gov" ] && echo "POL:policy0|${gov}|${mn:-0}|${mx:-0}" >> "$SNAPSHOT.tmp"
    fi

    if [ -s "$SNAPSHOT.tmp" ]; then
        mv -f "$SNAPSHOT.tmp" "$SNAPSHOT" 2>/dev/null
        nexus_log "service" "OK" "已记录原始参数快照 ($(wc -l < "$SNAPSHOT" 2>/dev/null) 个簇)"
    else
        rm -f "$SNAPSHOT.tmp" 2>/dev/null
    fi
}

nexus_log() {
    local module="$1"
    local level="$2"
    local msg="$3"
    # 兼容旧格式: nexus_log "module" "message" (无等级, 默认INFO)
    if [ -z "$msg" ]; then
        msg="$level"
        level="INFO"
    fi
    # 验证日志等级
    case "$level" in
        DEBUG|INFO|OK|WARN|ERROR|STEP) ;;
        *) level="INFO" ;;
    esac
    local log_file="$LOG_DIR/${module}.log"
    mkdir -p "$LOG_DIR" 2>/dev/null || true
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $msg" >> "$log_file" 2>/dev/null || true
    local lines=$(wc -l < "$log_file" 2>/dev/null || echo "0")
    if [ -n "$lines" ] && [ "$lines" -gt 500 ] 2>/dev/null; then
        tail -200 "$log_file" > "${log_file}.tmp" 2>/dev/null || true
        mv "${log_file}.tmp" "$log_file" 2>/dev/null || true
    fi
}

cleanup_old_logs() {
    mkdir -p "$LOG_DIR" 2>/dev/null || true

    # 历史版本遗留的大写日志并入小写同名文件，避免分类列表出现重复项
    local _legacy
    for _legacy in UIboost ALKipt; do
        [ -f "$LOG_DIR/$_legacy.log" ] || continue
        cat "$LOG_DIR/$_legacy.log" >> "$LOG_DIR/$(echo "$_legacy" | tr 'A-Z' 'a-z').log" 2>/dev/null
        rm -f "$LOG_DIR/$_legacy.log" 2>/dev/null
    done
    # ALKipt 已改名为 nexus-core，日志同步改名
    if [ -f "$LOG_DIR/alkipt.log" ]; then
        cat "$LOG_DIR/alkipt.log" >> "$LOG_DIR/core.log" 2>/dev/null
        rm -f "$LOG_DIR/alkipt.log" 2>/dev/null
    fi

    # core.log 轮转：超过500行时保留后200行
    local core_log="$LOG_DIR/core.log"
    if [ -f "$core_log" ]; then
        local lines=$(wc -l < "$core_log" 2>/dev/null || echo "0")
        if [ "$lines" -gt 500 ] 2>/dev/null; then
            tail -200 "$core_log" > "${core_log}.tmp" 2>/dev/null || true
            mv "${core_log}.tmp" "$core_log" 2>/dev/null || true
            nexus_log "service" "INFO" "core.log 已轮转 (保留最近200行)"
        fi
    fi
    find "$LOG_DIR" -name "*.log" -type f -mtime +7 -delete 2>/dev/null || true
    nexus_log "service" "INFO" "已清理7天前的旧日志"
}

cleanup_old_backups() {
    local backup_dir="$MODDIR/备份"
    mkdir -p "$backup_dir" 2>/dev/null || true
    local count=$(ls -1 "$backup_dir"/*.conf 2>/dev/null | wc -l || echo "0")
    if [ "$count" -gt 10 ] 2>/dev/null; then
        ls -1t "$backup_dir"/*.conf 2>/dev/null | tail -n +11 | xargs rm -f 2>/dev/null || true
        nexus_log "service" "INFO" "已清理旧备份，保留最近10个"
    fi
}

get_app_uid() {
    local pkg="$1"
    local uid=""
    uid=$(cmd package list package -U "$pkg" 2>/dev/null | grep -Eo "uid:[0-9]+" | cut -d: -f2 | head -1)
    [ -n "$uid" ] && echo "$uid" && return
    uid=$(pm dump "$pkg" 2>/dev/null | grep -m1 "userId=" | cut -d= -f2)
    [ -n "$uid" ] && echo "$uid" && return
    for dir in "/data/user/0/$pkg" "/data/user_de/0/$pkg" "/data/data/$pkg"; do
        if [ -d "$dir" ]; then
            uid=$(stat -c '%u' "$dir" 2>/dev/null)
            [ -n "$uid" ] && echo "$uid" && return
        fi
    done
}

# 读取配置开关，缺省返回 $2
read_switch() {
    local conf="$1"
    local default="$2"
    local key="$3"
    local val="$default"
    if [ -f "$conf" ]; then
        val=$(grep "^${key}=" "$conf" 2>/dev/null | cut -d'=' -f2 | tr -d '\r')
        [ -z "$val" ] && val="$default"
    fi
    echo "$val"
}

# 统一起进程存活判断：优先 PID 文件(kill -0)，否则 pgrep 兜底；返回 0=存活
is_running() {
    local pid_file="$1"
    local pgrep_pat="$2"
    if [ -n "$pid_file" ] && [ -f "$pid_file" ]; then
        local p=$(cat "$pid_file" 2>/dev/null | head -1)
        # 用 /proc/<pid> 目录存在性判断存活：WebUI/看门狗可能以非 root 运行，
        # kill -0 对 root 进程会因权限不足(EPERM)误判为进程不存在，进而误删 PID
        # 文件、把运行中的服务当成「未运行」反复重启。读 /proc/<pid> 目录不要求
        # 权限，存活判定更可靠（与 mvt_thermal.sh query_status 保持一致）。
        if [ -n "$p" ] && [ -d "/proc/$p" ]; then
            echo "$p"
            return 0
        fi
    fi
    if [ -n "$pgrep_pat" ]; then
        local p=$(pgrep -f "$pgrep_pat" 2>/dev/null | head -1)
        if [ -n "$p" ]; then
            echo "$p"
            return 0
        fi
    fi
    return 1
}

# 在多个候选路径中查找第一个存在的可执行/文件，回显路径
find_first_existing() {
    for p in "$@"; do
        if [ -f "$p" ]; then
            echo "$p"
            return 0
        fi
    done
    echo ""
    return 1
}



# ===================== UI 流畅度优化 (UIboots) =====================
# 移植自「UI流畅度优化_V4.2」：将系统桌面进程移入 top-app 并绑定大核。
# 开关: scripts/UIboost/uiboost.conf 的 uiboost_switch (1=开启 / 0=关闭，缺省开启)
start_uiboost() {
  local script="$MODDIR/scripts/UIboost/uiboost.sh"
  [ -f "$script" ] || { nexus_log "uiboost" "WARN" "UIboots 脚本不存在，跳过"; return; }
  # 仅小米 / 红米设备，或运行澎湃OS(HyperOS)的设备启用（厂商私有刷新率逻辑）
  local brand="$(getprop ro.product.brand 2>/dev/null; getprop ro.product.manufacturer 2>/dev/null; getprop ro.miui.ui.version.name 2>/dev/null; getprop ro.build.version.miui 2>/dev/null | tr 'A-Z' 'a-z')"
  case "$brand" in
    *xiaomi*|*redmi*|*hyperos*|*miui*) ;;
    *) nexus_log "uiboost" "INFO" "非小米/红米/澎湃OS设备，跳过 UI 流畅度优化(UIboots)"; return ;;
  esac
  local sw=$(read_switch "$MODDIR/scripts/UIboost/uiboost.conf" "1" "uiboost_switch")
  if [ "$sw" = "1" ]; then
    chmod 0755 "$script"
    setsid /system/bin/sh "$script" >/dev/null 2>&1 &
    nexus_log "uiboost" "OK" "UI 流畅度优化(UIboots)已启动 PID=$! (uiboost_switch=$sw)"
  else
    nexus_log "uiboost" "INFO" "UI 流畅度优化(UIboots)未启用 (uiboost_switch=$sw)"
  fi
}

watchdog_uiboost() {
  local script="$MODDIR/scripts/UIboost/uiboost.sh"
  [ -f "$script" ] || return
  # 仅小米 / 红米设备，或运行澎湃OS(HyperOS)的设备保活
  local brand="$(getprop ro.product.brand 2>/dev/null; getprop ro.product.manufacturer 2>/dev/null; getprop ro.miui.ui.version.name 2>/dev/null; getprop ro.build.version.miui 2>/dev/null | tr 'A-Z' 'a-z')"
  case "$brand" in
    *xiaomi*|*redmi*|*hyperos*|*miui*) ;;
    *) return ;;
  esac
  local sw=$(read_switch "$MODDIR/scripts/UIboost/uiboost.conf" "1" "uiboost_switch")
  [ "$sw" = "1" ] || return
  is_running "" "[u]iboost\.sh" >/dev/null && return
  chmod 0755 "$script"
  setsid /system/bin/sh "$script" >/dev/null 2>&1 &
  nexus_log "service" "WARN" "UI 流畅度优化(UIboots)进程已重启"
}

# ===================== 青山护眼 (小米节律护眼2.0/蓝光波形) =====================
# 移植自「青山护眼−小米14移植包1.5−303」：将护眼特性/资源文件 bind mount 到
# /product 使系统加载节律护眼2.0 + 蓝光波形。开关默认关闭。
# 开关: scripts/qingshan/qingshan.conf 的 qingshan_switch (1=开启 / 0=关闭，缺省关闭)
# ── 游戏自动定频（CPU/GPU）──────────────────────────────────────
# 与 mvt_thermal 的分工：mvt 管温控档位与上限，这里管"按用户档位锁死"。
# 两者都写 scaling_max_freq，因此定频只在游戏/手动期间接管，退出即归还。
# ── 云控治理 ───────────────────────────────────────────────────
# 只还原属性状态，不主动拉黑组件：开关由用户在 WebUI 决定，这里保证重启后仍然一致。
start_cloud() {
    local ctl="$MODDIR/scripts/cloud/cloud_ctl.sh"
    local conf="$CONF_DIR/cloud.conf"
    [ -f "$ctl" ] || return 0
    local want=0
    [ -f "$conf" ] && want=$(grep '^freeze=' "$conf" 2>/dev/null | cut -d'=' -f2)
    case "$want" in 1) ;; *) return 0 ;; esac
    # persist 属性重启本就保留，这里兜底一次，防止被系统或其它模块改回
    local cur
    cur=$(getprop persist.sys.sc_allow_conn 2>/dev/null)
    if [ "$cur" != "0" ]; then
        setprop persist.sys.sc_allow_conn 0 2>/dev/null
        nexus_log "service" "OK" "云控拉取已按配置冻结"
    fi
}

# 平台是否允许写频（0/1）。
# device.conf 只是安装期缓存，platform conf 才是硬件能力声明。
# 缓存缺失、字段为空、或写着 0，但 platform 目录里确实有当前平台的声明 → 以声明为准。
# 这条兜底是为真机事故加的：K90 上 device.conf 落成了 DEEP_SUPPORT=0，
# 识别明明成功（SOC_ID=sm8750），却导致游戏定频静默不启动、界面还显示"平台未收录"。
platform_deep() {
    local _pd _psid _pp _pcnt _pv
    _pd=$(grep '^DEEP_SUPPORT=' "$CONF_DIR/device.conf" 2>/dev/null | head -n1 | cut -d'=' -f2)
    if [ "$_pd" != "1" ]; then
        # 先确定「当前是哪个平台」：device.conf 优先，缺失时回落 getprop
        # （RO 上 ro.soc.model 可能带 -AB 之类后缀，剥掉再拼文件名）。
        _psid=$(grep '^SOC_ID=' "$CONF_DIR/device.conf" 2>/dev/null | head -n1 | cut -d'=' -f2)
        if [ -z "$_psid" ] || [ "$_psid" = "unknown" ]; then
            _psid=$(getprop ro.soc.model 2>/dev/null | tr 'A-Z' 'a-z')
            _psid="${_psid%%-*}"
        fi
        _pp=""
        if [ -n "$_psid" ] && [ "$_psid" != "unknown" ]; then
            _pp="$MODDIR/scripts/platform/${_psid}.conf"
            if [ ! -f "$_pp" ]; then
                # 只在目录恰好剩一份时才兜底。多份时 head -1 会取到别的平台，
                # 等于把未知设备误判成"可写频"，会往不存在的 OPP 档位写。
                _pcnt=$(ls "$MODDIR"/scripts/platform/*.conf 2>/dev/null | wc -l)
                if [ "$_pcnt" = "1" ]; then
                    _pp=$(ls "$MODDIR"/scripts/platform/*.conf 2>/dev/null | head -n1)
                else
                    _pp=""
                fi
            fi
        fi
        if [ -n "$_pp" ] && [ -f "$_pp" ]; then
            _pv=$(grep '^DEEP_SUPPORT=' "$_pp" 2>/dev/null | head -n1 | cut -d'=' -f2)
            case "$_pv" in 0|1) _pd="$_pv" ;; esac
        fi
    fi
    printf '%s' "${_pd:-0}"
}

start_gamefreq() {
    # 未收录平台不写频：不同 SoC 的 OPP 表不同，套用会写到不存在的档位
    local _deep
    _deep=$(platform_deep)
    if [ "$_deep" != "1" ]; then
        nexus_log "service" "WARN" "当前平台未收录，跳过游戏定频写频"
        return 0
    fi
    local ctl="$MODDIR/scripts/freq/freq_ctl.sh"
    local watch="$MODDIR/scripts/freq/freq_watch.sh"
    [ -f "$ctl" ] && [ -f "$watch" ] || return 0
    local conf="$CONF_DIR/game_freq.conf"
    [ -f "$conf" ] || return 0
    local en=$(read_switch "$conf" "0" "enabled")
    if [ "$en" != "1" ]; then
        nexus_log "service" "INFO" "游戏定频未启用"
        return 0
    fi
    # 上次异常退出可能残留锁频，先还原再拉起守护
    sh "$ctl" restore >/dev/null 2>&1
    if ! pgrep -f "[f]req_watch.sh start" >/dev/null 2>&1; then
        sh "$watch" start >/dev/null 2>&1 &
    fi
    nexus_log "service" "OK" "游戏定频已启动 (档位=$(sh "$ctl" status 2>/dev/null | grep -m1 '^PROF:' | cut -d: -f2))"
}

watchdog_gamefreq() {
    # 与 start_gamefreq 同源判断：未收录平台一律不写频
    local _deep
    _deep=$(platform_deep)
    [ "$_deep" = "1" ] || return 0
    local ctl="$MODDIR/scripts/freq/freq_ctl.sh"
    local watch="$MODDIR/scripts/freq/freq_watch.sh"
    [ -f "$ctl" ] && [ -f "$watch" ] || return 0
    local conf="$CONF_DIR/game_freq.conf"
    [ -f "$conf" ] || return 0
    local en=$(read_switch "$conf" "0" "enabled")
    if [ "$en" = "1" ]; then
        if ! pgrep -f "[f]req_watch.sh start" >/dev/null 2>&1; then
            sh "$watch" start >/dev/null 2>&1 &
            nexus_log "service" "INFO" "游戏定频守护已重新拉起"
        fi
    else
        # 关闭开关后必须归还频率，否则会一直锁在游戏档位
        if [ -f "$DATA_DIR/state/freq_mode" ]; then
            sh "$ctl" restore >/dev/null 2>&1
        fi
        pgrep -f "[f]req_watch.sh start" >/dev/null 2>&1 && pkill -f "[f]req_watch.sh start" 2>/dev/null
    fi
}

start_gamefps() {
    local script="$MODDIR/scripts/game/fps_unlock.sh"
    [ -f "$script" ] || return 0
    # 配置已外置，直接用固定路径，避免依赖子脚本输出
    local conf="$CONF_DIR/game_fps.conf"
    [ -f "$conf" ] || conf="$MODDIR/scripts/game/fps_config.conf"
    local enabled=$(read_switch "$conf" "1" "fps_unlock")
    local spoof=$(read_switch "$conf" "0" "fps_spoof")
    if [ "$enabled" != "1" ]; then
        nexus_log "service" "INFO" "游戏帧率解锁未启用"
        return 0
    fi
    sh "$script" apply >/dev/null 2>&1
    nexus_log "service" "OK" "游戏帧率解锁已应用 (机型伪装=$spoof)"
    if [ "$spoof" = "1" ]; then
        # 开机即刻伪装并常驻：游戏冷启动瞬间就读取机型决定帧率档位，
        # 等检测到进程再伪装已经来不及。
        sh "$script" spoof-on >/dev/null 2>&1
        sh "$script" start-watch >/dev/null 2>&1
        nexus_log "service" "OK" "机型伪装已启用并常驻"
    fi
}

watchdog_gamefps() {
    local script="$MODDIR/scripts/game/fps_unlock.sh"
    [ -f "$script" ] || return 0
    local conf
    conf=$(sh "$script" confpath 2>/dev/null | tail -1)
    [ -n "$conf" ] || conf="$MODDIR/scripts/game/fps_config.conf"
    local enabled=$(read_switch "$conf" "1" "fps_unlock")
    local spoof=$(read_switch "$conf" "0" "fps_spoof")
    [ "$enabled" = "1" ] || return 0
    if [ "$spoof" = "1" ] && ! pgrep -f "[f]ps_unlock.sh watch" >/dev/null 2>&1; then
        sh "$script" start-watch >/dev/null 2>&1
        nexus_log "service" "INFO" "机型伪装守护已重新拉起"
    fi
}

start_qingshan() {
  local script="$MODDIR/scripts/qingshan/qingshan.sh"
  [ -f "$script" ] || { nexus_log "qingshan" "WARN" "青山护眼脚本不存在，跳过"; return; }
  # 仅小米 / 红米设备，或运行澎湃OS(HyperOS)的设备启用（护眼为米系私有功能）
  local brand="$(getprop ro.product.brand 2>/dev/null; getprop ro.product.manufacturer 2>/dev/null; getprop ro.miui.ui.version.name 2>/dev/null; getprop ro.build.version.miui 2>/dev/null | tr 'A-Z' 'a-z')"
  case "$brand" in
    *xiaomi*|*redmi*|*hyperos*|*miui*) ;;
    *) nexus_log "qingshan" "INFO" "非小米/红米/澎湃OS设备，跳过青山护眼"; return ;;
  esac
  chmod 0755 "$script"
  local sw=$(read_switch "$MODDIR/scripts/qingshan/qingshan.conf" "0" "qingshan_switch")
  if [ "$sw" = "1" ]; then
    /system/bin/sh "$script" start >/dev/null 2>&1 &
    nexus_log "qingshan" "OK" "青山护眼已启用 (qingshan_switch=$sw)"
  else
    /system/bin/sh "$script" stop >/dev/null 2>&1 &
    nexus_log "qingshan" "INFO" "青山护眼未启用 (qingshan_switch=$sw)"
  fi
}

watchdog_qingshan() {
  local script="$MODDIR/scripts/qingshan/qingshan.sh"
  [ -f "$script" ] || return
  local brand="$(getprop ro.product.brand 2>/dev/null; getprop ro.product.manufacturer 2>/dev/null; getprop ro.miui.ui.version.name 2>/dev/null; getprop ro.build.version.miui 2>/dev/null | tr 'A-Z' 'a-z')"
  case "$brand" in
    *xiaomi*|*redmi*|*hyperos*|*miui*) ;;
    *) return ;;
  esac
  chmod 0755 "$script"
  local sw=$(read_switch "$MODDIR/scripts/qingshan/qingshan.conf" "0" "qingshan_switch")
  # 按开关状态校正挂载：开启则确保挂载，关闭则确保卸载
  if [ "$sw" = "1" ]; then
    /system/bin/sh "$script" start >/dev/null 2>&1 &
  else
    /system/bin/sh "$script" stop >/dev/null 2>&1 &
  fi
}

# ===================== Scene 调度 =====================

# 从 manifest.json 中提取 version 字段（兼容空格/引号差异）
get_manifest_version() {
    local file="$1"
    [ -f "$file" ] || { echo ""; return; }
    grep '"version"' "$file" 2>/dev/null | head -1 | sed 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/'
}

# 运行期轻量提示（系统通知，降级静默）
show_toast() {
    local title="$1"
    local text="$2"
    command -v cmd >/dev/null 2>&1 && \
        cmd notification post "LuciferNexus" "1" "$title" "$text" >/dev/null 2>&1 || true
}

# ===================== 冲突模块检测 =====================
# 检测同机是否安装了 HP_8Elite_Sched（LOVEscene）调度模块。
# 命中后本模块进入兼容模式：停止 nexus-core 线程分配、不再接管 Scene 调度、
# 还原交由对方模块管控，并提示用户。
# 全局标志: HP_SCHED_DETECTED / COMPAT_MODE
HP_SCHED_DETECTED="0"
COMPAT_MODE="0"

detect_hp_sched_module() {
    # 判定1: 精确匹配模块 id=HP_8Elite_Sched
    local hit_id="0"
    if [ -d "/data/adb/modules" ]; then
        for mp in /data/adb/modules/*/module.prop; do
            [ -f "$mp" ] || continue
            if grep -q '^id=HP_8Elite_Sched' "$mp" 2>/dev/null; then
                hit_id="1"
                nexus_log "service" "WARN" "检测到冲突模块: HP_8Elite_Sched ($mp)"
            fi
        done
    fi

    # 判定2: Scene 当前 manifest 含 LOVE_HP / LOVEscene 字样（LOVEscene 模块已接管调度）
    local hit_love="0"
    for sf in /data/user/0/com.omarea.vtools/files/manifest.json \
              /data/user_de/0/com.omarea.vtools/files/manifest.json \
              /data/data/com.omarea.vtools/files/manifest.json; do
        [ -f "$sf" ] || continue
        if grep -qi 'LOVE_HP\|LOVEscene\|LOVE_Scene' "$sf" 2>/dev/null; then
            hit_love="1"
            nexus_log "service" "WARN" "检测到 LOVEscene 调度配置: $sf"
        fi
    done

    if [ "$hit_id" = "1" ] || [ "$hit_love" = "1" ]; then
        HP_SCHED_DETECTED="1"
        COMPAT_MODE="1"
        nexus_log "service" "WARN" "检测到 HP_8Elite_Sched / LOVEscene 模块，开启兼容模式"
        nexus_log "service" "WARN" "已停止 nexus-core 线程分配，还原原机 Scene 调度"
        show_toast "LuciferNexus 兼容模式" \
            "检测到 LOVEscene(HP_8Elite_Sched)模块，已停止 nexus-core 并还原原机 Scene 调度"
    else
        nexus_log "service" "INFO" "未检测到冲突调度模块，正常接管 nexus-core / Scene"
    fi
}

# 通过 manifest 的 version 字段识别配置类型: hp / lp / 未知
detect_config_type() {
    local dir="$1"
    [ -d "$dir" ] || { echo ""; return; }
    local mf="$dir/manifest.json"
    [ -f "$mf" ] || { echo ""; return; }
    local ver
    ver=$(get_manifest_version "$mf")
    ver=$(echo "$ver" | tr '[:upper:]' '[:lower:]')
    case "$ver" in
        *hp*) echo "hp" ;;
        *gp*) echo "hp" ;;   # Gamma/性能型按 HP 处理
        *lp*) echo "lp" ;;
        *) echo "" ;;
    esac
}

start_scene() {
    nexus_log "scene" "INFO" "启动 Scene 调度..."

    if [ -f "$MODDIR/scripts/scene/util_func.sh" ]; then
        if . "$MODDIR/scripts/scene/util_func.sh" 2>/dev/null; then
            nexus_log "scene" "INFO" "已加载辅助函数 util_func.sh"
        else
            nexus_log "scene" "WARN" "util_func.sh 加载失败，部分功能可能不可用"
        fi
    else
        nexus_log "scene" "WARN" "未找到 util_func.sh，跳过辅助函数加载"
    fi

    if ! pm path com.omarea.vtools >/dev/null 2>&1; then
        nexus_log "scene" "WARN" "Scene 未安装，跳过配置同步"
        return
    fi

    nexus_log "scene" "INFO" "Scene 已安装，准备同步配置..."

    # 读取 SOC_FOLDER 确定配置目录
    local soc_folder="8gen3"
    if [ -f "$MODDIR/scripts/soc_type.conf" ]; then
        soc_folder=$(grep "^soc_folder=" "$MODDIR/scripts/soc_type.conf" 2>/dev/null | cut -d'=' -f2)
        [ -z "$soc_folder" ] && soc_folder="8gen3"
    fi
    nexus_log "scene" "INFO" "SOC: $soc_folder"

    # 查找 scene_config 目录
    # 识别优先级:
    #   1) WebUI 显式选择的模式 (scene_mode.conf)
    #   2) 已安装 Scene 的 manifest 版本 (HP/LP/GP)
    #   3) 解析模块自带各 scene_config_*/manifest.json 的 version 字段识别类型
    local scene_config_dir=""
    # 6 核版 8Gen3 (1+2+2+1) 使用专用 scene_config_hp_6c 配置
    local hp_sub="scene_config_hp"
    if is_6core_8gen3 2>/dev/null; then
        if [ -d "$MODDIR/scripts/scene/$soc_folder/scene_config_hp_6c" ]; then
            hp_sub="scene_config_hp_6c"
            nexus_log "scene" "INFO" "检测到 6 核 8Gen3，使用 HP 6核配置 (scene_config_hp_6c)"
        fi
    fi
    local hp_dir="$MODDIR/scripts/scene/$soc_folder/$hp_sub"
    local lp_sub="scene_config_lp"
    if is_6core_8gen3 2>/dev/null; then
        if [ -d "$MODDIR/scripts/scene/$soc_folder/scene_config_lp_6c" ]; then
            lp_sub="scene_config_lp_6c"
            nexus_log "scene" "INFO" "检测到 6 核 8Gen3，使用 LP 6核配置 (scene_config_lp_6c)"
        fi
    fi
    local lp_dir="$MODDIR/scripts/scene/$soc_folder/$lp_sub"
    local target_scene_dir="/data/user/0/com.omarea.vtools/files"
    local installed_version=""
    if [ -f "$target_scene_dir/manifest.json" ]; then
        installed_version=$(get_manifest_version "$target_scene_dir/manifest.json")
    fi
    nexus_log "scene" "INFO" "已安装 Scene 版本: ${installed_version:-无}"

    # 1) WebUI 选择的模式 (mode=hp / mode=lp，或 import=<name> 用户导入配置)
    local ui_mode=""
    local ui_import=""
    if [ -f "$MODDIR/scripts/scene/scene_mode.conf" ]; then
        ui_mode=$(grep "^mode=" "$MODDIR/scripts/scene/scene_mode.conf" 2>/dev/null | cut -d'=' -f2 | tr '[:upper:]' '[:lower:]')
        ui_import=$(grep "^import=" "$MODDIR/scripts/scene/scene_mode.conf" 2>/dev/null | cut -d'=' -f2 | tr -d ' ')
    fi
    nexus_log "scene" "INFO" "WebUI 选择模式: ${ui_mode:-无} 导入配置: ${ui_import:-无}"

    # 1a) 用户导入配置优先（WebUI「安装配置」选定导入配置时写入）
    if [ -n "$ui_import" ]; then
        local import_dir="$MODDIR/scripts/scene/import scene/$ui_import"
        if [ -d "$import_dir" ] && [ -f "$import_dir/manifest.json" ]; then
            scene_config_dir="$import_dir"
            nexus_log "scene" "INFO" "WebUI 选择导入配置 ($ui_import)，同步导入配置 ($scene_config_dir)"
        else
            nexus_log "scene" "WARN" "导入配置目录不存在或缺少 manifest: $import_dir，回退内置模式判定"
        fi
    fi

    # 1b) 内置模式
    if [ -z "$scene_config_dir" ]; then
        if [ "$ui_mode" = "hp" ] && [ -d "$hp_dir" ]; then
            scene_config_dir="$hp_dir"
            nexus_log "scene" "INFO" "WebUI 选择 HP，同步 HP ($scene_config_dir)"
        elif [ "$ui_mode" = "lp" ] && [ -d "$lp_dir" ]; then
            scene_config_dir="$lp_dir"
            nexus_log "scene" "INFO" "WebUI 选择 LP，同步 LP ($scene_config_dir)"
        fi
    fi

    # 2) 未选择 WebUI 模式时，回退到已安装 Scene 的 manifest 版本判断
    if [ -z "$scene_config_dir" ] && [ -n "$installed_version" ]; then
        installed_version=$(echo "$installed_version" | tr '[:upper:]' '[:lower:]')
        if echo "$installed_version" | grep -qi "lp"; then
            if [ -d "$lp_dir" ]; then
                scene_config_dir="$lp_dir"
                nexus_log "scene" "INFO" "已安装 LP 配置，同步 LP ($scene_config_dir)"
            fi
        elif echo "$installed_version" | grep -qi "hp\|gp"; then
            if [ -d "$hp_dir" ]; then
                scene_config_dir="$hp_dir"
                nexus_log "scene" "INFO" "已安装 HP/GP 配置，同步 HP ($scene_config_dir)"
            fi
        fi
    fi

    # 3) 仍无法判定: 解析模块自带各 scene_config_*/manifest.json 的 version 识别类型
    if [ -z "$scene_config_dir" ]; then
        nexus_log "scene" "INFO" "未从 WebUI/已安装版本判定，读取模块自带 manifest 识别..."

        # 通过 manifest 的 version 字段识别 HP 配置
        if [ -d "$hp_dir" ] && [ "$(detect_config_type "$hp_dir")" = "hp" ]; then
            scene_config_dir="$hp_dir"
            local hp_ver
            hp_ver=$(get_manifest_version "$hp_dir/manifest.json")
            nexus_log "scene" "INFO" "识别 HP 配置 (manifest: ${hp_ver}) → $scene_config_dir"
        elif [ -d "$lp_dir" ] && [ "$(detect_config_type "$lp_dir")" = "lp" ]; then
            scene_config_dir="$lp_dir"
            local lp_ver
            lp_ver=$(get_manifest_version "$lp_dir/manifest.json")
            nexus_log "scene" "INFO" "识别 LP 配置 (manifest: ${lp_ver}) → $scene_config_dir"
        fi

        # 兜底: 直接按目录名优先级 HP > LP
        if [ -z "$scene_config_dir" ]; then
            for dir in "$hp_dir" "$lp_dir" "$MODDIR/scripts/scene/scene_config"; do
                if [ -d "$dir" ]; then
                    scene_config_dir="$dir"
                    nexus_log "scene" "INFO" "兜底使用配置目录: $scene_config_dir"
                    break
                fi
            done
        fi
    fi

    if [ -z "$scene_config_dir" ]; then
        nexus_log "scene" "WARN" "未找到任何可用的 scene_config 目录，跳过同步"
        return
    fi

    # 记录当前生效的 scene 配置名（供 module.prop 状态栏展示）
    echo "${scene_config_dir##*/}" > "$MODDIR/scripts/scene/.active_scene_config" 2>/dev/null || true

    if [ -n "$scene_config_dir" ]; then
        local target_dir=""
        local wait_count=0
        while [ "$wait_count" -lt 10 ]; do
            for dir in "/data/user/0/com.omarea.vtools/files" "/data/user_de/0/com.omarea.vtools/files" "/data/data/com.omarea.vtools/files"; do
                if [ -d "$dir" ]; then
                    target_dir="$dir"
                    break 2
                fi
            done
            wait_count=$((wait_count + 1))
            nexus_log "scene" "INFO" "等待 Scene 目标目录就绪... ($wait_count/10)"
            sleep 3
        done

        if [ -n "$target_dir" ]; then
            nexus_log "scene" "INFO" "检测到 Scene 目标目录: $target_dir"
        else
            target_dir="/data/user/0/com.omarea.vtools/files"
            mkdir -p "$target_dir" 2>/dev/null || true
            if [ -d "$target_dir" ]; then
                nexus_log "scene" "WARN" "等待超时，已自行创建目标目录: $target_dir"
            else
                nexus_log "scene" "ERROR" "无法创建目标目录: $target_dir，同步将失败"
            fi
        fi

        local uid=""
        local uid_try=0
        while [ "$uid_try" -lt 5 ] && [ -z "$uid" ]; do
            uid=$(get_app_uid "com.omarea.vtools")
            if [ -z "$uid" ]; then
                uid_try=$((uid_try + 1))
                nexus_log "scene" "WARN" "UID 获取失败，重试 $uid_try/5..."
                sleep 3
            fi
        done

        nexus_log "scene" "INFO" "Scene UID: ${uid:-未获取到}"
        nexus_log "scene" "INFO" "目标目录: $target_dir (存在: $([ -d "$target_dir" ] && echo yes || echo no))"

        if [ -n "$uid" ] && [ -d "$target_dir" ]; then
            local src_total=$(ls -1 "$scene_config_dir"/*.json 2>/dev/null | wc -l | tr -d ' ')
            nexus_log "scene" "INFO" "开始同步配置: 源=$scene_config_dir (${src_total} 个 json) → 目标=$target_dir (UID=$uid)"

            local sync_ok=0 sync_fail=0 sync_overwrite=0 sync_new=0
            for src in "$scene_config_dir"/*.json; do
                [ -f "$src" ] || continue
                local file="${src##*/}"
                local dst="${target_dir}/${file}"
                local existed="no"
                [ -f "$dst" ] && existed="yes"

                if cp -af "$src" "$dst" 2>/dev/null; then
                    local ch_ok=1
                    chown "$uid:$uid" "$dst" 2>/dev/null || ch_ok=0
                    chmod 660 "$dst" 2>/dev/null || ch_ok=0
                    sync_ok=$((sync_ok + 1))
                    if [ "$existed" = "yes" ]; then
                        sync_overwrite=$((sync_overwrite + 1))
                        nexus_log "scene" "INFO" "已覆盖: $file"
                    else
                        sync_new=$((sync_new + 1))
                        nexus_log "scene" "INFO" "已新增: $file"
                    fi
                    if [ "$ch_ok" -eq 0 ]; then
                        nexus_log "scene" "WARN" "权限/属主设置失败: $file (当前模式: $(stat -c '%a' "$dst" 2>/dev/null), 属主: $(stat -c '%U' "$dst" 2>/dev/null))"
                    fi
                else
                    sync_fail=$((sync_fail + 1))
                    nexus_log "scene" "ERROR" "同步失败: $file → $dst (cp 返回非零，源是否存在: $([ -f "$src" ] && echo yes || echo no))"
                fi
            done

            # 清理目标目录中不属于当前配置源的多余 json（防止模式切换后残留旧配置继续生效）
            # 不删除：这些可能是用户自己在 Scene 里调过的参数，移到 scene_stale/ 保留，
            # 需要时能从那里取回（v5.9.1 审查 A-3：原实现直接 rm -f，用户配置不可恢复）
            local stale_cnt=0
            local stale_dir="$DATA_DIR/scene_stale"
            local stale_stamp=$(date '+%Y%m%d-%H%M%S')
            for dst_json in "$target_dir"/*.json; do
                [ -f "$dst_json" ] || continue
                local fname="${dst_json##*/}"
                if [ ! -f "$scene_config_dir/$fname" ]; then
                    mkdir -p "$stale_dir" 2>/dev/null
                    # sync_scene_config 会给拷入的 json 加 immutable，直接 mv 会 EPERM
                    command -v chattr >/dev/null 2>&1 && chattr -i "$dst_json" 2>/dev/null
                    if mv -f "$dst_json" "$stale_dir/${fname%.json}.$stale_stamp.$$.json" 2>/dev/null; then
                        stale_cnt=$((stale_cnt + 1))
                        nexus_log "scene" "INFO" "已移出非当前配置: $fname → $stale_dir/"
                    else
                        nexus_log "scene" "WARN" "移出失败，保留原地未动: $fname"
                    fi
                fi
            done
            [ "$stale_cnt" -gt 0 ] && nexus_log "scene" "OK" "共移出 $stale_cnt 个非当前配置到 $stale_dir（可从该目录找回）" || true

            nexus_log "scene" "OK" "配置同步完成: 成功=$sync_ok (新增=$sync_new, 覆盖=$sync_overwrite), 失败=$sync_fail, 清理残留=$stale_cnt, 源文件总数=$src_total"

            # 校验关键配置是否落地
            if [ -f "$target_dir/profile.json" ]; then
                nexus_log "scene" "INFO" "目标 profile.json 已就位"
            else
                nexus_log "scene" "WARN" "目标 profile.json 缺失，Scene 可能无法识别调度配置"
            fi
            if [ -f "$target_dir/manifest.json" ]; then
                local t_ver
                t_ver=$(get_manifest_version "$target_dir/manifest.json" 2>/dev/null)
                nexus_log "scene" "INFO" "目标 manifest.json 版本: ${t_ver:-未知}"
            else
                nexus_log "scene" "WARN" "目标 manifest.json 缺失"
            fi
        else
            nexus_log "scene" "WARN" "配置同步跳过 (uid=${uid:-空}, dir_exists=$([ -d "$target_dir" ] && echo yes || echo no))"
        fi
    else
        nexus_log "scene" "WARN" "未找到 scene_config 目录 (SOC=$soc_folder)，跳过配置同步"
    fi
}

# ===================== nexus-core 线程调度 =====================

# 找到 nexus-core 二进制，回显路径
find_core_bin() {
    find_first_existing \
        "$MODDIR/nexus-core" \
        "$MODDIR/bin/arm64-v8a/nexus-core" \
        "$MODDIR/bin/armeabi-v7a/nexus-core" \
        "$MODDIR/bin/x86/nexus-core" \
        "$MODDIR/bin/x86_64/nexus-core"
}

# 找到 eBPF 程序文件，回显路径
find_ebpf_file() {
    find_first_existing \
        "$MODDIR/ebpf/nexus-core-ebpf.o" \
        "$MODDIR/bin/arm64-v8a/nexus-core-ebpf.o" \
        "$MODDIR/bin/arm64-v8a/nexus-core-ebpf"
}

# 启动 nexus-core（含 eBPF 失败回退普通模式）。参数: $1=EBPF_ENABLED
launch_core() {
    local ebpf_enabled="$1"
    local bin=$(find_core_bin)
    [ -n "$bin" ] || { nexus_log "service" "ERROR" "未找到 nexus-core 二进制文件"; return; }
    chmod 755 "$bin" 2>/dev/null
    local conf_lines=$(wc -l < "$CONFIG_FILE" 2>/dev/null || echo "0")
    nexus_log "service" "INFO" "nexus-core 二进制: $bin"
    nexus_log "service" "INFO" "配置文件: $CONFIG_FILE ($conf_lines 条规则)"

    local ebpf_file=""
    if [ "$ebpf_enabled" = "1" ]; then
        ebpf_file=$(find_ebpf_file)
    fi

    if [ -n "$ebpf_file" ]; then
        nexus_log "service" "INFO" "eBPF 已启用，程序文件: $ebpf_file"
        nohup "$bin" -c "$CONFIG_FILE" -e "$ebpf_file" >/dev/null 2>&1 &
    else
        [ "$ebpf_enabled" = "1" ] && nexus_log "service" "WARN" "eBPF 已启用但未找到eBPF程序文件"
        nohup "$bin" -c "$CONFIG_FILE" >/dev/null 2>&1 &
    fi

    local pid=$!
    if [ -n "$pid" ] && [ "$pid" -gt 0 ] 2>/dev/null; then
        sleep 1
        # 用 /proc/<pid> 目录存在性判定存活：与 is_running 策略一致，
        # 避免看门狗/WebUI 以非 root 运行时 kill -0 因 EPERM 误判为已退出。
        if [ ! -d "/proc/$pid" ]; then
            nexus_log "service" "WARN" "nexus-core 启动后立即退出 (PID=$pid)，回退为普通模式"
            nohup "$bin" -c "$CONFIG_FILE" >/dev/null 2>&1 &
            pid=$!
            sleep 1
            if [ -d "/proc/$pid" ]; then
                nexus_log "service" "OK" "nexus-core 已启动（普通模式）PID=$pid"
            else
                nexus_log "service" "WARN" "nexus-core 普通模式也启动失败 PID=$pid"
            fi
        else
            nexus_log "service" "OK" "nexus-core 已启动 PID=$pid (eBPF: $([ -n "$ebpf_file" ] && echo "启用" || echo "无"))"
        fi
    else
        nexus_log "service" "WARN" "nexus-core 启动异常，PID=$pid"
    fi
}

watchdog_core() {
    [ "$HP_SCHED_DETECTED" = "1" ] && return
    local takeover_sw=$(read_switch "$MODDIR/scripts/takeover_love_scene.conf" "0" "takeover_switch")
    [ "$takeover_sw" = "1" ] && return
    is_running "" "[n]exus-core" >/dev/null && return
    local bin=$(find_core_bin)
    if [ -n "$bin" ] && [ -f "$CONFIG_FILE" ]; then
        chmod 755 "$bin" 2>/dev/null
        local ebpf_file=$(find_ebpf_file)
        if [ -n "$ebpf_file" ]; then
            nohup "$bin" -c "$CONFIG_FILE" -e "$ebpf_file" >/dev/null 2>&1 &
            sleep 1
            if ! is_running "" "[n]exus-core" >/dev/null; then
                nohup "$bin" -c "$CONFIG_FILE" >/dev/null 2>&1 &
            fi
        else
            nohup "$bin" -c "$CONFIG_FILE" >/dev/null 2>&1 &
        fi
        nexus_log "service" "WARN" "nexus-core 线程调度进程已重启"
    fi
}

# ===================== 动态温控 mvt =====================

launch_mvt() {
    chmod 0755 "$MODDIR/scripts/thermal/mvt_thermal.sh"
    # 用 setsid 让 mvt 脱离 service.sh 的进程组/会话，避免 service.sh 主进程退出时
    # 向进程组广播的 SIGHUP 波及到它（配合 mvt_thermal.sh 中 trap 不再捕获 HUP，
    # 彻底解决「启动后一瞬间被 SIGHUP 杀死 → PID 闪一下又变未运行」的问题）。
    setsid nohup /system/bin/sh "$MODDIR/scripts/thermal/mvt_thermal.sh" >/dev/null 2>&1 &
    nexus_log "service" "OK" "动态温控已启动 PID=$! (global_switch=$(grep '^global_switch=' "$MODDIR/scripts/thermal/thermal_config_mvt.conf" 2>/dev/null | cut -d'=' -f2))"
}

mvt_is_enabled() {
    [ -f "$MODDIR/scripts/thermal/mvt_thermal.sh" ] && [ -f "$MODDIR/scripts/thermal/thermal_config_mvt.conf" ] || return 1
    local sw=$(grep "^global_switch=" "$MODDIR/scripts/thermal/thermal_config_mvt.conf" 2>/dev/null | tail -n1 | cut -d'=' -f2 | tr -d '\r')
    [ "$sw" = "1" ]
}

watchdog_mvt() {
    mvt_is_enabled || return
    local pid
    pid=$(is_running "$MODDIR/mvt_thermal.pid" "[m]vt_thermal")
    if [ -n "$pid" ]; then
        # 用 PID 文件判断存活；若 PID 文件缺失但 pgrep 命中，则补写
        if [ ! -f "$MODDIR/mvt_thermal.pid" ] && [ -n "$pid" ]; then
            echo "$pid" > "$MODDIR/mvt_thermal.pid" 2>/dev/null
        fi
        return
    fi
    # 确实死亡则重启
    rm -f "$MODDIR/mvt_thermal.pid" 2>/dev/null
    launch_mvt
    nexus_log "service" "WARN" "动态温控进程已重启 PID=$!"
}

# ===================== 充电功耗后台记录 =====================
# 与 Web 页面内 JS 记录器协同：本进程在页面关闭时持续采样并持久化充电会话，
# 使「停止 Web 页面后仍能记录充电统计」成为可能。运行期受 mvt 功能开关管控。

MVT_POWER_LOGGER="$MODDIR/scripts/thermal/mvt_power_logger.sh"
MVT_POWER_LOG_PID="$MODDIR/mvt_power_logger.json"

start_mvt_power_logger() {
    [ -f "$MVT_POWER_LOGGER" ] || { nexus_log "power" "WARN" "充电记录守护脚本不存在，跳过"; return; }
    chmod 0755 "$MVT_POWER_LOGGER"
    # 已在运行则跳过
    if is_running "$MVT_POWER_LOG_PID" "[m]vt_power_logger"; then
        nexus_log "power" "INFO" "充电记录守护进程已在运行"
        return
    fi
    nohup /system/bin/sh "$MVT_POWER_LOGGER" >/dev/null 2>&1 &
    local pid=$!
    echo "$pid" > "$MVT_POWER_LOG_PID" 2>/dev/null
    nexus_log "service" "OK" "充电功耗后台记录已启动 PID=$pid"
}

watchdog_mvt_power_logger() {
    is_feature_active mvt || return
    [ -f "$MVT_POWER_LOGGER" ] || return
    is_running "$MVT_POWER_LOG_PID" "[m]vt_power_logger" >/dev/null && return
    rm -f "$MVT_POWER_LOG_PID" 2>/dev/null
    start_mvt_power_logger
    nexus_log "service" "WARN" "充电功耗后台记录进程已重启"
}

# ===================== ALKitro 缓存感知调度 =====================

watchdog_cache() {
    local eng="$MODDIR/nexus-cache/nexus-cache"
    [ -f "$eng" ] || return
    local sw=$(read_switch "$MODDIR/scripts/cache_config.conf" "1" "cache_switch")
    [ "$sw" = "1" ] || return
    is_running "" "[n]exus-cache" >/dev/null && return
    chmod 0755 "$eng"
    (cd "$MODDIR/nexus-cache" && nohup ./nexus-cache >/dev/null 2>&1 &)
    nexus_log "service" "WARN" "ALKitro 缓存感知调度进程已重启"
}

# ===================== module.prop 状态汇总 =====================

update_module_prop() {
    # 读取显示设置
    local soc_display="soc"
    local show_core="1"
    local show_scene="1"
    local show_mvt="1"
    local show_nexus-cache="1"

    if [ -f "$MODDIR/scripts/settings/module_settings.conf" ]; then
        local val
        val=$(grep "^soc_display=" "$MODDIR/scripts/settings/module_settings.conf" 2>/dev/null | cut -d'=' -f2)
        [ -n "$val" ] && soc_display="$val"
        val=$(grep "^show_core=" "$MODDIR/scripts/settings/module_settings.conf" 2>/dev/null | cut -d'=' -f2)
        [ -n "$val" ] && show_core="$val"
        val=$(grep "^show_scene=" "$MODDIR/scripts/settings/module_settings.conf" 2>/dev/null | cut -d'=' -f2)
        [ -n "$val" ] && show_scene="$val"
        val=$(grep "^show_mvt=" "$MODDIR/scripts/settings/module_settings.conf" 2>/dev/null | cut -d'=' -f2)
        [ -n "$val" ] && show_mvt="$val"
        val=$(grep "^show_nexus-cache=" "$MODDIR/scripts/settings/module_settings.conf" 2>/dev/null | cut -d'=' -f2)
        [ -n "$val" ] && show_nexus-cache="$val"
    fi

    local new_desc=""

    # SOC显示
    if [ "$soc_display" = "soc" ]; then
        local soc=$(getprop ro.soc.model 2>/dev/null || echo "")
        new_desc="soc型号: ${soc}"
    elif [ "$soc_display" = "device" ]; then
        local device=$(getprop ro.product.model 2>/dev/null || echo "")
        new_desc="机型: ${device}"
    fi

    # 线程分配状态（show_core 非 0 即显示，覆盖 1/true/空，仅显式 0 隐藏）
    if [ "$show_core" != "0" ]; then
        local core_status="off"
        local core_pid="0"
        local core_pid_val=$(pgrep -f "nexus-core -c" 2>/dev/null | head -1)
        if [ -n "$core_pid_val" ]; then
            core_status="on"
            core_pid="$core_pid_val"
        fi
        new_desc="$new_desc | 线程分配状态: ${core_status} | 线程分配PID: ${core_pid}"
    fi

    # Scene状态（show_scene 非 0 即显示）
    if [ "$show_scene" != "0" ]; then
        local scene_status=""
        if [ -d "$MODDIR/scripts/scene" ]; then
            scene_status="离线"
            # scene 调度配置目录存在即视为已就绪
            if [ -d "$MODDIR/scripts/scene/8gen3" ]; then
                scene_status="运行中"
            fi
            if pm path com.omarea.vtools >/dev/null 2>&1; then
                local scene_ver=""
                scene_ver=$(dumpsys package com.omarea.vtools 2>/dev/null | grep "versionName" | head -1 | sed 's/.*=\([0-9.]*\).*/\1/')
                if [ "$scene_status" = "运行中" ]; then
                    [ -n "$scene_ver" ] && scene_status="运行中($scene_ver)"
                else
                    scene_status="已安装"
                    [ -n "$scene_ver" ] && scene_status="已安装($scene_ver)"
                fi
            fi
        fi
        [ -n "$scene_status" ] && new_desc="$new_desc | scene调度状态: ${scene_status}"
    fi

    # 动态温控状态（show_mvt 非 0 即显示）
    if [ "$show_mvt" != "0" ]; then
        local mvt_status="未启用"
        local mvt_pid_val="0"
        if mvt_is_enabled; then
            mvt_status="off"
            mvt_pid_val=$(is_running "$MODDIR/mvt_thermal.pid" "[m]vt_thermal")
            if [ -n "$mvt_pid_val" ]; then
                mvt_status="on"
                [ ! -f "$MODDIR/mvt_thermal.pid" ] && echo "$mvt_pid_val" > "$MODDIR/mvt_thermal.pid" 2>/dev/null
            fi
        fi
        new_desc="$new_desc | 动态温控状态: ${mvt_status} | 动态温控PID: ${mvt_pid_val}"
    fi

    # 线程分配配置文件版本号
    if [ "$show_core" != "0" ]; then
        local core_conf_name="applist.conf"
        if [ -f "$CONF_DIR/applist_active.conf" ]; then
            core_conf_name=$(cat "$CONF_DIR/applist_active.conf" 2>/dev/null | tr -d ' ')
        elif [ -f "$MODDIR/applist_active.conf" ]; then
            core_conf_name=$(cat "$MODDIR/applist_active.conf" 2>/dev/null | tr -d ' ')
        fi
        [ -n "$core_conf_name" ] && new_desc="$new_desc | 线程分配配置: ${core_conf_name}"
    fi

    # scene 调度配置文件名称
    if [ "$show_scene" != "0" ]; then
        local scene_conf_name=""
        if [ -f "$MODDIR/scripts/scene/.active_scene_config" ]; then
            scene_conf_name=$(cat "$MODDIR/scripts/scene/.active_scene_config" 2>/dev/null | tr -d ' ')
        fi
        [ -z "$scene_conf_name" ] && scene_conf_name="未同步"
        new_desc="$new_desc | scene配置: ${scene_conf_name}"
    fi

    # ALKitro 缓存感知调度状态（show_nexus-cache 非 0 即显示）
    if [ "$show_nexus-cache" != "0" ]; then
        local nexus-cache_status="off"
        local nexus-cache_pid="0"
        if [ -f "$MODDIR/nexus-cache/nexus-cache" ]; then
            local cache_switch=$(read_switch "$MODDIR/scripts/cache_config.conf" "1" "cache_switch")
            if [ "$cache_switch" = "1" ]; then
                local nexus-cache_pid_val=$(pgrep -f "nexus-cache" 2>/dev/null | head -1)
                if [ -n "$nexus-cache_pid_val" ]; then
                    nexus-cache_status="on"
                    nexus-cache_pid="$nexus-cache_pid_val"
                fi
            fi
        fi
        new_desc="$new_desc | 缓存感知PID: ${nexus-cache_pid}"
    fi

    # 电池解容状态：读 battery_unlock.conf，与 WebUI / ctl 同源。
    # 旧版读的是循环次数开关文件（该功能已于 v5.9.2 整块移除），文案与真实状态对不上。
    local bu_status=""
    if [ -f "$MODDIR/scripts/battery/baa_disable.sh" ]; then
        local bu_en=0
        if [ -f "$CONF_DIR/battery_unlock.conf" ]; then
            bu_en=$(grep '^enabled=' "$CONF_DIR/battery_unlock.conf" 2>/dev/null | head -n1 | cut -d'=' -f2)
        fi
        if [ "$bu_en" = "1" ]; then bu_status="已启用"; else bu_status="未启用"; fi
    fi
    [ -n "$bu_status" ] && new_desc="$new_desc | 电池解容: ${bu_status}"

    # 运行时只显示实时状态，不显示基础功能描述前缀
    if [ -n "$new_desc" ]; then
        # 去掉开头多余的 " | "
        new_desc=$(echo "$new_desc" | sed 's/^ *| *//')
        sed -i "s#^description=.*#description=${new_desc}#" "$MODULE_PROP" 2>/dev/null || true
    else
        sed -i "s#^description=.*#description=LuciferNexus#" "$MODULE_PROP" 2>/dev/null || true
    fi
}

# ===================== 主流程 =====================

# ===================== 电池解容（BAA 老化降压禁用）=====================
# 危险功能：只在用户显式开启后才应用；非小米设备直接跳过。
# 覆盖文件在磁盘上持久存在，重启后由 Magisk/KSU 挂载生效；
# 这里只处理「已启用但覆盖丢失 / 服务被提前拉起」的兜底。
apply_baa_unlock() {
    local script="$MODDIR/scripts/battery/baa_disable.sh"
    [ -f "$script" ] || return 0
    local en=0
    if [ -f "$CONF_DIR/battery_unlock.conf" ]; then
        en=$(grep '^enabled=' "$CONF_DIR/battery_unlock.conf" 2>/dev/null | head -n1 | cut -d'=' -f2)
    fi
    [ "$en" = "1" ] || return 0
    chmod 0755 "$script" 2>/dev/null
    sh "$script" apply >/dev/null 2>&1
    nexus_log "service" "WARN" "电池解容已应用（BAA 老化降压已禁用）"
}

start_charge() {
    local conf="$CONF_DIR/charge.conf"
    [ -f "$conf" ] || return 0
    local fast
    fast=$(read_switch "$conf" "0" "fast_charge")
    [ "$fast" = "1" ] || return 0
    local node=/sys/class/xm_power/charger/charger_thermal/wired_thermal_remove
    [ -w "$node" ] || return 0
    printf '1' > "$node" 2>/dev/null
    nexus_log "service" "WARN" "开机恢复亮屏快充（已解除有线温控降档）"
}

main() {
    # ── 启动横幅：用分隔线区分每次启动，便于从日志快速定位一次完整启动 ──
    nexus_log "service" "INFO" "=============================================="
    nexus_log "service" "INFO" "LuciferNexus模块启动 (LuciferNexus)"
    nexus_log "service" "INFO" "MODDIR: $MODDIR"
    local _love_ver=""
    _love_ver=$(grep "^version=" "$MODULE_PROP" 2>/dev/null | head -1 | cut -d'=' -f2 | tr -d '\r')
    [ -z "$_love_ver" ] && _love_ver=$(grep "^versionCode=" "$MODULE_PROP" 2>/dev/null | head -1 | cut -d'=' -f2 | tr -d '\r')
    [ -n "$_love_ver" ] && nexus_log "service" "INFO" "模块版本: $_love_ver"
    # 设备/SOC 概要
    local _soc_folder="8gen3"
    if [ -f "$MODDIR/scripts/soc_type.conf" ]; then
        _soc_folder=$(grep "^soc_folder=" "$MODDIR/scripts/soc_type.conf" 2>/dev/null | cut -d'=' -f2 | tr -d '\r')
        [ -z "$_soc_folder" ] && _soc_folder="8gen3"
    fi
    local _is_6c="否"
    if is_6core_8gen3 2>/dev/null; then _is_6c="是 (1+2+2+1)"; fi
    nexus_log "service" "INFO" "SOC 架构: $_soc_folder | 6 核变体: $_is_6c"
    nexus_log "service" "INFO" "=============================================="

    cleanup_old_logs
    cleanup_old_backups

    # 改动系统参数之前先记录原始状态（只记录一次）
    snapshot_save

    # eBPF 配置
    local EBPF_ENABLED="1"
    if [ -f "$MODDIR/ebpf_state" ]; then
        EBPF_ENABLED=$(cat "$MODDIR/ebpf_state" 2>/dev/null || echo "1")
    fi
    nexus_log "service" "INFO" "eBPF 状态: $([ "$EBPF_ENABLED" = "1" ] && echo "启用" || echo "禁用")"

    # 冲突模块检测（HP_8Elite_Sched / LOVEscene）
    detect_hp_sched_module

    # 1. nexus-core 线程调度
    TAKEOVER_SWITCH=$(read_switch "$MODDIR/scripts/takeover_love_scene.conf" "0" "takeover_switch")
    if ! is_feature_active nexus-core; then
        nexus_log "service" "INFO" "功能管理：nexus-core 线程调度已禁用/卸载，跳过"
    elif [ "$HP_SCHED_DETECTED" = "1" ]; then
        nexus_log "service" "INFO" "兼容模式：跳过 nexus-core 线程分配"
    elif [ "$TAKEOVER_SWITCH" = "1" ]; then
        nexus_log "service" "INFO" "接管第三方调度模式：跳过 nexus-core 线程分配"
    else
        launch_core "$EBPF_ENABLED"
    fi

    # 2. CPU 核心设置：把 max_cpus 同步到 min_cpus
    local cpu_sync_count=0
    for MAX_CPUS in /sys/devices/system/cpu/cpu*/core_ctl/max_cpus; do
        if [ -e "$MAX_CPUS" ]; then
            local max_val=$(cat "$MAX_CPUS" 2>/dev/null)
            local min_cpus_file="${MAX_CPUS%/*}/min_cpus"
            if [ -f "$min_cpus_file" ]; then
                local min_val=$(cat "$min_cpus_file" 2>/dev/null)
                if [ -n "$max_val" ] && [ -n "$min_val" ] && [ "$max_val" != "$min_val" ]; then
                    chmod a+w "$min_cpus_file" 2>/dev/null
                    echo "$max_val" > "$min_cpus_file" 2>/dev/null
                    chmod a-w "$min_cpus_file" 2>/dev/null
                    cpu_sync_count=$((cpu_sync_count + 1))
                fi
            fi
        fi
    done
    nexus_log "service" "OK" "CPU核心设置完成 (同步 $cpu_sync_count 个核心)"

    # 3. Scene 调度
    if ! is_feature_active scene; then
        nexus_log "service" "INFO" "功能管理：Scene 调度已禁用/卸载，跳过"
    elif [ "$HP_SCHED_DETECTED" = "1" ]; then
        nexus_log "service" "INFO" "兼容模式：跳过 Scene 同步，还原交由 HP_8Elite_Sched/LOVEscene 模块管控"
    else
        start_scene
    fi

    # 4. 游戏三倍速
    if [ -f "$MODDIR/scripts/game/game_speed_state" ]; then
        local gs_state=$(cat "$MODDIR/scripts/game/game_speed_state" 2>/dev/null)
        if [ "$gs_state" = "1" ] && [ -f "$MODDIR/scripts/game/game_on.sh" ]; then
            sh "$MODDIR/scripts/game/game_on.sh" >/dev/null 2>&1 &
            nexus_log "service" "OK" "游戏三倍速已启动 (state=$gs_state)"
        else
            nexus_log "service" "INFO" "游戏三倍速未启用 (state=${gs_state:-未知})"
        fi
    else
        nexus_log "service" "INFO" "游戏三倍速状态文件不存在"
    fi

    # 5. [已移除] 旧「循环次数修复」：写 fg 节点可能直通 NVM 不可逆，v5.9.2 起整块删除

    # 6. dex2oat 调优
    if ! is_feature_active dex2oat; then
        nexus_log "dex2oat" "INFO" "功能管理：dex2oat 微调已禁用/卸载，跳过"
    elif [ -f "$MODDIR/scripts/dex2oat/dex2oat_tune.sh" ] && [ -f "$MODDIR/system.prop" ]; then
        nexus_log "dex2oat" "INFO" "应用dex2oat配置..."
        sh "$MODDIR/scripts/dex2oat/dex2oat_tune.sh" apply >/dev/null 2>&1
        nexus_log "dex2oat" "OK" "dex2oat配置已应用"
    fi

    # 7. 动态温控 mvt
    if ! is_feature_active mvt; then
        nexus_log "service" "INFO" "功能管理：动态温控 MVT 已禁用/卸载，跳过"
    elif mvt_is_enabled; then
        launch_mvt
    else
        if [ ! -f "$MODDIR/scripts/thermal/mvt_thermal.sh" ]; then
            nexus_log "service" "WARN" "动态温控脚本不存在"
        elif [ ! -f "$MODDIR/scripts/thermal/thermal_config_mvt.conf" ]; then
            nexus_log "service" "WARN" "动态温控配置文件不存在"
        else
            nexus_log "service" "INFO" "动态温控未启用 (global_switch=$(grep '^global_switch=' "$MODDIR/scripts/thermal/thermal_config_mvt.conf" 2>/dev/null | cut -d'=' -f2))"
        fi
    fi

    # 8. 充电功耗后台记录（与动态温控功能开关同生命周期；页面关闭时仍持续记录）
    if is_feature_active mvt; then
        start_mvt_power_logger
    else
        nexus_log "service" "INFO" "功能管理：动态温控 MVT 已禁用/卸载，跳过充电功耗后台记录"
    fi

    # 9. ALKitro 缓存感知调度
    if ! is_feature_active nexus-cache; then
        nexus_log "service" "INFO" "功能管理：ALKitro 缓存感知调度已禁用/卸载，跳过"
    elif [ -f "$MODDIR/nexus-cache/nexus-cache" ]; then
        local cache_switch=$(read_switch "$MODDIR/scripts/cache_config.conf" "1" "cache_switch")
        if [ "$cache_switch" = "1" ]; then
            chmod 0755 "$MODDIR/nexus-cache/nexus-cache"
            (cd "$MODDIR/nexus-cache" && nohup ./nexus-cache >/dev/null 2>&1 &)
            nexus_log "service" "OK" "ALKitro 缓存感知调度已启动 (cache_switch=$cache_switch)"
        else
            nexus_log "service" "INFO" "ALKitro 缓存感知调度未启用 (cache_switch=$cache_switch)"
        fi
    else
        nexus_log "service" "WARN" "ALKitro 引擎不存在，跳过"
    fi

    # 10. 游戏帧率解锁（和平精英等）
    start_gamefps
    start_charge
    apply_baa_unlock
    start_gamefreq
    start_cloud

    # 11. UI 流畅度优化 (UIboots)
    start_uiboost

    # 12. 青山护眼 (小米节律护眼2.0/蓝光波形)
    start_qingshan

    # 13. 更新 module.prop 运行状态（收尾）
    update_module_prop
    nexus_log "service" "INFO" "module.prop 状态已更新"

    # ── 启动汇总报告：一次启动的关键生效配置与功能状态一览 ──
    local _scene_cfg="未同步"
    [ -f "$MODDIR/scripts/scene/.active_scene_config" ] && _scene_cfg=$(cat "$MODDIR/scripts/scene/.active_scene_config" 2>/dev/null | tr -d ' ')
    local _core_cfg="未知"
    [ -f "$CONF_DIR/applist_active.conf" ] && _core_cfg=$(cat "$CONF_DIR/applist_active.conf" 2>/dev/null | tr -d ' ')
    [ -z "$_core_cfg" ] && [ -f "$MODDIR/applist_active.conf" ] && _core_cfg=$(cat "$MODDIR/applist_active.conf" 2>/dev/null | tr -d ' ')
    [ -z "$_core_cfg" ] && _core_cfg="$CONFIG_FILE"
    nexus_log "service" "INFO" "──── 启动汇总 ────"
    nexus_log "service" "INFO" "生效 Scene 配置: $_scene_cfg"
    nexus_log "service" "INFO" "生效 线程配置: $_core_cfg"
    nexus_log "service" "INFO" "功能状态: nexus-core=$(is_feature_active nexus-core && echo 启用 || echo 禁用) | Scene=$(is_feature_active scene && echo 启用 || echo 禁用) | MVT=$(is_feature_active mvt && echo 启用 || echo 禁用) | ALKitro=$(is_feature_active nexus-cache && echo 启用 || echo 禁用) | dex2oat=$(is_feature_active dex2oat && echo 启用 || echo 禁用)"
    [ "$HP_SCHED_DETECTED" = "1" ] && nexus_log "service" "WARN" "兼容模式已开启 (检测到冲突调度模块)"
    nexus_log "service" "OK" "模块服务初始化完成"

    # ===================== 看门狗循环（常驻，每 60s） =====================
    while true; do
        sleep 60
        # 单次轮询异常不影响整体循环存活；错误交由 nexus_log 统一记录
        {
            nexus_log "service" "DEBUG" "看门狗轮询开始"
            update_module_prop
            is_feature_active mvt && { watchdog_mvt; watchdog_mvt_power_logger; }
            is_feature_active nexus-cache && watchdog_nexus-cache
            watchdog_uiboost
            watchdog_gamefps
            watchdog_gamefreq
            watchdog_qingshan
            is_feature_active nexus-core && watchdog_core
            nexus_log "service" "DEBUG" "看门狗轮询结束"
        } 2>/dev/null || true
    done &
}

wait_sys_boot_completed
cd "$MODDIR" 2>/dev/null || true

# 提前加载辅助函数（is_6core_8gen3 等），供启动横幅与全局流程使用
if [ -f "$MODDIR/scripts/scene/util_func.sh" ]; then
    . "$MODDIR/scripts/scene/util_func.sh" 2>/dev/null || true
fi

main
