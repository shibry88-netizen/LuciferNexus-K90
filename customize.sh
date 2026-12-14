SKIPUNZIP=1

# 防止 Magisk util_functions.sh 的 set -e 因某个 best-effort 命令(如 ls/cp/pm 探测)返回非0而中断整个安装
set +e

INSTALL_LOG="$MODPATH/log/install.log"
mkdir -p "$MODPATH/log" 2>/dev/null

install_log() {
    local ts=$(date '+%Y-%m-%d %H:%M:%S')
    local level="${1:-INFO}"
    shift
    local msg="$*"
    echo "[$ts] [$level] $msg" >> "$INSTALL_LOG" 2>/dev/null
}

log_info()  { install_log "INFO"  "$@"; }
log_ok()    { install_log "OK"    "$@"; }
log_warn()  { install_log "WARN"  "$@"; }
log_error() { install_log "ERROR" "$@"; }
log_step()  { install_log "STEP"  "$@"; }

log_info "LuciferNexus 安装开始"
log_info "ZIP文件: $ZIPFILE"
log_info "安装路径: $MODPATH"

# v5.7.0 起移除 per-app：删掉旧版本残留的 Zygisk 组件与伴生配置，
# 否则升级后 Zygisk Next 仍会加载旧 so，继续在进程里留下匿名可执行映射。
rm -rf /data/adb/modules/LuciferNexus/zygisk 2>/dev/null
rm -rf /data/adb/modules_update/LuciferNexus/zygisk 2>/dev/null
rm -rf "$MODPATH/zygisk" 2>/dev/null
rm -f /data/adb/LuciferNexus/config/spoof_app.conf 2>/dev/null

# K90 专版：安装全程无交互，所有可选项一律采用推荐默认（全量安装 / 继续 / 开启）
wait_for_volume_key() { echo "1"; return 0; }

INSTALL_CORE=1
INSTALL_SCENE=1
INSTALL_WEBUI=1
INSTALL_MVT=1
INSTALL_DEX2OAT=1
INSTALL_CACHE=1
INSTALL_VULKAN=1
INSTALL_COMPAT=0
INHERIT_CONFIG=0

SOC_MODEL_RAW=$(getprop ro.soc.model)
HARDWARE_RAW=$(getprop ro.hardware)
SOC_PLATFORM=$(getprop ro.board.platform)
SOC_MODEL=$(echo "$SOC_MODEL_RAW" | tr 'A-Z' 'a-z')
# 部分 ROM 的 ro.soc.model 带 -AB / -AC 之类后缀（如 SM8750-AB）。
# 不剥掉就会落到 case 的 *) 分支 → SOC_ID=unknown → 裁剪切删光 scripts/platform
# → 运行期连"按平台声明自愈"都没料可读，永久降级且不可恢复。
# 运行期（ctl.sh / service.sh）早已按"可能带后缀"处理，安装期必须拉齐。
SOC_MODEL="${SOC_MODEL%%-*}"
HARDWARE=$(echo "$HARDWARE_RAW" | tr 'A-Z' 'a-z')

# 机型识别
DEVICE_MODEL=$(getprop ro.product.model 2>/dev/null)
DEVICE_BRAND=$(getprop ro.product.brand 2>/dev/null)
DEVICE_NAME=$(getprop ro.product.device 2>/dev/null)
MARKET_NAME=$(getprop ro.product.marketname 2>/dev/null)
# 小米系判定：brand 为主，MIUI/HyperOS 属性兜底（部分改版机 brand 被第三方 ROM 改写）
IS_XIAOMI=0
case "$DEVICE_BRAND" in
    Xiaomi|Redmi|POCO|xiaomi|redmi|poco|XIAOMI|REDMI|POCOPHONE) IS_XIAOMI=1 ;;
esac
if [ "$IS_XIAOMI" != "1" ]; then
    _mi=$(getprop ro.miui.ui.version.name 2>/dev/null)
    _hy=$(getprop ro.mi.os.version.name 2>/dev/null)
    if [ -n "$_mi" ] || [ -n "$_hy" ]; then IS_XIAOMI=1; fi
fi
MIUI_VERSION=$(getprop ro.miui.ui.version.name 2>/dev/null)
HYPEROS_VERSION=$(getprop ro.mi.os.version.name 2>/dev/null)
ANDROID_VERSION=$(getprop ro.build.version.release 2>/dev/null)
SDK_VERSION=$(getprop ro.build.version.sdk 2>/dev/null)
BUILD_DISPLAY=$(getprop ro.build.display.id 2>/dev/null)

# 机型名称映射（代号 → 具体机型）
get_device_name() {
    local codename="$1"
    case "$codename" in
        # ========== 骁龙8 Elite (SM8750) ==========
        haotian) echo "小米15 Pro" ;;
        peridot) echo "小米15" ;;
        # ========== 骁龙8 Gen3 (SM8650) ==========
        houji) echo "小米14" ;;
        shennong) echo "小米14 Pro" ;;
        manet) echo "Redmi K70 Pro" ;;
        dada) echo "小米14 Civi" ;;
        # ========== 骁龙8 Gen2 (SM8550) ==========
        nuwa) echo "小米13 Pro" ;;
        fuxi) echo "小米13" ;;
        babylon) echo "小米13 Ultra" ;;
        socrates) echo "Redmi K60 Pro" ;;
        mondrian) echo "Redmi K60" ;;
        vermeer) echo "Redmi K70" ;;
        # ========== 骁龙8 Gen1 (SM8450) ==========
        star) echo "小米12 Pro" ;;
        odin) echo "小米12" ;;
        thor) echo "小米12 Ultra" ;;
        unicorn) echo "小米MIX Fold 3" ;;
        # ========== 骁龙888 (SM8350) ==========
        venus) echo "小米11 Pro" ;;
        mars) echo "小米11" ;;
        supergalaxy) echo "Redmi K40 Pro" ;;
        # ========== 骁龙870/865 (SM8250) ==========
        joyeuse) echo "Redmi K40" ;;
        alioth) echo "Redmi K40" ;;
        cepheus) echo "小米10 Pro" ;;
        raphael) echo "小米10" ;;
        # ========== 骁龙780G (SM7325) ==========
        vela) echo "小米11 Lite 5G" ;;
        # ========== 一加 OnePlus ==========
        pineapple) echo "一加12" ;;
        banana) echo "一加 Ace 3" ;;
        pajero) echo "一加 Ace 3 Pro" ;;
        # ========== OPPO ==========
        phoenix) echo "OPPO Find X7" ;;
        hunt) echo "OPPO Find X7 Ultra" ;;
        # ========== realme ==========
        RMX3700) echo "realme GT5 Pro" ;;
        RMX3706) echo "realme GT5" ;;
        # ========== vivo ==========
        V2254A) echo "vivo X100 Pro" ;;
        V2256A) echo "vivo X100" ;;
        V2324A) echo "vivo X200 Pro" ;;
        V2322A) echo "vivo X200" ;;
        V2306A) echo "iQOO 12 Pro" ;;
        V2305A) echo "iQOO 12" ;;
        # ========== 三星 Samsung ==========
        SM-S928B) echo "Galaxy S24 Ultra" ;;
        SM-S926B) echo "Galaxy S24+" ;;
        SM-S921B) echo "Galaxy S24" ;;
        SM-S918B) echo "Galaxy S23 Ultra" ;;
        SM-S916B) echo "Galaxy S23+" ;;
        SM-S911B) echo "Galaxy S23" ;;
        SM-A556B) echo "Galaxy A55" ;;
        SM-A546B) echo "Galaxy A54" ;;
        # ========== 荣耀 Honor ==========
        BVL-AN16) echo "Magic6 Pro" ;;
        BVL-AN00) echo "Magic6" ;;
        # ========== 华为 Huawei ==========
        ALN-AL10) echo "Mate 60 Pro+" ;;
        ALN-AL00) echo "Mate 60 Pro" ;;
        TAS-AL00) echo "Mate 40 Pro" ;;
        # ========== 天玑 (Dimensity) ==========
        rothko) echo "Redmi K70 至尊版" ;;
        *) echo "" ;;
    esac
}

# 获取友好机型名称
FRIENDLY_NAME=""
if [ -n "$DEVICE_NAME" ]; then
    FRIENDLY_NAME=$(get_device_name "$DEVICE_NAME")
fi
# 如果映射表中没有，使用原始型号
if [ -z "$FRIENDLY_NAME" ] && [ -n "$DEVICE_MODEL" ]; then
    FRIENDLY_NAME="$DEVICE_MODEL"
fi

# 系统类型检测
SYSTEM_TYPE=""
if [ -n "$HYPEROS_VERSION" ]; then
    SYSTEM_TYPE="HyperOS $HYPEROS_VERSION"
elif [ -n "$MIUI_VERSION" ]; then
    SYSTEM_TYPE="MIUI $MIUI_VERSION"
elif [ -n "$ANDROID_VERSION" ]; then
    SYSTEM_TYPE="Android $ANDROID_VERSION"
fi

ROOT_TYPE="未知"
[ -n "$MAGISK_VER_CODE" ] && ROOT_TYPE="Magisk $MAGISK_VER_CODE"
[ -n "$APATCH_VER_CODE" ] && ROOT_TYPE="APatch $APATCH_VER_CODE"
[ -f "/data/adb/ksu/version" ] && ROOT_TYPE="KernelSU"

INSTALL_KSUWEBUI=0

log_info "设备检测: SOC=$SOC_MODEL_RAW Hardware=$HARDWARE_RAW Platform=$SOC_PLATFORM"
log_info "机型: $DEVICE_BRAND $DEVICE_MODEL ($DEVICE_NAME)"
log_info "系统: MIUI=$MIUI_VERSION HyperOS=$HYPEROS_VERSION"
log_info "Root类型: $ROOT_TYPE 架构: $ARCH"

# SOC 映射（内置映射表，支持 ro.soc.model 精确匹配 + ro.hardware 前缀匹配）
SOC_NAME=""
SOC_FOLDER=""
# v5.8：机型库从「K90 单平台」扩展为骁龙 888 → 8 Elite Gen 5 / 天玑 9000 → 9400+。
# SOC_ID 用于匹配 scripts/platform/<id>.conf；SOC_FOLDER 决定沿用哪套现成调度配置。
# 注意：只有 sm8750 有完整 8E 配置集，其余平台会由安装流程自动跳过 Scene，
# 并用运行时读取的真实 OPP 走通用调度，绝不套用 8E 的频率数值。
SOC_ID=""
DEEP_SUPPORT=0
case "$SOC_MODEL" in
    sm8750) SOC_NAME="骁龙 8 Elite";         SOC_ID="sm8750"; SOC_FOLDER="8E" ;;
    sm8850) SOC_NAME="骁龙 8 Elite Gen 5";   SOC_ID="sm8850"; SOC_FOLDER="8E5" ;;
    sm8650) SOC_NAME="骁龙 8 Gen 3";         SOC_ID="sm8650"; SOC_FOLDER="8gen3" ;;
    sm8550) SOC_NAME="骁龙 8 Gen 2";         SOC_ID="sm8550"; SOC_FOLDER="8gen2" ;;
    sm8475) SOC_NAME="骁龙 8+ Gen 1";        SOC_ID="sm8475"; SOC_FOLDER="8gen1" ;;
    sm8450) SOC_NAME="骁龙 8 Gen 1";         SOC_ID="sm8450"; SOC_FOLDER="8gen1" ;;
    sm8350) SOC_NAME="骁龙 888 / 888+";      SOC_ID="sm8350"; SOC_FOLDER="888" ;;
    sm8735) SOC_NAME="骁龙 8s Gen 4";        SOC_ID="sm8735"; SOC_FOLDER="8Sgen4" ;;
    sm7675) SOC_NAME="骁龙 8s Gen 3";        SOC_ID="sm7675"; SOC_FOLDER="8Sgen3" ;;
    mt6991) SOC_NAME="天玑 9400 / 9400+";    SOC_ID="mt6991"; SOC_FOLDER="d9400" ;;
    mt6989) SOC_NAME="天玑 9300 / 9300+";    SOC_ID="mt6989"; SOC_FOLDER="d9300" ;;
    mt6985) SOC_NAME="天玑 9100 / 9200 / 9200+"; SOC_ID="mt6985"; SOC_FOLDER="d9200" ;;
    mt6983) SOC_NAME="天玑 9000 / 9000+";    SOC_ID="mt6983"; SOC_FOLDER="d9000" ;;
    *) SOC_NAME="未收录处理器"; SOC_ID="unknown"; SOC_FOLDER="" ;;
esac

# ro.hardware 兜底（ro.soc.model 为空时）
if [ -z "$SOC_MODEL" ] && [ -n "$HARDWARE" ]; then
    SOC_MODEL="$HARDWARE"
    case "$SOC_MODEL" in
        sm8750*) SOC_NAME="骁龙 8 Elite"; SOC_ID="sm8750"; SOC_FOLDER="8E" ;;
        sm8850*) SOC_NAME="骁龙 8 Elite Gen 5"; SOC_ID="sm8850"; SOC_FOLDER="8E5" ;;
        sm8650*) SOC_NAME="骁龙 8 Gen 3"; SOC_ID="sm8650"; SOC_FOLDER="8gen3" ;;
        sm8550*) SOC_NAME="骁龙 8 Gen 2"; SOC_ID="sm8550"; SOC_FOLDER="8gen2" ;;
        sm8475*) SOC_NAME="骁龙 8+ Gen 1"; SOC_ID="sm8475"; SOC_FOLDER="8gen1" ;;
        sm8450*) SOC_NAME="骁龙 8 Gen 1"; SOC_ID="sm8450"; SOC_FOLDER="8gen1" ;;
        sm8350*) SOC_NAME="骁龙 888 / 888+"; SOC_ID="sm8350"; SOC_FOLDER="888" ;;
        sm8735*) SOC_NAME="骁龙 8s Gen 4"; SOC_ID="sm8735"; SOC_FOLDER="8Sgen4" ;;
        sm7675*) SOC_NAME="骁龙 8s Gen 3"; SOC_ID="sm7675"; SOC_FOLDER="8Sgen3" ;;
        mt6991*) SOC_NAME="天玑 9400 / 9400+"; SOC_ID="mt6991"; SOC_FOLDER="d9400" ;;
        mt6989*) SOC_NAME="天玑 9300 / 9300+"; SOC_ID="mt6989"; SOC_FOLDER="d9300" ;;
        mt6985*) SOC_NAME="天玑 9100 / 9200 / 9200+"; SOC_ID="mt6985"; SOC_FOLDER="d9200" ;;
        mt6983*) SOC_NAME="天玑 9000 / 9000+"; SOC_ID="mt6983"; SOC_FOLDER="d9000" ;;
        *) SOC_NAME="未收录处理器"; SOC_ID="unknown"; SOC_FOLDER="" ;;
    esac
fi

# 8Gen3 6核版(1+2+2+1)架构识别：在已识别为 8gen3 基础上，按 CPU 物理核心拓扑细分
# 标准 8Gen3 为 8 核(0-7)；6核 1+2+2+1 版为 0-5 共 6 个核心
#   - 1 个超大核(core 0)
#   - 2 个大核   (core 1-2)
#   - 2 个中核   (core 3-4)
#   - 1 个小核   (core 5)
# 通过读取每核所属 cluster (cpu_capacity / topology) 校验簇结构，避免仅凭最大编号误判
if [ "$SOC_FOLDER" = "8gen3" ]; then
    _cpu_max=0
    _cpu_count=0
    if [ -r /sys/devices/system/cpu/possible ]; then
        _possible=$(cat /sys/devices/system/cpu/possible 2>/dev/null)
        _cpu_max=$(echo "$_possible" | awk -F'[-,]' '{print $NF}')
        _cpu_count=$(echo "$_possible" | awk -F'[-,]' '{n=1; if(NF>=2){n=$NF-$1+1} print n}')
    fi
    if [ -z "$_cpu_max" ] || [ "$_cpu_max" = "0" ]; then
        _cpu_max=$(ls -d /sys/devices/system/cpu/cpu[0-9]* 2>/dev/null | grep -o '[0-9]\+' | sort -n | tail -1)
        _cpu_count=$(ls -d /sys/devices/system/cpu/cpu[0-9]* 2>/dev/null | grep -o '[0-9]\+' | wc -l)
    fi

    # 检测 6 核版：核心数=6 且最大编号=5
    _is_6core=0
    if [ "$_cpu_max" = "5" ] && [ "$_cpu_count" = "6" ]; then
        _is_6core=1
    fi

    # 进一步校验簇结构（1+2+2+1）：读取各核心 capacity，统计不同档位数
    if [ "$_is_6core" = "1" ]; then
        _clusters=""
        for _c in 0 1 2 3 4 5; do
            _cap=""
            if [ -r "/sys/devices/system/cpu/cpu${_c}/cpu_capacity" ]; then
                _cap=$(cat "/sys/devices/system/cpu/cpu${_c}/cpu_capacity" 2>/dev/null)
            fi
            [ -z "$_cap" ] && _cap=$(cat "/sys/devices/system/cpu/cpu${_c}/topology/cluster_id" 2>/dev/null)
            _clusters="${_clusters:+${_clusters}_}${_cap:-?}"
        done
        log_info "8Gen3 核心拓扑: max=$_cpu_max count=$_cpu_count capacity=[$_clusters]"
    fi

    if [ "$_is_6core" = "1" ] && [ -d "${MODPATH:-.}/scripts/config/8gen3 1+2+2+1" ]; then
        SOC_FOLDER="8gen3 1+2+2+1"
        SOC_NAME="8Gen3 (6核 1+2+2+1)"
        log_info "检测到 6 核 1+2+2+1 架构，切换至对应线程配置目录"
    elif [ "$_cpu_max" = "5" ] && [ "$_cpu_count" != "6" ]; then
        log_warn "8Gen3 检测到最大核心为5但核心数非6($_cpu_count)，保持标准8gen3配置"
    fi
