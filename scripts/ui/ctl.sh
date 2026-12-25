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
#    charge boost status|on|off  极限充电加速（改写 dtbo 分区，全米系骁龙机型自动适配）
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
DATA_DIR="${LN_DATA:-/data/adb/LuciferNexus}"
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
BAA_SCRIPT="$MODDIR/scripts/battery/baa_disable.sh"
DEV_CONF="$CONF_DIR/device.conf"

# ── 小米专属功能门禁（shell 层硬拦截，WebUI 只是第一道）──
is_xiaomi_dev() {
    local v=""
    [ -f "$DEV_CONF" ] && v=$(grep '^IS_XIAOMI=' "$DEV_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2)
    if [ -z "$v" ]; then
        case "$(getprop ro.product.brand 2>/dev/null)" in
            Xiaomi|Redmi|POCO|xiaomi|redmi|poco) v=1 ;;
        esac
        [ -n "$(getprop ro.miui.ui.version.name 2>/dev/null)" ] && v=1
        [ -n "$(getprop ro.mi.os.version.name 2>/dev/null)" ] && v=1
    fi
    [ "$v" = "1" ]
}
XIAOMI_ONLY_FEATURES="batteryunlock cloudcontrol"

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

    # 平台真相优先读安装期落盘的 device.conf
    local _sid _snm _deep _xm _pf _dv _psid _pcnt
    _sid=""; _snm=""; _deep=""; _xm="0"
    if [ -f "$DEV_CONF" ]; then
        _sid=$(grep '^SOC_ID=' "$DEV_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2)
        _snm=$(grep '^SOC_NAME=' "$DEV_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2-)
        _deep=$(grep '^DEEP_SUPPORT=' "$DEV_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2)
        _xm=$(grep '^IS_XIAOMI=' "$DEV_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2)
    fi
    # 自愈：device.conf 缺失、字段空、或写着 0 时，回落到「安装期裁剪后剩下的 platform conf」。
    # 安装期写 device.conf 可能失败（解压顺序、空间不足、OTA 后残留旧文件），
    # 一旦落成 0，游戏定频与温控上限会永久静默降级且不报错——真机上就是这么发生的。
    # 裁剪切保证 platform 目录最多只剩当前平台的一个 conf，读它等于读硬件能力声明本身，
    # 所以它的优先级高于 device.conf 这个缓存。
    if [ "$_deep" != "1" ]; then
        # 先确定「当前是哪个平台」：device.conf 优先，缺失时回落 getprop
        # （RO 上 ro.soc.model 可能带 -AB 之类后缀，剥掉再拼文件名）。
        _psid="$_sid"
        if [ -z "$_psid" ] || [ "$_psid" = "unknown" ]; then
            _psid=$(getprop ro.soc.model 2>/dev/null | tr 'A-Z' 'a-z')
            _psid="${_psid%%-*}"
        fi
        _pf=""
        if [ -n "$_psid" ] && [ "$_psid" != "unknown" ]; then
            _pf="$MODDIR/scripts/platform/${_psid}.conf"
            if [ ! -f "$_pf" ]; then
                # 只在目录恰好剩一份时兜底：多份时 head -1 会取到别的平台，
                # 把未知设备误判成可写频，和 service.sh 的 platform_deep 保持同一规则。
                _pcnt=$(ls "$MODDIR"/scripts/platform/*.conf 2>/dev/null | wc -l)
                if [ "$_pcnt" = "1" ]; then
                    _pf=$(ls "$MODDIR"/scripts/platform/*.conf 2>/dev/null | head -n1)
                else
                    _pf=""
                fi
            fi
        fi
        if [ -n "$_pf" ] && [ -f "$_pf" ]; then
            _dv=$(grep '^DEEP_SUPPORT=' "$_pf" 2>/dev/null | head -n1 | cut -d'=' -f2)
            case "$_dv" in 0|1) _deep="$_dv" ;; esac
        fi
    fi
    [ -z "$_deep" ] && _deep=0
    is_xiaomi_dev && _xm=1 || _xm=0
    echo "SOC:$(getprop ro.soc.model 2>/dev/null)"
    echo "SOC_ID:${_sid:-unknown}"
    echo "SOC_NAME:${_snm:-}"
    echo "DEEP_SUPPORT:${_deep:-0}"
    echo "SCENE_SUPPORT:$(grep '^SCENE_SUPPORT=' "$DEV_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2)"
    # 本机是否有 BAA 服务：没有就说明不存在老化降压，解容无需开启。
    # 服务名随 ROM 变化（K90 实测 vendor.xiaomi.hardware.batteryantiaging-service），
    # 用通配匹配，避免像旧版那样写死短名、把有服务的机器判成"本机无此功能"而锁死开关。
    local _baa=0 _bf
    for _bf in /vendor/bin/hw/*batteryantiaging* /vendor/bin/hw/*battantiaging*; do
        [ -e "$_bf" ] && { _baa=1; break; }
    done
    echo "BAA_SUPPORT:$_baa"
    echo "IS_XIAOMI:${_xm:-0}"
    echo "BRAND:$(getprop ro.product.brand 2>/dev/null)"
    echo "MODEL:$(getprop ro.product.model 2>/dev/null)"
    echo "MARKET:$(getprop ro.product.marketname 2>/dev/null)"
    echo "ABI:$(getprop ro.product.cpu.abilist 2>/dev/null | cut -d, -f1)"
    echo "PRESENT:$(cat /sys/devices/system/cpu/present 2>/dev/null)"
    echo "CONF:${CONFIG_FILE##*/}"
    # 版本一律从 module.prop 现读，避免前端写死后与模块版本脱节
    local _v _c
    _v=$(grep '^version=' "$MODDIR/module.prop" 2>/dev/null | cut -d= -f2)
    _c=$(grep '^versionCode=' "$MODDIR/module.prop" 2>/dev/null | cut -d= -f2)
    echo "MODULE_VERSION:${_v#v}"
    echo "MODULE_CODE:${_c}"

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
        boost)
            charge_boost "${3:-status}"
            ;;
        *)
            echo "ERR:usage charge status|fast on|off|gear <n>|probe|boost status|on|off"
            ;;
    esac
}

# ── 极限充电加速（融合 Xiaomi-charge-boost 的 dtbo 改写）─────────
# 仅适配红米 K90（annibale）；直接改写 dtbo 分区并重算 AVB，重启生效。
# 数据与备份放在 $DATA_DIR/chargeboost/，不污染原模块目录与 Xiaomi-charge-boost。
# Bootloader 解锁检测：优先读内核启动参数/bootconfig（隐藏 BL 的模块如 TrickyStore
# 只会 resetprop 改系统属性，改不到这里）；读不到再回退系统属性。返回 0=已解锁。
bl_unlocked() {
    local raw vbs fl
    raw=$(cat "${BL_CMDLINE:-/proc/cmdline}" 2>/dev/null; cat "${BL_BOOTCONFIG:-/proc/bootconfig}" 2>/dev/null)
    vbs=$(printf '%s\n' "$raw" | sed -n 's/.*verifiedbootstate[= ]*"\?\([a-z]*\)"\?.*/\1/p' | head -1)
    fl=$(printf '%s\n' "$raw" | sed -n 's/.*flash\.locked[= ]*"\?\([0-9]*\)"\?.*/\1/p' | head -1)
    [ "$vbs" = "orange" ] && return 0
    [ "$fl" = "0" ] && return 0
    [ "$(getprop ro.boot.verifiedbootstate 2>/dev/null)" = "orange" ] && return 0
    [ "$(getprop ro.boot.flash.locked 2>/dev/null)" = "0" ] && return 0
    [ "$(getprop ro.boot.vbmeta.device_state 2>/dev/null)" = "unlocked" ] && return 0
    return 1
}

# 展示用的 verifiedbootstate：启动参数优先，系统属性兜底
bl_vbstate() {
    local raw st
    raw=$(cat "${BL_CMDLINE:-/proc/cmdline}" 2>/dev/null; cat "${BL_BOOTCONFIG:-/proc/bootconfig}" 2>/dev/null)
    st=$(printf '%s\n' "$raw" | sed -n 's/.*verifiedbootstate[= ]*"\?\([a-z]*\)"\?.*/\1/p' | head -1)
    [ -n "$st" ] || st=$(getprop ro.boot.verifiedbootstate 2>/dev/null)
    echo "${st:-unknown}"
}

charge_boost() {
    local op="${1:-status}"
    local bdir="$MODDIR/scripts/chargeboost"
    local ddir="$DATA_DIR/chargeboost/dtbo"
    local sysout code supported=0 gen=1 mname="小米" mx=20500 mi=15500 soc="" brd="" pcr="" dcode=""
    # 复用 Xiaomi-charge-boost 的机型识别：已适配机型用表内参数，其它米系骁龙机型走通用逐项比对
    sysout=$(sh "$bdir/sysinfo.sh" 2>/dev/null)
    code=$(printf '%s\n' "$sysout" | sed -n '2p')
    if [ -f "$bdir/models.sh" ]; then
        MCB_ROOT="$bdir"
        . "$bdir/models.sh"
        dcode=$(detect_code 2>/dev/null) || dcode="$code"
        [ -n "$dcode" ] && code="$dcode"
        model_load "$code" 2>/dev/null
        if brd=$(brand_check "$code" 2>/dev/null) && pcr=$(platform_check "$SOC" 2>/dev/null); then
            supported=1
            mname="$MN"; mx="$MX"; mi="$MI"; gen="$GEN"; soc="$SOC"
        fi
    fi
    # Bootloader 锁定检测：锁定/强制 AVB 校验时禁止改写 dtbo（重算不了 vbmeta 签名，会无法开机）
    # 仅确认已解锁才放行；缺省按锁定处理
    local locked=1 vbstate
    vbstate=$(bl_vbstate)
    if bl_unlocked; then
        locked=0
    fi
    # 兜底：本模块曾成功改写 dtbo 并正常启动（存在写入记录），说明 BL 必然已解锁；
    # 避免隐藏 BL 的模块把属性伪装成 green/locked=1 时被误判
    if [ "$locked" = "1" ] && ls "$ddir"/written* >/dev/null 2>&1; then
        locked=0
    fi
    case "$op" in
        status)
            echo "SUPPORTED:${supported}"
            echo "CODE:${code:-unknown}"
            echo "MODEL:${mname}"
            echo "SOC:${soc}"
            echo "GEN:${gen}"
            echo "MI:${mi}"
            echo "MX:${mx}"
            echo "LOCKED:${locked}"
            echo "VBSTATE:${vbstate:-unknown}"
            if [ "$supported" != 1 ]; then
                echo "STATE:none"
                return 0
            fi
            local S st I=- V=- T=- pend=0 wt bt
            S=$(getprop ro.boot.slot_suffix 2>/dev/null)
            st=$(cat "$ddir/state$S" 2>/dev/null)
            [ -n "$st" ] || st=none
            if [ -f "$ddir/conf$S" ]; then read -r I V T _ < "$ddir/conf$S"; fi
            if [ -f "$ddir/written$S" ]; then
                wt=$(stat -c %Y "$ddir/written$S" 2>/dev/null || echo 0)
                bt=$(( $(date +%s 2>/dev/null || echo 0) - $(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0) ))
                [ "$wt" -gt "$bt" ] && pend=1
            fi
            echo "STATE:${st}"
            echo "I:${I:--}"
            echo "V:${V:--}"
            echo "T:${T:--}"
            echo "PENDING:${pend}"
            ;;
        on)
            [ "$supported" = "1" ] || { echo "ERR:仅支持小米/红米骁龙 SM8750/8850/8950/8975 机型（当前 ${code:-未知机型}）"; return 1; }
            if [ "$locked" = "1" ]; then
                log charge ERROR "极限充电加速（dtbo）已拒绝：Bootloader 已锁定（verifiedbootstate=${vbstate:-unknown}）"
                echo "ERR:Bootloader 已锁定（${vbstate:-unknown}），改写 dtbo 会导致无法开机，已拒绝；请先解锁 BL"
                return 1
            fi
            mkdir -p "$ddir" 2>/dev/null
            chmod 0755 "$bdir/dtbo/dtbopatch" "$bdir/dtbo/dtbopatch.bin" "$bdir/dtbo/dtbomulti" "$bdir/dtbo/dtbofv" "$bdir/dtbo/dtbofv.bin" 2>/dev/null
            local out rc err
            out=$(DTBO_D="$ddir" PROTO_F="$DATA_DIR/chargeboost/proto" sh "$bdir/dtbo/apply.sh" "$mx" 2800 55 - 2>&1)
            rc=$?
            if [ "$rc" = "0" ] && ! printf '%s\n' "$out" | grep -q '^! '; then
                log charge WARN "极限充电加速（dtbo）已写入：${mname} ${mx}mA / 55°C / 2800mV（通用模式=${gen}），重启生效"
                echo "OK:boost-on"
            else
                err=$(printf '%s\n' "$out" | grep '^! ' | tail -n1 | sed 's/^! //')
                [ -n "$err" ] || err="写入失败 rc=$rc"
                log charge ERROR "极限充电加速（dtbo）开启失败：$err"
                echo "ERR:$err"
                return 1
            fi
            ;;
        off)
            [ "$supported" = "1" ] || { echo "ERR:仅支持小米/红米骁龙 SM8750/8850/8950/8975 机型（当前 ${code:-未知机型}）"; return 1; }
            [ -d "$ddir" ] || { echo "ERR:没有可还原的 dtbo 备份"; return 1; }
            chmod 0755 "$bdir/dtbo/dtbopatch" "$bdir/dtbo/dtbopatch.bin" "$bdir/dtbo/dtbomulti" "$bdir/dtbo/dtbofv" "$bdir/dtbo/dtbofv.bin" 2>/dev/null
            local out rc err
            out=$(DTBO_D="$ddir" PROTO_F="$DATA_DIR/chargeboost/proto" sh "$bdir/dtbo/apply.sh" restore 2>&1)
            rc=$?
            if [ "$rc" = "0" ] && ! printf '%s\n' "$out" | grep -q '^! '; then
                log charge WARN "极限充电加速（dtbo）已还原原厂 dtbo，重启生效"
                echo "OK:boost-off"
            else
                err=$(printf '%s\n' "$out" | grep '^! ' | tail -n1 | sed 's/^! //')
                [ -n "$err" ] || err="还原失败 rc=$rc"
                log charge ERROR "极限充电加速（dtbo）还原失败：$err"
                echo "ERR:$err"
                return 1
            fi
            ;;
        *)
            echo "ERR:usage charge boost status|on|off"
            return 1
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
        batteryunlock) echo "电池解容|scripts/battery/baa_disable.sh||" ;;
        *)       return 1 ;;
    esac
}

