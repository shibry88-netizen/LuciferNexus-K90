#!/system/bin/sh
# ══════════════════════════════════════════════════════════════
#  LuciferNexus — 小米云控治理（cloud_ctl）
#
#  背景（GitHub 取长补短）：
#   · hexwander/joyctl —— 反编译 Joyose 的 TEG 云控框架，确认拉取走 MCC
#     (mcc.inf.miui.com)，配置落盘 /data/data/com.xiaomi.joyose/databases/teg_config.db，
#     并在每次拉取前读 persist.sys.sc_allow_conn，为 0 时跳过连接。
#     它的实测记录里，K90 Pro Max 的王者荣耀被锁在 0-3 小核 / GPU 最低档，
#     电池只有 30℃ —— 纯策略限频，不是温控。
#   · Jinsens/Jinsen —— pm disable 云控接收器 + 清 joyose 数据 + frozen 空文件
#   · Jinsens/Akrai —— 「空文件屏蔽」思路，冻结而非卸载，保留计步/伪基站防护
#   · Lrxc/android-firewall —— 按 UID 用 iptables 阻断 joyose / powerkeeper 联网
#
#  本脚本的取舍：
#   1. 只做「冻结拉取」不做「删组件」。禁 ThermalService 会和我们自己的温控打架，
#      删 Joyose 在 HyperOS 2+ 会连带掉计步、伪基站防护。
#   2. 默认关闭。云控里也有真正的温度保护策略，一刀切会让高温场景失去兜底。
#   3. 全程可回退：freeze off 还原属性并重新拉起 Joyose。
#
#  子命令：
#    status          诊断（属性 / 数据库 / 组件 / 机型覆盖）
#    freeze on|off   冻结或恢复云控拉取
#    probe           导出完整诊断
# ══════════════════════════════════════════════════════════════