fi

# 平台能力声明：只允许已收录平台写频，未收录一律只读
# 不依赖精确文件名：先按 SOC_ID 找，找不到就在 platform 目录里取唯一一份。
# 真机上出现过「SOC_ID 匹配成功、platform 目录里也确实有 conf，但精确路径没命中」
# 导致 DEEP_SUPPORT 落成 0、整个模块静默降级的事故，这里必须留兜底。
_pc=""
if [ -n "$SOC_ID" ] && [ "$SOC_ID" != "unknown" ]; then
    _pc="$MODPATH/scripts/platform/${SOC_ID}.conf"
    if [ ! -f "$_pc" ]; then
        # 注意：本块跑在平台裁剪之前，此刻目录里是整包 13 份 conf，
        # 所以 _pcnt 通常不等于 1，这段兜底在真实安装流程里基本不触发。
        # 真正兜住用户可见症状的是运行期 ctl.sh / service.sh 的自愈（裁剪后
        # 目录只剩一份，能读到硬件声明）。这里保留只是为了极端情况下的防御，
        # 不要指望它修安装期。
        _pcnt=$(ls "$MODPATH"/scripts/platform/*.conf 2>/dev/null | wc -l)
        if [ "$_pcnt" = "1" ]; then
            _pc=$(ls "$MODPATH"/scripts/platform/*.conf 2>/dev/null | head -n1)
        else
            _pc=""
        fi
    fi
fi
if [ -n "$_pc" ] && [ -f "$_pc" ]; then
    DEEP_SUPPORT=$(grep '^DEEP_SUPPORT=' "$_pc" 2>/dev/null | head -n1 | cut -d= -f2)
    case "$DEEP_SUPPORT" in 0|1) ;; *) DEEP_SUPPORT=0 ;; esac
fi
[ -z "$DEEP_SUPPORT" ] && DEEP_SUPPORT=0

SOC_DISPLAY="${SOC_MODEL_RAW:-${HARDWARE_RAW:-${SOC_PLATFORM:-未知}}}"
[ -n "$SOC_NAME" ] && SOC_DISPLAY="${SOC_NAME} (${SOC_DISPLAY})"

# CPU 簇架构（超大核+大核+中核+小核，按容量降序，格式 a+b+c+d）
# 标准 8Gen3 = 2+3+2+1；六核版 8Gen3 = 1+2+2+1（已被上方检测识别为「8gen3 1+2+2+1」）
SOC_CLUSTERS=""
case "${SOC_FOLDER:-8gen3}" in
    "8gen3 1+2+2+1") SOC_CLUSTERS="1+2+2+1" ;;
    8gen3) SOC_CLUSTERS="2+3+2+1" ;;
    8gen2) SOC_CLUSTERS="1+4+3" ;;
    8gen1|888|865|870|780G|695|680) SOC_CLUSTERS="1+3+4" ;;
    8E) SOC_CLUSTERS="2+6" ;;
    8Sgen3|8Sgen4) SOC_CLUSTERS="1+3+2+2" ;;
    d9200|d9200+|d9300|d9300+|d8300|d8200|d9500) SOC_CLUSTERS="1+3+4" ;;
    d8100) SOC_CLUSTERS="1+4+3" ;;
    *) SOC_CLUSTERS="" ;;
esac
# 动态回退：内置表无对应簇时，按真实 CPU 拓扑统计（自动识别六核等变体）
if [ -z "$SOC_CLUSTERS" ] && [ -r /sys/devices/system/cpu/cpu0/cpu_capacity ]; then
    _seen=""; _order=""
    for _c in $(ls -d /sys/devices/system/cpu/cpu[0-9]* 2>/dev/null); do
        _cap=$(cat "$_c/cpu_capacity" 2>/dev/null)
        _hit=0
        for _s in $_seen; do [ "$_s" = "$_cap" ] && _hit=1 && break; done
        [ "$_hit" = "0" ] && _seen="$_seen $_cap" && _order="$_order $_cap"
    done
    _sorted=$(echo $_order | tr ' ' '\n' | sort -rn | tr '\n' ' ')
    _cl=""
    for _cap in $_sorted; do
        _n=0
        for _c in $(ls -d /sys/devices/system/cpu/cpu[0-9]* 2>/dev/null); do
            [ "$(cat "$_c/cpu_capacity" 2>/dev/null)" = "$_cap" ] && _n=$((_n + 1))
        done
        _cl="${_cl:+${_cl}+}${_n}"
    done
    [ -n "$_cl" ] && SOC_CLUSTERS="$_cl"
fi

log_info "SOC检测结果: $SOC_NAME ($SOC_MODEL) → 文件夹: ${SOC_FOLDER:-8gen3} 架构: ${SOC_CLUSTERS:-未知}"

ui_print ""
ui_print "  LuciferNexus 安装程序"
ui_print "  ----------------------------"
ui_print ""
if [ -n "$FRIENDLY_NAME" ]; then
    ui_print "  机型: $FRIENDLY_NAME ($DEVICE_NAME)"
elif [ -n "$DEVICE_BRAND" ] && [ -n "$DEVICE_MODEL" ]; then
    ui_print "  机型: $DEVICE_BRAND $DEVICE_MODEL"
fi
ui_print "  处理器: ${SOC_DISPLAY}"
[ -n "$SOC_CLUSTERS" ] && ui_print "  CPU架构: ${SOC_CLUSTERS:-运行时探测}"
if [ -n "$SYSTEM_TYPE" ]; then
    ui_print "  系统: $SYSTEM_TYPE"
fi
ui_print "  架构: $ARCH | Root: $ROOT_TYPE"
ui_print ""
ui_print "  [!] 动态温控功能目前仅支持小米红米设备"
ui_print ""

if [ "${SOC_NAME:-未知处理器}" = "未知处理器" ]; then
    log_warn "未识别的SOC: $SOC_DISPLAY (使用默认8gen3配置)"
    ui_print "  [!] 未知处理器: ${SOC_DISPLAY}"
    ui_print ""
    ui_print "  该设备未在已知列表中，将使用默认8gen3配置"
    ui_print "  某些功能可能不兼容或无法正常工作"
    ui_print ""
    ui_print "  [+] 音量+ : 继续安装 (使用默认配置)"
    ui_print "  [-] 音量- : 取消安装"
    ui_print "  [ ] 等待  : 取消安装 (15秒)"
    ui_print ""

    unknown_result=$(wait_for_volume_key 15)

    case $unknown_result in
        1)
            log_info "用户选择继续安装（默认配置）"
            ui_print "  [OK] 继续安装（默认8gen3配置）"
            ui_print ""
            ;;
        *)
            log_warn "用户取消安装"
            ui_print ""
            ui_print "  [>>] QQ群反馈"
            ui_print "  [+] 音量+ : 群1 (1076387304)"
            ui_print "  [-] 音量- : 群2 (743551388)"
            ui_print ""

            group_result=$(wait_for_volume_key 10)

            case $group_result in
                1)
                    am start -a android.intent.action.VIEW -d "mqqapi://card/show_pslcard?src_type=internal&version=1&uin=1076387304&card_type=group&source=qrcode" >/dev/null 2>&1 || \
                    am start -a android.intent.action.VIEW -d "https://qm.qq.com/cgi-bin/qm/qr?_wv=1027&k=1076387304" >/dev/null 2>&1
                    ui_print "  [OK] 已打开群1"
                    ;;
                2)
                    am start -a android.intent.action.VIEW -d "mqqapi://card/show_pslcard?src_type=internal&version=1&uin=743551388&card_type=group&source=qrcode" >/dev/null 2>&1 || \
                    am start -a android.intent.action.VIEW -d "https://qm.qq.com/cgi-bin/qm/qr?_wv=1027&k=743551388" >/dev/null 2>&1
                    ui_print "  [OK] 已打开群2"
                    ;;
            esac

            ui_print ""
            abort "用户取消安装"
            ;;
    esac
fi

# 检测旧版本模块
OLD_MODULE=""
OLD_VERSION_TYPE=""  # alk 或 appopt

# 检测 nexus-core 旧版本（兼容多种旧模块名）
for old_name in "LuciferNexus" "LOVE_ALKipt_8Gen3" "LOVE_ALKipt"; do
    old_dir="/data/adb/modules/$old_name"
    if [ -d "$old_dir" ]; then
        # 直接检查是否存在 applist.conf（线程配置文件）
        if [ -f "$old_dir/applist.conf" ]; then
            OLD_MODULE="$old_dir"
            OLD_VERSION_TYPE="alk"
            break
        fi
        # 或者检查 module.prop 是否包含 ALK/LOVE
        if [ -f "$old_dir/module.prop" ] && grep -q "ALK\|LOVE" "$old_dir/module.prop" 2>/dev/null; then
            OLD_MODULE="$old_dir"
            OLD_VERSION_TYPE="alk"
            break
        fi
    fi
done

# 检测 AppOpt 旧版本
if [ -z "$OLD_MODULE" ]; then
    for old_name in "LOVE_AppOpt_8Gen3" "AppOpt"; do
        old_dir="/data/adb/modules/$old_name"
        if [ -d "$old_dir" ] && [ -f "$old_dir/module.prop" ]; then
            OLD_MODULE="$old_dir"
            OLD_VERSION_TYPE="appopt"
            break
        fi
    done
fi

# 读取旧模块版本号（优先 version 字段，回退 versionCode）
get_old_version() {
    local mod_dir="$1"
    local ver=""
    if [ -f "$mod_dir/module.prop" ]; then
        ver=$(grep "^version=" "$mod_dir/module.prop" 2>/dev/null | head -1 | cut -d'=' -f2-)
        if [ -z "$ver" ]; then
            ver=$(grep "^versionCode=" "$mod_dir/module.prop" 2>/dev/null | head -1 | cut -d'=' -f2-)
        fi
    fi
    [ -z "$ver" ] && ver="未知版本"
    echo "$ver"
}

# AppOpt 版本不兼容，直接退出
if [ "$OLD_VERSION_TYPE" = "appopt" ]; then
    OLD_MODULE_NAME=$(basename "$OLD_MODULE")
    OLD_MODULE_VERSION=$(get_old_version "$OLD_MODULE")
    log_error "检测到不兼容的旧版本: $OLD_MODULE_NAME (AppOpt, v$OLD_MODULE_VERSION)"
    ui_print ""
    ui_print "  [>>] 检测到不兼容的旧版本"
    ui_print "  [!] 发现已安装的 AppOpt 版本: $OLD_MODULE_NAME (v${OLD_MODULE_VERSION})"
    ui_print ""
    ui_print "  AppOpt 版本与本模块 (nexus-core) 不兼容"
    ui_print "  请先卸载旧版本后再安装"
    ui_print ""
    ui_print "  操作步骤："
    ui_print "  1. 打开 Magisk/KernelSU 管理器"
    ui_print "  2. 找到并卸载: $OLD_MODULE_NAME (v${OLD_MODULE_VERSION})"
    ui_print "  3. 重启设备"
    ui_print "  4. 重新安装本模块"
    ui_print ""
    abort "检测到不兼容的 AppOpt 版本 $OLD_MODULE_NAME (v$OLD_MODULE_VERSION)，请先卸载后再安装"
fi

# nexus-core 版本可以继承配置（稍后询问用户）

CONFLICT_MODULES=""
CONFLICT_COUNT=0
TOTAL_MODULES=0

log_info "========== 模块冲突检测 =========="

# 从配置文件读取关键词与白名单（直接从zip包读取，此时尚未解压）
# 兼容性说明: 避免使用 <<< here-string 与 unzip -Z1（busybox ash 不支持）
CONFLICT_KEYWORDS=""
CONFLICT_WHITELIST=""
CONFLICT_CONFIG_TMP="${TMPDIR:-/data/local/tmp}/conflict_detect.conf"
unzip -p "$ZIPFILE" "scripts/Conflict Detection/Conflict Detection log.txt" > "$CONFLICT_CONFIG_TMP" 2>/dev/null
# 若文件不存在则 unzip 可能向 stdout 输出提示，过滤掉无关键词/白名单的无效内容
if [ -s "$CONFLICT_CONFIG_TMP" ] && grep -q "\[关键词\]" "$CONFLICT_CONFIG_TMP" 2>/dev/null; then
    SECTION=""
    while IFS= read -r line || [ -n "$line" ]; do
        line=$(echo "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        case "$line" in
            "[关键词]") SECTION="keywords" ;;
            "[白名单]") SECTION="whitelist" ;;
            \#*|"") continue ;;
            *)
                case "$SECTION" in
                    keywords)  [ -z "$CONFLICT_KEYWORDS" ] && CONFLICT_KEYWORDS="$line" || CONFLICT_KEYWORDS="$CONFLICT_KEYWORDS $line" ;;
                    whitelist) [ -z "$CONFLICT_WHITELIST" ] && CONFLICT_WHITELIST="$line" || CONFLICT_WHITELIST="$CONFLICT_WHITELIST $line" ;;
                esac
                ;;
        esac
    done < "$CONFLICT_CONFIG_TMP"
fi
rm -f "$CONFLICT_CONFIG_TMP" 2>/dev/null

# 配置缺失或为空时使用默认值
[ -z "$CONFLICT_KEYWORDS" ] && CONFLICT_KEYWORDS="线程 调度 调度器 CPU调度 调度策略 sched scheduler cpuset 绑核 核心绑定 AppOpt nexus-core ALK scene 云控 cloud 分配 thread 温控 thermal 功耗 节能 省电 性能调度 限频 锁频 超频 降频 变频 perfd 频率控制 解容 解除电池锁容 dex2oat 缓存感知 nexus-cache cgroup配额 时间片 墓碑 进程清理 进程优化 杀后台 游戏加速 游戏调度 boost SchedBooster joyose per-app task_profiles lmkd Lmkd zram swappiness 内存防线 memoryDefense 内存释放 initCacheMemory A0后台优化 A0内存 hookLmkd 优雅后台 后台管理 进程挂起 内存管理"
[ -z "$CONFLICT_WHITELIST" ] && CONFLICT_WHITELIST="scene_systemless extreme_gt scene_swap_controller com.omarea.vtools Eclipse scene_resurgence LuciferNexus LOVE_ALKipt LOVE_AppOpt_8Gen3 LOVE_ALKipt_8Gen3 A0_Memory"

# 关键词 -> 本模块具体功能 的映射（用于冲突提示，方便用户跳过对应功能）
# 格式: 功能名:关键词1 关键词2 ...
CONFLICT_FEATURE_MAP="线程调度功能:线程 调度 调度器 CPU调度 调度策略 sched scheduler cpuset 绑核 核心绑定 nexus-core 分配 thread 性能调度 限频 锁频 超频 降频 变频 perfd 频率控制 游戏调度 游戏加速 boost SchedBooster joyose per-app task_profiles AppOpt
Scene调度功能:scene ALK 调度策略 性能调度 功耗 节能 省电
动态温控功能:温控 thermal 散热
Dex2oat功能:dex2oat 缓存感知
进程内存功能:nexus-cache cgroup配额 时间片 墓碑 进程清理 进程优化 杀后台 进程挂起 cgroup lmkd Lmkd zram swappiness 内存防线 memoryDefense 内存释放 initCacheMemory A0后台优化 A0内存 hookLmkd 优雅后台 后台管理 内存管理
Vulkan渲染功能:vulkan hwui skiavk skia 渲染 渲染引擎 图形渲染 graphics gpu渲染 hwui 渲染优化 VulkanRenderBoost"

log_info "关键词列表: $CONFLICT_KEYWORDS"
log_info "白名单: $CONFLICT_WHITELIST"

for dir in /data/adb/modules/*/; do
    [ -d "$dir" ] || continue
    mod_name=$(basename "$dir")
    [ "$mod_name" = "LuciferNexus" ] && continue
    [ "$mod_name" = "LOVE_ALKipt" ] && continue
    [ "$mod_name" = "LOVE_AppOpt_8Gen3" ] && continue
    [ "$mod_name" = "LOVE_ALKipt_8Gen3" ] && continue
    [ -f "$dir/disable" ] && continue
    # 必须同时存在 module.prop 和 service.sh 才算有效模块
    [ ! -f "$dir/module.prop" ] && continue
    [ ! -f "$dir/service.sh" ] && continue
    mod_name_field=""
    mod_desc=""
    mod_id=""
    mod_name_field=$(grep "^name=" "$dir/module.prop" 2>/dev/null | head -1 | cut -d'=' -f2-)
    mod_desc=$(grep "^description=" "$dir/module.prop" 2>/dev/null | head -1 | cut -d'=' -f2-)
    mod_id=$(grep "^id=" "$dir/module.prop" 2>/dev/null | head -1 | cut -d'=' -f2-)
    # 白名单匹配（目录名/ID/名称/描述任一命中即跳过）
    mod_skip=0
    for wl in $CONFLICT_WHITELIST; do
        if echo "$mod_name $mod_name_field $mod_id" | grep -qi "$wl"; then
            mod_skip=1
            log_info "模块[$mod_name] 命中白名单: $wl"
            break
        fi
    done
    [ "$mod_skip" = "1" ] && continue
    
    TOTAL_MODULES=$((TOTAL_MODULES + 1))
    log_info "模块[$TOTAL_MODULES]: $mod_name"
    log_info "  名称: $mod_name_field"
    log_info "  ID: $mod_id"
    log_info "  描述: $mod_desc"
    
    check_str=$(echo "$mod_name $mod_name_field $mod_id $mod_desc" | tr '[:upper:]' '[:lower:]')
    matched_keyword=""
    for kw in $CONFLICT_KEYWORDS; do
        kw_lower=$(echo "$kw" | tr '[:upper:]' '[:lower:]')
        if echo "$check_str" | grep -qi "$kw_lower"; then
            matched_keyword="$kw"
            CONFLICT_MODULES="$CONFLICT_MODULES $mod_name"
            CONFLICT_COUNT=$((CONFLICT_COUNT + 1))
            break
        fi
    done

    # 判断该冲突模块具体命中了本模块的哪些功能（供提示使用）
    feature_raw=""
    if [ -n "$matched_keyword" ]; then
        feature_raw=$(echo "$CONFLICT_FEATURE_MAP" | while IFS= read -r fmap || [ -n "$fmap" ]; do
            [ -z "$fmap" ] && continue
            fname="${fmap%%:*}"
            fkws="${fmap#*:}"
            for fkw in $fkws; do
                if echo "$check_str" | grep -qi "$fkw"; then
                    echo "$fname"
                    break
                fi
            done
        done)
    fi
    if [ -n "$feature_raw" ]; then
        feature_list=$(echo "$feature_raw" | tr '\n' '、')
        CONFLICT_FEATURE_INFO="$CONFLICT_FEATURE_INFO
    - $mod_name: 可能与 [ $feature_list ] 功能冲突"
        log_warn "  [冲突] $mod_name -> $feature_list"
    elif [ -n "$matched_keyword" ]; then
        CONFLICT_FEATURE_INFO="$CONFLICT_FEATURE_INFO
    - $mod_name: 可能存在冲突 (未明确匹配功能)"
        log_warn "  [冲突] $mod_name (关键词: $matched_keyword)"
    fi
    
    if [ -z "$matched_keyword" ]; then
        log_info "  [通过] 无冲突"
    fi
done

log_info "扫描模块总数: $TOTAL_MODULES"
log_info "冲突模块数量: $CONFLICT_COUNT"
log_info "========== 冲突检测完成 =========="

if [ "$CONFLICT_COUNT" -gt 0 ]; then
    log_warn "检测到 $CONFLICT_COUNT 个冲突模块: $CONFLICT_MODULES"
    ui_print "  [>>] 冲突检测"
    ui_print "  [>] 扫描 $TOTAL_MODULES 个模块, 发现 $CONFLICT_COUNT 个冲突"
    ui_print ""
    for cm in $CONFLICT_MODULES; do
        ui_print "    - $cm"
    done
    ui_print ""
    # 展示具体冲突功能，方便用户跳过
    if [ -n "$CONFLICT_FEATURE_INFO" ]; then
        ui_print "  [!] 冲突模块与本模块的功能关联:"
        ui_print "$CONFLICT_FEATURE_INFO"
        ui_print ""
        ui_print "  [!] 若继续安装，建议在自定义安装中"
        ui_print "      跳过对应冲突功能的安装，避免冲突"
        ui_print ""
    fi
    ui_print "  [+] 音量+ : 忽略冲突，继续安装"
    ui_print "  [-] 音量- : 退出安装"
    ui_print "  [ ] 等待  : 退出安装 (15秒)"
    ui_print ""
    conflict_result=$(wait_for_volume_key 15)
    if [ "$conflict_result" = "1" ]; then
        ui_print "  [OK] 忽略冲突，继续安装"
    else
        ui_print "  [X] 用户取消安装"
        abort "检测到冲突模块，用户取消安装"
    fi
    ui_print ""
fi

# 检测到 nexus-core 旧版本时，询问是否继承配置
if [ -n "$OLD_MODULE" ] && [ "$OLD_VERSION_TYPE" = "alk" ] && [ "$INSTALL_CORE" = "1" ]; then
    OLD_MODULE_NAME=$(basename "$OLD_MODULE")
    OLD_MODULE_VERSION=$(get_old_version "$OLD_MODULE")
    ui_print ""
    ui_print "  [>>] 检测到旧版本模块"
    ui_print "  [!] 发现已安装的 nexus-core 版本: $OLD_MODULE_NAME (v${OLD_MODULE_VERSION})"
    ui_print ""
    ui_print "  是否继承旧版本的配置文件？"
    ui_print "  [+] 音量+ : 继承配置 (推荐)"
    ui_print "  [-] 音量- : 不继承，使用默认配置"
    ui_print "  [ ] 等待  : 继承配置 (15秒)"
    ui_print ""

    inherit_result=$(wait_for_volume_key 15)
    if [ "$inherit_result" = "2" ]; then
        INHERIT_CONFIG=0
        log_info "用户选择不继承旧配置"
        ui_print "  [>] 不继承旧配置，使用默认配置"
    else
        INHERIT_CONFIG=1
        log_info "用户选择继承旧配置"
        ui_print "  [OK] 将继承旧版本配置"
    fi
    ui_print ""
fi

# ==================== 自动模式：按机型/系统/处理器自动判定可安装模块 ====================
# 判定规则：
#   线程调度 / WebUI / dex2oat : 通用，全部安装
#   Scene 调度                 : 需当前 SoC 存在对应配置目录
#   动态温控 (MVT)             : 仅 小米/红米 且 澎湃OS(HyperOS)/MIUI
#   ALKitro 缓存感知           : 仅 arm64 架构
#   Vulkan 渲染优化            : 需 Android 15 (SDK 35) 及以上
# 结果直接写入 INSTALL_* 变量，可安装/排除清单写入 AUTO_INCLUDE / AUTO_EXCLUDE。
auto_detect_modules() {
    AUTO_INCLUDE=""
    AUTO_EXCLUDE=""

    # 米系设备判定：品牌含 xiaomi/redmi，或系统为 HyperOS/MIUI
    _auto_brand=$(echo "${DEVICE_BRAND:-}" | tr 'A-Z' 'a-z')
    IS_MI_DEVICE=0
    case "$_auto_brand" in
        *xiaomi*|*redmi*) IS_MI_DEVICE=1 ;;
        *)
            if [ -n "$HYPEROS_VERSION" ] || [ -n "$MIUI_VERSION" ] || [ -n "$(getprop ro.build.version.miui 2>/dev/null)" ]; then
                IS_MI_DEVICE=1
            fi
            ;;
    esac

    # 米系系统判定：澎湃OS 或 MIUI
    IS_MI_SYSTEM=0
    if [ -n "$HYPEROS_VERSION" ] || [ -n "$MIUI_VERSION" ]; then
        IS_MI_SYSTEM=1
    fi

    # ---- 线程调度（通用）----
    INSTALL_CORE=1
    AUTO_INCLUDE="${AUTO_INCLUDE}
  [√] 线程调度 (nexus-core)"

    # ---- WebUI（通用）----
    INSTALL_WEBUI=1
    AUTO_INCLUDE="${AUTO_INCLUDE}
  [√] WebUI 管理面板"

    # ---- dex2oat 微调（通用）----
    INSTALL_DEX2OAT=1
    AUTO_INCLUDE="${AUTO_INCLUDE}
  [√] dex2oat 微调"

    # ---- Scene 调度（需 SoC 配置目录）----
    _auto_base="8gen3"
    [ "${SOC_FOLDER:-8gen3}" != "8gen3 1+2+2+1" ] && _auto_base="${SOC_FOLDER:-8gen3}"
    _auto_hp="$MODPATH/scripts/scene/$_auto_base/scene_config_hp"
    [ "$_is_6core" = "1" ] && [ -d "$MODPATH/scripts/scene/8gen3/scene_config_hp_6c" ] && _auto_hp="$MODPATH/scripts/scene/8gen3/scene_config_hp_6c"
    _auto_lp="$MODPATH/scripts/scene/$_auto_base/scene_config_lp"
    if [ -d "$_auto_hp" ] || [ -d "$_auto_lp" ] || [ "${SOC_FOLDER:-8gen3}" = "8gen3" ] || [ "$_is_6core" = "1" ]; then
        INSTALL_SCENE=1
        AUTO_INCLUDE="${AUTO_INCLUDE}
  [√] Scene 调度"
    else
        INSTALL_SCENE=0
        AUTO_EXCLUDE="${AUTO_EXCLUDE}
  [X] Scene 调度 — ${SOC_NAME:-未知处理器} 无对应配置"
    fi

    # ---- 动态温控（仅 小米/红米 + 澎湃OS/MIUI）----
    if [ "$IS_MI_DEVICE" = "1" ] && [ "$IS_MI_SYSTEM" = "1" ]; then
        INSTALL_MVT=1
        AUTO_INCLUDE="${AUTO_INCLUDE}
  [√] 动态温控"
    else
        INSTALL_MVT=0
        AUTO_EXCLUDE="${AUTO_EXCLUDE}
  [X] 动态温控 — 需小米/红米 + 澎湃OS/MIUI (当前: ${DEVICE_BRAND:-未知} / ${SYSTEM_TYPE:-未知系统})"
    fi

    # ---- ALKitro 缓存感知（仅 arm64）----
    _auto_arch="${ARCH:-$(getprop ro.product.cpu.abi 2>/dev/null)}"
    case "$_auto_arch" in
        *arm64*|*aarch64*)
            INSTALL_CACHE=1
            AUTO_INCLUDE="${AUTO_INCLUDE}
  [√] ALKitro 缓存感知调度"
            ;;
        *)
            INSTALL_CACHE=0
            AUTO_EXCLUDE="${AUTO_EXCLUDE}
  [X] ALKitro 缓存感知调度 — 仅支持 arm64 (当前: ${_auto_arch:-未知})"
            ;;
    esac

    # ---- Vulkan 渲染优化（需 Android 15 / SDK 35+）----
    if [ -n "$SDK_VERSION" ] && [ "$SDK_VERSION" -ge 35 ] 2>/dev/null; then
        INSTALL_VULKAN=1
        VULKAN_VERSION="1.4"
        VK_FALLBACK_MECH=1
        export VK_FALLBACK_MECH
        AUTO_INCLUDE="${AUTO_INCLUDE}
  [√] Vulkan 渲染优化 (特性版本 1.4)"
    else
        INSTALL_VULKAN=0
        AUTO_EXCLUDE="${AUTO_EXCLUDE}
  [X] Vulkan 渲染优化 — 需 Android 15+ (当前: Android ${ANDROID_VERSION:-未知} / SDK ${SDK_VERSION:-未知})"
    fi

    INSTALL_COMPAT=0
    INSTALL_MODE="auto"
    log_info "自动识别完成: nexus-core=$INSTALL_CORE Scene=$INSTALL_SCENE WebUI=$INSTALL_WEBUI MVT=$INSTALL_MVT Dex2oat=$INSTALL_DEX2OAT ALKitro=$INSTALL_CACHE Vulkan=$INSTALL_VULKAN"
}

