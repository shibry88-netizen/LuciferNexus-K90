#!/system/bin/sh
# ══════════════════════════════════════════════════════════════
#  LuciferNexus — WebUI 控制后端（ctl）
#  WebUI 只发短命令: sh <MODDIR>/scripts/ui/ctl.sh <子命令>
#  子命令:
#    status            引擎与设备状态（KEY:VALUE 行）
#    batt              电池 / 旁路状态（KEY:VALUE 行）
#    bypass on|off     旁路供电开关
#    start | stop      启停线程调度引擎
#    restart           重启引擎 + 温控守护
#    feat-list         功能状态列表
#    feat on|off <id>  启用 / 停用功能（即时生效）
#    logs-list         可用日志分类
#    logs <cat>        读取日志尾部
#    logs-clear <cat>  清空日志
#    selftest          环境自检
#  所有输出统一为可解析的单行文本，避免 WebUI 桥长命令截断。
# ══════════════════════════════════════════════════════════════

SELF="$0"
case "$SELF" in
    /*) ;;
    *) SELF="$PWD/$SELF" ;;
esac
UI_DIR="${SELF%/*}"
MODDIR="${UI_DIR%/scripts/ui}"

# ── 外部数据目录 ──────────────────────────────────────────────
# 配置与状态放在模块目录之外，覆盖安装 / 升级不会丢失。
#   $DATA_DIR/config/   用户配置（applist、feature_state、cache_config）
#   $DATA_DIR/backup/   系统参数原始快照，供 restore 还原
DATA_DIR="/data/adb/LuciferNexus"
CONF_DIR="$DATA_DIR/config"
BACKUP_DIR="$DATA_DIR/backup"

mkdir -p "$CONF_DIR" "$BACKUP_DIR" 2>/dev/null

# 配置文件查找：外部用户配置 > 模块内默认
# 注意: applist_active.conf 只存配置名称（用于状态展示），不是配置文件本身
pick_config() {
    local p
    for p in "$CONF_DIR/applist.conf" "$MODDIR/applist.conf"; do
        [ -s "$p" ] || continue
        local n
        n=$(wc -l < "$p" 2>/dev/null | tr -dc '0-9')
        [ -n "$n" ] && [ "$n" -gt 5 ] 2>/dev/null && { echo "$p"; return; }
    done
    echo "$MODDIR/applist.conf"
}
CONFIG_FILE=$(pick_config)
ACTIVE_NAME=""
[ -f "$CONF_DIR/applist_active.conf" ] && ACTIVE_NAME=$(cat "$CONF_DIR/applist_active.conf" 2>/dev/null | tr -d '\r\n')
[ -z "$ACTIVE_NAME" ] && [ -f "$MODDIR/applist_active.conf" ] && ACTIVE_NAME=$(cat "$MODDIR/applist_active.conf" 2>/dev/null | tr -d '\r\n')

# 状态文件：外部可写则用外部，否则退回模块内
if [ -d "$CONF_DIR" ] && [ -w "$CONF_DIR" ]; then
    FSTATE="$CONF_DIR/feature_state.conf"
    if [ ! -f "$FSTATE" ] && [ -f "$MODDIR/scripts/feature_state.conf" ]; then
        cp -f "$MODDIR/scripts/feature_state.conf" "$FSTATE" 2>/dev/null
    fi
else
    FSTATE="$MODDIR/scripts/feature_state.conf"
fi

LOG_DIR="$MODDIR/log"
MVT_SCRIPT="$MODDIR/scripts/thermal/mvt_thermal.sh"

# ── 日志 ──
log() {
    mkdir -p "$LOG_DIR" 2>/dev/null || true
    printf '[%s] [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$2" "$3" \
        >> "$LOG_DIR/$1.log" 2>/dev/null || true
}

# ── 功能状态 ──
feature_state_of() {
    if [ -f "$FSTATE" ]; then
        local v
        v=$(grep "^${1}=" "$FSTATE" 2>/dev/null | head -n1 | cut -d'=' -f2 | tr -d '\r')
        case "$v" in
            enabled|disabled|uninstalled) echo "$v"; return ;;
        esac
    fi
    echo "enabled"
}
feature_enabled() { [ "$(feature_state_of "$1")" = "enabled" ]; }

set_feature_state() {
    mkdir -p "${FSTATE%/*}" 2>/dev/null || true
    if [ -f "$FSTATE" ] && grep -q "^${1}=" "$FSTATE" 2>/dev/null; then
        sed -i "s#^${1}=.*#${1}=${2}#" "$FSTATE" 2>/dev/null
    else
        echo "${1}=${2}" >> "$FSTATE"
    fi
}

# ── 文件发现 ──
find_core_bin() {
    for p in "$MODDIR/nexus-core" \
             "$MODDIR/bin/arm64-v8a/nexus-core" \
             "$MODDIR/bin/armeabi-v7a/nexus-core" \
             "$MODDIR/bin/x86_64/nexus-core" \
             "$MODDIR/bin/x86/nexus-core"; do
        [ -f "$p" ] && { echo "$p"; return; }
    done
}

find_ebpf_file() {
    for p in "$MODDIR/ebpf/nexus-core-ebpf.o" \
             "$MODDIR/bin/arm64-v8a/nexus-core-ebpf.o" \
             "$MODDIR/bin/arm64-v8a/nexus-core-ebpf"; do
        [ -f "$p" ] && { echo "$p"; return; }
    done
}

engine_pid() { pgrep -f "[n]exus-core" 2>/dev/null | head -1; }

# ── status ──
do_status() {
    local pid st now clk up=0
    pid=$(engine_pid)
    echo "PID:${pid:-}"
    clk=100
    if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then
        st=$(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null)
        now=$(cut -d' ' -f1 /proc/uptime 2>/dev/null | cut -d'.' -f1)
        case "$st" in ''|*[!0-9]*) st=0 ;; esac
        case "$now" in ''|*[!0-9]*) now=0 ;; esac
        if [ "$now" -gt 0 ] && [ "$st" -gt 0 ] && [ "$now" -gt "$st" ]; then
            up=$(( (now * clk - st) / clk ))
        fi
    fi
    echo "UP:$up"

    # eBPF: 可用:已加载
    local avail=0 on=0 ebf
    ebf=$(find_ebpf_file)
    if [ -n "$ebf" ] && { [ "$(cat "$MODDIR/ebpf_state" 2>/dev/null)" = "1" ] || [ -z "$(cat "$MODDIR/ebpf_state" 2>/dev/null)" ]; }; then
        avail=1
    fi
    [ -z "$ebf" ] && avail=0
    if [ "$avail" = "1" ] && [ -n "$pid" ]; then
        tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q -- " -e " && on=1
    fi
    echo "EBPF:$avail:$on"

    echo "SOC:$(getprop ro.soc.model 2>/dev/null)"
    echo "BRAND:$(getprop ro.product.brand 2>/dev/null)"
    echo "MODEL:$(getprop ro.product.model 2>/dev/null)"
    echo "MARKET:$(getprop ro.product.marketname 2>/dev/null)"
    echo "ABI:$(getprop ro.product.cpu.abilist 2>/dev/null | cut -d, -f1)"
    echo "PRESENT:$(cat /sys/devices/system/cpu/present 2>/dev/null)"
    echo "CONF:${CONFIG_FILE##*/}"

    # 每核频率：0:当前:最大
    local d idx cur mx
    for d in /sys/devices/system/cpu/cpu[0-9]*; do
        [ -d "$d" ] || continue
        idx="${d##*cpu}"
        cur=$(cat "$d/cpufreq/scaling_cur_freq" 2>/dev/null)
        [ -z "$cur" ] && cur=$(cat "$d/cpufreq/cpuinfo_cur_freq" 2>/dev/null)
        mx=$(cat "$d/cpufreq/cpu_clock_max" 2>/dev/null)
        [ -z "$mx" ] && mx=$(cat "$d/cpufreq/scaling_max_freq" 2>/dev/null)
        case "$cur" in ''|*[!0-9]*) cur=0 ;; esac
        case "$mx" in ''|*[!0-9]*) mx=0 ;; esac
        echo "CPU:$idx:$cur:$mx"
    done
}

