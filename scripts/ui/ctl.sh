#!/system/bin/sh
# ══════════════════════════════════════════════════════════════
#  LuciferNexus — WebUI 控制后端（ctl）
#  WebUI 只发短命令: sh <MODDIR>/scripts/ui/ctl.sh <子命令>
#  子命令:
#    status            引擎与设备状态（KEY:VALUE 行）
#    batt              电池 / 旁路状态（KEY:VALUE 行）
#    bypass on|off     旁路供电开关
#    charge status     充电协议 / 功率诊断（KEY:VALUE 行）
#    charge fast on|off 亮屏快充（解除有线温控降档）
#    charge gear <n>   厂商充电档位（越大越保守）
#    charge probe      导出协议相关节点到 /data/adb/LuciferNexus/charge_probe.txt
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
    *) SELF="${PWD:-.}/$SELF" ;;
esac
UI_DIR="${SELF%/*}"
MODDIR="${UI_DIR%/scripts/ui}"

# ── MODDIR 健壮性 ────────────────────────────────────────────
# WebUI 执行桥在部分管理器（mksh + su -c）下 $0/$PWD 不可靠，推导出的
# MODDIR 可能为空或错路径，进而导致 $MODDIR/scripts/** 全部找不到
# （表现为"功能点了没反应 / 当前机型未知 / 模板不可写"）。
# 以 module.prop 为锚点依次探测候选路径，任一命中即采用。
_mod_ok() { [ -n "$1" ] && [ -f "$1/module.prop" ]; }
if ! _mod_ok "$MODDIR"; then
    for _c in \
        /data/adb/modules/LuciferNexus \
        /data/adb/modules_update/LuciferNexus \
        "$UI_DIR/.." \
        "$UI_DIR/../.." ; do
        if _mod_ok "$_c"; then MODDIR="$_c"; break; fi
    done
fi
# 仍无效则回落到前端约定的固定路径，保证后续拼接至少方向正确
_mod_ok "$MODDIR" || MODDIR="/data/adb/modules/LuciferNexus"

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

# ── charge：充电协议诊断 / 亮屏快充 / 厂商档位 ────────────────
# 参考社区方案（chg_thermal_42c、MiFastCharge、FreePPS）的实测结论：
#   · 小米 HyperOS 的充电策略由 /sys/class/xm_power/charger/charger_thermal 下的
#     厂商节点接管，直接写 battery/current_now 一类的限流会被驱动立刻改回。
#   · wired_thermal_remove = 1 解除有线充电的温控降档（亮屏/高温不再强制掉功率）。
#   · wired_ctrl_limit 是厂商充电档位，数值越大越保守，范围因机型而异。
# 本实现只做「解除降档 + 档位步进」，不硬写电流，避免过流风险；默认关闭。
CHG_CONF="$CONF_DIR/charge.conf"
SYSFS="${SYSFS:-/sys}"   # 可覆盖，便于离线回归测试

# ── 充电节点探测 ─────────────────────────────────────────────
# 各平台导出的节点名并不统一：qcom_smb5 / qcom_battmgr / 标准 typec class /
# 小米 xm_power 各自不同，把单一路径写死就会在某些机型上读空（界面显示 "--"）。
# 这里按「已知候选 → 目录扫描」两级回退，命中即回传节点路径，界面能看到数据来源。

chg_short() {  # 全路径压成 "父目录/文件名"，便于界面展示（纯 shell，不依赖 sed）
    local p="$1" b d
    case "$p" in ""|-) printf '-'; return 0 ;; esac
    p="${p%/}"
    b="${p##*/}"
    d="${p%/*}"
    printf '%s/%s' "${d##*/}" "$b"
}

chg_scan() {  # $1=名称子串(空格分隔) 其余=目录；输出 "值|路径"
    local pats="$1" d f n pat v
    shift
    for d in "$@"; do
        [ -d "$d" ] || continue
        for f in "$d"/*; do
            [ -f "$f" ] || continue
            n="${f##*/}"
            for pat in $pats; do
                case "$n" in
                    *"$pat"*)
                        v=$(cat "$f" 2>/dev/null)
                        case "$v" in ""|unknown|UNKNOWN|Unknown) continue ;; esac
                        printf '%s|%s' "$v" "$f"
                        return 0
                        ;;
                esac
            done
        done
    done
    return 1
}