# 打印自动识别出的可安装 / 排除清单
print_auto_plan() {
    echo "$AUTO_INCLUDE" | while IFS= read -r _l; do [ -n "$_l" ] && ui_print "$_l"; done
    if [ -n "$AUTO_EXCLUDE" ]; then
        ui_print ""
        ui_print "  ---- 已排除以下模块 ----"
        echo "$AUTO_EXCLUDE" | while IFS= read -r _l; do [ -n "$_l" ] && ui_print "$_l"; done
    fi
}

# ==================== 第一级：安装模式（自动 / 标准） ====================
ui_print "  [>>] 安装模式"
ui_print "  [+] 音量+ : 标准安装 (兼容 / 全量 / 自定义，手动选择)"
ui_print "  [-] 音量- : 自动安装 (自动识别机型与系统，推荐)"
ui_print "  [ ] 等待  : 取消安装 (20秒)"
ui_print ""
ui_print "  [!] 自动安装: 自动识别机型/系统/处理器，排除不兼容功能后一键安装"
ui_print "  [!] 标准安装: 继续选择 兼容安装(仅线程+WebUI) / 全量安装 / 自定义安装"
ui_print "  [!] 非米系手机或只需部分功能，请选择自定义或兼容安装"
ui_print "  [!] 模块全量安装不可与其他的线程、调度模块共同使用"
ui_print "  [!] 临时root或者免解选兼容安装，不然开机红字不要怪我"
ui_print ""

mode_result=$(wait_for_volume_key 20)

if [ "$mode_result" = "3" ]; then
    log_warn "用户取消安装"
    ui_print "  [X] 安装已取消"
    abort "用户取消安装"

# ---------------- 自动安装 ----------------
elif [ "$mode_result" = "2" ]; then
    log_info "安装模式: 自动安装"
    ui_print "  [>] 自动安装"
    ui_print ""

    auto_detect_modules

    ui_print "  ---- 设备识别 ----"
    ui_print "  机型   : ${DEVICE_BRAND:-未知} ${FRIENDLY_NAME:-${DEVICE_MODEL:-未知}}"
    ui_print "  处理器 : ${SOC_NAME:-未知处理器}"
    ui_print "  系统   : ${SYSTEM_TYPE:-未知系统} (Android ${ANDROID_VERSION:-?})"
    ui_print "  Root   : $ROOT_TYPE"
    ui_print ""
    ui_print "  ---- 将安装以下模块 ----"
    print_auto_plan
    ui_print ""
    ui_print "  [>>] 是否按以上结果安装？"
    ui_print "  [+] 音量+ : 确认安装"
    ui_print "  [-] 音量- : 改为自定义安装"
    ui_print "  [ ] 等待  : 确认安装 (20秒)"
    ui_print ""

    auto_confirm=$(wait_for_volume_key 20)
    if [ "$auto_confirm" = "2" ]; then
        # 音量- → 改为自定义安装
        log_info "自动模式: 用户改为自定义安装"
        custom_result="2"
    else
        # 音量+ 或等待超时 → 确认安装
        log_info "自动模式: 确认安装"
        ui_print "  [OK] 已确认，开始安装"
        ui_print ""
        custom_result="9"
    fi

# ---------------- 标准安装 ----------------
else
    log_info "安装模式: 标准安装"
    ui_print "  [>>] 标准安装"
    ui_print "  [+] 音量+ : 兼容安装 (仅线程 + WebUI)"
    ui_print "  [-] 音量- : 继续选择 全量安装 / 自定义安装"
    ui_print "  [ ] 等待  : 兼容安装 (15秒)"
    ui_print ""
    ui_print "  兼容安装  : 仅线程调度与 Web 管理面板，适合临时 root / 免解锁"
    ui_print "  全量安装  : 一键安装全部功能（Vulkan 会单独询问）"
    ui_print "  自定义安装: 逐项选择要安装的功能"
    ui_print ""

    std_result=$(wait_for_volume_key 15)

    if [ "$std_result" = "1" ] || [ "$std_result" = "3" ]; then
        # 一次上键（或超时）→ 兼容安装
        log_info "安装模式: 兼容安装"
        ui_print "  [>] 兼容安装"
        INSTALL_MODE="compat"
        # 兼容安装仅保留线程调度 + WebUI，关闭其他全部功能
        INSTALL_COMPAT=1
        INSTALL_SCENE=0
        INSTALL_MVT=0
        INSTALL_DEX2OAT=0
        INSTALL_CACHE=0
        INSTALL_VULKAN=0
        ui_print ""
        ui_print "  已选择: 线程调度 + WebUI"
        ui_print "  [>] 仅安装线程配置与 Web 管理面板"
        ui_print ""
        custom_result="9"
    else
        # 一次下键 → 进入第二级：全量安装 / 自定义安装
        ui_print "  [>>] 请选择安装方式"
        ui_print "  [-] 音量- : 全量安装 (全部功能)"
        ui_print "  [+] 音量+ : 自定义安装 (逐项勾选)"
        ui_print "  [ ] 等待  : 全量安装 (15秒)"
        ui_print ""

        full_or_custom=$(wait_for_volume_key 15)

        if [ "$full_or_custom" = "1" ]; then
            # 一次下键 + 一次上键 → 自定义安装
            log_info "安装模式: 自定义安装"
            custom_result="2"
        else
            # 两次下键（或超时）→ 全量安装
            log_info "安装模式: 全量安装"
            custom_result="1"
        fi
    fi