# ── batt ──
do_batt() {
    local b=/sys/class/power_supply/battery
    local s l c v t f bp
    s=$(cat "$b/status" 2>/dev/null)
    l=$(cat "$b/capacity" 2>/dev/null)
    c=$(cat "$b/current_now" 2>/dev/null)
    [ -z "$c" ] && c=$(cat /sys/class/power_supply/bms/current_now 2>/dev/null)
    v=$(cat "$b/voltage_now" 2>/dev/null)
    [ -z "$v" ] && v=$(cat /sys/class/power_supply/bms/voltage_now 2>/dev/null)
    t=$(cat "$b/temp" 2>/dev/null)
    f=$(cat "$b/charge_full" 2>/dev/null)
    [ -z "$f" ] && f=$(cat "$b/charge_full_design" 2>/dev/null)
    bp=0
    if [ -f "$MVT_SCRIPT" ]; then
        bp=$(sh "$MVT_SCRIPT" query-bypass 2>/dev/null | tr -dc '01' | head -c1)
    fi
    echo "S:${s}"
    echo "L:${l}"
    echo "C:${c}"
    echo "V:${v}"
    echo "T:${t}"
    echo "F:${f}"
    echo "BP:${bp:-0}"
}

do_bypass() {
    [ -f "$MVT_SCRIPT" ] || { echo "ERR:温控脚本缺失"; return 1; }
    case "$2" in
        on)  sh "$MVT_SCRIPT" enable-bypass 2>/dev/null; log mvt INFO "WebUI 开启旁路供电"; echo "OK:on" ;;
        off) sh "$MVT_SCRIPT" disable-bypass 2>/dev/null; log mvt INFO "WebUI 关闭旁路供电"; echo "OK:off" ;;
        *)   echo "ERR:参数"; return 1 ;;
    esac
}

