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
STATE_SPOOF="$MODDIR/.fps_spoof_on"
BACKUP_DIR="$MODDIR/scripts/game/.backup"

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

spoof_on() {
    [ -f "$STATE_SPOOF" ] && return 0
    resetprop ro.product.model "$SPOOF_MODEL" 2>/dev/null
    resetprop ro.product.marketname "$SPOOF_MARKET" 2>/dev/null
    resetprop ro.product.device "$SPOOF_DEVICE" 2>/dev/null
    resetprop ro.product.name "$SPOOF_PRODUCT" 2>/dev/null
    touch "$STATE_SPOOF" 2>/dev/null
    logf "INFO" "机型伪装已启用: $SPOOF_MARKET ($SPOOF_MODEL)"
}

spoof_off() {
    [ -f "$STATE_SPOOF" ] || return 0
    # 从 .orig_props 逐项还原真实值；缺项时跳过，绝不写空串（写空会让机型属性残缺）
    local p v
    for p in ro.product.model ro.product.marketname ro.product.device ro.product.name; do
        v=$(grep "^${p}=" "$MODDIR/.orig_props" 2>/dev/null | head -1 | cut -d'=' -f2-)
        [ -n "$v" ] && resetprop "$p" "$v" 2>/dev/null
    done
    # .orig_props 缺失时兜底：从当前值里剔除伪装值，避免留下 K90 Ultra 的残留
    if [ ! -f "$MODDIR/.orig_props" ]; then
        [ "$(getprop ro.product.model 2>/dev/null)" = "$SPOOF_MODEL" ] && resetprop ro.product.model "" 2>/dev/null
    fi
    rm -f "$STATE_SPOOF" 2>/dev/null
    logf "INFO" "机型伪装已还原"
}

# 记录真实机型，供还原使用（只记录一次）
save_orig_props() {
    [ -f "$MODDIR/.orig_props" ] && return 0
    {
        echo "ro.product.model=$(getprop ro.product.model)"
        echo "ro.product.marketname=$(getprop ro.product.marketname)"
        echo "ro.product.device=$(getprop ro.product.device)"
        echo "ro.product.name=$(getprop ro.product.name)"
    } > "$MODDIR/.orig_props" 2>/dev/null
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
    rm -f "$MODDIR/.orig_props" 2>/dev/null
    logf "INFO" "帧率解锁已还原"
    echo "OK:restored"
}

do_status() {
    local enabled=$(cfg fps_unlock 1)
    local spoof=$(cfg fps_spoof 0)
    local ini_n=0 f
    for f in $(find_game_ini "$PKG_MAIN"); do ini_n=$((ini_n + 1)); done
    local cur_model=$(getprop ro.product.model)
    local refresh=$(settings get system peak_refresh_rate 2>/dev/null)
    echo "ENABLED:${enabled}"
    echo "SPOOF_CFG:${spoof}"
    echo "SPOOF_ON:$([ -f "$STATE_SPOOF" ] && echo 1 || echo 0)"
    echo "SPOOF_MODEL:${SPOOF_MARKET} (${SPOOF_MODEL})"
    echo "MODEL:${cur_model}"
    echo "REFRESH:${refresh}"
    echo "INI_COUNT:${ini_n}"
    echo "GAME_RUNNING:$(game_running)"
}

do_watch() {
    # 常驻维持伪装。早期版本是「检测到游戏进程才伪装、退出即还原」，
    # 但游戏在启动瞬间就读取机型决定帧率档位，等进程起来已经晚了；
    # 且退出即还原会让下一次冷启动又读到真实机型。改为：配置开着就常驻，
    # 只在属性被系统重置时补写。
    while true; do
        local spoof
        spoof=$(cfg fps_spoof 0)
        if [ "$spoof" = "1" ]; then
            if [ ! -f "$STATE_SPOOF" ]; then
                save_orig_props
                spoof_on
            fi
        else
            [ -f "$STATE_SPOOF" ] && spoof_off
        fi
        sleep 5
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