fi

    if [ "$custom_result" = "2" ]; then
        ui_print "  [>] 自定义安装"
        ui_print ""
        INSTALL_MODE="custom"

        ui_print "  [>>] 线程调度"
        ui_print "  [+] 音量+ : 安装"
        ui_print "  [-] 音量- : 跳过"
        ui_print ""
        appopt_result=$(wait_for_volume_key 10)
        [ "$appopt_result" = "2" ] && INSTALL_CORE=0
        ui_print "  [${INSTALL_CORE}] 线程调度"
        ui_print ""

        # 6 核 8gen3 基础目录仍为 scripts/scene/8gen3，HP 子目录为 scene_config_hp_6c
        _chk_base="8gen3"
        [ "${SOC_FOLDER:-8gen3}" != "8gen3 1+2+2+1" ] && _chk_base="${SOC_FOLDER:-8gen3}"
        SOC_SCENE_HP_CHECK="$MODPATH/scripts/scene/$_chk_base/scene_config_hp"
        [ "$_is_6core" = "1" ] && [ -d "$MODPATH/scripts/scene/8gen3/scene_config_hp_6c" ] && SOC_SCENE_HP_CHECK="$MODPATH/scripts/scene/8gen3/scene_config_hp_6c"
        SOC_SCENE_LP_CHECK="$MODPATH/scripts/scene/$_chk_base/scene_config_lp"
        if [ -d "$SOC_SCENE_HP_CHECK" ] || [ -d "$SOC_SCENE_LP_CHECK" ] || [ "${SOC_FOLDER:-8gen3}" = "8gen3" ] || [ "$_is_6core" = "1" ]; then
            ui_print "  [>>] Scene 调度"
            ui_print "  [!] 需要 Scene 9 或更高版本"
            ui_print "  [+] 音量+ : 安装"
            ui_print "  [-] 音量- : 跳过"
            ui_print ""
            scene_result=$(wait_for_volume_key 10)
            [ "$scene_result" = "2" ] && INSTALL_SCENE=0
            ui_print "  [${INSTALL_SCENE}] Scene 调度"
            ui_print ""
        else
            INSTALL_SCENE=0
            ui_print "  [!] Scene 调度 (${SOC_FOLDER:-8gen3} 无配置)"
            ui_print ""
        fi

        ui_print "  [>>] 动态温控"
        ui_print "  [!] 仅支持小米红米设备"
        ui_print "  [+] 音量+ : 安装"
        ui_print "  [-] 音量- : 跳过"
        ui_print ""
        mvt_result=$(wait_for_volume_key 10)
        [ "$mvt_result" = "2" ] && INSTALL_MVT=0
        ui_print "  [${INSTALL_MVT}] 动态温控"
        ui_print ""

        ui_print "  [>>] WebUI"
        ui_print "  [!] 提供 Web 管理面板，用于配置线程分配、Scene 调度等"
        ui_print "  [+] 音量+ : 安装"
        ui_print "  [-] 音量- : 跳过"
        ui_print ""
        webui_result=$(wait_for_volume_key 10)
        [ "$webui_result" = "2" ] && INSTALL_WEBUI=0
        ui_print "  [${INSTALL_WEBUI}] WebUI"
        ui_print ""

        ui_print "  [>>] 后续添加功能"
        ui_print ""

        ui_print "  [>>] dex2oat微调"
        ui_print "  [!] 优化 dex2oat 编译调度，加快应用安装与启动"
        ui_print "  [+] 音量+ : 安装"
        ui_print "  [-] 音量- : 跳过"
        ui_print ""
        dex2oat_result=$(wait_for_volume_key 10)
        [ "$dex2oat_result" = "2" ] && INSTALL_DEX2OAT=0
        ui_print "  [${INSTALL_DEX2OAT}] dex2oat微调"
        ui_print ""

        ui_print "  [>>] 缓存感知调度"
        ui_print "  [!] ALKitro 缓存感知，优化缓存分配提升流畅度"
        ui_print "  [!] 仅支持 arm64 架构"
        ui_print "  [+] 音量+ : 安装"
        ui_print "  [-] 音量- : 跳过"
        ui_print ""
        cache_result=$(wait_for_volume_key 10)
        [ "$cache_result" = "2" ] && INSTALL_CACHE=0
        ui_print "  [${INSTALL_CACHE}] ALKitro 缓存感知调度"
        ui_print ""

        # Vulkan 渲染需安卓 15 (SDK 35) 及以上
        if [ -n "$SDK_VERSION" ] && [ "$SDK_VERSION" -lt 35 ] 2>/dev/null; then
            INSTALL_VULKAN=0
            ui_print "  [>>] Vulkan 渲染优化"
            ui_print "  [!] 需要安卓 15 (SDK 35) 及以上，当前系统 Android $ANDROID_VERSION (SDK $SDK_VERSION)"
            ui_print "  [X] 已自动跳过 Vulkan 渲染优化"
            ui_print ""
        else
            ui_print "  [>>] Vulkan 渲染优化"
            ui_print "  [!] HWUI 强制 Vulkan 渲染"
            ui_print "  [+] 音量+ : 开启"
            ui_print "  [-] 音量- : 跳过"
            ui_print ""
            vulkan_result=$(wait_for_volume_key 10)
            [ "$vulkan_result" = "2" ] && INSTALL_VULKAN=0
            ui_print "  [${INSTALL_VULKAN}] Vulkan 渲染优化"
            ui_print ""
        fi

        # Vulkan 特性版本选择（仅在选择安装时询问）
        if [ "$INSTALL_VULKAN" = "1" ]; then
            ui_print "  [>>] Vulkan 特性版本选择"
            ui_print "  [!] 依次选择，音量- 跳过当前版本进入下一档"
            ui_print "  [+] 音量+ : 选择 1.4 (推荐)"
            ui_print "  [-] 音量- : 进入 1.3"
            ui_print ""
            _vk_v=$(wait_for_volume_key 10)
            if [ "$_vk_v" != "2" ]; then
                VULKAN_VERSION="1.4"
            else
                ui_print "  [+] 音量+ : 选择 1.3"
                ui_print "  [-] 音量- : 进入 1.2"
                ui_print ""
                _vk_v=$(wait_for_volume_key 10)
                if [ "$_vk_v" != "2" ]; then
                    VULKAN_VERSION="1.3"
                else
                    ui_print "  [+] 音量+ : 选择 1.2"
                    ui_print "  [-] 音量- : 使用 1.1"
                    ui_print ""
                    _vk_v=$(wait_for_volume_key 10)
                    if [ "$_vk_v" != "2" ]; then
                        VULKAN_VERSION="1.2"
                    else
                        VULKAN_VERSION="1.1"
                    fi
                fi
            fi
            ui_print "  [OK] Vulkan 版本: $VULKAN_VERSION"
            ui_print ""
            # 渲染回退机制询问（在版本选择之后）
            ui_print "  [>>] Vulkan 渲染回退机制"
            ui_print "  [!] 新机型建议关闭以释放极致性能，老机型保留开启"
            ui_print "  [+] 音量+ : 开启回退 (推荐老机型)"
            ui_print "  [-] 音量- : 关闭回退 (新机型)"
            ui_print ""
            _vk_fb=$(wait_for_volume_key 10)
            if [ "$_vk_fb" = "2" ]; then
                VK_FALLBACK_MECH=0
export VULKAN_VERSION VK_FALLBACK_MECH
                ui_print "  [OK] 渲染回退机制: 关闭"
            else
                VK_FALLBACK_MECH=1
                ui_print "  [OK] 渲染回退机制: 开启"
            fi
            export VK_FALLBACK_MECH
            ui_print ""
        fi
    elif [ "$custom_result" = "1" ]; then
        log_info "安装模式: 全量安装"
        ui_print "  [OK] 全量安装"
        ui_print ""
        INSTALL_MODE="full"
        # Vulkan 渲染已分离为独立安装项：不再随全量自动安装，单独询问
        INSTALL_VULKAN=0
        VULKAN_VERSION="1.4"
        # Vulkan 渲染需安卓 15 (SDK 35) 及以上
        if [ -n "$SDK_VERSION" ] && [ "$SDK_VERSION" -lt 35 ] 2>/dev/null; then
            ui_print "  [>>] Vulkan 渲染优化（独立安装项）"
            ui_print "  [!] 需要安卓 15 (SDK 35) 及以上，当前系统 Android $ANDROID_VERSION (SDK $SDK_VERSION)"
            ui_print "  [X] 已自动跳过 Vulkan 渲染优化"
            ui_print ""
        else
            ui_print "  [>>] Vulkan 渲染优化（独立安装项）"
            ui_print "  [!] 已从全量安装中分离，可独立选择是否安装"
            ui_print "  [+] 音量+ : 安装"
            ui_print "  [-] 音量- : 跳过"
            ui_print ""
            vulkan_result=$(wait_for_volume_key 10)
            if [ "$vulkan_result" = "2" ]; then
                INSTALL_VULKAN=0
                ui_print "  [>>] 跳过 Vulkan 渲染优化"
            else
                INSTALL_VULKAN=1
                ui_print "  [OK] Vulkan 渲染优化: 本次安装"
                ui_print "  [>>] Vulkan 特性版本选择"
                ui_print "  [!] 依次选择，音量- 跳过当前版本进入下一档"
                ui_print "  [+] 音量+ : 选择 1.4 (推荐)"
                ui_print "  [-] 音量- : 进入 1.3"
                ui_print ""
                _vk_v=$(wait_for_volume_key 10)
                if [ "$_vk_v" != "2" ]; then
                    VULKAN_VERSION="1.4"
                else
                    ui_print "  [+] 音量+ : 选择 1.3"
                    ui_print "  [-] 音量- : 进入 1.2"
                    ui_print ""
                    _vk_v=$(wait_for_volume_key 10)
                    if [ "$_vk_v" != "2" ]; then
                        VULKAN_VERSION="1.3"
                    else
                        ui_print "  [+] 音量+ : 选择 1.2"
                        ui_print "  [-] 音量- : 使用 1.1"
                        ui_print ""
                        _vk_v=$(wait_for_volume_key 10)
                        if [ "$_vk_v" != "2" ]; then
                            VULKAN_VERSION="1.2"
                        else
                            VULKAN_VERSION="1.1"
                        fi
                    fi
                fi
                ui_print "  [OK] Vulkan 版本: $VULKAN_VERSION"
                ui_print ""
                # 渲染回退机制询问（在版本选择之后）
                ui_print "  [>>] Vulkan 渲染回退机制"
                ui_print "  [!] 新机型建议关闭以释放极致性能，老机型保留开启"
                ui_print "  [+] 音量+ : 开启回退 (推荐老机型)"
                ui_print "  [-] 音量- : 关闭回退 (新机型)"
                ui_print ""
                _vk_fb=$(wait_for_volume_key 10)
                if [ "$_vk_fb" = "2" ]; then
                    VK_FALLBACK_MECH=0
                    ui_print "  [OK] 渲染回退机制: 关闭"
                else
                    VK_FALLBACK_MECH=1
                    ui_print "  [OK] 渲染回退机制: 开启"
                fi
                export VK_FALLBACK_MECH
                ui_print ""
            fi
        fi
        ui_print ""
    fi

log_info "功能选择: nexus-core=$INSTALL_CORE Scene=$INSTALL_SCENE WebUI=$INSTALL_WEBUI MVT=$INSTALL_MVT Dex2oat=$INSTALL_DEX2OAT ALKitro=$INSTALL_CACHE Vulkan=$INSTALL_VULKAN"

ui_print "  [1/3] 释放文件"
log_step "开始释放文件"

unzip -o "$ZIPFILE" -x 'META-INF/*' -d "$MODPATH" >/dev/null 2>&1
if [ $? -ne 0 ]; then
    log_error "文件释放失败"
    ui_print "  [X] 释放失败，请重新下载"
    abort "文件释放失败"
fi
log_ok "文件释放完成"
ui_print "  [OK] 完成"
ui_print ""

ui_print "  [2/3] 部署模块"
log_step "开始部署模块"

# ─────────────────────────────────────────────────────────────
# 模块功能管理：首次安装/更新时快照各功能完整原始文件到隐藏备份目录
# 供 WebUI「模块功能管理」卸载后还原使用，无需重刷模块。
# 仅当备份目录不存在时快照（保留用户经功能管理还原/卸载后的当前状态，更新不覆盖）。
# 注意：必须在功能部署(rm 未选功能)之前快照，才能保留全部功能的原始文件。
# ─────────────────────────────────────────────────────────────
BACKUP_DIR="$MODPATH/scripts/.deploy_backup"
# 功能 -> 需要快照的文件/目录 (相对 MODPATH，用 : 分隔多个)
# ===== 平台与功能固定，不再询问（SOC 由上方自动检测决定） =====
# v5.8 移除 K90 硬编码：此前无论检测到什么，都会被强制改回 8E，
# 导致非 K90 机型刷入后仍按 SM8750 的簇结构写频。
INSTALL_CORE=1
INSTALL_SCENE=1
INSTALL_MVT=1
INSTALL_WEBUI=1
INSTALL_DEX2OAT=1
INSTALL_CACHE=1
INSTALL_VULKAN=1
VULKAN_VERSION="1.4"
# K90 为新机型，关闭 Vulkan 渲染回退机制以释放性能
VK_FALLBACK_MECH=0

_SOC_TYPE_FOLDER="${SOC_FOLDER:-8E}"
FEATURE_FILES="nexus-core:nexus-core:applist.conf:ebpf:bin scene:scripts/scene:scripts/scene/scene_backup mvt:scripts/thermal/mvt_thermal.sh:scripts/thermal/thermal_config_mvt.conf:scripts/thermal nexus-cache:nexus-cache:scripts/cache_config.conf dex2oat:scripts/dex2oat vulkan:scripts/vulkan webui:webroot"
if [ ! -d "$BACKUP_DIR" ]; then
    log_step "快照模块功能原始文件 (供功能管理还原)"
    mkdir -p "$BACKUP_DIR"
    for entry in $FEATURE_FILES; do
        fid="${entry%%:*}"
        rest="${entry#*:}"
        fdir="$BACKUP_DIR/$fid"
        mkdir -p "$fdir"
        IFS=':'
        for f in $rest; do
            IFS=' '
            src="$MODPATH/$f"
            if [ -e "$src" ]; then
                cp -a "$src" "$fdir/" 2>/dev/null || true
            fi
        done
        IFS=' '
    done
    log_ok "功能快照完成: $BACKUP_DIR"
else
    log_info "功能备份已存在，跳过快照（保留当前状态）"
fi
# 初始化功能状态文件（默认全部启用）
FEATURE_STATE="$MODPATH/scripts/feature_state.conf"
if [ ! -f "$FEATURE_STATE" ]; then
    : > "$FEATURE_STATE"
    for entry in $FEATURE_FILES; do
        fid="${entry%%:*}"
        echo "$fid=enabled" >> "$FEATURE_STATE"
    done
    log_ok "功能状态文件已初始化"
fi

_chk_base="8gen3"
[ "${SOC_FOLDER:-8gen3}" != "8gen3 1+2+2+1" ] && _chk_base="${SOC_FOLDER:-8gen3}"
SOC_SCENE_HP_DIR="$MODPATH/scripts/scene/$_chk_base/scene_config_hp"
[ "$_is_6core" = "1" ] && [ -d "$MODPATH/scripts/scene/8gen3/scene_config_hp_6c" ] && SOC_SCENE_HP_DIR="$MODPATH/scripts/scene/8gen3/scene_config_hp_6c"
SOC_SCENE_LP_DIR="$MODPATH/scripts/scene/$_chk_base/scene_config_lp"
if [ ! -d "$SOC_SCENE_HP_DIR" ] && [ ! -d "$SOC_SCENE_LP_DIR" ] && [ "${SOC_FOLDER:-8gen3}" != "8gen3" ] && [ "$_is_6core" != "1" ]; then
    INSTALL_SCENE=0
    log_warn "${SOC_FOLDER:-8gen3} 无Scene配置，自动跳过"
    ui_print "  [!] ${SOC_FOLDER:-8gen3} 无Scene配置，自动跳过Scene调度"
    ui_print ""
fi