# ── 引擎启停 ──
do_start() {
    feature_enabled nexus-core || { echo "ERR:线程调度已被停用"; return 1; }
    local pid bin eb
    pid=$(engine_pid)
    if [ -n "$pid" ]; then echo "OK:already:$pid"; return 0; fi
    bin=$(find_core_bin)
    [ -n "$bin" ] || { echo "ERR:未找到引擎文件"; log service ERROR "未找到 nexus-core 二进制"; return 1; }
    [ -f "$CONFIG_FILE" ] || { echo "ERR:缺少配置文件"; return 1; }
    chmod 0755 "$bin" 2>/dev/null
    eb=""
    [ "$(cat "$MODDIR/ebpf_state" 2>/dev/null)" = "1" ] && eb=$(find_ebpf_file)
    if [ -n "$eb" ]; then
        nohup "$bin" -c "$CONFIG_FILE" -e "$eb" >/dev/null 2>&1 &
    else
        nohup "$bin" -c "$CONFIG_FILE" >/dev/null 2>&1 &
    fi
    sleep 1
    pid=$(engine_pid)
    if [ -z "$pid" ] && [ -n "$eb" ]; then
        nohup "$bin" -c "$CONFIG_FILE" >/dev/null 2>&1 &
        sleep 1
        pid=$(engine_pid)
    fi
    if [ -n "$pid" ]; then
        log service OK "WebUI 启动线程调度 PID=$pid"
        echo "OK:started:$pid"
    else
        log service WARN "WebUI 启动线程调度失败"
        echo "ERR:启动失败"
        return 1
    fi
}

do_stop() {
    local pid
    pid=$(engine_pid)
    if [ -z "$pid" ]; then echo "OK:already"; return 0; fi
    pkill -f "[n]exus-core" 2>/dev/null
    sleep 1
    pid=$(engine_pid)
    [ -n "$pid" ] && pkill -9 -f "[n]exus-core" 2>/dev/null
    log service INFO "WebUI 停止线程调度"
    echo "OK:stopped"
}

do_restart() {
    do_stop >/dev/null
    sleep 1
    do_start
    # 温控守护
    if feature_enabled mvt && [ -f "$MVT_SCRIPT" ]; then
        pkill -f "[m]vt_thermal" 2>/dev/null
        sleep 0.5
        nohup sh "$MVT_SCRIPT" >/dev/null 2>&1 &
    fi
    log service OK "WebUI 重启模块服务"
    echo "OK:restarted"
}

# ── 功能开关 ──
declare_feature() {
    case "$1" in
        nexus-core)  echo "线程调度|nexus-core|applist.conf|ebpf|bin|nexus-core" ;;
        scene)   echo "Scene 调度|scripts/scene|scripts/scene/scene_backup|" ;;
        mvt)     echo "动态温控|scripts/thermal/mvt_thermal.sh|scripts/thermal/thermal_config_mvt.conf|scripts/thermal|mvt_thermal" ;;
        nexus-cache) echo "缓存感知|nexus-cache|scripts/cache_config.conf|nexus-cache" ;;
        dex2oat) echo "dex2oat 微调|scripts/dex2oat||" ;;
        vulkan)  echo "Vulkan 渲染|scripts/vulkan||" ;;
        webui)   echo "WebUI 界面|webroot||" ;;
        *)       return 1 ;;
    esac
}

