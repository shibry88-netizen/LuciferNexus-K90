#!/system/bin/sh
# ─────────────────────────────────────────────────────────────
# 游戏帧率解锁（和平精英 / 和平精英亚运版）
# 思路取自 GitHub 同类方案（ahkehra/GameUnlocker、yadavnikhil03/GameUnlocker）：
#   游戏按「机型白名单」决定开放哪一档帧率，白名单外的机型最高只能选 60 帧。
# 本模块做三层处理，全部可独立开关，且不依赖 Zygisk：
#   1) 系统层：强制 120Hz 刷新率，关闭智能切换
#   2) 游戏层：改写 UE4 的 UserCustom.ini，把各画质档的帧率上限拉到 120
#   3) 伪装层（默认关闭）：游戏运行期间把机型属性伪装成已适配机型，退出即还原
# 用法: fps_unlock.sh status | apply | restore | watch
# ─────────────────────────────────────────────────────────────
SELF=${0%/*}
MODDIR=${SELF%/*/*}
# 执行桥下 $0 可能不可靠；以 module.prop 为锚点探测真实模块目录
if [ ! -f "$MODDIR/module.prop" ]; then
    for _c in /data/adb/modules/LuciferNexus /data/adb/modules_update/LuciferNexus; do
        [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
    done
fi
[ -n "$MODDIR" ] && [ -f "$MODDIR/module.prop" ] || MODDIR="/data/adb/modules/LuciferNexus"
LOG_FILE="$MODDIR/log/gamefps.log"
DATA_DIR="/data/adb/LuciferNexus"
EXT_CONF="$DATA_DIR/config/game_fps.conf"
TPL_CONF="$MODDIR/scripts/game/fps_config.conf"

# 配置外置：实际生效的是 /data/adb/LuciferNexus/config/game_fps.conf，
# 模块目录内只保留默认模板。模块目录可能只读 / 重刷被覆盖，写进去会"看似成功、重启丢失"。
resolve_conf() {
    if [ -f "$EXT_CONF" ]; then echo "$EXT_CONF"; return 0; fi
    mkdir -p "$DATA_DIR/config" 2>/dev/null
    if [ -f "$TPL_CONF" ]; then
        if cp -f "$TPL_CONF" "$EXT_CONF" 2>/dev/null && [ -f "$EXT_CONF" ]; then
            echo "$EXT_CONF"; return 0
        fi
        echo "$TPL_CONF"; return 0
    fi
    echo "$EXT_CONF"
}
CONF=$(resolve_conf)

# 纯 shell 取值：从 "key=value" 里取 value，只保留首尾数字字符。
# 零外部命令依赖（不调用 cut/tr/sed/awk）——这是真机 toybox 上"写入失败"的根因：
# tr -d '\015' 会把 \015 当字面字符删除，把值 "1" 删空。
# 实现：用参数展开去掉 = 前缀，再用 case 逐字符剔除非数字（含 CR、空格）。
digits_of() {
    local s="$1" o="" c
    while [ -n "$s" ]; do
        c="${s%${s#?}}"      # 取首字符：去掉「去掉首字符后的剩余」
        s="${s#?}"           # 去掉首字符
        case "$c" in
            0|1|2|3|4|5|6|7|8|9) o="${o}${c}" ;;
        esac
    done
    printf '%s' "$o"
}

# 不用 grep：用 shell 的 read 逐行读，匹配 key= 开头的行，取最后一个值
cfg_line_val() {
    local file="$1" key="$2" line val=""
    [ -f "$file" ] || { printf ''; return 0; }
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            "${key}="*) val="${line#${key}=}" ;;
        esac
    done < "$file"
    printf '%s' "$val"
}

cfgval() {
    # 读的是整行 "key=value"，先取 = 后，再提数字
    local v="${1#*=}"
    digits_of "$v"
}