SELF="$0"
case "$SELF" in
    /*) ;;
    *) SELF="${PWD:-.}/$SELF" ;;
esac
_HERE="${SELF%/*}"
MODDIR="${_HERE%/scripts/cloud}"
_mod_ok() { [ -n "$1" ] && [ -f "$1/module.prop" ]; }
if ! _mod_ok "$MODDIR"; then
    for _c in /data/adb/modules/LuciferNexus /data/adb/modules_update/LuciferNexus "$_HERE/.." "$_HERE/../.."; do
        _mod_ok "$_c" && { MODDIR="$_c"; break; }
    done
fi
_mod_ok "$MODDIR" || MODDIR="/data/adb/modules/LuciferNexus"

DATA_DIR=/data/adb/LuciferNexus
CONF_DIR="$DATA_DIR/config"
STATE_DIR="$DATA_DIR/state"
CONF="$CONF_DIR/cloud.conf"
LOG_FILE="$MODDIR/log/cloud.log"
JOYOSE_DB="/data/data/com.xiaomi.joyose/databases/teg_config.db"
PROP_KEY="persist.sys.sc_allow_conn"

mkdir -p "$CONF_DIR" "$STATE_DIR" "${LOG_FILE%/*}" 2>/dev/null

log() {
    [ -d "${LOG_FILE%/*}" ] || return 0
    printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S' 2>/dev/null)" "$1" >> "$LOG_FILE" 2>/dev/null
}

# ── 配置（纯 shell，不依赖 cut/sed）────────────────────────────
cfg_get() {
    local k="$1" d="$2" ln v=""
    [ -f "$CONF" ] || { printf '%s' "$d"; return 0; }
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in "$k="*) v="${ln#*=}" ;; esac
    done < "$CONF"
    printf '%s' "${v:-$d}"
}

cfg_set() {
    local k="$1" v="$2" ln tmp="$CONF.tmp"
    mkdir -p "$CONF_DIR" 2>/dev/null
    : > "$tmp" 2>/dev/null || return 1
    if [ -f "$CONF" ]; then
        while IFS= read -r ln || [ -n "$ln" ]; do
            case "$ln" in "$k="*) continue ;; esac
            [ -n "$ln" ] && printf '%s\n' "$ln" >> "$tmp"
        done < "$CONF"
    fi
    printf '%s=%s\n' "$k" "$v" >> "$tmp"
    mv -f "$tmp" "$CONF" 2>/dev/null
}

# ── 各读取单元 ─────────────────────────────────────────────────

prop_val() {  # $1=属性名
    local v
    v=$(getprop "$1" 2>/dev/null)
    printf '%s' "$v"
}

joyose_pid() {
    pidof com.xiaomi.joyose 2>/dev/null || printf ''
}

db_info() {
    # 输出 "存在|大小KB|修改时间" ；不存在输出 "0|0|-"
    if [ -f "$JOYOSE_DB" ]; then
        local sz mt
        sz=$(stat -c %s "$JOYOSE_DB" 2>/dev/null)
        case "$sz" in ''|*[!0-9]*) sz=0 ;; esac
        mt=$(stat -c %y "$JOYOSE_DB" 2>/dev/null | head -c 19)
        printf '1|%s|%s' "$((sz / 1024))" "${mt:--}"
    else
        printf '0|0|-'
    fi
}

comp_state() {  # $1=组件全名
    # dumpsys package 里 disabledComponents 判断，拿不到就返回 unknown
    local out
    out=$(dumpsys package "$1" 2>/dev/null | grep -m1 -E 'enabled=(true|false|default)' 2>/dev/null)
    case "$out" in
        *"enabled=false"*) printf 'disabled' ;;
        *"enabled=true"*)  printf 'enabled' ;;
        *)                 printf 'unknown' ;;
    esac
}

model_code() {
    local d
    d=$(getprop ro.product.device 2>/dev/null)
    printf '%s' "$d"
}

# 云控覆盖库（来自 hexwander/joyctl 的 catalog，K90 系列四条）
model_known() {
    case "$1" in
        warsaw|prague|annibale|myron) printf '1' ;;
        *) printf '0' ;;
    esac
}

# ── 状态 ───────────────────────────────────────────────────────
do_status() {
    local pv db db_ok db_sz db_mt jp dev known cfg_en
    pv=$(prop_val "$PROP_KEY")
    [ -z "$pv" ] && pv="（未设置）"
    db=$(db_info)
    db_ok="${db%%|*}"
    db="${db#*|}"
    db_sz="${db%%|*}"
    db_mt="${db#*|}"
    jp=$(joyose_pid)
    dev=$(model_code)
    known=$(model_known "$dev")
    cfg_en=$(cfg_get freeze 0)

    echo "CFG_FREEZE:${cfg_en}"
    echo "PROP:${pv}"
    # 属性为 0 = 已冻结；1 或空 = 允许拉取
    case "$pv" in
        0) echo "FROZEN:1" ;;
        *) echo "FROZEN:0" ;;
    esac
    echo "DB_OK:${db_ok}"
    echo "DB_KB:${db_sz}"
    echo "DB_MTIME:${db_mt}"
    echo "JOYOSE_PID:${jp:-0}"
    echo "DEVICE:${dev:-未知}"
    echo "DEVICE_KNOWN:${known}"
    echo "CLOUD_RECV:$(comp_state com.miui.powerkeeper/.cloudcontrol.CloudUpdateReceiver)"
    echo "CLOUD_JOB:$(comp_state com.miui.powerkeeper/.cloudcontrol.CloudUpdateJobService)"
    echo "THERMAL_SVC:$(comp_state com.miui.powerkeeper/.thermal.ThermalService)"
}

# ── 冻结 / 恢复 ────────────────────────────────────────────────
do_freeze() {
    local on="$1"
    case "$on" in
        1|on|true)
            cfg_set freeze 1
            setprop "$PROP_KEY" 0 2>/dev/null
            # 让 Joyose 重新读属性：下一次拉取前它会看到 0
            am force-stop com.xiaomi.joyose 2>/dev/null
            local now
            now=$(prop_val "$PROP_KEY")
            if [ "$now" = "0" ]; then
                log "云控拉取已冻结 ($PROP_KEY=0)，Joyose 已重启"
                echo "OK:frozen"
            else
                log "冻结失败：$PROP_KEY 读出为 '${now}'"
                echo "ERR:prop:$PROP_KEY=${now:-空}"
            fi
            ;;
        0|off|false)
            cfg_set freeze 0
            setprop "$PROP_KEY" 1 2>/dev/null
            am force-stop com.xiaomi.joyose 2>/dev/null
            local now
            now=$(prop_val "$PROP_KEY")
            if [ "$now" = "1" ]; then
                log "云控拉取已恢复 ($PROP_KEY=1)"
                echo "OK:recovered"
            else
                log "恢复失败：$PROP_KEY 读出为 '${now}'"
                echo "ERR:prop:$PROP_KEY=${now:-空}"
            fi
            ;;
        *)
            echo "ERR:arg"
            ;;
    esac
}

# ── 完整诊断 ───────────────────────────────────────────────────
do_probe() {
    do_status
    echo "--- 组件 ---"
    for c in \
        com.miui.powerkeeper/.cloudcontrol.CloudUpdateReceiver \
        com.miui.powerkeeper/.cloudcontrol.CloudUpdateJobService \
        com.miui.powerkeeper/.thermal.ThermalService \
        com.xiaomi.joyose/.sysbase.FakeCellSettingsActivity
    do
        echo "$c=$(comp_state "$c")"
    done
    echo "--- 相关属性 ---"
    for k in "$PROP_KEY" ro.miui.ui.version.name ro.mi.os.version.name \
             ro.product.device ro.product.marketname ro.board.platform
    do
        echo "$k=$(prop_val "$k")"
    done
    echo "--- Joyose 进程 ---"
    ps -A 2>/dev/null | grep -i joyose | head -5
    echo "--- 云控数据库 ---"
    ls -l "$JOYOSE_DB" 2>/dev/null || echo "未找到 $JOYOSE_DB"
    echo "--- 温控缓存 ---"
    ls /cache/miui-thermal/ 2>/dev/null | head -5 || echo "无"
    echo "--- 覆盖库 ---"
    echo "K90系列: warsaw(K90 Ultra) prague(K90 Max) annibale(K90) myron(K90 Pro Max)"
}

case "${1:-status}" in
    status)  do_status ;;
    freeze)  do_freeze "${2:-}" ;;
    probe)   do_probe ;;
    *)
        echo "用法: cloud_ctl.sh status | freeze on|off | probe"
        exit 1
        ;;
esac