do_feat_list() {
    local id st
    for id in nexus-core scene mvt nexus-cache dex2oat vulkan webui; do
        st=$(feature_state_of "$id")
        echo "${id}=${st}"
    done
    # 游戏帧率解锁独立于 feature_state，从自身配置读取。
    # 注意：实际生效的是外置的 $CONF_DIR/game_fps.conf，模块目录里的
    # fps_config.conf 只是出厂模板，永远不会被开关改写。读错文件会让首页
    # 开关永远显示「已启用」——这正是「关不掉」的原因。
    local fps="$CONF_DIR/game_fps.conf"
    [ -f "$fps" ] || fps="$MODDIR/scripts/game/fps_config.conf"
    local fv=1 _line
    if [ -f "$fps" ]; then
        while IFS= read -r _line || [ -n "$_line" ]; do
            _line="${_line%$(printf '\r')}"
            case "$_line" in fps_unlock=*) fv="${_line#fps_unlock=}" ;; esac
        done < "$fps"
    fi
    [ -n "$fv" ] || fv=1
    [ "$fv" = "1" ] && echo "gamefps=enabled" || echo "gamefps=disabled"
    # 游戏定频同样独立配置（同上：统一读外置目录）
    local fc="$CONF_DIR/game_freq.conf"
    local gv=0
    if [ -f "$fc" ]; then
        while IFS= read -r _line || [ -n "$_line" ]; do
            _line="${_line%$(printf '\r')}"
            case "$_line" in enabled=*) gv="${_line#enabled=}" ;; esac
        done < "$fc"
    fi
    [ -n "$gv" ] || gv=0
    [ "$gv" = "1" ] && echo "gamefreq=enabled" || echo "gamefreq=disabled"
    # 云控治理：独立配置，默认关闭
    local cc="$CONF_DIR/cloud.conf"
    local cv=0
    [ -f "$cc" ] && cv=$(grep '^freeze=' "$cc" 2>/dev/null | cut -d'=' -f2)
    [ -z "$cv" ] && cv=0
    [ "$cv" = "1" ] && echo "cloudcontrol=enabled" || echo "cloudcontrol=disabled"
    # 电池解容：独立配置，默认关闭（危险功能，必须显式开启）
    local bc="$CONF_DIR/battery_unlock.conf"
    local bv=0
    if [ -f "$bc" ]; then
        bv=$(grep '^enabled=' "$bc" 2>/dev/null | head -n1 | cut -d'=' -f2)
    fi
    [ -z "$bv" ] && bv=0
    [ "$bv" = "1" ] && echo "batteryunlock=enabled" || echo "batteryunlock=disabled"
}