# 最可靠的写入：用 read 读取现值 → printf 重定向重建整个文件 → 用 read 回读校验。
# 全程除 mkdir/dd 外不依赖外部命令，且回读与写入用同一套解析，杜绝假失败。
write_cfg() {
    local k="$1" v="$2" f unlock spoof chk
    for f in "$EXT_CONF" "$TPL_CONF"; do
        mkdir -p "${f%/*}" 2>/dev/null
        unlock=$(cfgval "$(cfg_line_val "$f" fps_unlock)")
        spoof=$(cfgval "$(cfg_line_val "$f" fps_spoof)")
        [ -z "$unlock" ] && unlock=1
        [ -z "$spoof" ] && spoof=0
        [ "$k" = "fps_unlock" ] && unlock="$v"
        [ "$k" = "fps_spoof" ] && spoof="$v"
        if printf '# game fps config\nfps_unlock=%s\nfps_spoof=%s\n' "$unlock" "$spoof" > "$f" 2>/dev/null; then
            chk=$(cfgval "$(cfg_line_val "$f" "$k")")
            [ "$chk" = "$v" ] && { CONF="$f"; return 0; }
        fi
    done
    return 1
}

# 诊断：输出各路径存在/可写状态与当前值，供 UI 失败时展示根因
do_diag() {
    echo "MODDIR:$MODDIR"
    echo "EXT:$EXT_CONF:$([ -f "$EXT_CONF" ] && echo 1 || echo 0):$([ -w "$EXT_CONF" ] && echo 1 || echo 0)"
    echo "TPL:$TPL_CONF:$([ -f "$TPL_CONF" ] && echo 1 || echo 0):$([ -w "$TPL_CONF" ] && echo 1 || echo 0)"
    echo "DIR:$DATA_DIR/config:$([ -d "$DATA_DIR/config" ] && echo 1 || echo 0):$([ -w "$DATA_DIR/config" ] && echo 1 || echo 0)"
    echo "SPOOF:$(cfg fps_spoof 0)"
    echo "UNLOCK:$(cfg fps_unlock 1)"
}
PKG_MAIN="com.tencent.tmgp.pubgmhd"
PKG_QQ="com.tencent.tmgp.sgame"
# 状态文件放外置目录，模块目录可能只读
STATE_SPOOF="$DATA_DIR/.fps_spoof_on"
BACKUP_DIR="$MODDIR/scripts/game/.backup"
# 伪装属性模板 → 模块根目录的 system.prop（由框架在 post-fs-data 阶段应用）
SPOOF_PROP_SRC="$MODDIR/scripts/game/spoof.prop"
SPOOF_PROP_DST="$MODDIR/system.prop"
ORIG_PROPS="$MODDIR/.orig_props"
# 需要伪装 / 还原的全部属性（含分区变体，游戏会交叉校验 model 与 device）
SPOOF_KEYS="ro.product.model ro.product.marketname ro.product.device ro.product.name ro.build.product
ro.product.system.model ro.product.system.device ro.product.system.name
ro.product.vendor.model ro.product.vendor.device ro.product.vendor.name
ro.product.odm.model ro.product.odm.device ro.product.odm.name
ro.product.product.model ro.product.product.device ro.product.product.name"

# 目标伪装机型：REDMI K90 Ultra（代号 warsaw，型号 2604FRK1EC）
# 骁龙 8 Elite + 165Hz 高刷游戏手机，与 K90 同为 Adreno 830 平台，
# 比小米14(8 Gen 3)更接近真机，游戏校验 GPU 平台时不易穿帮，且本身在高帧白名单内。
SPOOF_MODEL="2604FRK1EC"
SPOOF_MARKET="REDMI K90 Ultra"
SPOOF_DEVICE="warsaw"
SPOOF_PRODUCT="warsaw"

logf() {
    mkdir -p "$MODDIR/log" 2>/dev/null
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$1] $2" >> "$LOG_FILE" 2>/dev/null
}

cfg() {
    local k="$1" d="$2" v
    # 全部用纯 shell：cfg_line_val 逐行读 + digits_of 提数字
    v=$(cfgval "$(cfg_line_val "$CONF" "$k")")
    [ -n "$v" ] && echo "$v" || echo "$d"
}

set_cfg() {
    write_cfg "$1" "$2"
}

# 游戏配置文件可能出现在多个路径，全部返回
find_game_ini() {
    local pkg="$1"
    local base="/sdcard/Android/data/$pkg/files"
    [ -d "$base" ] || return 0
    find "$base" -name "UserCustom.ini" -o -name "UserSettings.ini" 2>/dev/null
}

