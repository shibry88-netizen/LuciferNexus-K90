#!/system/bin/sh
# 动态温控 MVT 引擎（已移入 scripts/thermal/）
case "$0" in
    */*) SCRIPT_DIR=$(cd "${0%/*}" 2>/dev/null && pwd) ;;
    *)   SCRIPT_DIR=$(pwd) ;;
esac
MODDIR=${SCRIPT_DIR%/*/*}
SYSFS="${SYSFS:-/sys}"
CONFIG_FILE="$MODDIR/scripts/thermal/thermal_config_mvt.conf"
LOG_FILE="$MODDIR/log/mvt.log"
THERMAL_DIR="/data/vendor/thermal/config"
PID_FILE="$MODDIR/mvt_thermal.pid"
# 温控墙触发标记文件（存在 = 当前处于温度墙触发状态，用于避免重复弹通知）
WALL_HIT_FILE="$MODDIR/mvt_wall_hit"
# 标记当前旁路由「温度墙触发」联动开启（区别于手动/旁路温度阈值触发），用于温度回落后自动回收
WALL_BYPASS_FILE="$MODDIR/mvt_wall_bypass"
# 与「游戏定频」的仲裁：
#   freq_owner 记录定频守护的 PID（存活则视为它独占频率节点）
#   freq_cap.conf 是温控投递过去的频率上限，由定频引擎取 min 后生效
DATA_DIR="/data/adb/LuciferNexus"
FREQ_OWNER_FILE="$DATA_DIR/state/freq_owner"
FREQ_CAP_FILE="$DATA_DIR/state/freq_cap.conf"
# 原始温控配置快照（与 service.sh / ctl.sh 共用同一份 backup 目录）
BACKUP_DIR="$DATA_DIR/backup"
THERMAL_ORIG="$BACKUP_DIR/thermal-normal.conf.orig"

# 返回定频守护 PID；没有或不存活返回空
freq_owner_pid() {
    [ -f "$FREQ_OWNER_FILE" ] || return 0
    _fo_p=$(cat "$FREQ_OWNER_FILE" 2>/dev/null)
    case "$_fo_p" in ''|*[!0-9]*) return 0 ;; esac
    [ -d "/proc/$_fo_p" ] || return 0
    printf '%s' "$_fo_p"
}

# 把本档位的上限投递给定频引擎（内容不变则不写，避免每 3 秒刷盘）
# 用法: write_freq_cap <prime%> <perf%> <gpu%>
write_freq_cap() {
    [ -n "$(freq_owner_pid)" ] || return 0
    _fc_cur=$(cat "$FREQ_CAP_FILE" 2>/dev/null)
    _fc_new="cpu_prime=$1
cpu_perf=$2
gpu=$3"
    [ "$_fc_cur" = "$_fc_new" ] && return 0
    mkdir -p "${FREQ_CAP_FILE%/*}" 2>/dev/null
    printf '%s\n' "$_fc_new" > "$FREQ_CAP_FILE" 2>/dev/null
    mvt_log "INFO 频率由游戏定频接管，投递温控上限 prime=$1% perf=$2% gpu=$3%"
}

mvt_log() {
    local level="${1:-INFO}"
    local msg="$2"
    [ -z "$msg" ] && level="INFO" && msg="$1"
    mkdir -p "$MODDIR/log" 2>/dev/null
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $msg" >> "$LOG_FILE" 2>/dev/null
    local lines=$(wc -l < "$LOG_FILE" 2>/dev/null || echo "0")
    if [ "$lines" -gt 200 ] 2>/dev/null; then
        tail -100 "$LOG_FILE" > "${LOG_FILE}.tmp" 2>/dev/null
        mv "${LOG_FILE}.tmp" "$LOG_FILE" 2>/dev/null
    fi
}

# 运行期系统通知（与 service.sh show_toast 一致的风格，降级静默）
# 用法: send_mvt_notify <标题> <内容> [通知ID]
# 通知ID 用于区分不同事件（相同 ID 的通知会互相覆盖），默认 mvt_bypass
send_mvt_notify() {
    local title="$1"
    local text="$2"
    local tag="${3:-mvt_bypass}"
    command -v cmd >/dev/null 2>&1 && \
        cmd notification post "LuciferNexus" "$tag" "$title" "$text" >/dev/null 2>&1 || true
}