do_feat() {
    local op="$2" fid="$3"
    case "$fid" in
        ''|feature|list) do_feat_list; return 0 ;;
    esac
    case "$op" in on|enable) op=enable ;; off|disable) op=disable ;; *) echo "ERR:操作"; return 1 ;; esac

    # 小米专属功能：非小米设备一律拒绝，即使直接调 ctl 也不放行
    case " $XIAOMI_ONLY_FEATURES " in
        *" $fid "*)
            if ! is_xiaomi_dev; then echo "ERR:XIAOMI_ONLY"; return 1; fi
            ;;
    esac

    if [ "$op" = "enable" ]; then
        set_feature_state "$fid" enabled
        case "$fid" in
            nexus-core)  do_start >/dev/null; echo "OK:线程调度已启用" ;;
            mvt)     [ -f "$MVT_SCRIPT" ] && { pkill -f "[m]vt_thermal" 2>/dev/null; sleep 0.3; nohup sh "$MVT_SCRIPT" >/dev/null 2>&1 & }; echo "OK:动态温控已启用" ;;
            nexus-cache) [ -f "$MODDIR/nexus-cache/nexus-cache" ] && { ( cd "$MODDIR/nexus-cache" && nohup ./nexus-cache >/dev/null 2>&1 & ); echo "OK:缓存感知已启用"; } || echo "OK:缓存感知已启用(待重启生效)" ;;
            scene)   echo "OK:Scene 已启用，需重启模块生效" ;;
            gamefreq) do_freq freq set enabled 1 >/dev/null 2>&1; echo "OK:游戏定频已启用" ;;
            cloudcontrol) do_cloud cloud freeze on >/dev/null 2>&1; echo "OK:云控已冻结（需重启 Joyose 生效）" ;;
            batteryunlock)
                [ -f "$BAA_SCRIPT" ] || { echo "ERR:脚本缺失"; return 1; }
                chmod 0755 "$BAA_SCRIPT" 2>/dev/null
                # 解容是「禁用 BAA 老化降压」：失败必须回滚状态，
                # 否则界面显示已启用、实际服务还在跑。
                # 用返回码判定并把 stdout / stderr 分流：KSU/APatch 无
                # resetprop、kill 或 tar 的告警会写 stderr，若用 2>&1 合并再
                # case OK:* 判断，会被这些噪音打断，误报「开启失败」——
                # 而实际覆盖文件与 enabled=1 早已落盘、重启后正常生效。
                _bt="${LOG_DIR}/.baa_on.$$"
                mkdir -p "$LOG_DIR" 2>/dev/null
                sh "$BAA_SCRIPT" on >"${_bt}.out" 2>"${_bt}.err"
                _brc=$?
                if [ "$_brc" -eq 0 ]; then
                    set_feature_state "$fid" enabled
                    echo "OK:电池解容已启用（需完整重启生效）"
                else
                    set_feature_state "$fid" disabled
                    _be=$(tail -n1 "${_bt}.err" 2>/dev/null)
                    [ -n "$_be" ] || _be=$(tail -n1 "${_bt}.out" 2>/dev/null)
                    echo "ERR:${_be:-开启失败}"
                    rm -f "${_bt}.out" "${_bt}.err"
                    return 1
                fi
                rm -f "${_bt}.out" "${_bt}.err" ;;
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
            batteryunlock)
                # 不吞返回码：数据还原失败时不能报"已关闭"了事，
                # 用户需要知道备份还在、可以手动恢复。
                if [ -f "$BAA_SCRIPT" ]; then
                    _bo=$(sh "$BAA_SCRIPT" off 2>&1 | tail -n1)
                    case "$_bo" in
                        OK:off)           echo "OK:电池解容已关闭" ;;
                        ERR:RESTORE_FAIL) echo "ERR:解容已关闭，但学习数据还原失败（备份保留，可手动恢复）" ;;
                        *)                echo "ERR:解容关闭异常${_bo:+（$_bo）}" ;;
                    esac
                else
                    echo "ERR:脚本缺失"
                fi ;;
            *)       echo "OK:已停用" ;;
        esac
    fi
    log service INFO "功能 ${fid} -> ${op}"
}