# ini 可能是 UTF-16LE，统一转成 UTF-8 处理再写回
ini_to_utf8() {
    local f="$1"
    if head -c 2 "$f" 2>/dev/null | od -An -tx1 | grep -qi "ff fe"; then
        iconv -f UTF-16LE -t UTF-8 "$f" 2>/dev/null
    else
        cat "$f" 2>/dev/null
    fi
}

utf8_to_ini() {
    local f="$1" src="$2"
    if head -c 2 "$f" 2>/dev/null | od -An -tx1 | grep -qi "ff fe"; then
        iconv -f UTF-8 -t UTF-16LE "$src" > "$f" 2>/dev/null
    else
        cat "$src" > "$f" 2>/dev/null
    fi
}

# 把帧率上限写成 120（保留其余内容），返回改写后的文本到临时文件
patch_ini() {
    local in="$1" out="$2"
    local tmp
    tmp=$(mktemp 2>/dev/null || echo "/data/local/tmp/fps_ini_$$.txt")
    ini_to_utf8 "$in" > "$tmp" 2>/dev/null
    cp -f "$tmp" "$out" 2>/dev/null
    local keys="r.PUBGDeviceFPSLow r.PUBGDeviceFPSMid r.PUBGDeviceFPSHigh r.PUBGDeviceFPSHDR r.PUBGDeviceFPSUltralHigh r.PUBGDeviceFPSDef"
    local k
    for k in $keys; do
        if grep -q "+CVars=${k}=" "$out" 2>/dev/null; then
            sed -i "s|+CVars=${k}=[0-9.]*|+CVars=${k}=120|g" "$out" 2>/dev/null
        fi
    done
    # 没有高帧键时追加
    if ! grep -q "r.PUBGDeviceFPSUltralHigh" "$out" 2>/dev/null; then
        printf '\n[DeviceProfile]\n+CVars=r.PUBGDeviceFPSUltralHigh=120\n+CVars=r.PUBGDeviceFPSHigh=120\n' >> "$out" 2>/dev/null
    fi
    rm -f "$tmp" 2>/dev/null
}

apply_system_refresh() {
    # 强制 120Hz：写系统刷新率上下限，并关闭智能切换
    settings put system peak_refresh_rate 120.0 2>/dev/null
    settings put system min_refresh_rate 120.0 2>/dev/null
    settings put secure miui_refresh_rate 120 2>/dev/null
    # 部分澎湃版本用这两个键控制“智能切换”
    settings put system speed_mode_status 0 2>/dev/null
    logf "INFO" "系统刷新率已锁定 120Hz"
}

apply_game_ini() {
    local n=0
    local f
    for f in $(find_game_ini "$PKG_MAIN"); do
        mkdir -p "$BACKUP_DIR" 2>/dev/null
        local bkp="$BACKUP_DIR/$(echo "$f" | tr '/' '_').bak"
        [ -f "$bkp" ] || cp -f "$f" "$bkp" 2>/dev/null
        local out="${f}.nexus_tmp"
        patch_ini "$f" "$out" 2>/dev/null
        utf8_to_ini "$f" "$out" 2>/dev/null
        rm -f "$out" 2>/dev/null
        n=$((n + 1))
    done
    [ "$n" -gt 0 ] && logf "OK" "已改写游戏帧率配置 $n 个文件" || logf "INFO" "未找到游戏配置文件（游戏未安装或未首次启动）"
    echo "$n"
}

# ── resetprop 探测 ──────────────────────────────────────────
# KernelSU / APatch 默认不带 resetprop；Magisk 放在 /data/adb/magisk/。
# 找不到也不影响核心功能 —— 重启后的 system.prop 才是真正生效路径。
find_resetprop() {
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

setprop_via() {
    local rp="$1" p="$2" v="$3"
    if [ "$rp" = "magisk" ]; then
        magisk --resetprop "$p" "$v" >/dev/null 2>&1
    else
        "$rp" "$p" "$v" >/dev/null 2>&1
    fi
}

# 把 spoof.prop 逐条写进当前属性区。
# 只让 getprop 立即变化，对「已在运行」的 App 无效（Build 字段已缓存），
# 真正对游戏生效必须等重启后 zygote 重新读取 system.prop。
spoof_apply_live() {
    local rp p v ln n=0
    [ -f "$SPOOF_PROP_SRC" ] || return 1
    rp=$(find_resetprop) || return 1
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in
            ''|'#'*) continue ;;
            ro.*=*)
                p="${ln%%=*}"; v="${ln#*=}"
                [ -n "$v" ] || continue
                setprop_via "$rp" "$p" "$v"
                n=$((n + 1))
                ;;
        esac
    done < "$SPOOF_PROP_SRC"
    [ "$n" -gt 0 ]
}