# 平台温度墙：安装期只保留当前平台的 conf，用它覆盖全局默认值。
# 不同 SoC 发热差异大（888 与 8 Elite 不是一个量级），统一 48/46/44
# 对老平台等于没有温控。读不到就退回全局配置。
PLATFORM_WALL=""
_load_platform_wall() {
    local sid="" pf="" w="" pcnt=""
    if [ -f "$DATA_DIR/config/device.conf" ]; then
        sid=$(grep '^SOC_ID=' "$DATA_DIR/config/device.conf" 2>/dev/null | head -n1 | cut -d'=' -f2)
    fi
    # 与 ctl.sh / service.sh 同一套规则：device.conf 不可信时回落 getprop。
    # 温度墙按平台差异很大（888 是 44/44/42/40/38/36，全局默认是 48/48/46/44/42/40），
    # 读不到就退回全局，等于让老平台高 4℃ 运行。
    if [ -z "$sid" ] || [ "$sid" = "unknown" ]; then
        sid=$(getprop ro.soc.model 2>/dev/null | tr 'A-Z' 'a-z')
        sid="${sid%%-*}"
    fi
    [ -n "$sid" ] && [ "$sid" != "unknown" ] || return 0
    pf="$MODDIR/scripts/platform/${sid}.conf"
    if [ ! -f "$pf" ]; then
        # 只在目录恰好剩一份时兜底，多份时 head -1 会取到别的平台。
        pcnt=$(ls "$MODDIR"/scripts/platform/*.conf 2>/dev/null | wc -l)
        if [ "$pcnt" = "1" ]; then
            pf=$(ls "$MODDIR"/scripts/platform/*.conf 2>/dev/null | head -n1)
        else
            return 0
        fi
    fi
    w=$(grep '^THERMAL_WALL=' "$pf" 2>/dev/null | head -n1 | cut -d'=' -f2-)
    [ -n "$w" ] && PLATFORM_WALL="$w"
}
_load_platform_wall

read_config() {
    local key="$1"
    local default="$2"
    # 平台温度墙优先于全局默认
    if [ "$key" = "thermal_temp_wall" ] && [ -n "$PLATFORM_WALL" ]; then
        echo "$PLATFORM_WALL"
        return
    fi
    if [ -f "$CONFIG_FILE" ]; then
        local value=$(grep "^${key}=" "$CONFIG_FILE" 2>/dev/null | head -1 | cut -d'=' -f2-)
        if [ -n "$value" ]; then
            echo "$value"
            return
        fi
    fi
    echo "$default"
}

get_battery_info() {
    battery_level=$(cat ${SYSFS}/class/power_supply/battery/capacity 2>/dev/null || echo "50")
    battery_temp=$(cat ${SYSFS}/class/power_supply/battery/temp 2>/dev/null || echo "250")
    battery_temp=$((battery_temp / 10))
    is_charging=$(cat ${SYSFS}/class/power_supply/battery/status 2>/dev/null || echo "Discharging")
}

get_foreground_app() {
    foreground_app=""
    foreground_app=$(dumpsys window windows 2>/dev/null | grep "mCurrentFocus" | head -1 | sed 's/.*{[^ ]* [^ ]* \([^\/}]*\).*/\1/' 2>/dev/null) || true
}

is_game_app() {
    local app_list=$(read_config "app_list" "")
    if [ -z "$app_list" ]; then
        echo "0"
        return
    fi
    echo "$app_list" | tr '|' '\n' | grep -q "^${foreground_app}$" 2>/dev/null
    if [ $? -eq 0 ]; then
        echo "1"
    else
        echo "0"
    fi
}

# ===================== 四档性能策略（K90 / 骁龙 8 Elite 专用） =====================
# 每档同时控制三件事：CPU 各簇频率上限、GPU 频率上限、温度墙。
# 档位映射的厂商温控文件目录（1 最宽松 … 5 最严格）与档位语义一致，确保「档位」真的改变行为。
profile_dir_of() {
    case "$1" in
        eco)     echo 5 ;;
        balance) echo 3 ;;
        perf)    echo 2 ;;
        max)     echo 1 ;;
        *)       echo 3 ;;
    esac
}

# CPU 频率上限百分比（相对 cpuinfo_max_freq）
profile_cpu_pct_of() {
    case "$1" in
        eco)     echo "50 55" ;;   # Prime 簇 / 其余簇（8 Elite 无小核）
        balance) echo "70 75" ;;
        perf)    echo "100 100" ;;
        max)     echo "100 100" ;;
        *)       echo "70 75" ;;
    esac
}

# GPU 频率上限百分比
profile_gpu_pct_of() {
    case "$1" in
        eco)     echo 45 ;;
        balance) echo 70 ;;
        perf)    echo 100 ;;
        max)     echo 100 ;;
        *)       echo 70 ;;
    esac
}

# 温度墙（℃），0 = 不限制
profile_wall_of() {
    case "$1" in
        eco)     echo 40 ;;
        balance) echo 44 ;;
        perf)    echo 48 ;;
        max)     echo 0 ;;
        *)       echo 44 ;;
    esac
}

profile_label_of() {
    case "$1" in
        eco)     echo "省电" ;;
        balance) echo "平衡" ;;
        perf)    echo "高性能" ;;
        max)     echo "极致" ;;
        *)       echo "平衡" ;;
    esac
}

# 从可用频率表里挑「不超过 target 的最高频率」，避免写入不存在的频点被内核拒绝
nearest_freq() {
    _nf_avail="$1"; _nf_target="$2"; _nf_best="0"
    for _nf_f in $_nf_avail; do
        case "$_nf_f" in ''|*[!0-9]*) continue ;; esac
        if [ "$_nf_f" -le "$_nf_target" ] 2>/dev/null && [ "$_nf_f" -gt "$_nf_best" ] 2>/dev/null; then
            _nf_best=$_nf_f
        fi
    done
    echo "$_nf_best"
}

# 写 CPU 各簇上限。
# 簇角色按 cpuinfo_max_freq 判定，不按 policy 编号：8 Elite 是 2×4.32G + 6×3.53G，
# 没有小核，把第一簇当小核砍会把两个超大核压到一半以下。
# 定频引擎接管期间不写节点，只投递上限给 freq_cap.conf，由它取 min 后生效。
apply_cpu_limits() {
    _ap="$1"
    _pcts=$(profile_cpu_pct_of "$_ap")
    _pct_prime=$(echo "$_pcts" | awk '{print $1}')
    _pct_perf=$(echo "$_pcts" | awk '{print $2}')

    # 先找 prime 簇（cpuinfo_max_freq 最大者），决定每簇用哪个百分比
    _prime_pol=""
    _prime_max=0
    for _pol in ${SYSFS}/devices/system/cpu/cpufreq/policy*; do
        [ -d "$_pol" ] || continue
        _mx=$(cat "$_pol/cpuinfo_max_freq" 2>/dev/null)
        case "$_mx" in ''|*[!0-9]*) continue ;; esac
        if [ "$_mx" -gt "$_prime_max" ] 2>/dev/null; then
            _prime_max=$_mx
            _prime_pol=$_pol
        fi
    done

    if [ -n "$(freq_owner_pid)" ]; then
        write_freq_cap "$_pct_prime" "$_pct_perf" "$(profile_gpu_pct_of "$_ap")"
        return 0
    fi

    for _pol in ${SYSFS}/devices/system/cpu/cpufreq/policy*; do
        [ -d "$_pol" ] || continue
        _max=$(cat "$_pol/cpuinfo_max_freq" 2>/dev/null)
        case "$_max" in ''|*[!0-9]*) continue ;; esac
        if [ "$_pol" = "$_prime_pol" ]; then _pct=$_pct_prime; else _pct=$_pct_perf; fi
        _target=$(( _max * _pct / 100 ))
        _avail=$(cat "$_pol/scaling_available_frequencies" 2>/dev/null)
        if [ -n "$_avail" ]; then
            _f=$(nearest_freq "$_avail" "$_target")
        else
            _f=$_target
        fi
        [ -z "$_f" ] || [ "$_f" = "0" ] && _f=$_target
        echo "$_f" > "$_pol/scaling_max_freq" 2>/dev/null || true
    done
}