# CC 方向：优先字符串型节点（normal/reverse 无歧义），其次数字型（1=CC1,2=CC2）
chg_cc() {  # 输出 "状态|原始值|来源"，状态 cc1/cc2/none/-
    local p v st="" raw="" src="" d f
    for p in \
        "$SYSFS"/class/typec/port0/orientation \
        "$SYSFS"/class/power_supply/usb/typec_cc_orientation \
        "$SYSFS"/class/power_supply/usb/cc_orientation \
        "$SYSFS"/class/typec/port0/cc_orientation \
        "$SYSFS"/class/power_supply/port0/cc_orientation \
        "$SYSFS"/class/power_supply/port/cc_orientation ; do
        [ -f "$p" ] || continue
        v=$(cat "$p" 2>/dev/null)
        case "$v" in
            normal|NORMAL|Normal)   st=cc1 ;;
            reverse|REVERSE|Reverse) st=cc2 ;;
            1) st=cc1 ;;
            2) st=cc2 ;;
            0) st=none ;;
            *) st="" ;;
        esac
        [ -n "$st" ] && { raw="$v"; src="$p"; break; }
    done
    if [ -z "$src" ]; then
        for d in "$SYSFS"/class/power_supply/*/ "$SYSFS"/class/typec/*/; do
            [ -d "$d" ] || continue
            for f in "$d"/*cc_orientation "$d"/orientation; do
                [ -f "$f" ] || continue
                v=$(cat "$f" 2>/dev/null)
                case "$v" in ""|unknown|UNKNOWN|Unknown) continue ;; esac
                case "$v" in
                    normal|NORMAL)  st=cc1 ;;
                    reverse|REVERSE) st=cc2 ;;
                    1) st=cc1 ;;
                    2) st=cc2 ;;
                    0) st=none ;;
                    *) continue ;;
                esac
                raw="$v"; src="$f"; break
            done
            [ -n "$src" ] && break
        done
    fi
    printf '%s|%s|%s' "${st:--}" "${raw:--}" "$(chg_short "${src:--}")"
}

chg_pd() {  # PD 合同是否建立：pd_active → typec partner PD 版本 → 高压合同
    local p v
    v=$(cat "$SYSFS"/class/power_supply/usb/pd_active 2>/dev/null)
    case "$v" in 0|1) printf '%s|usb/pd_active' "$v"; return 0 ;; esac
    for p in "$SYSFS"/class/typec/*/usb_power_delivery_revision \
             "$SYSFS"/class/typec/*-partner/usb_power_delivery_revision ; do
        [ -f "$p" ] || continue
        v=$(cat "$p" 2>/dev/null)
        case "$v" in ""|0|0.0|unknown) continue ;; esac
        printf '1|%s' "$(chg_short "$p")"
        return 0
    done
    v=$(cat "$SYSFS"/class/power_supply/usb/voltage_max 2>/dev/null)
    case "$v" in
        ""|*[!0-9]*) ;;
        *) [ "$v" -gt 5000000 ] 2>/dev/null && { printf '1|usb/voltage_max'; return 0; } ;;
    esac
    printf -- '-|-'
}

chg_proto() {  # 充电器类型：优先 real_type，其次 type；输出 "名称|性质|来源"
    local p v
    for p in "$SYSFS"/class/power_supply/usb/real_type "$SYSFS"/class/power_supply/usb/type ; do
        [ -f "$p" ] || continue
        v=$(cat "$p" 2>/dev/null)
        case "$v" in ""|Unknown|unknown|None|none) continue ;; esac
        case "$v" in \[*) v="${v#\[}" ;; esac      # 部分驱动用 [X] 标记当前项
        case "$v" in *\]) v="${v%\]}" ;; esac
        case "$v" in USB_*) v="${v#USB_}" ;; esac  # 统一成 DCP / PD / PD_PPS 等
        printf '%s|direct|%s' "$v" "$(chg_short "$p")"
        return 0
    done
    printf -- '-|none|-'
}

chg_get() {
    local k="$1" d="$2" ln v=""
    if [ -f "$CHG_CONF" ]; then
        while IFS= read -r ln || [ -n "$ln" ]; do
            case "$ln" in "$k="*) v="${ln#*=}" ;; esac
        done < "$CHG_CONF"
    fi
    printf '%s' "${v:-$d}"
}

chg_set() {
    local k="$1" v="$2" fast gear ln f2="" g2=""
    fast=$(chg_get fast_charge 0)
    gear=$(chg_get gear 0)
    [ "$k" = fast_charge ] && fast="$v"
    [ "$k" = gear ] && gear="$v"
    mkdir -p "$CONF_DIR" 2>/dev/null
    printf 'fast_charge=%s\ngear=%s\n' "$fast" "$gear" > "$CHG_CONF" 2>/dev/null || return 1
    [ -f "$CHG_CONF" ] || return 1
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in
            fast_charge=*) f2="${ln#*=}" ;;
            gear=*)        g2="${ln#*=}" ;;
        esac
    done < "$CHG_CONF"
    [ "$f2" = "$fast" ] && [ "$g2" = "$gear" ]
}

do_charge() {
    local op="${2:-status}"
    local b="$SYSFS"/class/power_supply/battery
    local u="$SYSFS"/class/power_supply/usb
    local xm="$SYSFS"/class/xm_power/charger/charger_thermal
    case "$op" in
        status)
            local s l c v t f ue ur tr gear fast xmp bp bpo
            local ccx cc ccraw ccsrc pdx pd pdsrc prx prx2 proto protosrc protonode
            local vmax imax ver fchg pmax xg
            s=$(cat "$b/status" 2>/dev/null)
            l=$(cat "$b/capacity" 2>/dev/null)
            c=$(cat "$b/current_now" 2>/dev/null)
            [ -z "$c" ] && c=$(cat /sys/class/power_supply/bms/current_now 2>/dev/null)
            v=$(cat "$b/voltage_now" 2>/dev/null)
            [ -z "$v" ] && v=$(cat /sys/class/power_supply/bms/voltage_now 2>/dev/null)
            t=$(cat "$b/temp" 2>/dev/null)
            f=$(cat "$b/charge_full" 2>/dev/null)
            [ -z "$f" ] && f=$(cat "$b/charge_full_design" 2>/dev/null)
            ue=$(cat "$u/online" 2>/dev/null)
            ur=$(cat "$u/current_now" 2>/dev/null)
            tr=$(cat "$xm/wired_thermal_remove" 2>/dev/null)
            gear=$(cat "$xm/wired_ctrl_limit" 2>/dev/null)
            fast=$(chg_get fast_charge 0)
            [ -d "$xm" ] && xmp=1 || xmp=0
            # CC 方向：字符串型 typec 节点 → 数字型 power_supply 节点 → 目录扫描
            ccx=$(chg_cc)
            cc="${ccx%%|*}"; ccx="${ccx#*|}"
            ccraw="${ccx%%|*}"; ccsrc="${ccx#*|}"
            # PD 合同：pd_active → typec partner 的 PD 版本 → 高压合同
            pdx=$(chg_pd)
            pd="${pdx%%|*}"; pdsrc="${pdx#*|}"
            # 充电器类型：real_type / type，直接读，不做功率推断
            prx=$(chg_proto)
            proto="${prx%%|*}"; prx2="${prx#*|}"
            protosrc="${prx2%%|*}"; protonode="${prx2#*|}"
            # 协商上限（µV / µA），用于解释"为什么只有 xx W"
            vmax=$(cat "$u/voltage_max" 2>/dev/null)
            imax=$(cat "$u/current_max" 2>/dev/null)
            [ -z "$imax" ] && imax=$(cat "$u/input_current_limit" 2>/dev/null)
            # 小米适配器认证位（拼写就是 pd_verifed，少一个 i）
            ver=$(cat "$u/pd_verifed" 2>/dev/null)
            [ -z "$ver" ] && ver=$(cat "$u/pd_verified" 2>/dev/null)
            if [ -z "$ver" ]; then
                ver=$(chg_scan "pd_verif" /sys/class/power_supply/*/ 2>/dev/null)
                ver="${ver%%|*}"
            fi
            # pmic-glink 导出的厂商充电模式（部分内核有，读不到就空）
            xg=/sys/devices/platform/pmic-glink/pmic_glink.power-supply.0/xiaomi
            fchg=$(cat "$xg/fastchg_mode" 2>/dev/null)
            pmax=$(cat "$xg/power_max" 2>/dev/null)
            local bp=0 bpo
            if [ -f "$MVT_SCRIPT" ]; then
                bpo=$(sh "$MVT_SCRIPT" query-bypass 2>/dev/null)
                case "$bpo" in *1*) bp=1 ;; *) bp=0 ;; esac
            fi
            echo "S:${s}"
            echo "L:${l}"
            echo "C:${c}"
            echo "V:${v}"
            echo "T:${t}"
            echo "F:${f}"
            echo "USB_ON:${ue}"
            echo "USB_CUR:${ur}"
            echo "USB_TYPE:${proto}"
            echo "USB_TYPE_SRC:${protosrc}"
            echo "USB_TYPE_NODE:${protonode}"
            echo "PD:${pd}"
            echo "PD_SRC:${pdsrc}"
            echo "CC:${cc}"
            echo "CC_RAW:${ccraw}"
            echo "CC_SRC:${ccsrc}"
            echo "VMAX:${vmax}"
            echo "IMAX:${imax}"
            echo "VER:${ver}"
            echo "FASTCHG:${fchg}"
            echo "POWER_MAX:${pmax}"
            echo "XM:${xmp}"
            echo "TR:${tr}"
            echo "GEAR:${gear}"
            echo "FAST:${fast}"
            echo "GEAR_SAVED:$(chg_get gear 0)"
            echo "BP:${bp}"
            ;;
        fast)
            local v="${3:-}"
            case "$v" in on|off) ;; *) echo "ERR:arg"; return 1 ;; esac
            local tv=0; [ "$v" = "on" ] && tv=1
            if [ ! -e "$xm/wired_thermal_remove" ]; then
                echo "ERR:no-xm-node"; return 1
            fi
            chg_set fast_charge "$tv" || { echo "ERR:write-cfg"; return 1; }
            printf '%s' "$tv" > "$xm/wired_thermal_remove" 2>/dev/null
            local chk
            chk=$(cat "$xm/wired_thermal_remove" 2>/dev/null)
            if [ "$chk" = "$tv" ]; then
                [ "$tv" = 1 ] && log charge WARN "WebUI 开启亮屏快充（已解除有线温控降档）"
                [ "$tv" = 0 ] && log charge INFO "WebUI 关闭亮屏快充（交回官方温控）"
                echo "OK:fast-$v"
            else
                echo "ERR:node-reject"
            fi
            ;;
        gear)
            local v="${3:-}"
            [ -n "$v" ] || { echo "ERR:arg"; return 1; }
            case "$v" in *[!0-9]*) echo "ERR:arg"; return 1 ;; esac
            [ "$v" -ge 0 ] && [ "$v" -le 40 ] || { echo "ERR:range"; return 1; }
            if [ ! -e "$xm/wired_ctrl_limit" ]; then
                echo "ERR:no-xm-node"; return 1
            fi
            printf '%s' "$v" > "$xm/wired_ctrl_limit" 2>/dev/null
            local chk
            chk=$(cat "$xm/wired_ctrl_limit" 2>/dev/null)
            if [ "$chk" = "$v" ]; then
                chg_set gear "$v"
                log charge INFO "WebUI 充电档位 -> $v"
                echo "OK:gear-$v"
            else
                echo "ERR:node-reject"
            fi
            ;;
        probe)
            # 只导出与协议判定相关的节点 + 厂商 / typec 全量，避免整树 dump 撑爆执行桥。
            # 结果落盘，便于用户直接把文件发回来定位。
            local p n d out
            out="$DATA_DIR/charge_probe.txt"
            {
                echo "# LuciferNexus charge probe"
                echo "[summary]"
                echo "CC=$(chg_cc)"
                echo "PD=$(chg_pd)"
                echo "PROTO=$(chg_proto)"
                echo "VER=$(cat "$u/pd_verifed" 2>/dev/null)"
                echo "[battery]"
                for n in status capacity current_now voltage_now temp charge_type health charge_full charge_full_design charge_counter cycle_count; do
                    [ -f "$b/$n" ] && echo "battery.$n=$(cat "$b/$n" 2>/dev/null)"
                done
                echo "[usb]"
                for n in online present type real_type voltage_now voltage_max current_max input_current_limit pd_active typec_cc_orientation typec_mode typec_power_role pd_verifed; do
                    [ -f "$u/$n" ] && echo "usb.$n=$(cat "$u/$n" 2>/dev/null)"
                done
                echo "[usb-all]"
                for p in "$u"/*; do
                    [ -f "$p" ] || continue
                    echo "usb.${p##*/}=$(cat "$p" 2>/dev/null)"
                done
                echo "[xm_power]"
                for d in "$SYSFS"/class/xm_power/*/ "$SYSFS"/class/xm_power/*/*/; do
                    [ -d "$d" ] || continue
                    for p in "$d"*; do
                        [ -f "$p" ] || continue
                        echo "${d#"$SYSFS"/class/xm_power/}${p##*/}=$(cat "$p" 2>/dev/null)"
                    done
                done
                echo "[typec]"
                for d in "$SYSFS"/class/typec/*/; do
                    [ -d "$d" ] || continue
                    for p in "$d"*; do
                        [ -f "$p" ] || continue
                        echo "${d#"$SYSFS"/class/typec/}${p##*/}=$(cat "$p" 2>/dev/null)"
                    done
                done
                echo "[power_supply]"
                for d in "$SYSFS"/class/power_supply/*/; do
                    [ -d "$d" ] || continue
                    echo "node=${d#"$SYSFS"/class/power_supply/}"
                done
            } > "$out" 2>/dev/null
            echo "CC=$(chg_cc)"
            echo "PD=$(chg_pd)"
            echo "PROTO=$(chg_proto)"
            echo "FILE=$out"
            ;;
        *)
            echo "ERR:usage charge status|fast on|off|gear <n>|probe"
            ;;
    esac
}

# ── 频率定频（CPU / GPU）───────────────────────────────────────
# 引擎在 scripts/freq/，这里只做命令代理与状态合并，避免 UI 直接拼路径。
FREQ_CTL="$MODDIR/scripts/freq/freq_ctl.sh"
CLOUD_CTL="$MODDIR/scripts/cloud/cloud_ctl.sh"
FREQ_WATCH="$MODDIR/scripts/freq/freq_watch.sh"
FREQ_CONF="$CONF_DIR/game_freq.conf"

freq_ensure_watch() {
    freq_watch_alive && return 0
    sh "$FREQ_WATCH" start >/dev/null 2>&1 &
}

freq_watch_alive() {
    local p="$DATA_DIR/state/freq_watch.pid" pid
    [ -f "$p" ] || return 1
    pid=$(cat "$p" 2>/dev/null)
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    [ -d "/proc/$pid" ]
}

do_cloud() {
    local op="${2:-status}"
    [ -f "$CLOUD_CTL" ] || { echo "ERR:引擎缺失"; return 1; }
    case "$op" in
        status) sh "$CLOUD_CTL" status ;;
        probe)  sh "$CLOUD_CTL" probe ;;
        freeze) sh "$CLOUD_CTL" freeze "${3:-}" ;;
        set)
            # WebUI 的开关走这里：set enabled 1/0 → freeze on/off
            case "$3" in
                enabled)
                    if [ "$4" = "1" ]; then sh "$CLOUD_CTL" freeze on; else sh "$CLOUD_CTL" freeze off; fi
                    ;;
                *) echo "ERR:arg" ;;
            esac
            ;;
        *) echo "ERR:op" ;;
    esac
}

do_freq() {
    local op="${2:-status}"
    [ -f "$FREQ_CTL" ] || { echo "ERR:引擎缺失"; return 1; }
    case "$op" in
        status)
            sh "$FREQ_CTL" status 2>/dev/null | while IFS= read -r _l; do echo "$_l"; done
            if freq_watch_alive; then echo "WATCH:1"; else echo "WATCH:0"; fi
            ;;
        probe)    sh "$FREQ_CTL" probe ;;
        apply)    sh "$FREQ_CTL" apply "${3:-}" "${4:-}" ;;
        restore)  sh "$FREQ_CTL" restore ;;
        set)
            [ -n "$3" ] || { echo "ERR:arg"; return 1; }
            case "$3" in
                enabled)
                    sh "$FREQ_CTL" set enabled "$4" || { echo "ERR:write"; return 1; }
                    if [ "$4" = "1" ]; then
                        freq_ensure_watch
                        echo "OK:enabled"
                    else
                        sh "$FREQ_WATCH" stop >/dev/null 2>&1
                        echo "OK:disabled"
                    fi
                    ;;
                *)
                    sh "$FREQ_CTL" set "$3" "$4"
                    # 手动开关即时生效，不必等下一轮
                    case "$3" in manual|profile|lock)
                        freq_ensure_watch
                        # 改档位/锁死后立即按新配置写一次，不用等守护下一轮
                        freq_watch_alive && sleep 0.2 && sh "$FREQ_CTL" apply >/dev/null 2>&1
                        ;;
                    esac
                    ;;
            esac
            ;;
        start)
            sh "$FREQ_CTL" set enabled 1 >/dev/null 2>&1
            freq_watch_alive && { echo "OK:already"; return 0; }
            freq_ensure_watch
            echo "OK:started"
            ;;
        stop)
            sh "$FREQ_WATCH" stop >/dev/null 2>&1
            sh "$FREQ_CTL" set enabled 0 >/dev/null 2>&1
            echo "OK:stopped"
            ;;
        once)     sh "$FREQ_WATCH" once ;;
        front)
            # 取当前前台包名，供"添加当前应用"用：点击触发，低频，允许 pipe
            local line tok
            line=$(dumpsys activity activities 2>/dev/null | grep -m1 -E 'topResumedActivity=|mResumedActivity:')
            [ -n "$line" ] || { echo "ERR:no-foreground"; return 1; }
            for tok in $line; do
                case "$tok" in
                    */*.*) echo "PKG:${tok%%/*}"; return 0 ;;
                esac
            done
            echo "ERR:parse"
            ;;
        app-add)
            local pkg="$3" cur
            case "$pkg" in ''|*[!A-Za-z0-9._]*) echo "ERR:bad-pkg"; return 1 ;; esac
            cur=$(sh "$FREQ_CTL" status 2>/dev/null | while IFS= read -r _l; do
                case "$_l" in APPS:*) echo "${_l#APPS:}" ;; esac
            done)
            case ",$cur," in
                *",$pkg,"*) echo "OK:exists"; return 0 ;;
            esac
            if [ -z "$cur" ]; then cur="$pkg"; else cur="$cur,$pkg"; fi
            sh "$FREQ_CTL" set apps "$cur" >/dev/null 2>&1
            echo "OK:added:$pkg"
            ;;
        app-del)
            local pkg="$3" cur out="" one
            [ -n "$pkg" ] || { echo "ERR:arg"; return 1; }
            cur=$(sh "$FREQ_CTL" status 2>/dev/null | while IFS= read -r _l; do
                case "$_l" in APPS:*) echo "${_l#APPS:}" ;; esac
            done)
            for one in $(printf '%s' "$cur" | tr ',' ' '); do
                [ -n "$one" ] || continue
                [ "$one" = "$pkg" ] && continue
                if [ -z "$out" ]; then out="$one"; else out="$out,$one"; fi
            done
            sh "$FREQ_CTL" set apps "$out" >/dev/null 2>&1
            echo "OK:removed:$pkg"
            ;;
        *)
            echo "ERR:usage freq status|probe|apply|restore|set|start|stop|once|front|app-add|app-del"
            ;;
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
    # 游戏定频同样独立配置
    local fc="$CONF_DIR/game_freq.conf"
    local gv=0
    [ -f "$fc" ] && gv=$(grep '^enabled=' "$fc" 2>/dev/null | cut -d'=' -f2)
    [ -z "$gv" ] && gv=0
    [ "$gv" = "1" ] && echo "gamefreq=enabled" || echo "gamefreq=disabled"
    # 云控治理：独立配置，默认关闭
    local cc="$CONF_DIR/cloud.conf"
    local cv=0
    [ -f "$cc" ] && cv=$(grep '^freeze=' "$cc" 2>/dev/null | cut -d'=' -f2)
    [ -z "$cv" ] && cv=0
    [ "$cv" = "1" ] && echo "cloudcontrol=enabled" || echo "cloudcontrol=disabled"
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
            gamefreq) do_freq freq set enabled 1 >/dev/null 2>&1; echo "OK:游戏定频已启用" ;;
            cloudcontrol) do_cloud cloud freeze on >/dev/null 2>&1; echo "OK:云控已冻结（需重启 Joyose 生效）" ;;
            *)       echo "OK:已启用" ;;
        esac
    else
        set_feature_state "$fid" disabled
        case "$fid" in
            nexus-core)  do_stop >/dev/null; echo "OK:线程调度已停用" ;;
            mvt)     pkill -f "[m]vt_thermal" 2>/dev/null; echo "OK:动态温控已停用" ;;
            nexus-cache) pkill -f "[n]exus-cache" 2>/dev/null; echo "OK:缓存感知已停用" ;;
            scene)   echo "OK:Scene 已停用，需重启模块生效" ;;
            gamefreq) do_freq freq set enabled 0 >/dev/null 2>&1; echo "OK:游戏定频已停用" ;;
            cloudcontrol) do_cloud cloud freeze off >/dev/null 2>&1; echo "OK:云控已恢复" ;;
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
    echo "FPS:$([ -f "$MODDIR/scripts/game/fps_unlock.sh" ] && echo 1 || echo 0)"
    echo "FPSTPL:$([ -f "$MODDIR/scripts/game/fps_config.conf" ] && echo 1 || echo 0)"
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
# ── 游戏帧率：内联兜底（不依赖 fps_unlock.sh 是否存在）────────
# 执行桥路径异常 / 模块更新未完成时，$MODDIR/scripts/game/fps_unlock.sh 可能
# 找不到，原实现会整条链路哑掉（= "当前机型未知 / 写入失败"）。
# 这里用纯 shell 实现最小闭环：读配置 / 写配置 / resetprop 伪装。
GFPS_SPOOF_MODEL="2604FRK1EC"
GFPS_SPOOF_MARKET="REDMI K90 Ultra"
GFPS_SPOOF_DEVICE="warsaw"
GFPS_SPOOF_PROP_SRC="$MODDIR/scripts/game/spoof.prop"
GFPS_SPOOF_PROP_DST="$MODDIR/system.prop"
GFPS_SPOOF_KEYS="ro.product.model ro.product.marketname ro.product.device ro.product.name ro.build.product
ro.product.system.model ro.product.system.device ro.product.system.name
ro.product.vendor.model ro.product.vendor.device ro.product.vendor.name
ro.product.odm.model ro.product.odm.device ro.product.odm.name
ro.product.product.model ro.product.product.device ro.product.product.name"