# ── 电池解容（BAA 老化降压禁用）──
do_batteryunlock() {
    [ -f "$BAA_SCRIPT" ] || { echo "ERR:脚本缺失"; return 1; }
    is_xiaomi_dev || { echo "ERR:XIAOMI_ONLY"; return 1; }
    case "$2" in
        status) sh "$BAA_SCRIPT" status ;;
        on)     sh "$BAA_SCRIPT" on ;;
        off)    sh "$BAA_SCRIPT" off ;;
        apply)  sh "$BAA_SCRIPT" apply ;;
        backup) sh "$BAA_SCRIPT" backup ;;
        restore) sh "$BAA_SCRIPT" restore ;;
        *)      echo "ERR:用法 status|on|off|apply|backup|restore" ;;
    esac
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
    local thermal_ok=1    # 没有 .orig 时视为不适用

    # 1) 温控配置文件
    if [ -f "$BACKUP_DIR/thermal-normal.conf.orig" ]; then
        thermal_ok=0
        if mkdir -p /data/vendor/thermal/config 2>/dev/null &&
           cp -f "$BACKUP_DIR/thermal-normal.conf.orig" /data/vendor/thermal/config/thermal-normal.conf 2>/dev/null; then
            thermal_ok=1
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

    # 温控是唯一不可逆项：orig 存在却没写回去，必须报失败。
    # 否则调用方（卸载流程）会当作已还原，把唯一的 .orig 快照删掉。
    if [ "$thermal_ok" != "1" ]; then
        log service ERR "温控配置还原失败：orig 存在但未写回"
        echo "ERR:thermal_restore_failed"
        return 1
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
    if [ "$op" = "compile" ]; then
        local sub="${3:-status}"
        local script="$MODDIR/scripts/dex2oat/dex2oat_compile.sh"
        local work="$DATA_DIR/dex2oat"
        local sf="$work/compile.state"
        case "$sub" in
            start)
                local scope="${4:-third}"
                case "$scope" in third|all) ;; *) echo "ERR:scope"; return 1 ;; esac
                if [ "$cur" = "verify" ]; then echo "ERR:verify-mode"; return 1; fi
                local pid
                pid=$(sed -n 's/^PID://p' "$sf" 2>/dev/null | head -1)
                if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then echo "ERR:busy"; return 1; fi
                [ -f "$script" ] || { echo "ERR:no-script"; return 1; }
                mkdir -p "$work" 2>/dev/null
                rm -f "$work/compile.stop" 2>/dev/null
                if command -v setsid >/dev/null 2>&1; then
                    MODDIR="$MODDIR" LN_DATA="$DATA_DIR" setsid sh "$script" run "$scope" </dev/null >/dev/null 2>&1 &
                else
                    MODDIR="$MODDIR" LN_DATA="$DATA_DIR" nohup sh "$script" run "$scope" </dev/null >/dev/null 2>&1 &
                fi
                echo "OK:started"
                ;;
            stop)
                mkdir -p "$work" 2>/dev/null
                touch "$work/compile.stop" 2>/dev/null
                echo "OK:stopping"
                ;;
            status)
                if [ -f "$sf" ]; then
                    # 进程已消失但状态还停在 RUNNING=1（被系统杀死/异常退出）时自动纠正
                    if grep -q '^RUNNING:1' "$sf" 2>/dev/null; then
                        local pid st now
                        pid=$(sed -n 's/^PID://p' "$sf" 2>/dev/null | head -1)
                        st=$(sed -n 's/^START://p' "$sf" 2>/dev/null | head -1)
                        now=$(date +%s 2>/dev/null || echo 0)
                        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
                            :
                        elif [ -z "$pid" ] && [ -n "$st" ] && [ $((now - st)) -lt 15 ] 2>/dev/null; then
                            :   # 刚启动，脚本尚未写入 PID
                        else
                            sed -i 's/^RUNNING:1$/RUNNING:0/' "$sf" 2>/dev/null
                            sed -i 's/^STOPPED:0$/STOPPED:2/' "$sf" 2>/dev/null
                            grep -q '^FINISH:.' "$sf" 2>/dev/null || echo "FINISH:${now}" >> "$sf" 2>/dev/null
                        fi
                    fi
                    cat "$sf"
                else
                    echo "RUNNING:0"
                    echo "TOTAL:0"
                    echo "DONE:0"
                    echo "OK:0"
                    echo "FAIL:0"
                    echo "CURRENT:"
                    echo "SCOPE:"
                    echo "MODE:"
                    echo "START:"
                    echo "FINISH:"
                    echo "STOPPED:0"
                fi
                ;;
            *) echo "ERR:arg"; return 1 ;;
        esac
        return 0
    fi
    echo "MODE:$cur"
    echo "APPS_THIRD:$(pm list packages -3 2>/dev/null | wc -l | tr -d ' ')"
    echo "APPS_ALL:$(pm list packages 2>/dev/null | wc -l | tr -d ' ')"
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