# 写 GPU 频率上限（Adreno devfreq），失败静默（不同内核节点不同）
apply_gpu_limits() {
    _gp="$1"
    _pct=$(profile_gpu_pct_of "$_gp")
    # 定频接管期间同样不碰节点，上限已由 apply_cpu_limits 连同 GPU 一起投递
    [ -n "$(freq_owner_pid)" ] && return 0
    for _dev in ${SYSFS}/class/kgsl/kgsl-3d0/devfreq ${SYSFS}/class/devfreq/*gpu*; do
        [ -d "$_dev" ] || continue
        _avail=$(cat "$_dev/available_frequencies" 2>/dev/null)
        _cur_max=$(cat "$_dev/max_freq" 2>/dev/null)
        _hw_max=""
        for _f in $_avail; do
            case "$_f" in ''|*[!0-9]*) continue ;; esac
            [ "$_f" -gt "${_hw_max:-0}" ] 2>/dev/null && _hw_max=$_f
        done
        [ -z "$_hw_max" ] && _hw_max=$_cur_max
        case "$_hw_max" in ''|*[!0-9]*) continue ;; esac
        _target=$(( _hw_max * _pct / 100 ))
        _f=$(nearest_freq "$_avail" "$_target")
        [ -z "$_f" ] || [ "$_f" = "0" ] && _f=$_target
        if [ "$_pct" = "100" ]; then
            echo "$_hw_max" > "$_dev/max_freq" 2>/dev/null || true
        else
            echo "$_f" > "$_dev/max_freq" 2>/dev/null || true
        fi
        # 极致档：GPU 走 performance 并锁频；其余档恢复默认 governor
        if [ "$_gp" = "max" ]; then
            echo performance > "$_dev/governor" 2>/dev/null || true
        else
            echo simple_ondemand > "$_dev/governor" 2>/dev/null || true
        fi
    done
    # 同步写 pwrlevel 档位号：部分内核只认档位不认 devfreq 频率，
    # 且 WebUI 统一按 pwrlevel 读数，不写会出现「界面显示满频、实际被限」的错觉。
    _kgsl="${SYSFS}/class/kgsl/kgsl-3d0"
    if [ -f "$_kgsl/num_pwrlevels" ] && [ -f "$_kgsl/max_pwrlevel" ]; then
        _n=$(cat "$_kgsl/num_pwrlevels" 2>/dev/null)
        case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
        if [ "$_n" -gt 1 ] 2>/dev/null; then
            _lvl=$(( (100 - _pct) * (_n - 1) / 100 ))
            [ "$_lvl" -lt 0 ] && _lvl=0
            [ "$_lvl" -ge "$_n" ] && _lvl=$((_n - 1))
            echo "$_lvl" > "$_kgsl/max_pwrlevel" 2>/dev/null || true
        fi
    fi
    # Adreno 传统节点兜底
    if [ -f ${SYSFS}/class/kgsl/kgsl-3d0/max_gpu_freq ]; then
        _hw_max=$(cat ${SYSFS}/class/kgsl/kgsl-3d0/max_pwrlevel 2>/dev/null)
        _maxf=$(cat ${SYSFS}/class/kgsl/kgsl-3d0/devfreq/max_freq 2>/dev/null)
        if [ -n "$_maxf" ] && [ "$_pct" != "100" ]; then
            echo $(( _maxf * _pct / 100 )) > ${SYSFS}/class/kgsl/kgsl-3d0/max_gpu_freq 2>/dev/null || true
        fi
    fi
    # 极致档解除 GPU 空闲降频限制，其余档还原
    if [ -f ${SYSFS}/class/kgsl/kgsl-3d0/force_clk_on ]; then
        if [ "$_gp" = "max" ]; then
            echo 1 > ${SYSFS}/class/kgsl/kgsl-3d0/force_clk_on 2>/dev/null || true
        else
            echo 0 > ${SYSFS}/class/kgsl/kgsl-3d0/force_clk_on 2>/dev/null || true
        fi
    fi
    return 0
}

# 应用整套档位策略（CPU + GPU + 厂商温控文件 + 温度墙）
apply_profile() {
    local prof="$1"
    local dir=$(profile_dir_of "$prof")
    local wall=$(profile_wall_of "$prof")

    apply_cpu_limits "$prof"
    apply_gpu_limits "$prof"

    # 厂商温控策略文件：档位越激进用越宽松的配置
    if [ -f "$SCRIPT_DIR/$dir/thermal-scene.conf" ]; then
        mkdir -p "$THERMAL_DIR" 2>/dev/null
        chown -R root:system "$THERMAL_DIR" 2>/dev/null
        chcon -R u:object_r:thermal_data_file:s0 "$THERMAL_DIR" 2>/dev/null
        thermal_snapshot
        cp -f "$SCRIPT_DIR/$dir/thermal-scene.conf" "$THERMAL_DIR/thermal-normal.conf" 2>/dev/null
    fi

    apply_temp_wall_state "$wall"
    echo "$prof" > "$MODDIR/.thermal_profile_applied" 2>/dev/null
    mvt_log "INFO 应用档位[$(profile_label_of "$prof")] CPU上限=$(profile_cpu_pct_of "$prof" | tr ' ' '/')% GPU上限=$(profile_gpu_pct_of "$prof")% 温度墙=${wall}℃ 温控文件=$dir"
}

current_profile() {
    local p=$(read_config "thermal_profile" "balance")
    case "$p" in
        eco|balance|perf|max) echo "$p" ;;
        *) echo "balance" ;;
    esac
}

apply_thermal() {
    local scene="$1"
    # 四档策略优先：配置了 thermal_profile 就按档位执行，忽略旧的 1~5 数字档位
    if grep -q '^thermal_profile=' "$CONFIG_FILE" 2>/dev/null; then
        local prof=$(current_profile)
        # 旁路场景仍走专用温控文件，但保留档位的 CPU/GPU 上限与温度墙
        if [ "$scene" = "bypass" ] && [ -f "$SCRIPT_DIR/t_bypass_1" ]; then
            thermal_snapshot
            cp -f "$SCRIPT_DIR/t_bypass_1" "$THERMAL_DIR/thermal-normal.conf" 2>/dev/null
            apply_cpu_limits "$prof"
            apply_gpu_limits "$prof"
            apply_temp_wall_state "$(profile_wall_of "$prof")"
            echo "$prof" > "$MODDIR/.thermal_profile_applied" 2>/dev/null
        else
            apply_profile "$prof"
        fi
        return
    fi

    local thermal_level=$(read_config "thermal_scene" "1 1")
    local screen_state="0"
    
    if [ -f ${SYSFS}/class/backlight/panel0-backlight/brightness ]; then
        local brightness=$(cat ${SYSFS}/class/backlight/panel0-backlight/brightness 2>/dev/null || echo "0")
        [ "$brightness" -gt 0 ] 2>/dev/null && screen_state="1"
    fi
    
    local level
    if [ "$screen_state" = "1" ]; then
        level=$(echo "$thermal_level" | awk '{print $1}')
    else
        level=$(echo "$thermal_level" | awk '{print $2}')
    fi
    
    local time_config=$(read_config "thermal_scene_time" "0 0 0")
    local start_time=$(echo "$time_config" | awk '{print $1}')
    local end_time=$(echo "$time_config" | awk '{print $2}')
    local time_level=$(echo "$time_config" | awk '{print $3}')
    local current_hour=$(date +%H)
    
    if [ "$start_time" != "$end_time" ] && [ "$time_level" != "0" ]; then
        if [ "$start_time" -lt "$end_time" ] 2>/dev/null; then
            if [ "$current_hour" -ge "$start_time" ] && [ "$current_hour" -lt "$end_time" ] 2>/dev/null; then
                level="$time_level"
            fi
        else
            if [ "$current_hour" -ge "$start_time" ] || [ "$current_hour" -lt "$end_time" ] 2>/dev/null; then
                level="$time_level"
            fi
        fi
    fi
    
    mkdir -p "$THERMAL_DIR" 2>/dev/null
    chown -R root:system "$THERMAL_DIR" 2>/dev/null
    chcon -R u:object_r:thermal_data_file:s0 "$THERMAL_DIR" 2>/dev/null

    # 自定义档位：按用户参数调节 cpu_limits / temp_state，绕过厂商档位文件
    if [ "$level" = "custom" ]; then
        apply_custom_thermal "$scene"
        return
    fi

    local thermal_file=""
    if [ "$scene" = "bypass" ]; then
        thermal_file="$SCRIPT_DIR/t_bypass_1"
    else
        # 钳制目录上限为 5（thermal/ 仅含 1~5 目录）：档位 5 映射到目录 5
        local thermal_dir=$((level + 1))
        if [ "$thermal_dir" -gt 5 ] 2>/dev/null; then
            thermal_dir=5
        fi
        if [ "$thermal_dir" -lt 1 ] 2>/dev/null; then
            thermal_dir=1
        fi
        thermal_file="$SCRIPT_DIR/$thermal_dir/thermal-scene.conf"
    fi

    if [ -f "$thermal_file" ]; then
        thermal_snapshot
        cp -f "$thermal_file" "$THERMAL_DIR/thermal-normal.conf" 2>/dev/null
        mvt_log "INFO 应用温控: 档位$level 场景:$scene 文件:$(basename "$thermal_file")"
    else
        mvt_log "WARN 温控文件不存在: $thermal_file"
    fi

    # 按档位温度墙写 temp_state（与充电统计红线一致）
    # thermal_temp_wall 索引 0~5 对应 档位0~档位5；0 表示该档不限温度墙
    local wall_map=$(read_config "thermal_temp_wall" "48 48 46 44 42 40")
    local wall=$(echo "$wall_map" | awk -v i="$level" '{ if (i>=0 && i<=5) print $i+1; else print 0 }')
    case "$wall" in ''|*[!0-9]*) wall=0 ;; esac
    apply_temp_wall_state "$wall"
}

# 将温度墙写入 kernel thermal_message/temp_state（毫摄氏度，0=不限制）
# 该温度墙即"充电/温度上限"：达到后系统主动降频控温，与图表红线、温度旁路阈值语义一致
apply_temp_wall_state() {
    local wall_c="$1"
    case "$wall_c" in ''|*[!0-9]*) wall_c=0 ;; esac
    local t_message=${SYSFS}/class/thermal/thermal_message
    [ "$wall_c" -gt 110 ] 2>/dev/null && wall_c=110
    if [ -f "$t_message/temp_state" ]; then
        if [ "$wall_c" -gt 0 ] 2>/dev/null; then
            echo "$((wall_c * 1000))" > "$t_message/temp_state" 2>/dev/null
        else
            echo "0" > "$t_message/temp_state" 2>/dev/null
        fi
    fi
}

# 计算「当前生效的温度墙」(℃)，0 表示不限制
# 与 apply_thermal / apply_custom_thermal 写入 temp_state 的取值规则保持一致：
#   普通档位 → thermal_temp_wall 按档位索引取值；自定义档位 → custom_temp_wall
# 供主循环判断是否已触发温度墙并发送通知。
current_temp_wall() {
    local thermal_level=$(read_config "thermal_scene" "1 1")
    local screen_state="0"

    if [ -f ${SYSFS}/class/backlight/panel0-backlight/brightness ]; then
        local brightness=$(cat ${SYSFS}/class/backlight/panel0-backlight/brightness 2>/dev/null || echo "0")
        [ "$brightness" -gt 0 ] 2>/dev/null && screen_state="1"
    fi

    local level
    if [ "$screen_state" = "1" ]; then
        level=$(echo "$thermal_level" | awk '{print $1}')
    else
        level=$(echo "$thermal_level" | awk '{print $2}')
    fi

    local wall=0
    if [ "$level" = "custom" ]; then
        wall=$(read_config "custom_temp_wall" "0")
    else
        local wall_map=$(read_config "thermal_temp_wall" "48 48 46 44 42 40")
        wall=$(echo "$wall_map" | awk -v i="$level" '{ if (i>=0 && i<=5) print $i+1; else print 0 }')
    fi
    case "$wall" in ''|*[!0-9]*) wall=0 ;; esac
    echo "$wall"
}

# 自定义档位：解除厂商严格温控后，仅按用户设定的温度墙写 temp_state
# 说明：自定义档位以"温度限制"为核心（参考 MIUI 动态温控：温度旁路>手动旁路>电量旁路>游戏旁路，
#       温度墙即"充电温度墙"），不设频率上限（避免与"温度墙"语义冲突）
# 参数: $1=场景(用于日志)
apply_custom_thermal() {
    local scene="$1"
    # 先写入最宽松档（目录1）解除厂商默认严格温控，作为自定义基础
    if [ -f "$SCRIPT_DIR/1/thermal-scene.conf" ]; then
        thermal_snapshot
        cp -f "$SCRIPT_DIR/1/thermal-scene.conf" "$THERMAL_DIR/thermal-normal.conf" 2>/dev/null
    fi

    local temp_wall=$(read_config "custom_temp_wall" "0")   # 单位:℃，0=不限
    case "$temp_wall" in
        ''|*[!0-9]*) temp_wall=0 ;;
    esac
    [ "$temp_wall" -gt 110 ] 2>/dev/null && temp_wall=110

    # temp_state 单位毫摄氏度，0 表示不限制
    apply_temp_wall_state "$temp_wall"

    mvt_log "INFO 应用自定义温控(温度墙): 温度墙${temp_wall}℃ 场景:$scene"
}

# 判断 thermal-normal.conf 是不是模块自己写进去的。
# 某些 ROM 出厂没有这个文件：首次开机 service 的 snapshot_save 看不到它，
# 模块写入后（开机即充电 / 旁路 / 游戏场景第一轮就会 apply），本脚本会在
# restore_default_thermal 之前先调 thermal_snapshot，把模块自己的配置
# 错当"原厂配置"存成 orig。之后 restore/卸载会把它写回去 —— 反向污染。
thermal_conf_is_ours() {
    _tc="$1"
    for _m in "$SCRIPT_DIR"/*/thermal-scene.conf "$SCRIPT_DIR"/t_bypass_1; do
        [ -f "$_m" ] || continue
        cmp -s "$_m" "$_tc" 2>/dev/null && return 0
    done
    return 1
}