do_feat_list() {
    local id st
    for id in nexus-core scene mvt nexus-cache dex2oat vulkan webui; do
        st=$(feature_state_of "$id")
        echo "${id}=${st}"
    done
    # 游戏帧率解锁独立于 feature_state，从自身配置读取
    local fps="$MODDIR/scripts/game/fps_config.conf"
    local fv=1
    [ -f "$fps" ] && fv=$(grep '^fps_unlock=' "$fps" 2>/dev/null | cut -d'=' -f2)
    [ -z "$fv" ] && fv=1
    [ "$fv" = "1" ] && echo "gamefps=enabled" || echo "gamefps=disabled"
}

do_feat() {
    local op="$2" fid="$3"
    case "$fid" in
        ''|feature|list) do_feat_list; return 0 ;;
    esac
    case "$op" in on|enable) op=enable ;; off|disable) op=disable ;; *) echo "ERR:操作"; return 1 ;; esac

    if [ "$op" = "enable" ]; then
        set_feature_state "$fid" enabled
        case "$fid" in
            nexus-core)  do_start >/dev/null; echo "OK:线程调度已启用" ;;
            mvt)     [ -f "$MVT_SCRIPT" ] && { pkill -f "[m]vt_thermal" 2>/dev/null; sleep 0.3; nohup sh "$MVT_SCRIPT" >/dev/null 2>&1 & }; echo "OK:动态温控已启用" ;;
            nexus-cache) [ -f "$MODDIR/nexus-cache/nexus-cache" ] && { ( cd "$MODDIR/nexus-cache" && nohup ./nexus-cache >/dev/null 2>&1 & ); echo "OK:缓存感知已启用"; } || echo "OK:缓存感知已启用(待重启生效)" ;;
            scene)   echo "OK:Scene 已启用，需重启模块生效" ;;
            *)       echo "OK:已启用" ;;
        esac
    else
        set_feature_state "$fid" disabled
        case "$fid" in
            nexus-core)  do_stop >/dev/null; echo "OK:线程调度已停用" ;;
            mvt)     pkill -f "[m]vt_thermal" 2>/dev/null; echo "OK:动态温控已停用" ;;
            nexus-cache) pkill -f "[n]exus-cache" 2>/dev/null; echo "OK:缓存感知已停用" ;;
            scene)   echo "OK:Scene 已停用，需重启模块生效" ;;
            *)       echo "OK:已停用" ;;
        esac
    fi
    log service INFO "功能 ${fid} -> ${op}"
}

# ── 日志 ──
do_logs_list() {
    # 按小写去重，避免历史版本留下的 UIboost.log / uiboost.log 同时出现
    ls -1 "$LOG_DIR" 2>/dev/null | grep '\.log$' | sed 's/\.log$//' | awk '
        { k = tolower($0); if (!(k in seen)) { seen[k] = 1; print } }'
}

do_logs() {
    local cat="${2:-}"
    [ -z "$cat" ] && cat=service
    tail -n 200 "$LOG_DIR/$cat.log" 2>/dev/null
}

do_logs_clear() {
    local cat="${2:-}"
    [ -z "$cat" ] && { echo "ERR:缺少分类"; return 1; }
    : > "$LOG_DIR/$cat.log" 2>/dev/null
    echo "OK:cleared"
}

# ── 自检 ──
do_selftest() {
    mkdir -p "$LOG_DIR" 2>/dev/null
    [ -f "$FSTATE" ] || : > "$FSTATE" 2>/dev/null
    echo "BRIDGE:ok"
    echo "MODDIR:$([ -d "$MODDIR" ] && echo 1 || echo 0)"
    echo "PATH:${MODDIR}"
    echo "CTL:1"
    echo "ACTION:$([ -f "$MODDIR/action.sh" ] && echo 1 || echo 0)"
    echo "ENGINE:$([ -n "$(find_core_bin)" ] && echo 1 || echo 0)"
    echo "CONF:$([ -f "$CONFIG_FILE" ] && echo 1 || echo 0)"
    echo "MVT:$([ -f "$MVT_SCRIPT" ] && echo 1 || echo 0)"
    echo "LOGDIR:$([ -d "$LOG_DIR" ] && echo 1 || echo 0)"
    echo "STATE:$([ -f "$FSTATE" ] && echo 1 || echo 0)"
    echo "EXTDIR:$([ -d "$CONF_DIR" ] && echo 1 || echo 0)"
    echo "SNAP:$([ -s "$SNAPSHOT" ] && echo 1 || echo 0)"
    echo "ROOT:$(id -u 2>/dev/null)"
}