if [ -f "$MODPATH/bin/arm64-v8a/nexus-core" ]; then
    cp -f "$MODPATH/bin/arm64-v8a/nexus-core" "$MODPATH/nexus-core"
    log_ok "调度引擎: arm64-v8a"
    ui_print "  [OK] 调度引擎 (arm64)"
elif [ -f "$MODPATH/bin/armeabi-v7a/nexus-core" ]; then
    cp -f "$MODPATH/bin/armeabi-v7a/nexus-core" "$MODPATH/nexus-core"
    log_ok "调度引擎: armeabi-v7a"
    ui_print "  [OK] 调度引擎 (arm)"
elif [ -f "$MODPATH/bin/x86/nexus-core" ]; then
    cp -f "$MODPATH/bin/x86/nexus-core" "$MODPATH/nexus-core"
    log_ok "调度引擎: x86"
    ui_print "  [OK] 调度引擎 (x86)"
elif [ -f "$MODPATH/bin/x86_64/nexus-core" ]; then
    cp -f "$MODPATH/bin/x86_64/nexus-core" "$MODPATH/nexus-core"
    log_ok "调度引擎: x86_64"
    ui_print "  [OK] 调度引擎 (x86_64)"
else
    log_error "调度引擎缺失"
    ui_print "  [X] 调度引擎缺失"
    abort "模块文件损坏"
fi
chmod 0755 "$MODPATH/nexus-core"

SOC_CONFIG_DIR="$MODPATH/scripts/config/${SOC_FOLDER:-8gen3}"
CONFIG_NAME=""

# 自动选择最新线程配置：优先 ALK/LOVE 系列的 *.prop（位于 <soc>_new list 目录），否则取 <soc> 目录下版本号最新的 *.conf
# 版本号比较函数：提取 V 后的主版本.次版本（如 V2.10 > V2.9），避免 sort -n 对 V1.10/V1.9 排序错误
# 参数: $1=目录  $2=文件后缀(含点,默认 .conf)  $3=关键字过滤(可选,如 ALK)
latest_conf() {
    local dir="$1" suffix="${2:-.conf}" filter="${3:-}"
    local best="" best_major=0 best_minor=0
    local f major minor
    for f in "$dir"/*"$suffix"; do
        [ -f "$f" ] || continue
        case "$f" in
            *templates.conf*) continue ;;
        esac
        if [ -n "$filter" ] && ! echo "$f" | grep -qi "$filter"; then
            continue
        fi
        # 提取版本号: 匹配 V后 数字.数字 或 数字
        local ver vstr
        vstr=$(basename "$f" "$suffix")
        ver=$(echo "$vstr" | sed -n 's/.*V\([0-9][0-9]*\(\.[0-9][0-9]*\)\?\).*/\1/p')
        if [ -z "$ver" ]; then
            continue
        fi
        major=$(echo "$ver" | cut -d'.' -f1)
        minor=$(echo "$ver" | cut -d'.' -f2)
        [ -z "$minor" ] && minor=0
        # 去除前导零防止 08/09 被当作八进制 (ash 兼容写法)
        major=$(echo "$major" | sed 's/^0*//'); [ -z "$major" ] && major=0
        minor=$(echo "$minor" | sed 's/^0*//'); [ -z "$minor" ] && minor=0
        if [ "$major" -gt "$best_major" ] || { [ "$major" -eq "$best_major" ] && [ "$minor" -gt "$best_minor" ]; }; then
            best="$f"; best_major=$major; best_minor=$minor
        fi
    done
    echo "$best"
}
# 配置选择优先级（v5.9.1 修正）：
#   `*_new list/*.prop` 只是说明性文件（实测 8 Elite 只有 38 条规则），
#   原逻辑把它排在最前，导致 8E 丢掉 applist LOVE 的 791 条规则。
#   现在优先完整 applist，再退到带版本号的 LOVE/ALK。
SOC_CONFIG_FILE=""
for _cand in "$SOC_CONFIG_DIR/applist.conf" "$SOC_CONFIG_DIR"/applist\ V*.conf; do
    [ -f "$_cand" ] && { SOC_CONFIG_FILE="$_cand"; break; }
done
# 回退: <soc> 目录下 LOVE/*.conf 最新版本
[ -z "$SOC_CONFIG_FILE" ] && SOC_CONFIG_FILE=$(latest_conf "$SOC_CONFIG_DIR" ".conf" "LOVE")
# 再回退: <soc> 目录下任意带版本号的 *.conf 最新
[ -z "$SOC_CONFIG_FILE" ] && SOC_CONFIG_FILE=$(latest_conf "$SOC_CONFIG_DIR" ".conf")

if [ -n "$SOC_CONFIG_FILE" ] && [ -f "$SOC_CONFIG_FILE" ]; then
    cp -f "$SOC_CONFIG_FILE" "$MODPATH/applist.conf"
    CONFIG_NAME=$(basename "$SOC_CONFIG_FILE" .prop)
    CONFIG_NAME=$(basename "$CONFIG_NAME" .conf)
    log_ok "线程配置: ${SOC_FOLDER:-8gen3} ($CONFIG_NAME)"
    ui_print "  [OK] 线程配置: $CONFIG_NAME"
else
    log_info "使用默认线程配置"
    ui_print "  [>] 使用默认线程配置"
    CONFIG_NAME="默认配置"
fi

ui_print ""

if [ -f "$MODPATH/applist.conf" ]; then
    RULE_COUNT=$(grep -v "^#" "$MODPATH/applist.conf" 2>/dev/null | grep -v "^$" | grep -v "^!" | wc -l)
    GAME_COUNT=$(grep -cE "miHoYo|tencent\.tmgp|UnityMain|UnityGfx|kurogame|netease|epicgames" "$MODPATH/applist.conf" 2>/dev/null || echo "0")
fi

if [ -f "/system/vendor/bin/msm_irqbalance" ]; then
    mkdir -p "$MODPATH/system/vendor/bin"
    touch "$MODPATH/system/vendor/bin/msm_irqbalance"
    ui_print "  [OK] 屏蔽 irqbalance"
fi

if [ -n "$(pm path com.xiaomi.joyose 2>/dev/null)" ] && \
   [ -n "$(getprop ro.miui.ui.version.code 2>/dev/null)" ]; then
    pm disable --user 0 com.xiaomi.joyose/.smartop.SmartOpService >/dev/null 2>&1 || true
    echo 'pm enable com.xiaomi.joyose/.smartop.SmartOpService' >> "$MODPATH/uninstall.sh" 2>/dev/null || true
    ui_print "  [OK] HyperOS 兼容"
fi

if [ "$INHERIT_CONFIG" = "1" ] && [ -d "$OLD_MODULE" ]; then
    ui_print "  [>] 继承旧配置..."
    ui_print "  [>] 旧模块路径: $OLD_MODULE (v$(get_old_version "$OLD_MODULE"))"

    # 继承线程配置
    if [ -f "$OLD_MODULE/applist.conf" ] && [ "$INSTALL_CORE" = "1" ]; then
        OLD_RULE_COUNT=$(grep -v "^#" "$OLD_MODULE/applist.conf" 2>/dev/null | grep -v "^$" | grep -v "^!" | wc -l)
        DEFAULT_RULE_COUNT=$(grep -v "^#" "$MODPATH/applist.conf" 2>/dev/null | grep -v "^$" | grep -v "^!" | wc -l)
        ui_print "  [>] 旧配置规则数: $OLD_RULE_COUNT 条"
        ui_print "  [>] 默认配置规则数: $DEFAULT_RULE_COUNT 条"
        
        # 比较配置内容，如果不同则继承
        OLD_HASH=$(md5sum "$OLD_MODULE/applist.conf" 2>/dev/null | cut -d' ' -f1)
        DEFAULT_HASH=$(md5sum "$MODPATH/applist.conf" 2>/dev/null | cut -d' ' -f1)
        
        if [ "$OLD_HASH" != "$DEFAULT_HASH" ]; then
            cp -f "$OLD_MODULE/applist.conf" "$MODPATH/applist.conf"
            CONFIG_NAME="继承旧配置"
            RULE_COUNT=$OLD_RULE_COUNT
            GAME_COUNT=$(grep -cE "miHoYo|tencent\.tmgp|UnityMain|UnityGfx|kurogame|netease|epicgames" "$MODPATH/applist.conf" 2>/dev/null || echo "0")
            ui_print "  [OK] applist.conf 已继承 (配置内容不同)"
        else
            ui_print "  [>] 配置内容相同，跳过继承"
        fi
    else
        ui_print "  [!] 旧模块无 applist.conf 或线程调度未启用"
    fi

    # 继承 Scene 配置
    if [ -d "$OLD_MODULE/scripts/scene/scene_config" ] && [ "$INSTALL_SCENE" = "1" ]; then
        mkdir -p "$MODPATH/scripts/scene"
        cp -rf "$OLD_MODULE/scripts/scene/scene_config" "$MODPATH/scripts/scene/"
        ui_print "  [OK] scene_config"
    fi
    
    OLD_SOC_HP="$OLD_MODULE/scripts/scene/${SOC_FOLDER:-8gen3}/scene_config_hp"
    if [ -d "$OLD_SOC_HP" ] && [ "$INSTALL_SCENE" = "1" ]; then
        NEW_SOC_HP="$MODPATH/scripts/scene/${SOC_FOLDER:-8gen3}/scene_config_hp"
        mkdir -p "$NEW_SOC_HP"
        cp -rf "$OLD_SOC_HP/." "$NEW_SOC_HP/" 2>/dev/null
        ui_print "  [OK] scene_${SOC_FOLDER:-8gen3}_hp"
    fi

    if [ -f "$MODPATH/applist.conf" ] && [ "$INSTALL_CORE" = "1" ]; then
        RULE_COUNT=$(grep -v "^#" "$MODPATH/applist.conf" 2>/dev/null | grep -v "^$" | grep -v "^!" | wc -l)
        GAME_COUNT=$(grep -cE "miHoYo|tencent\.tmgp|UnityMain|UnityGfx|kurogame|netease|epicgames" "$MODPATH/applist.conf" 2>/dev/null || echo "0")
    fi

    # 记录当前生效的线程配置版本名（供 module.prop 状态栏展示）
    [ -z "$CONFIG_NAME" ] && CONFIG_NAME="默认配置"
    echo "$CONFIG_NAME" > "$MODPATH/applist_active.conf" 2>/dev/null || true

    # ── 配置外置 ──────────────────────────────────────────────
    # 放到模块目录之外: /data/adb/LuciferNexus/config
    # 覆盖安装 / 升级只补缺失项，绝不覆盖用户已改过的配置。
    DATA_DIR="/data/adb/LuciferNexus"
    CONF_DIR="$DATA_DIR/config"
    mkdir -p "$CONF_DIR" "$DATA_DIR/backup" 2>/dev/null
    if [ -d "$CONF_DIR" ] && [ -w "$CONF_DIR" ]; then
        if [ ! -f "$CONF_DIR/applist.conf" ]; then
            if [ -n "$OLD_MODULE" ] && [ -f "$OLD_MODULE/applist.conf" ]; then
                cp -f "$OLD_MODULE/applist.conf" "$CONF_DIR/applist.conf" 2>/dev/null
                ui_print "  [OK] 已迁移旧版绑核配置"
            elif [ -f "$MODPATH/applist.conf" ]; then
                cp -f "$MODPATH/applist.conf" "$CONF_DIR/applist.conf" 2>/dev/null
                ui_print "  [OK] 配置已外置 (首次)"
            fi
        else
            ui_print "  [OK] 保留已有用户配置"
        fi
        echo "$CONFIG_NAME" > "$CONF_DIR/applist_active.conf" 2>/dev/null || true
        if [ ! -f "$CONF_DIR/feature_state.conf" ] && [ -f "$FEATURE_STATE" ]; then
            cp -f "$FEATURE_STATE" "$CONF_DIR/feature_state.conf" 2>/dev/null
        fi
        if [ ! -f "$CONF_DIR/cache_config.conf" ] && [ -f "$MODPATH/scripts/cache_config.conf" ]; then
            cp -f "$MODPATH/scripts/cache_config.conf" "$CONF_DIR/cache_config.conf" 2>/dev/null
        fi
        if [ ! -f "$CONF_DIR/module_settings.conf" ] && [ -f "$MODPATH/scripts/settings/module_settings.conf" ]; then
            cp -f "$MODPATH/scripts/settings/module_settings.conf" "$CONF_DIR/module_settings.conf" 2>/dev/null
        fi
    fi
    log_info "外部配置目录: $CONF_DIR"

    if [ -f "$OLD_MODULE/scripts/dex2oat/dex2oat_config.conf" ] && [ "$INSTALL_DEX2OAT" = "1" ]; then
        mkdir -p "$MODPATH/scripts/dex2oat"
        cp -f "$OLD_MODULE/scripts/dex2oat/dex2oat_config.conf" "$MODPATH/scripts/dex2oat/dex2oat_config.conf"
        ui_print "  [OK] dex2oat_config.conf"
    fi

    if [ -f "$OLD_MODULE/scripts/dex2oat/last_compile.conf" ] && [ "$INSTALL_DEX2OAT" = "1" ]; then
        mkdir -p "$MODPATH/scripts/dex2oat"
        cp -f "$OLD_MODULE/scripts/dex2oat/last_compile.conf" "$MODPATH/scripts/dex2oat/last_compile.conf"
        ui_print "  [OK] dex2oat配置和时间戳"
    fi

    ui_print "  [OK] 配置继承完成"
    ui_print ""
fi

# ─────────────────────────────────────────────────────────────
# 青山护眼 (米系节律护眼2.0/蓝光波形) 设备兼容判断
# 非小米/红米设备且系统非澎湃OS(MIUI/HyperOS) → 不安装此功能
# ─────────────────────────────────────────────────────────────
QINGSHAN_OK=0
_BRAND_LOW=$(echo "$DEVICE_BRAND" | tr 'A-Z' 'a-z')
case "$_BRAND_LOW" in
    *xiaomi*|*redmi*) QINGSHAN_OK=1 ;;
    *)
        if [ -n "$HYPEROS_VERSION" ] || [ -n "$MIUI_VERSION" ] || [ -n "$(getprop ro.build.version.miui 2>/dev/null)" ]; then
            QINGSHAN_OK=1
        fi
        ;;
esac
if [ "$QINGSHAN_OK" = "1" ]; then
    log_info "青山护眼: 米系设备/澎湃OS，保留 (默认关闭，可在 WebUI 米系杂项设置中开启)"
else
    log_info "青山护眼: 非小米/红米/澎湃OS设备，不安装"
    rm -rf "$MODPATH/scripts/qingshan"
fi

ui_print "  [>>] 功能部署"
log_step "开始功能部署"

if [ "$INSTALL_CORE" = "1" ]; then
    log_ok "线程调度: $CONFIG_NAME ($RULE_COUNT 条规则, $GAME_COUNT 条游戏)"
    ui_print "  [OK] 线程调度: $CONFIG_NAME ($RULE_COUNT 条规则, $GAME_COUNT 条游戏)"

    # 部署 eBPF 程序文件（与 nexus-core 同架构）
    EBPF_DEPLOYED=0
    if [ -f "$MODPATH/bin/arm64-v8a/nexus-core-ebpf" ]; then
        mkdir -p "$MODPATH/ebpf"
        cp -f "$MODPATH/bin/arm64-v8a/nexus-core-ebpf" "$MODPATH/ebpf/nexus-core-ebpf.o"
        chmod 0644 "$MODPATH/ebpf/nexus-core-ebpf.o"
        EBPF_DEPLOYED=1
        log_ok "eBPF 程序: arm64-v8a"
        ui_print "  [OK] eBPF 渲染优化 (arm64)"
    elif [ -f "$MODPATH/bin/armeabi-v7a/nexus-core-ebpf" ]; then
        mkdir -p "$MODPATH/ebpf"
        cp -f "$MODPATH/bin/armeabi-v7a/nexus-core-ebpf" "$MODPATH/ebpf/nexus-core-ebpf.o"
        chmod 0644 "$MODPATH/ebpf/nexus-core-ebpf.o"
        EBPF_DEPLOYED=1
        log_ok "eBPF 程序: armeabi-v7a"
        ui_print "  [OK] eBPF 渲染优化 (arm)"
    elif [ -f "$MODPATH/bin/x86/nexus-core-ebpf" ]; then
        mkdir -p "$MODPATH/ebpf"
        cp -f "$MODPATH/bin/x86/nexus-core-ebpf" "$MODPATH/ebpf/nexus-core-ebpf.o"
        chmod 0644 "$MODPATH/ebpf/nexus-core-ebpf.o"
        EBPF_DEPLOYED=1
        log_ok "eBPF 程序: x86"
        ui_print "  [OK] eBPF 渲染优化 (x86)"
    elif [ -f "$MODPATH/bin/x86_64/nexus-core-ebpf" ]; then
        mkdir -p "$MODPATH/ebpf"
        cp -f "$MODPATH/bin/x86_64/nexus-core-ebpf" "$MODPATH/ebpf/nexus-core-ebpf.o"
        chmod 0644 "$MODPATH/ebpf/nexus-core-ebpf.o"
        EBPF_DEPLOYED=1
        log_ok "eBPF 程序: x86_64"
        ui_print "  [OK] eBPF 渲染优化 (x86_64)"
    fi