# 覆盖 thermal-normal.conf 之前先留一份原文件，只留一次。
# service.sh 的 snapshot_save 也会做同样的事（开机早期），此处兜底：
# 万一快照没跑成（用户直接调本脚本、或 service 阶段异常），覆盖前仍有一道保险。
thermal_snapshot() {
    [ -f "$THERMAL_ORIG" ] && return 0
    [ -f "$THERMAL_DIR/thermal-normal.conf" ] || return 0
    # 内容就是模块自带的某个档位配置 → 不是原厂，不能当快照存
    if thermal_conf_is_ours "$THERMAL_DIR/thermal-normal.conf"; then
        mvt_log "INFO 跳过温控快照：内容是模块自己写入的，不是原厂配置"
        return 0
    fi
    mkdir -p "$BACKUP_DIR" 2>/dev/null || return 1
    # 先写临时文件再改名，防止 cp 中途被杀留下半截 orig 被当成原样
    if cp -f "$THERMAL_DIR/thermal-normal.conf" "$THERMAL_ORIG.tmp" 2>/dev/null &&
       mv -f "$THERMAL_ORIG.tmp" "$THERMAL_ORIG" 2>/dev/null; then
        mvt_log "INFO 已快照原始温控配置 → $THERMAL_ORIG"
        return 0
    fi
    rm -f "$THERMAL_ORIG.tmp" 2>/dev/null
    mvt_log "WARN 原始温控配置快照失败，仍继续（覆盖后原文件将不可恢复）"
    return 1
}