# ── 原始快照与还原 ──
SNAPSHOT="$BACKUP_DIR/orig_snapshot.conf"

do_restore() {
    if [ ! -s "$SNAPSHOT" ] && [ ! -f "$BACKUP_DIR/thermal-normal.conf.orig" ]; then
        echo "ERR:没有可用的原始快照"
        return 1
    fi

    local n=0 line tag name gov mn mx base

    # 1) 温控配置文件
    if [ -f "$BACKUP_DIR/thermal-normal.conf.orig" ]; then
        if mkdir -p /data/vendor/thermal/config 2>/dev/null &&
           cp -f "$BACKUP_DIR/thermal-normal.conf.orig" /data/vendor/thermal/config/thermal-normal.conf 2>/dev/null; then
            n=$((n + 1))
        fi
    fi

    # 2) 每簇 governor / 频率
    if [ -s "$SNAPSHOT" ]; then
        while IFS= read -r line; do
            case "$line" in
                POL:*)
                    tag=${line#POL:}
                    name=${tag%%|*}
                    gov=$(echo "$tag" | cut -d'|' -f2)
                    mn=$(echo "$tag" | cut -d'|' -f3)
                    mx=$(echo "$tag" | cut -d'|' -f4)
                    base="/sys/devices/system/cpu/cpufreq/$name"
                    [ -d "$base" ] || base="/sys/devices/system/cpu/cpu${name#policy}/cpufreq"
                    [ -d "$base" ] || continue
                    [ -n "$mx" ] && [ "$mx" != "0" ] && echo "$mx" > "$base/scaling_max_freq" 2>/dev/null && n=$((n + 1))
                    [ -n "$mn" ] && [ "$mn" != "0" ] && echo "$mn" > "$base/scaling_min_freq" 2>/dev/null
                    [ -n "$gov" ] && echo "$gov" > "$base/scaling_governor" 2>/dev/null
                    ;;
            esac
        done < "$SNAPSHOT"
    fi

    log service INFO "还原原始参数，生效 ${n} 项"
    echo "OK:restored:${n}"
}