else
    rm -f "$MODPATH/nexus-core"
    rm -f "$MODPATH/applist.conf"
    rm -rf "$MODPATH/ebpf"
    log_info "跳过线程调度"
    ui_print "  >> 跳过线程调度"
fi

if [ "$INSTALL_SCENE" = "1" ]; then
    SCENE_TARGET="/data/user/0/com.omarea.vtools/files"
    SCENE_DEVICE_MANIFEST="$SCENE_TARGET/manifest.json"

    # 读取 manifest.json 的 version 字段 (与 service.sh get_manifest_version 一致)
    get_scene_version() {
        local f="$1"
        [ -f "$f" ] || return 0
        grep '"version"' "$f" 2>/dev/null | head -1 | sed 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/'
    }
    # Scene 基础目录: 6 核 8gen3 仍使用 scripts/scene/8gen3 (专用子目录为 scene_config_hp_6c)
    SOC_SCENE_BASE="$MODPATH/scripts/scene/${SOC_FOLDER:-8gen3}"
    # 6 核 8gen3 的 HP 子目录优先用 scene_config_hp_6c
    SOC_SCENE_HP_SUB="scene_config_hp"
    if [ "$_is_6core" = "1" ] && [ -d "$SOC_SCENE_BASE/scene_config_hp_6c" ]; then
        SOC_SCENE_HP_SUB="scene_config_hp_6c"
    fi
    SOC_SCENE_DIR="$SOC_SCENE_BASE"

    SCENE_HP_MANIFEST=""
    SCENE_LP_MANIFEST=""

    ui_print "  [>] SOC: ${SOC_FOLDER:-8gen3}"
    ui_print "  [>] Scene目录: $SOC_SCENE_DIR"

    # 检测 Scene 版本
    SCENE_INSTALLED=0
    SCENE_VERSION=""
    if pm path com.omarea.vtools >/dev/null 2>&1; then
        SCENE_INSTALLED=1
        # 方法1: 使用 pm dump
        SCENE_VERSION=$(pm dump com.omarea.vtools 2>/dev/null | grep "versionName" | head -1 | sed 's/.*=\([0-9.]*\).*/\1/')
        # 方法2: 如果方法1失败，尝试 dumpsys
        if [ -z "$SCENE_VERSION" ]; then
            SCENE_VERSION=$(dumpsys package com.omarea.vtools 2>/dev/null | grep "versionName" | head -1 | sed 's/.*=\([0-9.]*\).*/\1/')
        fi
        # 方法3: 如果前两种方法都失败，尝试读取 APK 文件
        if [ -z "$SCENE_VERSION" ]; then
            apk_path=$(pm path com.omarea.vtools 2>/dev/null | sed 's/package://')
            if [ -n "$apk_path" ] && [ -f "$apk_path" ]; then
                SCENE_VERSION=$(unzip -p "$apk_path" AndroidManifest.xml 2>/dev/null | strings | grep -o 'versionName="[^"]*"' | head -1 | sed 's/versionName="//;s/"//')
            fi
        fi
        log_info "Scene 已安装: 版本=${SCENE_VERSION:-未知}"
        ui_print "  [>] Scene 已安装: 版本=${SCENE_VERSION:-未知}"
        
        # 检查 Scene 版本是否 >= 9
        if [ -n "$SCENE_VERSION" ]; then
            SCENE_MAJOR=$(echo "$SCENE_VERSION" | cut -d'.' -f1)
            if [ -n "$SCENE_MAJOR" ] && [ "$SCENE_MAJOR" -lt 9 ] 2>/dev/null; then
                log_warn "Scene 版本 $SCENE_VERSION 低于 9，Scene 调度可能无法正常工作"
                ui_print "  [!] Scene 版本 $SCENE_VERSION 低于 9"
                ui_print "  [!] 建议升级到 Scene 9 或更高版本"
                ui_print ""
            fi
        fi
    else
        log_info "Scene 未安装"
        ui_print "  [>] Scene 未安装，将跳过配置同步"
    fi

    # manifest.json 字段验证
    validate_manifest() {
        local manifest_file="$1"
        local label="$2"
        [ -f "$manifest_file" ] || { log_warn "$label manifest.json 不存在"; return 1; }

        # 检查是否为有效JSON
        if ! grep -q '"version"' "$manifest_file" 2>/dev/null; then
            log_error "$label manifest.json 缺少 version 字段"
            ui_print "  [!] $label manifest.json 缺少 version 字段"
            return 1
        fi

        # 提取并验证 version 字段
        local version
        version=$(grep '"version"' "$manifest_file" 2>/dev/null | head -1 | sed 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/')
        if [ -z "$version" ]; then
            log_error "$label manifest.json version 字段为空"
            ui_print "  [!] $label manifest.json version 字段为空"
            return 1
        fi

        # 检查 features 字段
        if ! grep -q '"features"' "$manifest_file" 2>/dev/null; then
            log_warn "$label manifest.json 缺少 features 字段，将自动补全"
            ui_print "  [!] $label manifest.json 缺少 features 字段"
        fi

        # 检查必要 features 子字段并补全
        local features_content
        features_content=$(sed -n '/"features"/,/}/p' "$manifest_file" 2>/dev/null)

        local missing_features=""
        for field in strict pedestal fas; do
            if ! echo "$features_content" | grep -q "\"$field\""; then
                missing_features="$missing_features $field"
            fi
        done

        if [ -n "$missing_features" ]; then
            log_warn "$label manifest.json features 缺少字段:$missing_features，将自动补全"
            ui_print "  [>] $label 补全 features:$missing_features"

            # 读取现有内容并补全缺失字段
            local tmp_file="${manifest_file}.tmp"
            cp "$manifest_file" "$tmp_file"

            # 在 features 对象末尾追加缺失字段 (用 awk 逐字段插入，完全 ash/busybox 兼容)
            for field in $missing_features; do
                local add_val="true"
                case "$field" in
                    strict)   add_val="true" ;;
                    pedestal) add_val="false" ;;
                    fas)      add_val="true" ;;
                esac
                awk -v fld="$field" -v val="$add_val" 'BEGIN{inserted=0} {if(!inserted && match($0,/"features"[[:space:]]*:[[:space:]]*\{/)){sub(/"features"[[:space:]]*:[[:space:]]*\{/, "\"features\": {\n    \"" fld "\": " val ","); inserted=1} print}' "$tmp_file" > "${tmp_file}.f" && mv "${tmp_file}.f" "$tmp_file"
            done

            # 修复可能的尾部逗号问题 (ash 兼容写法)
            awk 'BEGIN{prev=""} {if(prev ~ /,$/ && $0 ~ /^}/) sub(/,$/,"",prev); printf "%s%s", (NR>1?"\n":""), prev; prev=$0} END{print prev}' "$tmp_file" > "${tmp_file}.fixed" 2>/dev/null
            if [ -s "${tmp_file}.fixed" ]; then
                cp "${tmp_file}.fixed" "$manifest_file"
            fi
            rm -f "$tmp_file" "${tmp_file}.fixed"
        fi

        log_ok "$label manifest.json 验证通过: version=$version"
        return 0
    }

    # 查找HP配置: 优先SoC目录 (6核用 scene_config_hp_6c)，回退到8gen3
    SOC_HP_MANIFEST="$SOC_SCENE_BASE/$SOC_SCENE_HP_SUB/manifest.json"
    if [ -f "$SOC_HP_MANIFEST" ]; then
        SCENE_HP_MANIFEST="$SOC_HP_MANIFEST"
        ui_print "  [OK] 找到 ${SOC_FOLDER:-8gen3} 的HP调度配置 ($SOC_SCENE_HP_SUB)"
    elif [ -f "$MODPATH/scripts/scene/8gen3/scene_config_hp/manifest.json" ]; then
        SCENE_HP_MANIFEST="$MODPATH/scripts/scene/${SOC_FOLDER:-8gen3}/scene_config_hp/manifest.json"
        ui_print "  [>] ${SOC_FOLDER:-8gen3} 无HP配置，使用8gen3 HP配置"
    fi

    # 查找LP配置: 优先SoC目录 (6核用 scene_config_lp_6c)，回退到8gen3
    SOC_SCENE_LP_SUB="scene_config_lp"
    if [ "$_is_6core" = "1" ] && [ -d "$SOC_SCENE_BASE/scene_config_lp_6c" ]; then
        SOC_SCENE_LP_SUB="scene_config_lp_6c"
    fi
    SOC_LP_MANIFEST="$SOC_SCENE_BASE/$SOC_SCENE_LP_SUB/manifest.json"
    if [ -f "$SOC_LP_MANIFEST" ]; then
        SCENE_LP_MANIFEST="$SOC_LP_MANIFEST"
        ui_print "  [OK] 找到 ${SOC_FOLDER:-8gen3} 的Scene LP配置 ($SOC_SCENE_LP_SUB)"
    elif [ -f "$MODPATH/scripts/scene/8gen3/scene_config_lp/manifest.json" ]; then
        SCENE_LP_MANIFEST="$MODPATH/scripts/scene/${SOC_FOLDER:-8gen3}/scene_config_lp/manifest.json"
    fi

    # 验证找到的 manifest.json
    [ -n "$SCENE_HP_MANIFEST" ] && validate_manifest "$SCENE_HP_MANIFEST" "HP"
    [ -n "$SCENE_LP_MANIFEST" ] && validate_manifest "$SCENE_LP_MANIFEST" "LP"

    # 8gen2等SoC: 仅有LP配置时默认使用LP
    if [ -z "$SCENE_HP_MANIFEST" ] && [ -n "$SCENE_LP_MANIFEST" ]; then
        ui_print "  [>] ${SOC_FOLDER:-8gen3} 仅有LP配置，将使用LP配置"
        scene_config_type="lp"
    elif [ -z "$SCENE_HP_MANIFEST" ]; then
        ui_print "  [!] 未找到 ${SOC_FOLDER:-8gen3} 的Scene配置"
        INSTALL_SCENE=0
    fi

    if [ "$INSTALL_SCENE" = "1" ]; then
        hp_version=""
        [ -f "$SCENE_HP_MANIFEST" ] && hp_version=$(get_scene_version "$SCENE_HP_MANIFEST")

        lp_version=""
        [ -f "$SCENE_LP_MANIFEST" ] && lp_version=$(get_scene_version "$SCENE_LP_MANIFEST")

        device_version=""
        [ -f "$SCENE_DEVICE_MANIFEST" ] && device_version=$(get_scene_version "$SCENE_DEVICE_MANIFEST")

        # 仅当尚未确定配置类型时，根据设备已有配置判断
        log_info "设备版本: ${device_version:-无}"
        log_info "HP版本: ${hp_version:-无}"
        log_info "LP版本: ${lp_version:-无}"
        log_info "当前scene_config_type: ${scene_config_type:-无}"

        ui_print "  [>] 设备配置版本: ${device_version:-无}"

        if [ -z "$scene_config_type" ] && [ -n "$device_version" ]; then
            # 归一化：去除两端空白后用于精确比较
            dv_norm=$(echo "$device_version" | tr -d ' \t\r')
            hp_norm=$(echo "$hp_version" | tr -d ' \t\r')
            lp_norm=$(echo "$lp_version" | tr -d ' \t\r')

            # 优先检测 LOVE 系列配置
            if echo "$device_version" | grep -qi "LOVE.*LP"; then
                scene_config_type="lp"
                ui_print "  [>] 检测到 LOVE LP 配置 → 安装 LP"
            elif echo "$device_version" | grep -qi "LOVE.*HP"; then
                scene_config_type="hp"
                ui_print "  [>] 检测到 LOVE HP 配置 → 安装 HP"
            elif echo "$device_version" | grep -qi "LOVE GP"; then
                scene_config_type="hp"
                ui_print "  [>] 检测到 LOVE GP 配置 → 安装 HP"
            # 官方配置（纯 HP / LP 字面，无 LOVE 前缀）
            elif echo "$device_version" | grep -qi "HP"; then
                scene_config_type="hp"
                ui_print "  [>] 检测到 HP 配置 (官方/LOVE) → 安装 HP"
            elif echo "$device_version" | grep -qi "LP"; then
                scene_config_type="lp"
                ui_print "  [>] 检测到 LP 配置 (官方/LOVE) → 安装 LP"
            # 精确匹配模块内置版本号（去空白后比较，兼容官方与自定义版本串）
            elif [ -n "$lp_norm" ] && [ "$dv_norm" = "$lp_norm" ]; then
                scene_config_type="lp"
                ui_print "  [>] 精确匹配 LP 版本 → 安装 LP"
            elif [ -n "$hp_norm" ] && [ "$dv_norm" = "$hp_norm" ]; then
                scene_config_type="hp"
                ui_print "  [>] 精确匹配 HP 版本 → 安装 HP"
            elif echo "$device_version" | grep -qi "LOVE"; then
                scene_config_type="hp"
                ui_print "  [>] 检测到 LOVE 配置 → 安装 HP"
            else
                scene_config_type="unknown"
                ui_print ""
                ui_print "  检测到设备配置: $device_version"
                ui_print "  当前配置未知"
                ui_print ""
                ui_print "  [+] 音量+ : 继续安装HP配置"
                ui_print "  [-] 音量- : 跳过Scene安装"
                ui_print "  [ ] 等待  : 跳过Scene安装 (15秒)"
                ui_print ""
                scene_confirm=$(wait_for_volume_key 15)
                if [ "$scene_confirm" = "1" ]; then
                    scene_config_type="hp"
                    ui_print "  [OK] 将安装 HP 配置"
                else
                    INSTALL_SCENE=0
                    ui_print "  >> 跳过 Scene 安装"
                fi
            fi
        elif [ -z "$scene_config_type" ]; then
            # 未装 Scene / 设备配置为空：依据模块自带 manifest 判定 (与运行时 start_scene 一致)
            if [ -n "$SCENE_HP_MANIFEST" ] && echo "$(get_scene_version "$SCENE_HP_MANIFEST")" | grep -qi "LP"; then
                scene_config_type="lp"
            elif [ -n "$SCENE_LP_MANIFEST" ] && [ -z "$SCENE_HP_MANIFEST" ]; then
                scene_config_type="lp"
            else
                scene_config_type="hp"
            fi
            ui_print "  [>] 依据模块 manifest 识别 → $(echo "$scene_config_type" | tr '[:lower:]' '[:upper:]') 配置"
        fi

        log_info "配置类型: ${scene_config_type:-未确定}"
        ui_print "  [>] 最终配置类型: ${scene_config_type:-hp}"
        ui_print ""
    fi
fi