restore_default_thermal() {
    # 有快照 → 还原原文件（不是删）。删掉只会回落到 /vendor/etc 的出厂配置，
    # 但原主（用户/其他温控模块）放在这里的自定义配置就永久丢了。
    if [ -f "$THERMAL_ORIG" ]; then
        # 已经是原样就不重复写盘：本函数在主循环里每 3 秒可能被调用一次
        if [ -f "$THERMAL_DIR/thermal-normal.conf" ] &&
           cmp -s "$THERMAL_ORIG" "$THERMAL_DIR/thermal-normal.conf" 2>/dev/null; then
            return 0
        fi
        mkdir -p "$THERMAL_DIR" 2>/dev/null
        if cp -f "$THERMAL_ORIG" "$THERMAL_DIR/thermal-normal.conf" 2>/dev/null; then
            mvt_log "INFO 已从快照还原原始温控配置"
            return 0
        fi
        mvt_log "WARN 快照还原失败，保留当前配置不动（快照仍在 $THERMAL_ORIG）"
        return 1
    fi
    # 无快照 = 原本就没有这个文件，移除模块写入的即回到系统默认
    if [ -f "$THERMAL_DIR/thermal-normal.conf" ]; then
        rm -f "$THERMAL_DIR/thermal-normal.conf" 2>/dev/null
        mvt_log "INFO 恢复默认温控（无原始快照，移除模块写入的配置）"
    fi
}