# system.prop 与 dex2oat 调优共用（Magisk 只认模块根目录这一个文件名），
# 用标记段隔离：写入/移除时只动自己的段，另一段原样保留。
spoof_write_prop() {
    local tmp="${SPOOF_PROP_DST}.tmp" ln inside=0
    [ -f "$SPOOF_PROP_SRC" ] || return 1
    : > "$tmp" 2>/dev/null || return 1
    if [ -f "$SPOOF_PROP_DST" ]; then
        while IFS= read -r ln || [ -n "$ln" ]; do
            case "$ln" in
                "# >>> spoof >>>") inside=1; continue ;;
                "# <<< spoof <<<") inside=0; continue ;;
            esac
            [ "$inside" = 0 ] && printf '%s\n' "$ln" >> "$tmp" 2>/dev/null
        done < "$SPOOF_PROP_DST"
    fi
    {
        echo "# >>> spoof >>>"
        cat "$SPOOF_PROP_SRC"
        echo "# <<< spoof <<<"
    } >> "$tmp" 2>/dev/null
    mv -f "$tmp" "$SPOOF_PROP_DST" 2>/dev/null
}

spoof_drop_prop() {
    local tmp="${SPOOF_PROP_DST}.tmp" ln inside=0 keep=0
    [ -f "$SPOOF_PROP_DST" ] || return 0
    : > "$tmp" 2>/dev/null || return 1
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in
            "# >>> spoof >>>") inside=1; continue ;;
            "# <<< spoof <<<") inside=0; continue ;;
        esac
        [ "$inside" = 0 ] && printf '%s\n' "$ln" >> "$tmp" 2>/dev/null
    done < "$SPOOF_PROP_DST"
    # 摘掉后是否还有有效属性（dex2oat 段）？没有就删文件，避免 dex2oat 误判
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in
            ''|'#'*) continue ;;
            *=*) keep=1 ;;
        esac
    done < "$tmp"
    if [ "$keep" = 1 ]; then
        mv -f "$tmp" "$SPOOF_PROP_DST" 2>/dev/null
    else
        rm -f "$tmp" "$SPOOF_PROP_DST" 2>/dev/null
    fi
    return 0
}

spoof_on() {
    save_orig_props
    # 1) 落 system.prop —— 框架在 post-fs-data（zygote 之前）应用，
    #    这是唯一能让 Build.MODEL 对游戏生效的路径
    spoof_write_prop
    # 2) 有 resetprop 就顺带改运行期属性（getprop 立刻变，供状态回读）
    spoof_apply_live
    touch "$STATE_SPOOF" 2>/dev/null
    logf "INFO" "机型伪装已写入: $SPOOF_MARKET ($SPOOF_MODEL)，重启后对游戏生效"
}

spoof_off() {
    # 移除 spoof 段：下次开机不再应用，zygote 读回真机型号
    spoof_drop_prop
    # 还原运行期属性（有 resetprop 时）
    local rp p v ln
    rp=$(find_resetprop)
    if [ -n "$rp" ] && [ -f "$ORIG_PROPS" ]; then
        while IFS= read -r ln || [ -n "$ln" ]; do
            case "$ln" in
                ro.*=*)
                    p="${ln%%=*}"; v="${ln#*=}"
                    [ -n "$v" ] || continue
                    setprop_via "$rp" "$p" "$v"
                    ;;
            esac
        done < "$ORIG_PROPS"
    fi
    rm -f "$STATE_SPOOF" 2>/dev/null
    logf "INFO" "机型伪装已关闭（system.prop 已移除）"
}

# 记录真实属性值，供关闭时还原（只记录一次）
save_orig_props() {
    [ -f "$ORIG_PROPS" ] && return 0
    {
        local p v
        for p in $SPOOF_KEYS; do
            v=$(getprop "$p" 2>/dev/null)
            [ -n "$v" ] && echo "$p=$v"
        done
    } > "$ORIG_PROPS" 2>/dev/null
}