if [ "$INSTALL_SCENE" = "1" ]; then
    # 依据已确定的 scene_config_type 选择目标目录 (并校验存在，避免 HP/LP 错配)
    SOC_SCENE_BASE="$MODPATH/scripts/scene/${SOC_FOLDER:-8gen3}"
    SOC_SCENE_HP_SUB="scene_config_hp"
    if [ "$_is_6core" = "1" ] && [ -d "$SOC_SCENE_BASE/scene_config_hp_6c" ]; then
        SOC_SCENE_HP_SUB="scene_config_hp_6c"
    fi
    SOC_SCENE_LP_SUB="scene_config_lp"
    if [ "$_is_6core" = "1" ] && [ -d "$SOC_SCENE_BASE/scene_config_lp_6c" ]; then
        SOC_SCENE_LP_SUB="scene_config_lp_6c"
    fi
    if [ "$scene_config_type" = "lp" ] && [ -d "$SOC_SCENE_BASE/$SOC_SCENE_LP_SUB" ]; then
        SCENE_CONFIG_TYPE="lp"
        SOC_SCENE_DIR="$SOC_SCENE_BASE/$SOC_SCENE_LP_SUB"
        CONFIG_TYPE_NAME="LP"
    elif [ "$scene_config_type" = "hp" ] && [ -d "$SOC_SCENE_BASE/$SOC_SCENE_HP_SUB" ]; then
        SCENE_CONFIG_TYPE="hp"
        SOC_SCENE_DIR="$SOC_SCENE_BASE/$SOC_SCENE_HP_SUB"
        CONFIG_TYPE_NAME="HP"
    elif [ -d "$SOC_SCENE_BASE/$SOC_SCENE_HP_SUB" ]; then
        # 兜底：HP 目录存在则装 HP
        SCENE_CONFIG_TYPE="hp"
        SOC_SCENE_DIR="$SOC_SCENE_BASE/$SOC_SCENE_HP_SUB"
        CONFIG_TYPE_NAME="HP"
    elif [ -d "$SOC_SCENE_BASE/$SOC_SCENE_LP_SUB" ]; then
        SCENE_CONFIG_TYPE="lp"
        SOC_SCENE_DIR="$SOC_SCENE_BASE/$SOC_SCENE_LP_SUB"
        CONFIG_TYPE_NAME="LP"
    else
        INSTALL_SCENE=0
        log_warn "未找到任何 Scene 配置目录，跳过"
        ui_print "  [!] 未找到 Scene 配置目录，跳过"
    fi

    if [ "$INSTALL_SCENE" = "1" ]; then
        log_ok "Scene调度: ${SOC_FOLDER:-8gen3} ${CONFIG_TYPE_NAME}配置"
        ui_print "  [OK] Scene 调度 (${SOC_FOLDER:-8gen3} ${CONFIG_TYPE_NAME}配置)"
        SCENE_BAK="$MODPATH/scripts/scene/scene_backup"

        ui_print "  [>] 安装目录: $SOC_SCENE_DIR"
    ui_print "  [>] 配置类型: $CONFIG_TYPE_NAME"
    log_info "安装目录: $SOC_SCENE_DIR"
    log_info "配置类型: $CONFIG_TYPE_NAME"

    mkdir -p "$SCENE_TARGET"
    # 备份已有 Scene 配置 (仅当目标目录已有 json 文件)
    if ls "$SCENE_TARGET"/*.json >/dev/null 2>&1; then
        mkdir -p "$SCENE_BAK"
        chmod 644 "$SCENE_TARGET"/*.json 2>/dev/null || true
        cp -f "$SCENE_TARGET"/*.json "$SCENE_BAK/" 2>/dev/null || true
        BACKUP_COUNT=$(ls -1 "$SCENE_BAK"/*.json 2>/dev/null | wc -l)
        if [ "$BACKUP_COUNT" -gt 0 ] 2>/dev/null; then
            log_info "已备份Scene原机配置: $BACKUP_COUNT 个文件"
            ui_print "  [OK] 已备份 Scene 原机配置 ($BACKUP_COUNT 个文件)"
        fi
    fi

    if [ -d "$SOC_SCENE_DIR" ]; then
        # 先清理旧文件，确保 HP 配置不被残留的 LP 文件覆盖
        rm -f "$SCENE_TARGET"/*.json 2>/dev/null || true
        cp -rf "$SOC_SCENE_DIR/." "$SCENE_TARGET/" 2>/dev/null
        cp -f "$SOC_SCENE_DIR/manifest.json" "$SCENE_TARGET/manifest.json" 2>/dev/null
        CONFIG_COUNT=$(ls -1 "$SOC_SCENE_DIR" 2>/dev/null | wc -l)
        log_ok "Scene配置安装: $CONFIG_COUNT 个文件 (源: $SOC_SCENE_DIR)"
        ui_print "  [OK] 已安装 $CONFIG_COUNT 个${SOC_FOLDER:-8gen3} ${CONFIG_TYPE_NAME}配置文件"
        if [ -f "$SCENE_TARGET/manifest.json" ]; then
            INSTALLED_VERSION=$(get_scene_version "$SCENE_TARGET/manifest.json")
            log_ok "Scene配置版本: $INSTALLED_VERSION (文件来源: $SOC_SCENE_DIR)"
            ui_print "  [OK] 安装的配置版本: $INSTALLED_VERSION"
        fi
    else
        log_warn "未找到Scene ${CONFIG_TYPE_NAME}配置目录"
        ui_print "  [!] 未找到 ${SOC_FOLDER:-8gen3} ${CONFIG_TYPE_NAME}配置目录: $SOC_SCENE_DIR"
    fi
    fi
else
    rm -rf "$MODPATH/scripts/scene"
    ui_print "  >> 跳过 Scene 调度"
fi


mkdir -p "$MODPATH/scripts"

if [ "$INSTALL_MVT" = "1" ]; then
    log_ok "动态温控: 启用"
    ui_print "  [OK] 动态温控"
    [ -f "$MODPATH/scripts/thermal/mvt_thermal.sh" ] && set_perm "$MODPATH/scripts/thermal/mvt_thermal.sh" 0 0 0755
else
    rm -f "$MODPATH/scripts/thermal/mvt_thermal.sh"
    rm -rf "$MODPATH/scripts/thermal"
    rm -rf "$MODPATH/thermal"
    rm -f "$MODPATH/thermal_config_mvt.conf"
    log_info "跳过动态温控"
    ui_print "  >> 跳过动态温控"
fi

if [ "$INSTALL_COMPAT" = "1" ]; then
    # 只移除三倍速相关文件，保留游戏帧率解锁（fps_unlock.sh / fps_config.conf / spoof.prop）
    rm -f "$MODPATH/scripts/game/game_on.sh" "$MODPATH/scripts/game/game_off.sh" "$MODPATH/scripts/game/game_speed_state"
    log_info "兼容安装: 跳过游戏三倍速"
    ui_print "  >> 跳过游戏三倍速 (兼容安装)"
elif [ -d "$MODPATH/scripts/game" ]; then
    set_perm "$MODPATH/scripts/game/game_on.sh" 0 0 0755 2>/dev/null
    set_perm "$MODPATH/scripts/game/game_off.sh" 0 0 0755 2>/dev/null
    echo "1" > "$MODPATH/scripts/game/game_speed_state"
    log_ok "游戏三倍速: 默认开启"
    ui_print "  [OK] 游戏三倍速 (默认开启)"
fi

# 电池解容：BAA 老化降压禁用（危险，默认关闭，由用户在 WebUI 显式开启）
if [ -f "$MODPATH/scripts/battery/baa_disable.sh" ]; then
    set_perm "$MODPATH/scripts/battery/baa_disable.sh" 0 0 0755
    log_ok "电池解容: 已就绪（默认关闭）"
    ui_print "  [OK] 电池解容 (默认关闭，需手动开启)"
fi
# 循环次数修复：v5.9.2 起整块移除（写 fg 节点可能直通 NVM，不可逆）
ui_print "  [--] 循环次数修复已移除（写 NVM 不可逆）"

if [ "$INSTALL_DEX2OAT" = "1" ]; then
    if [ -f "$MODPATH/scripts/dex2oat/dex2oat_tune.sh" ]; then
        set_perm "$MODPATH/scripts/dex2oat/dex2oat_tune.sh" 0 0 0755
        sh "$MODPATH/scripts/dex2oat/dex2oat_tune.sh" generate >/dev/null 2>&1
        if [ -f "$MODPATH/system.prop" ]; then
            log_ok "dex2oat微调: 启用"
            ui_print "  [OK] dex2oat微调"
        else
            log_warn "dex2oat配置生成失败"
            ui_print "  [!] dex2oat配置生成失败"
        fi
    fi
else
    rm -rf "$MODPATH/scripts/dex2oat"
    rm -f "$MODPATH/system.prop"
    log_info "跳过dex2oat微调"
    ui_print "  >> 跳过dex2oat微调"
fi

if [ "$INSTALL_CACHE" = "1" ]; then
    log_ok "ALKitro 缓存感知调度: 启用"
    ui_print "  [OK] ALKitro 缓存感知调度"
    # 复制 ALKitro 引擎到模块运行目录
    CACHE_SRC="$MODPATH/bin/arm64-v8a/nexus-cache"
    if [ -f "$CACHE_SRC/nexus-cache" ] && [ "$ARCH" = "arm64" ]; then
        mkdir -p "$MODPATH/nexus-cache"
        cp -f "$CACHE_SRC/nexus-cache" "$MODPATH/nexus-cache/nexus-cache"
        # 按识别到的 SoC 选择对应引擎参数配置；缺失时回退到 8gen3 默认配置
        CACHE_SOC_CONF="$CACHE_SRC/${SOC_FOLDER:-8gen3}/config.prop"
        if [ -f "$CACHE_SOC_CONF" ]; then
            cp -f "$CACHE_SOC_CONF" "$MODPATH/nexus-cache/config.prop"
            log_ok "ALKitro 引擎参数: ${SOC_FOLDER:-8gen3} (${SOC_NAME:-未知})"
            ui_print "  [OK] ALKitro 配置 (${SOC_FOLDER:-8gen3})"
        else
            cp -f "$CACHE_SRC/config.prop" "$MODPATH/nexus-cache/config.prop"
            log_ok "ALKitro 引擎参数: 回退默认 8gen3 (${SOC_FOLDER:-8gen3} 无专属配置)"
            ui_print "  [OK] ALKitro 配置 (默认 8gen3)"
        fi
        set_perm "$MODPATH/nexus-cache/nexus-cache" 0 0 0755
        log_ok "ALKitro 引擎已部署"
        ui_print "  [OK] ALKitro 引擎"
        # 生成默认开关配置（仅 8Gen3 设备默认启用，其余默认停用，用户可在 WebUI 手动启用）
        CACHE_DEFAULT_SWITCH=1
        [ "$SOC_NAME" != "8Gen3" ] && CACHE_DEFAULT_SWITCH=0
        mkdir -p "$MODPATH/scripts"
        cat > "$MODPATH/scripts/cache_config.conf" << NEXUSCACHECONF
# ALKitro 缓存感知调度配置
# 0 = 停用, 1 = 启用
cache_switch=${CACHE_DEFAULT_SWITCH}
NEXUSCACHECONF
        if [ "$CACHE_DEFAULT_SWITCH" = "1" ]; then
            log_ok "ALKitro 配置已生成 (默认启用)"
            ui_print "  [OK] ALKitro 配置 (默认启用)"
        else
            log_warn "当前设备非8Gen3，ALKitro 已默认停用 (可在WebUI手动启用)"
            ui_print "  [!] 非8Gen3设备: ALKitro 缓存感知已默认停用"
            ui_print "      如需使用，可在 WebUI 管理面板中手动启用"
        fi
    else
        log_warn "ALKitro 引擎缺失或架构不支持 (仅支持 arm64，当前: ${ARCH:-未知})"
        ui_print "  [!] ALKitro 引擎缺失或架构不支持 (仅支持 arm64)"
        rm -rf "$MODPATH/nexus-cache"
        rm -f "$MODPATH/scripts/cache_config.conf"
        INSTALL_CACHE=0
    fi
else
    rm -rf "$MODPATH/nexus-cache"
    rm -f "$MODPATH/scripts/cache_config.conf"
    log_info "跳过 ALKitro 缓存感知调度"
    ui_print "  >> 跳过 ALKitro 缓存感知调度"
fi

# ==================== Vulkan 渲染优化 ====================
# 自定义安装: 已通过询问设置 INSTALL_VULKAN (默认安装，音量-跳过)
# 全量安装: 默认安装
if [ "$INSTALL_VULKAN" = "1" ]; then
    VULKAN_DIR="$MODPATH/scripts/vulkan"
    VULKAN_PROP_FILE="$VULKAN_DIR/vulkan.prop"
    VULKAN_CONFIG_FILE="$VULKAN_DIR/vulkan_config.conf"
    if [ -f "$VULKAN_DIR/vk_env_scanner" ] && [ -f "$VULKAN_DIR/vk_interact_daemon" ] && [ -f "$VULKAN_DIR/vk_prop_compiler" ]; then
        ui_print "  [OK] Vulkan 渲染优化"
        log_ok "Vulkan 渲染优化: 启用"
        # 初始化输出文件
        : > "$VULKAN_PROP_FILE"
        # 执行引擎生成 Vulkan prop 与配置状态（保留 ui_print 交互提示输出）
        (
            export VULKAN_PROP_FILE="$VULKAN_PROP_FILE"
            export VULKAN_CONFIG_FILE="$VULKAN_CONFIG_FILE"
            export VULKAN_VERSION="$VULKAN_VERSION"
            . "$VULKAN_DIR/vk_env_scanner"
            . "$VULKAN_DIR/vk_interact_daemon"
            . "$VULKAN_DIR/vk_prop_compiler"
        ) 2>&1
        # 将 Vulkan prop 合并进 system.prop（若 dex2oat 已生成则追加，否则直接作为 system.prop）
        if [ -s "$VULKAN_PROP_FILE" ]; then
            if [ -f "$MODPATH/system.prop" ]; then
                echo "" >> "$MODPATH/system.prop"
                cat "$VULKAN_PROP_FILE" >> "$MODPATH/system.prop"
            else
                cp -f "$VULKAN_PROP_FILE" "$MODPATH/system.prop"
            fi
            log_ok "Vulkan 属性已注入 system.prop"
        else
            log_warn "Vulkan 属性生成失败"
            ui_print "  [!] Vulkan 属性生成失败"
            rm -f "$VULKAN_PROP_FILE" "$VULKAN_CONFIG_FILE"
            INSTALL_VULKAN=0
        fi
    else
        log_warn "Vulkan 引擎文件缺失"
        ui_print "  [!] Vulkan 引擎文件缺失"
        rm -rf "$VULKAN_DIR"
        INSTALL_VULKAN=0
    fi
else
    rm -rf "$MODPATH/scripts/vulkan"
    rm -f "$MODPATH/system.prop.vulkan"
    log_info "跳过 Vulkan 渲染优化"
    ui_print "  >> 跳过 Vulkan 渲染优化"
fi

mkdir -p "$MODPATH/scripts"
# Scene 基础目录统一用 8gen3 (6核专用子目录 scene_config_hp_6c 由运行时 is_6core_8gen3 动态选择)
_SOC_TYPE_FOLDER="${SOC_FOLDER:-8gen3}"
[ "$_is_6core" = "1" ] && _SOC_TYPE_FOLDER="8gen3"
echo "soc_folder=${_SOC_TYPE_FOLDER}" > "$MODPATH/scripts/soc_type.conf"
echo "soc_name=${SOC_NAME:-未知}" >> "$MODPATH/scripts/soc_type.conf"
echo "soc_model=${SOC_MODEL:-未知}" >> "$MODPATH/scripts/soc_type.conf"

if [ "$INSTALL_SCENE" = "0" ]; then
    sed -i 's/ | scene调度状态:[^|]*//g' "$MODPATH/module.prop" 2>/dev/null
fi
if [ "$INSTALL_MVT" = "0" ]; then
    sed -i 's/ | 动态温控PID:[^|]*//g' "$MODPATH/module.prop" 2>/dev/null
fi
if [ "$INSTALL_CACHE" = "0" ]; then
    sed -i 's/ | 缓存感知PID:[^|]*//g' "$MODPATH/module.prop" 2>/dev/null
fi

if [ "$INSTALL_WEBUI" = "1" ]; then
    # v5.9.5 起开屏资源迁移到 intro/，旧的 splash/ 一律清掉，
    # 既省 17MB 也避免旧 index.html 残留引用命中缓存
    rm -rf "$MODPATH/webroot/splash"
    ui_print "  [OK] WebUI 管理面板"
else
    if [ -d "$MODPATH/webroot" ]; then
        [ -f "$MODPATH/webroot/icon.png" ] && mv "$MODPATH/webroot/icon.png" "$MODPATH/webroot/不启用.png"
        rm -f "$MODPATH/webroot/index.html" "$MODPATH/webroot/app.js" "$MODPATH/webroot/style.css" "$MODPATH/webroot/config.json"
        # 开屏影片 17MB，不装 WebUI 就没有任何入口能播到它，必须一起删掉
        rm -rf "$MODPATH/webroot/splash"
        rm -rf "$MODPATH/webroot/intro"
    fi
    ui_print "  >> 跳过 WebUI"
fi

# 静态资源带上本次安装的 versionCode：升级后 WebView 会重新拉取，
# 不会继续用缓存里的旧 app.js 导致界面与模块版本不一致。
if [ -f "$MODPATH/webroot/index.html" ]; then
    _BV=$(grep '^versionCode=' "$MODPATH/module.prop" 2>/dev/null | cut -d= -f2)
    case "$_BV" in ''|*[!0-9]*) _BV="0" ;; esac
    sed -i "s/__BUILD__/$_BV/g" "$MODPATH/webroot/index.html" 2>/dev/null
fi

ui_print ""

ui_print "  [OK] 平台数据已精简：仅保留骁龙 8 Elite (SM8750)"
ui_print ""

ui_print "  [3/3] 设置权限"
log_step "设置文件权限"