# ── 诊断包 ──
do_bugreport() {
    local ts out tmp
    ts=$(date '+%Y%m%d_%H%M%S' 2>/dev/null)
    out="/sdcard/Download/LuciferNexus_diag_${ts}.tar.gz"
    tmp="/data/local/tmp/lnx_diag_$$"
    rm -rf "$tmp"
    mkdir -p "$tmp/meta" "$tmp/log" 2>/dev/null || { echo "ERR:无法创建临时目录"; return 1; }

    {
        echo "time=$(date '+%Y-%m-%d %H:%M:%S')"
        echo "module=$(grep '^version=' "$MODDIR/module.prop" 2>/dev/null | cut -d= -f2)"
        echo "id=$(grep '^id=' "$MODDIR/module.prop" 2>/dev/null | cut -d= -f2)"
        echo "soc=$(getprop ro.soc.model)"
        echo "board=$(getprop ro.board.platform)"
        echo "model=$(getprop ro.product.model)"
        echo "fingerprint=$(getprop ro.build.fingerprint)"
        echo "sdk=$(getprop ro.build.version.sdk)"
        echo "kernel=$(uname -r) $(uname -m)"
        echo "selinux=$(getenforce 2>/dev/null)"
        echo "moddir=$MODDIR"
        echo "datadir=$DATA_DIR"
    } > "$tmp/meta/info.txt" 2>/dev/null

    sh "$SELF" status    > "$tmp/meta/status.txt"    2>&1
    sh "$SELF" batt      > "$tmp/meta/battery.txt"   2>&1
    sh "$SELF" feat-list > "$tmp/meta/features.txt"  2>&1
    sh "$SELF" selftest  > "$tmp/meta/selftest.txt"  2>&1

    getprop > "$tmp/meta/getprop.txt" 2>/dev/null
    cp "$LOG_DIR"/*.log "$tmp/log/" 2>/dev/null
    [ -s "$SNAPSHOT" ] && cp -f "$SNAPSHOT" "$tmp/meta/orig_snapshot.conf" 2>/dev/null
    cp -r /sys/fs/pstore "$tmp/pstore" 2>/dev/null
    ls -l /data/adb/modules > "$tmp/meta/modules.txt" 2>/dev/null

    tar -czf "$out" -C "$tmp" . 2>/dev/null
    rm -rf "$tmp"

    if [ -f "$out" ]; then
        log service OK "已导出诊断包 $out"
        echo "OK:$out"
    else
        echo "ERR:打包失败，请检查存储权限"
        return 1
    fi
}

# ── Scene 模式（HP 高性能 / LP 省电） ──
do_scene() {
    local op="${2:-get}" MODE_FILE="$MODDIR/scripts/scene/scene_mode.conf"
    if [ "$op" = "set" ]; then
        case "${3:-}" in hp|lp) ;; *) echo "ERR:arg"; return 1 ;; esac
        mkdir -p "$MODDIR/scripts/scene" 2>/dev/null
        {
            echo "mode=${3}"
            echo "import=${3}"
        } > "$MODE_FILE" 2>/dev/null
        log scene INFO "WebUI 切换 Scene 模式 -> ${3}"
        echo "OK:${3}"
        return 0
    fi
    local cur="hp"
    [ -f "$MODE_FILE" ] && cur=$(grep '^mode=' "$MODE_FILE" 2>/dev/null | cut -d'=' -f2 | tr -d ' \r')
    [ -z "$cur" ] && cur="hp"
    echo "MODE:$cur"
    local active="未同步"
    [ -f "$MODDIR/scripts/scene/.active_scene_config" ] && active=$(cat "$MODDIR/scripts/scene/.active_scene_config" 2>/dev/null | tr -d ' ')
    echo "ACTIVE:${active}"
    [ -d "$MODDIR/scripts/scene/8E/scene_config_hp" ] && echo "HAVE_HP:1" || echo "HAVE_HP:0"
    [ -d "$MODDIR/scripts/scene/8E/scene_config_lp" ] && echo "HAVE_LP:1" || echo "HAVE_LP:0"
}

# ── dex2oat 编译模式 ──
do_dex() {
    local op="${2:-get}" CONF="$MODDIR/scripts/dex2oat/dex2oat_config.conf"
    local cur="speed-profile"
    [ -f "$CONF" ] && cur=$(grep '^compile_mode=' "$CONF" 2>/dev/null | cut -d'=' -f2 | tr -d ' \r')
    [ -z "$cur" ] && cur="speed-profile"
    if [ "$op" = "set" ]; then
        case "${3:-}" in
            speed|speed-profile|everything|verify) ;;
            *) echo "ERR:arg"; return 1 ;;
        esac
        mkdir -p "$MODDIR/scripts/dex2oat" 2>/dev/null
        if grep -q '^compile_mode=' "$CONF" 2>/dev/null; then
            sed -i "s/^compile_mode=.*/compile_mode=${3}/" "$CONF" 2>/dev/null
        else
            echo "compile_mode=${3}" >> "$CONF" 2>/dev/null
        fi
        sh "$MODDIR/scripts/dex2oat/dex2oat_tune.sh" >/dev/null 2>&1
        log dex2oat INFO "WebUI 切换编译模式 -> ${3}"
        echo "OK:${3}"
        return 0
    fi
    echo "MODE:$cur"
}

# ── 线程配置概览 ──
do_conf_info() {
    local f="$CONFIG_FILE"
    echo "NAME:$(basename "$f" 2>/dev/null)"
    echo "LINES:$([ -f "$f" ] && wc -l < "$f" 2>/dev/null | tr -d ' ' || echo 0)"
    echo "PATH:$f"
}