main() {
    local global_switch=$(read_config "global_switch" "0")
    local thermal_scene=$(read_config "thermal_scene" "1 1")
    local thermal_charge=$(read_config "thermal_charge" "1")
    local thermal_app=$(read_config "thermal_app" "1")
    mvt_log "INFO 温控服务启动"
    mvt_log "INFO global_switch=$global_switch thermal_scene=$thermal_scene charge=$thermal_charge app=$thermal_app"

    # 防止进程被系统低内存回收
    renice -n -10 -p $$ 2>/dev/null || true
    echo -1000 > /proc/$$/oom_score_adj 2>/dev/null || true

    # 检查是否已有实例运行（用 /proc/<pid> 判断，避免非 root 时 kill -0 权限误判）
    if [ -f "$PID_FILE" ]; then
        local old_pid=$(cat "$PID_FILE" 2>/dev/null)
        if [ -n "$old_pid" ] && [ -d "/proc/$old_pid" ]; then
            mvt_log "WARN 已有实例运行 PID=$old_pid，退出"
            return
        fi
        rm -f "$PID_FILE"
    fi

    # 写入PID文件
    echo $$ > "$PID_FILE"

    # 清理函数
    cleanup() {
        rm -f "$PID_FILE"
        restore_default_thermal
        mvt_log "INFO 温控服务停止"
        exit 0
    }
    # 仅捕获 TERM/INT 做清理退出。
    # 注意：不要捕获 HUP。本进程由 service.sh 以 nohup 方式拉起，当 service.sh
    # 自身退出时会向子进程发送 SIGHUP；若在此捕获 HUP 并执行 cleanup 退出，会
    # 导致服务刚启动就被父 shell 退出信号杀掉，表现为「PID 闪一下又变未运行」的
    # 重启死循环。nohup 已默认忽略 SIGHUP，故这里不处理 HUP 即可常驻运行。
    trap cleanup TERM INT

    if [ "$global_switch" != "1" ]; then
        mvt_log "INFO 温控已关闭 (global_switch=0)"
        rm -f "$PID_FILE"
        return
    fi
    
    local current_log=$(read_config "current_txt" "0")
    
    while true; do
        global_switch=$(read_config "global_switch" "0")
        if [ "$global_switch" != "1" ]; then
            restore_default_thermal
            # 关闭温控时把 CPU/GPU 上限与温度墙一并还原为系统默认
            if [ -f "$MODDIR/.thermal_profile_applied" ]; then
                apply_cpu_limits perf
                apply_gpu_limits perf
                apply_temp_wall_state 0
                rm -f "$MODDIR/.thermal_profile_applied" 2>/dev/null
                mvt_log "INFO 温控已关闭: 还原 CPU/GPU 频率上限与温度墙"
            fi
            # 清除温度墙触发标记，避免关闭期间残留导致重新开启后不再通知
            rm -f "$WALL_HIT_FILE" 2>/dev/null
            # 若旁路是温度墙联动开启的，关闭温控时一并回收，避免残留旁路状态
            if [ -f "$WALL_BYPASS_FILE" ]; then
                disable_bypass >/dev/null 2>&1
                rm -f "$WALL_BYPASS_FILE" 2>/dev/null
                mvt_log "INFO 温控已关闭: 回收温度墙联动开启的旁路供电"
            fi
            sleep 10
            continue
        fi
        
        local thermal_charge=$(read_config "thermal_charge" "1")
        local thermal_app=$(read_config "thermal_app" "1")
        local thermal_scene=$(read_config "thermal_scene" "1 1")

        get_battery_info
        get_foreground_app
        local is_game=$(is_game_app)

        # ===== 温度旁路：达到开启温度自动开旁路，低于关闭温度自动退旁路（仅充电时）=====
        # bypass_supply_temp = "开启温度 关闭温度"（摄氏度），用双阈值做迟滞，避免边界抖动
        local bypass_temp_cfg=$(read_config "bypass_supply_temp" "0 0")
        local bypass_on_temp=$(echo "$bypass_temp_cfg" | awk '{print $1}')
        local bypass_off_temp=$(echo "$bypass_temp_cfg" | awk '{print $2}')
        case "$bypass_on_temp" in ''|*[!0-9]*) bypass_on_temp=0 ;; esac
        case "$bypass_off_temp" in ''|*[!0-9]*) bypass_off_temp=0 ;; esac
        local bypass_already=$( [ -f "$BYPASS_STATUS_FILE" ] && echo 1 || echo 0 )
        local bypass_auto_on=$( [ -f "$BYPASS_AUTO_FILE" ] && echo 1 || echo 0 )

        if [ "$is_charging" = "Charging" ] && [ "$bypass_on_temp" -gt 0 ] 2>/dev/null; then
            # 达到开启温度且未处于旁路 → 自动开启旁路供电
            if [ "$battery_temp" -ge "$bypass_on_temp" ] 2>/dev/null && [ "$bypass_already" = "0" ]; then
                enable_bypass >/dev/null 2>&1
                touch "$BYPASS_AUTO_FILE" 2>/dev/null
                send_mvt_notify "旁路供电已开启" "电池温度达到 ${bypass_on_temp}°C，已自动开启旁路供电"
                mvt_log "INFO 温度旁路触发开启: 已开启旁路 (温度${battery_temp}°C >= 旁路开启${bypass_on_temp}°C 电量=${battery_level}% 当前温度墙=$(current_temp_wall)°C)"
                bypass_already=1
                bypass_auto_on=1
            fi
            # 已处于温度自动旁路且温度回落到关闭温度以下 → 自动退出旁路供电
            if [ "$bypass_auto_on" = "1" ] && [ "$bypass_already" = "1" ] \
               && [ "$bypass_off_temp" -gt 0 ] 2>/dev/null \
               && [ "$battery_temp" -le "$bypass_off_temp" ] 2>/dev/null; then
                disable_bypass >/dev/null 2>&1
                rm -f "$BYPASS_AUTO_FILE" 2>/dev/null
                send_mvt_notify "旁路供电已退出" "电池温度回落至 ${bypass_off_temp}°C，已自动退出旁路供电"
                mvt_log "INFO 温度旁路触发退出: 已退出旁路 (温度${battery_temp}°C <= 旁路关闭${bypass_off_temp}°C 电量=${battery_level}% 当前温度墙=$(current_temp_wall)°C)"
                bypass_already=0
                bypass_auto_on=0
            fi
        fi

        # ===== 温度墙触发检测 + 联动旁路供电 =====
        # 温度墙由内核按 temp_state 自动降频；脚本侧负责：
        #   1) 越过/回落温度墙时各通知一次（迟滞 2℃ 防抖）
        #   2) 触发时联动开启旁路供电（绕开电池、减少发热），并在回落后回收
        #   3) 以上每一步均写 mvt.log，便于事后排查触发原因与联动结果
        local wall_now=$(current_temp_wall)
        case "$wall_now" in ''|*[!0-9]*) wall_now=0 ;; esac
        if [ "$wall_now" -gt 0 ] 2>/dev/null; then
            # 迟滞 2℃：回落到 (墙-2) 以下才判定解除，避免边界抖动反复弹通知
            local wall_release=$((wall_now - 2))
            [ "$wall_release" -lt 0 ] 2>/dev/null && wall_release=0
            if [ "$battery_temp" -ge "$wall_now" ] 2>/dev/null; then
                if [ ! -f "$WALL_HIT_FILE" ]; then
                    touch "$WALL_HIT_FILE" 2>/dev/null
                    send_mvt_notify "温度墙已触发" "电池温度 ${battery_temp}°C 达到温度墙 ${wall_now}°C，系统已开始降频控温" "mvt_wall"
                    mvt_log "INFO 温度墙触发: 温度${battery_temp}°C >= 温度墙${wall_now}°C (档位=${thermal_scene} 电量=${battery_level}% 充电=${is_charging} 旁路=${bypass_already})"
                    # 温度墙触发 → 联动开启旁路供电（仅充电时，绕开电池以减少发热）
                    if [ "$bypass_already" = "0" ] && [ "$is_charging" = "Charging" ]; then
                        enable_bypass >/dev/null 2>&1
                        touch "$WALL_BYPASS_FILE" 2>/dev/null
                        send_mvt_notify "旁路供电已开启" "温度墙 ${wall_now}°C 已触发，自动开启旁路供电以降低发热" "mvt_wall_bypass"
                        mvt_log "INFO 温度墙触发旁路供电: 已开启旁路 (温度${battery_temp}°C >= 温度墙${wall_now}°C，由温度墙联动触发)"
                        bypass_already=1
                    else
                        mvt_log "INFO 温度墙触发旁路供电: 跳过联动 (旁路已开启=${bypass_already} 充电中=${is_charging})"
                    fi
                fi
            elif [ "$battery_temp" -le "$wall_release" ] 2>/dev/null; then
                if [ -f "$WALL_HIT_FILE" ]; then
                    rm -f "$WALL_HIT_FILE" 2>/dev/null
                    send_mvt_notify "温度已回落" "电池温度 ${battery_temp}°C 已低于温度墙，温控恢复正常" "mvt_wall"
                    mvt_log "INFO 温度墙解除: 温度${battery_temp}°C <= 回滞阈值${wall_release}°C (温度墙${wall_now}°C 电量=${battery_level}%)"
                    # 若旁路是由温度墙联动开启的，温度回落后一并关闭，避免长期旁路不充电
                    if [ -f "$WALL_BYPASS_FILE" ]; then
                        disable_bypass >/dev/null 2>&1
                        rm -f "$WALL_BYPASS_FILE" 2>/dev/null
                        send_mvt_notify "旁路供电已退出" "温度已回落至 ${battery_temp}°C，温度墙联动的旁路供电已关闭" "mvt_wall_bypass"
                        mvt_log "INFO 温度墙解除旁路供电: 已关闭旁路 (温度${battery_temp}°C <= ${wall_release}°C，联动旁路已回收)"
                        bypass_already=0
                    fi
                fi
            fi
        else
            rm -f "$WALL_HIT_FILE" 2>/dev/null
        fi

        if [ "$current_log" = "1" ]; then
            local now_current=$(cat ${SYSFS}/class/power_supply/battery/current_now 2>/dev/null || echo "0")
            local current_n=$(wc -l < "$MODDIR/log/current.log" 2>/dev/null || echo "0")
            if [ "$current_n" -gt 500 ] 2>/dev/null; then
                tail -400 "$MODDIR/log/current.log" > "$MODDIR/log/current.tmp" 2>/dev/null
                mv "$MODDIR/log/current.tmp" "$MODDIR/log/current.log" 2>/dev/null
            fi
            echo "$(date +%H:%M:%S) 电量${battery_level}% 温度${battery_temp}°C 电流${now_current}mA 档位${thermal_scene}" >> "$MODDIR/log/current.log" 2>/dev/null
        fi
        
        local scene="default"
        local should_apply=0
        local bypass_active=0
        [ -f "$BYPASS_STATUS_FILE" ] && bypass_active=1

        if [ "$bypass_active" = "1" ]; then
            scene="bypass"
            should_apply=1
        elif [ "$thermal_app" = "1" ] && [ "$is_game" = "1" ]; then
            scene="game"
            should_apply=1
        elif [ "$thermal_charge" = "1" ] && [ "$is_charging" = "Charging" ]; then
            scene="charging"
            should_apply=1
        fi

        if [ "$should_apply" = "1" ]; then
            apply_thermal "$scene"
        else
            restore_default_thermal
            # 默认场景也要让档位生效：写入 CPU/GPU 上限与温度墙，仅跳过厂商温控文件替换
            if grep -q '^thermal_profile=' "$CONFIG_FILE" 2>/dev/null; then
                _p=$(current_profile)
                if [ "$(cat "$MODDIR/.thermal_profile_applied" 2>/dev/null)" != "$_p" ]; then
                    apply_cpu_limits "$_p"
                    apply_gpu_limits "$_p"
                    apply_temp_wall_state "$(profile_wall_of "$_p")"
                    echo "$_p" > "$MODDIR/.thermal_profile_applied" 2>/dev/null
                    mvt_log "INFO 应用档位[$(profile_label_of "$_p")] (日常场景)"
                fi
            fi
        fi

        [ "$bypass_active" = "1" ] && mvt_log "INFO 旁路供电保持中 (bypass_active=1)"
        
        sleep 3
    done
}