game_running() {
    pgrep -f "$PKG_MAIN" >/dev/null 2>&1 && echo 1 || echo 0
}

do_apply() {
    save_orig_props
    apply_system_refresh
    apply_game_ini >/dev/null 2>&1
    setprop debug.game.video.support true 2>/dev/null
    setprop debug.game.video.speed true 2>/dev/null
    logf "OK" "帧率解锁已应用"
    echo "OK:applied"
}

do_restore() {
    spoof_off
    settings put system min_refresh_rate 60.0 2>/dev/null
    settings put system peak_refresh_rate 120.0 2>/dev/null
    rm -f "$ORIG_PROPS" 2>/dev/null
    logf "INFO" "帧率解锁已还原"
    echo "OK:restored"
}

do_status() {
    local enabled=$(cfg fps_unlock 1)
    local spoof=$(cfg fps_spoof 0)
    local ini_n=0 f
    for f in $(find_game_ini "$PKG_MAIN"); do ini_n=$((ini_n + 1)); done
    local cur_model=$(getprop ro.product.model 2>/dev/null)
    local refresh=$(settings get system peak_refresh_rate 2>/dev/null)
    # 三个独立事实：配置是否开 / system.prop 是否就位 / 属性当前是否已是伪装值
    local prop_on=0; [ -f "$SPOOF_PROP_DST" ] && prop_on=1
    local active=0; [ "$cur_model" = "$SPOOF_MODEL" ] && active=1
    echo "ENABLED:${enabled}"
    echo "SPOOF_CFG:${spoof}"
    echo "SPOOF_PROP:${prop_on}"
    echo "SPOOF_ACTIVE:${active}"
    echo "SPOOF_ON:${prop_on}"
    echo "SPOOF_MODEL:${SPOOF_MARKET} (${SPOOF_MODEL})"
    echo "MODEL:${cur_model}"
    echo "REFRESH:${refresh}"
    echo "INI_COUNT:${ini_n}"
    echo "GAME_RUNNING:$(game_running)"
    echo "RESETPROP:$([ -n "$(find_resetprop)" ] && echo 1 || echo 0)"
}

do_watch() {
    # 常驻守护。system.prop 是持久化的，正常情况下无需干预；
    # 这里只兜「system.prop 被手工删掉」和「运行期属性被系统重置」两种情况。
    while true; do
        local spoof
        spoof=$(cfg fps_spoof 0)
        if [ "$spoof" = "1" ]; then
            [ -f "$SPOOF_PROP_DST" ] || { save_orig_props; spoof_on; }
        elif [ -f "$SPOOF_PROP_DST" ]; then
            spoof_off
        fi
        sleep 10
    done
}

case "${1:-}" in
    status)    do_status ;;
    apply)     do_apply ;;
    restore)   do_restore ;;
    watch)     do_watch ;;
    spoof-on)  save_orig_props; spoof_on ;;
    spoof-off) spoof_off ;;
    confpath)  echo "$CONF" ;;
    diag)      do_diag ;;
    set)
        # set <key> <0|1>：写配置并回读校验，成功输出 OK，失败输出 ERR
        if write_cfg "${2:-}" "${3:-}"; then
            echo "OK:set-$2"
        else
            # 失败时附带诊断，便于定位是路径不可写还是其他原因
            echo "ERR:write-failed:$2 EXT=$([ -f "$EXT_CONF" ] && echo 1 || echo 0)/$([ -w "$EXT_CONF" ] && echo 1 || echo 0) TPL=$([ -f "$TPL_CONF" ] && echo 1 || echo 0)/$([ -w "$TPL_CONF" ] && echo 1 || echo 0) DIR=$([ -w "$DATA_DIR/config" ] && echo 1 || echo 0)"
            exit 1
        fi ;;
    start-watch)
        # 立即拉起守护进程（先清掉旧的，避免多开）
        pkill -f "[f]ps_unlock.sh watch" 2>/dev/null
        nohup sh "$0" watch >/dev/null 2>&1 &
        echo "OK:watch-started" ;;
    *) echo "ERR:usage status|apply|restore|watch|set|diag|confpath|start-watch" ; exit 1 ;;
esac