_gfps_read_env() {
    local conf="$CONF_DIR/game_fps.conf" ln u=1 s=0
    if [ -f "$conf" ]; then
        while IFS= read -r ln || [ -n "$ln" ]; do
            case "$ln" in
                fps_unlock=*) case "${ln#fps_unlock=}" in 0|1) u="${ln#fps_unlock=}" ;; esac ;;
                fps_spoof=*)  case "${ln#fps_spoof=}"  in 0|1) s="${ln#fps_spoof=}"  ;; esac ;;
            esac
        done < "$conf"
    fi
    printf '%s %s' "$u" "$s"
}

_gfps_write() {
    local k="$1" v="$2" conf="$CONF_DIR/game_fps.conf" env u s ln chk=""
    env=$(_gfps_read_env); u=${env% *}; s=${env#* }
    [ "$k" = fps_unlock ] && u="$v"
    [ "$k" = fps_spoof ]  && s="$v"
    mkdir -p "$CONF_DIR" 2>/dev/null
    printf '# game fps config\nfps_unlock=%s\nfps_spoof=%s\n' "$u" "$s" > "$conf" 2>/dev/null || return 1
    [ -f "$conf" ] || return 1
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in "${k}="*) chk="${ln#*=}" ;; esac
    done < "$conf"
    [ "$chk" = "$v" ]
}