# ── 游戏帧率 / 机型伪装 ──
# 全部逻辑集中在 scripts/game/fps_unlock.sh：
#   模板库、属性族展开、原值快照、system.prop 落盘、resetprop 同步。
# ctl 只做参数校验与转发，避免两份实现漂移。
do_gamefps() {
    local op="${2:-get}"
    local FPS="$MODDIR/scripts/game/fps_unlock.sh"
    local have_fps=0; [ -f "$FPS" ] && have_fps=1

    if [ "$have_fps" != 1 ]; then
        if [ "$op" = "get" ]; then
            echo "ENABLED:1"
            echo "SPOOF_CFG:0"
            echo "SPOOF_PROP:0"
            echo "SPOOF_ACTIVE:0"
            echo "MODEL:未知"
            echo "TEMPLATE_COUNT:0"
        fi
        echo "ERR:no-script"
        return 1
    fi

    case "$op" in
        get)
            sh "$FPS" status 2>/dev/null
            ;;
        templates)
            sh "$FPS" templates 2>/dev/null
            ;;
        on|off)
            local v=1; [ "$op" = "off" ] && v=0
            local w
            w=$(sh "$FPS" set fps_unlock "$v" 2>/dev/null)
            case "$w" in
                OK:*)
                    if [ "$v" = 1 ]; then
                        sh "$FPS" apply >/dev/null 2>&1
                    else
                        sh "$FPS" restore >/dev/null 2>&1
                    fi
                    log game INFO "WebUI 帧率解锁 -> $op"
                    echo "OK:$op"
                    ;;
                *)
                    log game WARN "帧率解锁开关写入失败 ($CONF_DIR/game_fps.conf)"
                    echo "ERR:write-failed $w"
                    ;;
            esac
            ;;
        spoof)
            # spoof on <模板id> [full] | spoof off
            local act="${3:-}" id="${4:-}" full="${5:-}" out
            case "$act" in
                on)
                    out=$(sh "$FPS" spoof on "$id" "$full" 2>/dev/null)
                    case "$out" in
                        OK:*) log game INFO "WebUI 机型伪装 -> $out"; echo "$out" ;;
                        *)    echo "ERR:spoof-failed $out" ;;
                    esac
                    ;;
                off)
                    sh "$FPS" spoof off >/dev/null 2>&1
                    log game INFO "WebUI 机型伪装 -> off"
                    echo "OK:spoof-off"
                    ;;
                *)
                    echo "ERR:usage gamefps spoof on <id> [full] | spoof off"
                    ;;
            esac
            ;;
        apply)
            sh "$FPS" apply >/dev/null 2>&1
            echo "OK:applied"
            ;;
        mode)
            local m="${3:-}" mo
            mo=$(sh "$FPS" mode "$m" 2>/dev/null)
            case "$mo" in
                OK:*) log game INFO "WebUI 伪装范围 -> $m"; echo "$mo" ;;
                *per-app-removed*) echo "ERR:per-app-removed" ;;
                *)    echo "ERR:mode $mo" ;;
            esac
            ;;
        pkgs)
            shift 2
            # 保留 stderr：写入失败时把真实原因带回 WebUI，而不是只显示"添加失败"
            sh "$FPS" pkgs "$@" 2>&1
            ;;
        full)
            local fo
            fo=$(sh "$FPS" full "${3:-}" 2>&1)
            case "$fo" in
                OK:*) log game INFO "WebUI 完整伪装 -> ${3:-}"; echo "$fo" ;;
                *)    echo "ERR:full $fo" ;;
            esac
            ;;
        tpl-save)
            local ts
            shift 2
            ts=$(sh "$FPS" tpl-save "$@" 2>/dev/null)
            case "$ts" in
                OK:*) log game INFO "WebUI 保存自定义模板"; echo "$ts" ;;
                *)    echo "ERR:tpl-save $ts" ;;
            esac
            ;;
        tpl-del)
            local td
            td=$(sh "$FPS" tpl-del "${3:-}" 2>/dev/null)
            case "$td" in
                OK:*) log game INFO "WebUI 删除自定义模板"; echo "$td" ;;
                *)    echo "ERR:tpl-del $td" ;;
            esac
            ;;
        *)
            echo "ERR:usage gamefps get|on|off|templates|spoof|full|mode|pkgs|tpl-save|tpl-del|apply"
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
    batteryunlock) do_batteryunlock "$@" ;;
    reboot)      do_reboot ;;
    bugreport)   do_bugreport ;;
    paths)       do_paths ;;
    *)           echo "ERR:unknown-command ${1:-}" ;;
esac