# ── 温控四档 ──
# 用法: ctl.sh thermal            → 输出当前档位与档位信息
#       ctl.sh thermal set <档位> → 立即切换
do_thermal() {
    local op="${2:-get}"
    if [ "$op" = "set" ]; then
        local p="${3:-}"
        case "$p" in eco|balance|perf|max) ;; *) echo "ERR:invalid-profile"; return 1 ;; esac
        sh "$MVT_SCRIPT" profile "$p" 2>/dev/null || echo "WARN:mvt-not-running"
        log mvt INFO "WebUI 切换温控档位 -> $p"
        echo "PROFILE:$p"
        return 0
    fi
    local cur
    cur=$(sh "$MVT_SCRIPT" profile 2>/dev/null || grep '^thermal_profile=' "$MODDIR/scripts/thermal/thermal_config_mvt.conf" 2>/dev/null | cut -d'=' -f2)
    [ -z "$cur" ] && cur="balance"
    echo "PROFILE:$cur"
    local idx=0
    for p in eco balance perf max; do
        case "$p" in
            eco)     label="省电"; pct="55/60"; gpu="45"; wall="40" ;;
            balance) label="平衡"; pct="75/80"; gpu="70"; wall="44" ;;
            perf)    label="高性能"; pct="100/100"; gpu="100"; wall="48" ;;
            max)     label="极致"; pct="100/100"; gpu="100"; wall="0" ;;
        esac
        echo "OPT:${idx}:${p}:${label}:${pct}:${gpu}:${wall}"
        idx=$((idx + 1))
    done
    # 当前实际生效值（读取 sysfs，便于确认档位真的生效）
    local i=0
    for pol in /sys/devices/system/cpu/cpufreq/policy*; do
        [ -d "$pol" ] || continue
        echo "POL${i}:$(cat "$pol/scaling_max_freq" 2>/dev/null):$(cat "$pol/cpuinfo_max_freq" 2>/dev/null)"
        i=$((i + 1))
    done
    echo "GPU:$(cat /sys/class/kgsl/kgsl-3d0/devfreq/max_freq 2>/dev/null)"
}

# ── 游戏帧率解锁 ──
do_gamefps() {
    local op="${2:-get}"
    local FPS="$MODDIR/scripts/game/fps_unlock.sh"
    local CONF="$MODDIR/scripts/game/fps_config.conf"
    case "$op" in
        get)
            sh "$FPS" status 2>/dev/null
            ;;
        on|off)
            local v=1; [ "$op" = "off" ] && v=0
            sed -i "s/^fps_unlock=.*/fps_unlock=$v/" "$CONF" 2>/dev/null
            if [ "$v" = "1" ]; then sh "$FPS" apply >/dev/null 2>&1; else sh "$FPS" restore >/dev/null 2>&1; fi
            log game INFO "WebUI 帧率解锁 -> $op"
            echo "OK:$op"
            ;;
        spoof)
            local v="${3:-}"
            case "$v" in on) v=1 ;; off) v=0 ;; *) echo "ERR:arg"; return 1 ;; esac
            sed -i "s/^fps_spoof=.*/fps_spoof=$v/" "$CONF" 2>/dev/null
            if [ "$v" = "0" ]; then sh "$FPS" spoof-off >/dev/null 2>&1; fi
            log game INFO "WebUI 机型伪装 -> $v"
            echo "OK:spoof-$v"
            ;;
        apply)
            sh "$FPS" apply >/dev/null 2>&1
            echo "OK:applied"
            ;;
        *)
            echo "ERR:usage gamefps get|on|off|spoof|apply"
            ;;
    esac
}

# ── 路径信息 ──
do_paths() {
    echo "MODDIR:$MODDIR"
    echo "DATA:$DATA_DIR"
    echo "CONF:$CONFIG_FILE"
    echo "STATE:$FSTATE"
    echo "EXT:$([ -d "$CONF_DIR" ] && echo 1 || echo 0)"
    echo "SNAP:$([ -s "$SNAPSHOT" ] && echo 1 || echo 0)"
}

case "$1" in
    status)      do_status ;;
    batt)        do_batt ;;
    bypass)      do_bypass "$@" ;;
    start)       do_start ;;
    stop)        do_stop ;;
    restart)     do_restart ;;
    feat-list)   do_feat_list ;;
    feat)        do_feat "$@" ;;
    logs-list)   do_logs_list ;;
    logs)        do_logs "$@" ;;
    logs-clear)  do_logs_clear "$@" ;;
    selftest)    do_selftest ;;
    restore)     do_restore ;;
    thermal)     do_thermal "$@" ;;
    scene)       do_scene "$@" ;;
    dex)         do_dex "$@" ;;
    conf-info)   do_conf_info ;;
    mvt-restart) pkill -f "[m]vt_thermal" 2>/dev/null; sleep 0.3; nohup sh "$MVT_SCRIPT" >/dev/null 2>&1 & echo "OK:restarted" ;;
    gamefps)     do_gamefps "$@" ;;
    bugreport)   do_bugreport ;;
    paths)       do_paths ;;
    *)           echo "ERR:unknown-command ${1:-}" ;;
esac