set_perm_recursive "$MODPATH" 0 0 0755 0644
[ -f "$MODPATH/nexus-core" ] && set_perm "$MODPATH/nexus-core" 0 0 0755
[ -f "$MODPATH/service.sh" ] && set_perm "$MODPATH/service.sh" 0 0 0755
[ -f "$MODPATH/uninstall.sh" ] && set_perm "$MODPATH/uninstall.sh" 0 0 0755
[ -f "$MODPATH/action.sh" ] && set_perm "$MODPATH/action.sh" 0 0 0755
[ -f "$MODPATH/post-fs-data.sh" ] && set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
[ -f "$MODPATH/scripts/game/spoof.prop" ] && set_perm "$MODPATH/scripts/game/spoof.prop" 0 0 0644
[ -d "$MODPATH/webroot" ] && set_perm_recursive "$MODPATH/webroot" 0 0 0755 0644
[ -f "$MODPATH/nexus-cache/nexus-cache" ] && set_perm "$MODPATH/nexus-cache/nexus-cache" 0 0 0755
[ -f "$MODPATH/scripts/vulkan/vk_env_scanner" ] && set_perm "$MODPATH/scripts/vulkan/vk_env_scanner" 0 0 0755
[ -f "$MODPATH/scripts/vulkan/vk_interact_daemon" ] && set_perm "$MODPATH/scripts/vulkan/vk_interact_daemon" 0 0 0755
[ -f "$MODPATH/scripts/vulkan/vk_prop_compiler" ] && set_perm "$MODPATH/scripts/vulkan/vk_prop_compiler" 0 0 0755
# 赋予所有辅助脚本执行权限，确保开机启动脚本可正常调用
for _sh in "$MODPATH/scripts"/*.sh "$MODPATH/scripts"/*/*.sh "$MODPATH/scripts"/*/*/*.sh; do
    [ -f "$_sh" ] && set_perm "$_sh" 0 0 0755
done

# ── 机型伪装：按已有配置同步 system.prop ──────────────────────
# 覆盖安装要保留上次的开关状态，否则会出现「开关开着但文件没写」的错位。
# 该文件与 dex2oat 调优共用，因此只写 "# >>> spoof >>>" 标记段。
_SPOOF_CONF="/data/adb/LuciferNexus/config/game_fps.conf"
_SPOOF_ON=0
if [ -f "$_SPOOF_CONF" ]; then
    while IFS= read -r _ln || [ -n "$_ln" ]; do
        case "$_ln" in
            fps_spoof=*)
                _v="${_ln#*=}"
                _f="${_v%"${_v#?}"}"
                [ "$_f" = "1" ] && _SPOOF_ON=1
                ;;
        esac
    done < "$_SPOOF_CONF"
fi
# v5.7.0 起移除 per-app：旧配置里的 spoof_mode=app 不再生效，统一按整机处理
# 先摘掉旧 spoof 段（保留 dex2oat 段）
if [ -f "$MODPATH/system.prop" ]; then
    _SP_TMP="$MODPATH/system.prop.inst"
    : > "$_SP_TMP" 2>/dev/null
    _SP_IN=0
    while IFS= read -r _ln || [ -n "$_ln" ]; do
        case "$_ln" in
            "# >>> spoof >>>") _SP_IN=1; continue ;;
            "# <<< spoof <<<") _SP_IN=0; continue ;;
        esac
        [ "$_SP_IN" = 0 ] && printf '%s\n' "$_ln" >> "$_SP_TMP" 2>/dev/null
    done < "$MODPATH/system.prop"
    mv -f "$_SP_TMP" "$MODPATH/system.prop" 2>/dev/null
fi
if [ "$_SPOOF_ON" = "1" ] && [ -f "$MODPATH/scripts/game/spoof.prop" ]; then
    # 优先复用 WebUI 按模板生成的外置属性文件，覆盖安装不丢用户选择的机型
    _SPOOF_SRC="/data/adb/LuciferNexus/config/spoof.prop"
    [ -f "$_SPOOF_SRC" ] || _SPOOF_SRC="$MODPATH/scripts/game/spoof.prop"
    {
        echo "# >>> spoof >>>"
        cat "$_SPOOF_SRC"
        echo "# <<< spoof <<<"
    } >> "$MODPATH/system.prop" 2>/dev/null
    log_ok "机型伪装: 已按配置写入 system.prop"
else
    # 关闭状态且没有其他段时删除文件
    _SP_KEEP=0
    if [ -f "$MODPATH/system.prop" ]; then
        while IFS= read -r _ln || [ -n "$_ln" ]; do
            case "$_ln" in
                ''|'#'*) continue ;;
                *=*) _SP_KEEP=1 ;;
            esac
        done < "$MODPATH/system.prop"
    fi
    [ "$_SP_KEEP" = "1" ] || rm -f "$MODPATH/system.prop" 2>/dev/null
fi

log_ok "权限设置完成"
ui_print "  [OK] 权限设置完成"
ui_print ""

# [3.x] 烧录正版校验标记（安装期生成，普通用户不易伪造）
# 前端 checkModuleAuth 会校验该标记与 module.prop 的一致性，仅改 module.prop 文本无法绕过
LOVE_AUTH_DIR="$MODPATH/secure"
LOVE_AUTH_FILE="$LOVE_AUTH_DIR/.nexus_auth"
mkdir -p "$LOVE_AUTH_DIR"
LOVE_VC=$(grep -m1 '^versionCode=' "$MODPATH/module.prop" 2>/dev/null | cut -d= -f2 | tr -d '\r')
LOVE_AUTH_RAW="LuciferNexus|LuciferNexus|${LOVE_VC:-2000}|nexus-license-2024"
# 计算混淆校验值（相邻字符 ASCII 求和，无进位丢失，稳定可复算）
LOVE_AUTH_SUM=""
for i in $(seq 0 $((${#LOVE_AUTH_RAW} - 2))); do
    # 注意：变量必须在双引号内才能展开；单引号字符用 "'" 表示，整体 "'${VAR}'" 传给 printf
    a=$(printf '%d' "'${LOVE_AUTH_RAW:$i:1}'")
    b=$(printf '%d' "'${LOVE_AUTH_RAW:$((i+1)):1}'")
    LOVE_AUTH_SUM="${LOVE_AUTH_SUM}$((a + b))"
done
printf '%s' "$LOVE_AUTH_SUM" > "$LOVE_AUTH_FILE"
set_perm "$LOVE_AUTH_FILE" 0 0 0600
ui_print "  [OK] 正版校验标记已烧录"
ui_print ""

# ── 平台配置裁剪（v5.8）──────────────────────────────────────
# 用户要求「只保留对应处理器的配置」：把 scripts/platform 里不匹配的 conf 全部删掉，
# 未收录平台再删掉 8E 专属数据目录，避免把 K90 的调度参数套到别的 SoC 上。
_keep="${SOC_ID:-unknown}"
_plat_dir="$MODPATH/scripts/platform"
if [ -d "$_plat_dir" ]; then
    for _pf in "$_plat_dir"/*.conf; do
        [ -f "$_pf" ] || continue
        [ "${_pf##*/}" = "${_keep}.conf" ] || rm -f "$_pf" 2>/dev/null
    done
fi
# 线程调度规则目录同步裁剪：只保留与当前平台匹配的一套 applist
_cfg_dir="$MODPATH/scripts/config"
if [ -d "$_cfg_dir" ] && [ -n "${SOC_FOLDER}" ]; then
    for _cd in "$_cfg_dir"/*/; do
        [ -d "$_cd" ] || continue
        _cn="${_cd%/}"
        _cn="${_cn##*/}"
        if [ "$_cn" = "${SOC_FOLDER}" ]; then
            continue
        fi
        # "8E_new list" 是 8 Elite 的模板目录，仅 8E 保留
        if [ "$_cn" = "8E_new list" ] && [ "${SOC_FOLDER}" = "8E" ]; then
            continue
        fi
        rm -rf "$_cd" 2>/dev/null
    done
fi
# Scene 配置只有 8 Elite 一套，其他平台不启用 Scene
if [ "${SOC_FOLDER}" != "8E" ]; then
    rm -rf "$MODPATH/scripts/scene/8E" 2>/dev/null
    rm -f "$MODPATH/scripts/thermal/1/thermal-scene.conf" \
          "$MODPATH/scripts/thermal/2/thermal-scene.conf" \
          "$MODPATH/scripts/thermal/3/thermal-scene.conf" \
          "$MODPATH/scripts/thermal/4/thermal-scene.conf" \
          "$MODPATH/scripts/thermal/5/thermal-scene.conf" 2>/dev/null
fi
if [ "$_keep" = "unknown" ]; then
    rm -rf "$MODPATH/scripts/config" "$MODPATH/scripts/scene/8E" 2>/dev/null
fi
# device.conf 是运行期唯一的平台真相：ctl.sh / WebUI / service.sh 都读它
# Scene 配置只有 8 Elite 一套，其他平台明确标记不支持，避免界面显示可开但实际空转
_scene_sup=0
[ "${SOC_FOLDER}" = "8E" ] && _scene_sup=1
mkdir -p /data/adb/LuciferNexus/config 2>/dev/null
{
    echo "SOC_ID=$_keep"
    echo "SCENE_SUPPORT=$_scene_sup"
    echo "SOC_NAME=${SOC_NAME:-未收录处理器}"
    echo "SOC_MODEL=${SOC_MODEL_RAW:-}"
    echo "SOC_CLUSTERS=${SOC_CLUSTERS:-}"
    echo "DEEP_SUPPORT=${DEEP_SUPPORT:-0}"
    echo "IS_XIAOMI=$IS_XIAOMI"
    echo "BRAND=${DEVICE_BRAND:-}"
    echo "MODEL=${DEVICE_MODEL:-}"
    echo "MARKET=${MARKET_NAME:-}"
    echo "HYPEROS=${HYPEROS_VERSION:-}"
} > /data/adb/LuciferNexus/config/device.conf 2>/dev/null

# 回读校验：写失败或字段丢失会让模块在运行期永久静默降级，必须在安装时就喊出来，
# 而不是等用户发现"功能开关点了没反应"再来查。
_dev_chk=$(grep '^DEEP_SUPPORT=' /data/adb/LuciferNexus/config/device.conf 2>/dev/null | head -n1 | cut -d'=' -f2)
if [ "$_dev_chk" != "$DEEP_SUPPORT" ]; then
    log_warn "device.conf 校验失败: 期望 DEEP_SUPPORT=$DEEP_SUPPORT, 实得 ${_dev_chk:-空}"
    ui_print "  [!] device.conf 写入异常，运行期将按 platform 声明自愈"
fi
log_info "平台裁剪: 保留 ${_keep}.conf | IS_XIAOMI=$IS_XIAOMI | DEEP_SUPPORT=${DEEP_SUPPORT:-0}"

ui_print "  ----------------------------"
ui_print "  [>>] 安装总结"
ui_print "  ----------------------------"
ui_print ""

log_info "========== 安装总结 =========="
log_info "设备: $FRIENDLY_NAME ($DEVICE_NAME)"
log_info "处理器: ${SOC_NAME:-未知} (${SOC_MODEL:-未知}) → ${SOC_FOLDER:-8gen3}"
log_info "系统: $SYSTEM_TYPE"
log_info "Root: $ROOT_TYPE | 架构: $ARCH"

if [ -n "$FRIENDLY_NAME" ]; then
    ui_print "  机型: $FRIENDLY_NAME ($DEVICE_NAME)"
elif [ -n "$DEVICE_BRAND" ] && [ -n "$DEVICE_MODEL" ]; then
    ui_print "  机型: $DEVICE_BRAND $DEVICE_MODEL"
fi
ui_print "  处理器: ${SOC_NAME:-未收录} (${SOC_MODEL_RAW:-未知})"
[ -n "$SOC_CLUSTERS" ] && ui_print "  CPU架构: ${SOC_CLUSTERS:-运行时探测}"
ui_print "  调度规则: ${SOC_FOLDER:-未收录}"
if [ -n "$SYSTEM_TYPE" ]; then
    ui_print "  系统: $SYSTEM_TYPE"
fi
ui_print "  Root: $ROOT_TYPE | 架构: $ARCH"
ui_print ""

ui_print "  已安装功能:"
INSTALLED_COUNT=0
[ "$INSTALL_CORE" = "1" ] && ui_print "    [OK] 线程调度: $CONFIG_NAME ($RULE_COUNT 条规则, $GAME_COUNT 条游戏)" && INSTALLED_COUNT=$((INSTALLED_COUNT+1)) && log_ok "线程调度: $CONFIG_NAME ($RULE_COUNT 条规则, $GAME_COUNT 条游戏)"
[ "$INSTALL_SCENE" = "1" ] && ui_print "    [OK] Scene 调度" && INSTALLED_COUNT=$((INSTALLED_COUNT+1)) && log_ok "Scene调度: 已安装"
[ "$INSTALL_MVT" = "1" ] && ui_print "    [OK] 动态温控" && INSTALLED_COUNT=$((INSTALLED_COUNT+1)) && log_ok "动态温控: 已安装"
[ "$INSTALL_WEBUI" = "1" ] && ui_print "    [OK] WebUI 管理面板" && INSTALLED_COUNT=$((INSTALLED_COUNT+1)) && log_ok "WebUI面板: 已安装"
[ "$INSTALL_DEX2OAT" = "1" ] && ui_print "    [OK] dex2oat微调" && INSTALLED_COUNT=$((INSTALLED_COUNT+1)) && log_ok "dex2oat微调: 已安装"
[ "$INSTALL_CACHE" = "1" ] && ui_print "    [OK] ALKitro 缓存感知调度" && INSTALLED_COUNT=$((INSTALLED_COUNT+1)) && log_ok "ALKitro 缓存感知调度: 已安装"
[ "$INSTALL_VULKAN" = "1" ] && ui_print "    [OK] Vulkan 渲染优化" && INSTALLED_COUNT=$((INSTALLED_COUNT+1)) && log_ok "Vulkan 渲染优化: 已安装"
if [ "$INSTALL_VULKAN" = "1" ] && [ -f "$MODPATH/scripts/vulkan/vulkan_config.conf" ]; then
    # 读取 Vulkan 配置状态，整合输出安装摘要
    VK_VER=""; VK_SYSTYPE=""; VK_DEVICE=""; VK_FALLBACK=""; VK_XIAOMI=""
    . "$MODPATH/scripts/vulkan/vulkan_config.conf"
    [ -n "$vulkan_version" ] && VK_VER="$vulkan_version"
    [ -n "$system_type" ] && VK_SYSTYPE="$system_type"
    [ -n "$device_type" ] && VK_DEVICE="$device_type"
    if [ "$fallback_mech" = "true" ]; then VK_FALLBACK="开启"; else VK_FALLBACK="关闭"; fi
    if [ "$xiaomi_compat" = "true" ]; then VK_XIAOMI="开启"; else VK_XIAOMI="关闭"; fi
    ui_print "         Vulkan 版本 : $VK_VER"
    ui_print "         系统类型     : $VK_SYSTYPE"
    ui_print "         平台优化     : $VK_DEVICE"
    ui_print "         回退机制     : $VK_FALLBACK"
    ui_print "         小米兼容     : $VK_XIAOMI"
fi

SKIPED_COUNT=0
[ "$INSTALL_CORE" = "0" ] && ui_print "    >> 线程调度 (跳过)" && SKIPED_COUNT=$((SKIPED_COUNT+1))
[ "$INSTALL_SCENE" = "0" ] && ui_print "    >> Scene 调度 (跳过)" && SKIPED_COUNT=$((SKIPED_COUNT+1))
[ "$INSTALL_MVT" = "0" ] && ui_print "    >> 动态温控 (跳过)" && SKIPED_COUNT=$((SKIPED_COUNT+1))
[ "$INSTALL_WEBUI" = "0" ] && ui_print "    >> WebUI 管理面板 (跳过)" && SKIPED_COUNT=$((SKIPED_COUNT+1))
[ "$INSTALL_DEX2OAT" = "0" ] && ui_print "    >> dex2oat微调 (跳过)" && SKIPED_COUNT=$((SKIPED_COUNT+1))
[ "$INSTALL_CACHE" = "0" ] && ui_print "    >> ALKitro 缓存感知调度 (跳过)" && SKIPED_COUNT=$((SKIPED_COUNT+1))
[ "$INSTALL_VULKAN" = "0" ] && ui_print "    >> Vulkan 渲染优化 (跳过)" && SKIPED_COUNT=$((SKIPED_COUNT+1))

ui_print ""
ui_print "  统计: 已安装 $INSTALLED_COUNT 个, 跳过 $SKIPED_COUNT 个"
log_info "统计: 已安装 $INSTALLED_COUNT 个, 跳过 $SKIPED_COUNT 个"

ui_print ""
if [ "$INSTALL_WEBUI" = "1" ]; then
    ui_print "  [!] WebUI 管理面板: 开机后可通过通知栏或快捷面板打开"
    ui_print "        用于在线调整线程分配、Scene 调度等配置"
fi
if [ "$INSTALLED_COUNT" -gt 1 ]; then
    ui_print "  [!] 全量安装不可与其他线程/调度模块共同使用，"
    ui_print "        请确保已卸载旧版本或其他同类模块"
fi
ui_print "  [!] 首次开机加载较慢属正常现象，请耐心等待"
ui_print "  ----------------------------"
ui_print ""
ui_print "  安装完成! 请重启设备使配置生效"
log_info "LuciferNexus 安装完成"

ui_print ""
ui_print "  请重启设备使配置生效"
ui_print "  日志文件: $INSTALL_LOG"
ui_print "  ----------------------------"
ui_print ""
