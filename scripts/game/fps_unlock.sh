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
LOG_FILE="$MODDIR/log/gamefps.log"
CONF="$MODDIR/scripts/game/fps_config.conf"
PKG_MAIN="com.tencent.tmgp.pubgmhd"
PKG_QQ="com.tencent.tmgp.sgame"
STATE_SPOOF="$MODDIR/.fps_spoof_on"
BACKUP_DIR="$MODDIR/scripts/game/.backup"

# 目标伪装机型（已确认在和平精英高帧白名单内的小米旗舰）
SPOOF_MODEL="23127PN0CC"
SPOOF_MARKET="Xiaomi 14"
SPOOF_DEVICE="houji"
SPOOF_PRODUCT="houji"

logf() {
    mkdir -p "$MODDIR/log" 2>/dev/null
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$1] $2" >> "$LOG_FILE" 2>/dev/null
}

cfg() {
    local k="$1" d="$2" v
    v=$(grep "^${k}=" "$CONF" 2>/dev/null | head -1 | cut -d'=' -f2-)
    [ -n "$v" ] && echo "$v" || echo "$d"
}

set_cfg() {
    local k="$1" v="$2"
    if grep -q "^${k}=" "$CONF" 2>/dev/null; then
        sed -i "s|^${k}=.*|${k}=${v}|" "$CONF" 2>/dev/null
    else
        echo "${k}=${v}" >> "$CONF" 2>/dev/null
    fi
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
    local real_model real_market
    real_model=$(grep "^ro.product.model=" "$MODDIR/.orig_props" 2>/dev/null | cut -d'=' -f2-)
    real_market=$(grep "^ro.product.marketname=" "$MODDIR/.orig_props" 2>/dev/null | cut -d'=' -f2-)
    [ -n "$real_model" ] && resetprop ro.product.model "$real_model" 2>/dev/null
    [ -n "$real_market" ] && resetprop ro.product.marketname "$real_market" 2>/dev/null
    resetprop ro.product.device "" 2>/dev/null
    resetprop ro.product.name "" 2>/dev/null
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
    echo "MODEL:${cur_model}"
    echo "REFRESH:${refresh}"
    echo "INI_COUNT:${ini_n}"
    echo "GAME_RUNNING:$(game_running)"
}

do_watch() {
    # 常驻守护：仅在开启伪装时，游戏运行期间维持伪装、退出后还原
    local last="0"
    while true; do
        local spoof=$(cfg fps_spoof 0)
        local running=$(game_running)
        if [ "$spoof" = "1" ] && [ "$running" = "1" ]; then
            spoof_on
            last="1"
        elif [ "$last" = "1" ]; then
            spoof_off
            last="0"
        fi
        sleep 2
    done
}

case "${1:-}" in
    status)    do_status ;;
    apply)     do_apply ;;
    restore)   do_restore ;;
    watch)     do_watch ;;
    spoof-on)  save_orig_props; spoof_on ;;
    spoof-off) spoof_off ;;
    *) echo "ERR:usage status|apply|restore|watch" ; exit 1 ;;
esac