BYPASS_STATUS_FILE="$MODDIR/bypass_active"
# 标记当前旁路由「温度阈值」自动触发（区别于手动开启），用于温度回落时自动退出
BYPASS_AUTO_FILE="$MODDIR/bypass_auto"

enable_bypass() {
    touch "$BYPASS_STATUS_FILE"
    mkdir -p "$THERMAL_DIR" 2>/dev/null
    chown -R root:system "$THERMAL_DIR" 2>/dev/null
    chcon -R u:object_r:thermal_data_file:s0 "$THERMAL_DIR" 2>/dev/null
    local bypass_file="$SCRIPT_DIR/t_bypass_1"
    if [ -f "$bypass_file" ]; then
        thermal_snapshot
        cp -f "$bypass_file" "$THERMAL_DIR/thermal-normal.conf" 2>/dev/null
        mvt_log "OK" "旁路供电已开启"
    fi
    echo "1"
}

disable_bypass() {
    rm -f "$BYPASS_STATUS_FILE"
    rm -f "$BYPASS_AUTO_FILE"
    restore_default_thermal
    mvt_log "INFO" "旁路供电已关闭"
    echo "0"
}

query_bypass() {
    if [ -f "$BYPASS_STATUS_FILE" ]; then
        echo "1"
    else
        echo "0"
    fi
}