_gfps_find_resetprop() {
    local c
    for c in /data/adb/magisk/resetprop /data/adb/ksu/bin/resetprop /data/adb/ap/bin/resetprop; do
        [ -x "$c" ] && { echo "$c"; return 0; }
    done
    for c in /data/adb/modules/*/system/bin/resetprop; do
        [ -x "$c" ] && { echo "$c"; return 0; }
    done
    c=$(command -v resetprop 2>/dev/null)
    [ -n "$c" ] && { echo "$c"; return 0; }
    command -v magisk >/dev/null 2>&1 && { echo "magisk"; return 0; }
    return 1
}

_gfps_setprop() {
    local rp="$1" p="$2" v="$3"
    if [ "$rp" = "magisk" ]; then
        magisk --resetprop "$p" "$v" >/dev/null 2>&1
    else
        "$rp" "$p" "$v" >/dev/null 2>&1
    fi
}

_gfps_inline_status() {
    local env u s model refresh prop_on active rp
    env=$(_gfps_read_env); u=${env% *}; s=${env#* }
    model=$(getprop ro.product.model 2>/dev/null)
    [ -n "$model" ] || model="未知"
    refresh=$(settings get system peak_refresh_rate 2>/dev/null)
    prop_on=0; [ -f "$GFPS_SPOOF_PROP_DST" ] && prop_on=1
    active=0; [ "$model" = "$GFPS_SPOOF_MODEL" ] && active=1
    rp=0; [ -n "$(_gfps_find_resetprop)" ] && rp=1
    echo "ENABLED:${u}"
    echo "SPOOF_CFG:${s}"
    echo "SPOOF_PROP:${prop_on}"
    echo "SPOOF_ACTIVE:${active}"
    echo "SPOOF_ON:${prop_on}"
    echo "SPOOF_MODEL:${GFPS_SPOOF_MARKET} (${GFPS_SPOOF_MODEL})"
    echo "MODEL:${model}"
    echo "REFRESH:${refresh}"
    echo "INI_COUNT:0"
    echo "GAME_RUNNING:$(pgrep -f com.tencent.tmgp.pubgmhd >/dev/null 2>&1 && echo 1 || echo 0)"
    echo "RESETPROP:${rp}"
}

# system.prop 与 dex2oat 共用，按标记段隔离，只动 spoof 段
_gfps_write_prop() {
    local tmp="${GFPS_SPOOF_PROP_DST}.tmp" ln inside=0
    [ -f "$GFPS_SPOOF_PROP_SRC" ] || return 1
    : > "$tmp" 2>/dev/null || return 1
    if [ -f "$GFPS_SPOOF_PROP_DST" ]; then
        while IFS= read -r ln || [ -n "$ln" ]; do
            case "$ln" in
                "# >>> spoof >>>") inside=1; continue ;;
                "# <<< spoof <<<") inside=0; continue ;;
            esac
            [ "$inside" = 0 ] && printf '%s\n' "$ln" >> "$tmp" 2>/dev/null
        done < "$GFPS_SPOOF_PROP_DST"
    fi
    {
        echo "# >>> spoof >>>"
        cat "$GFPS_SPOOF_PROP_SRC"
        echo "# <<< spoof <<<"
    } >> "$tmp" 2>/dev/null
    mv -f "$tmp" "$GFPS_SPOOF_PROP_DST" 2>/dev/null
}

_gfps_drop_prop() {
    local tmp="${GFPS_SPOOF_PROP_DST}.tmp" ln inside=0 keep=0
    [ -f "$GFPS_SPOOF_PROP_DST" ] || return 0
    : > "$tmp" 2>/dev/null || return 1
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in
            "# >>> spoof >>>") inside=1; continue ;;
            "# <<< spoof <<<") inside=0; continue ;;
        esac
        [ "$inside" = 0 ] && printf '%s\n' "$ln" >> "$tmp" 2>/dev/null
    done < "$GFPS_SPOOF_PROP_DST"
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in
            ''|'#'*) continue ;;
            *=*) keep=1 ;;
        esac
    done < "$tmp"
    if [ "$keep" = 1 ]; then
        mv -f "$tmp" "$GFPS_SPOOF_PROP_DST" 2>/dev/null
    else
        rm -f "$tmp" "$GFPS_SPOOF_PROP_DST" 2>/dev/null
    fi
    return 0
}

_gfps_prop_ok() {
    local ln f=0
    [ -f "$GFPS_SPOOF_PROP_DST" ] || return 1
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in "ro.product.model=$GFPS_SPOOF_MODEL") f=1 ;; esac
    done < "$GFPS_SPOOF_PROP_DST"
    [ "$f" = 1 ]
}

_gfps_inline_spoof_on() {
    local orig="$CONF_DIR/game_props_orig.conf" p v rp
    if [ ! -f "$orig" ]; then
        {
            for p in $GFPS_SPOOF_KEYS; do
                v=$(getprop "$p" 2>/dev/null)
                [ -n "$v" ] && echo "$p=$v"
            done
        } > "$orig" 2>/dev/null
    fi
    # 核心：写 system.prop 的 spoof 段，重启后由框架在 zygote 之前应用
    _gfps_write_prop
    # 有 resetprop 就顺带改运行期属性
    rp=$(_gfps_find_resetprop)
    [ -n "$rp" ] && [ -f "$GFPS_SPOOF_PROP_SRC" ] && {
        while IFS= read -r ln || [ -n "$ln" ]; do
            case "$ln" in
                ro.*=*)
                    p="${ln%%=*}"; v="${ln#*=}"
                    [ -n "$v" ] && _gfps_setprop "$rp" "$p" "$v"
                    ;;
            esac
        done < "$GFPS_SPOOF_PROP_SRC"
    }
    return 0
}

_gfps_inline_spoof_off() {
    # 摘掉 spoof 段，下次开机不再应用；dex2oat 段保留
    _gfps_drop_prop
    local orig="$CONF_DIR/game_props_orig.conf" ln p v rp
    rp=$(_gfps_find_resetprop)
    [ -n "$rp" ] && [ -f "$orig" ] && {
        while IFS= read -r ln || [ -n "$ln" ]; do
            case "$ln" in
                ro.*=*)
                    p="${ln%%=*}"; v="${ln#*=}"
                    [ -n "$v" ] && _gfps_setprop "$rp" "$p" "$v"
                    ;;
            esac
        done < "$orig"
    }
    rm -f "$CONF_DIR/.fps_spoof_on" 2>/dev/null
}

do_gamefps() {
    local op="${2:-get}"
    local FPS="$MODDIR/scripts/game/fps_unlock.sh"
    local CONF="$CONF_DIR/game_fps.conf"
    local TPL="$MODDIR/scripts/game/fps_config.conf"
    local have_fps=0; [ -f "$FPS" ] && have_fps=1
    case "$op" in
        get)
            local out=""
            [ "$have_fps" = 1 ] && out=$(sh "$FPS" status 2>/dev/null)
            if [ -n "$out" ]; then echo "$out"; else _gfps_inline_status; fi
            ;;
        on|off)
            local v=1; [ "$op" = "off" ] && v=0
            local w="" ok=0
            [ "$have_fps" = 1 ] && w=$(sh "$FPS" set fps_unlock "$v" 2>/dev/null)
            case "$w" in OK:*) ok=1 ;; esac
            [ "$ok" = 1 ] || { _gfps_write fps_unlock "$v" && ok=1; }
            if [ "$ok" = 1 ]; then
                if [ "$have_fps" = 1 ]; then
                    if [ "$v" = 1 ]; then sh "$FPS" apply >/dev/null 2>&1; else sh "$FPS" restore >/dev/null 2>&1; fi
                fi
                log game INFO "WebUI 帧率解锁 -> $op"
                echo "OK:$op"
            else
                log game WARN "帧率解锁开关写入失败 ($CONF)"
                echo "ERR:write-failed MODDIR=$MODDIR FPS=$have_fps TPL=$([ -f "$TPL" ] && echo 1 || echo 0) DIR=$([ -w "$CONF_DIR" ] && echo 1 || echo 0)"
            fi
            ;;
        spoof)
            local v="${3:-}"
            case "$v" in on) v=1 ;; off) v=0 ;; *) echo "ERR:arg"; return 1 ;; esac
            local w="" ok=0
            [ "$have_fps" = 1 ] && w=$(sh "$FPS" set fps_spoof "$v" 2>/dev/null)
            case "$w" in OK:*) ok=1 ;; esac
            [ "$ok" = 1 ] || { _gfps_write fps_spoof "$v" && ok=1; }
            if [ "$ok" = 1 ]; then
                if [ "$v" = 0 ]; then
                    [ "$have_fps" = 1 ] && sh "$FPS" spoof-off >/dev/null 2>&1
                    _gfps_inline_spoof_off
                    pkill -f "[f]ps_unlock.sh watch" 2>/dev/null
                else
                    # 核心路径是 system.prop + 重启：zygote 在开机时把
                    # Build.MODEL 缓存成静态字段，运行期 resetprop 改不动它。
                    if [ "$have_fps" = 1 ]; then
                        sh "$FPS" spoof-on >/dev/null 2>&1
                    fi
                    # 子脚本没写成（不存在 / 路径错 / 不可写）时内联补齐
                    _gfps_prop_ok || _gfps_inline_spoof_on
                    [ "$have_fps" = 1 ] && sh "$FPS" start-watch >/dev/null 2>&1
                fi
                log game INFO "WebUI 机型伪装 -> $v"
                echo "OK:spoof-$v"
            else
                log game WARN "机型伪装开关写入失败 ($CONF)"
                echo "ERR:write-failed MODDIR=$MODDIR FPS=$have_fps TPL=$([ -f "$TPL" ] && echo 1 || echo 0) DIR=$([ -w "$CONF_DIR" ] && echo 1 || echo 0)"
            fi
            ;;
        apply)
            [ "$have_fps" = 1 ] && sh "$FPS" apply >/dev/null 2>&1
            echo "OK:applied"
            ;;
        *)
            echo "ERR:usage gamefps get|on|off|spoof|apply"
            ;;
    esac
}

# ── 重启设备（让 system.prop 在 zygote 启动前生效）──
do_reboot() {
    log module INFO "WebUI 请求重启设备"
    echo "OK:rebooting"
    sync 2>/dev/null
    ( sleep 2; svc power reboot 2>/dev/null || reboot 2>/dev/null ) >/dev/null 2>&1 &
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
    charge)      do_charge "$@" ;;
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
    freq)        do_freq "$@" ;;
    cloud)       do_cloud "$@" ;;
    reboot)      do_reboot ;;
    bugreport)   do_bugreport ;;
    paths)       do_paths ;;
    *)           echo "ERR:unknown-command ${1:-}" ;;
esac