query_status() {
    get_battery_info
    get_foreground_app
    local is_game=$(is_game_app)
    local global_switch=$(read_config "global_switch" "0")
    local thermal_charge=$(read_config "thermal_charge" "1")
    local thermal_app=$(read_config "thermal_app" "1")
    local thermal_scene=$(read_config "thermal_scene" "1 1")
    local bypass_status="0"
    [ -f "$BYPASS_STATUS_FILE" ] && bypass_status="1"
    local pid=""
    local running="0"

    # 检查进程是否存活
    # 用 /proc/$pid 目录判断存活：WebUI/本脚本可能以非 root 运行，kill -0 对 root 进程
    # 会因权限不足（EPERM）误判为进程不存在，从而误删 PID 文件、把运行中的服务显示成「未运行」。
    # 读取 /proc/<pid> 目录不要求权限，存活判断更可靠。
    if [ -f "$PID_FILE" ]; then
        pid=$(cat "$PID_FILE" 2>/dev/null)
        if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then
            running="1"
        else
            # PID文件存在但进程已死，清理
            pid=""
            rm -f "$PID_FILE"
        fi
    fi

    # PID文件无效时使用pgrep（[m]vt_thermal 避免匹配到执行本命令的shell自身）
    if [ -z "$pid" ]; then
        pid=$(pgrep -f "[m]vt_thermal" 2>/dev/null | head -1) || true
        if [ -n "$pid" ]; then
            running="1"
        fi
    fi

    local scene="default"
    if [ "$bypass_status" = "1" ]; then
        scene="bypass"
    elif [ "$thermal_charge" = "1" ] && [ "$is_charging" = "Charging" ]; then
        scene="charging"
    fi

    printf '{"ok":true,"global_switch":"%s","battery_level":%s,"battery_temp":%s,"is_charging":"%s","thermal_scene":"%s","thermal_charge":"%s","thermal_app":"%s","current_scene":"%s","bypass_status":"%s","pid":"%s","running":"%s"}\n' \
        "$global_switch" "$battery_level" "$battery_temp" "$is_charging" "$thermal_scene" "$thermal_charge" "$thermal_app" "$scene" "$bypass_status" "$pid" "$running"
}

case "${1:-}" in
    applycpu)
        # 调试/排障：按档位写一次 CPU 上限（受定频仲裁保护）
        apply_cpu_limits "${2:-balance}"
        echo "OK:cpu:${2:-balance}"
        exit 0
        ;;
    applygpu)
        apply_gpu_limits "${2:-balance}"
        echo "OK:gpu:${2:-balance}"
        exit 0
        ;;
    freq-owner)
        if _p=$(freq_owner_pid) && [ -n "$_p" ]; then
            echo "OWNER:$_p"
            [ -f "$FREQ_CAP_FILE" ] && sed 's/^/CAP:/' "$FREQ_CAP_FILE" 2>/dev/null
        else
            echo "OWNER:"
        fi
        exit 0
        ;;
    profile)
        # 用法: mvt_thermal.sh profile            → 输出当前档位
        #       mvt_thermal.sh profile perf       → 立即切换并应用
        if [ -z "${2:-}" ]; then
            echo "$(current_profile)"
            exit 0
        fi
        case "$2" in
            eco|balance|perf|max) ;;
            *) echo "ERR:invalid-profile" ; exit 1 ;;
        esac
        # 写入配置（存在则替换，不存在则追加）
        if grep -q '^thermal_profile=' "$CONFIG_FILE" 2>/dev/null; then
            sed -i "s/^thermal_profile=.*/thermal_profile=$2/" "$CONFIG_FILE" 2>/dev/null
        else
            echo "thermal_profile=$2" >> "$CONFIG_FILE" 2>/dev/null
        fi
        # 立即应用一次，无需等待主循环
        apply_profile "$2"
        echo "OK:$(profile_label_of "$2")"
        exit 0
        ;;
    enable-bypass)
        enable_bypass
        exit 0
        ;;
    disable-bypass)
        disable_bypass
        exit 0
        ;;
    query-bypass)
        query_bypass
        exit 0
        ;;
    query-status)
        query_status
        exit 0
        ;;
    stop)
        # 停止服务并还原系统默认温控文件
        pkill -f "mvt_thermal" 2>/dev/null
        cleanup
        exit 0
        ;;
esac

main
