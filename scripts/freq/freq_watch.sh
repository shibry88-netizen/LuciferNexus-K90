#!/system/bin/sh
# ══════════════════════════════════════════════════════════════
#  LuciferNexus — 游戏自动定频守护（freq_watch）
#
#  触发链路：白名单进程存活 → 应用用户档位 → 常驻守护；进程退出 → 8s 迟滞恢复。
#  为什么用 pidof 而不是 logcat 事件流：
#   · logcat 管道会随轮转/截断产生空洞，需要额外解析；pidof 每次 1 次 fork，
#     对 1~3 个白名单包 × 0.5Hz 的开销低于一次 dumpsys。
#  为什么必须迟滞：游戏切场景会短暂重启子进程，立即恢复会造成频率抖动。
#  为什么必须温度兜底：锁死高频时厂商温控拿不到调度权，软件侧要自己让路。
#
#  子命令：start | stop | once
# ══════════════════════════════════════════════════════════════

SELF="$0"
case "$SELF" in
    /*) ;;
    *) SELF="${PWD:-.}/$SELF" ;;
esac
_HERE="${SELF%/*}"
MODDIR="${_HERE%/scripts/freq}"
_mod_ok() { [ -n "$1" ] && [ -f "$1/module.prop" ]; }
if ! _mod_ok "$MODDIR"; then
    for _c in /data/adb/modules/LuciferNexus /data/adb/modules_update/LuciferNexus "$_HERE/.." "$_HERE/../.."; do
        _mod_ok "$_c" && { MODDIR="$_c"; break; }
    done
fi
_mod_ok "$MODDIR" || MODDIR="/data/adb/modules/LuciferNexus"

CTL="$MODDIR/scripts/freq/freq_ctl.sh"
DATA_DIR=/data/adb/LuciferNexus
STATE_DIR="$DATA_DIR/state"
CONF="$DATA_DIR/config/game_freq.conf"
SYSFS="${SYSFS:-/sys}"
MODE_F="$STATE_DIR/freq_mode"
# 控制权声明：本文件存在且 PID 存活时，温控引擎不再直接写频率节点，
# 改为投递 freq_cap.conf 由定频引擎取 min 后生效。
OWNER_F="$STATE_DIR/freq_owner"
PIDF="$STATE_DIR/freq_watch.pid"
LOG_FILE="$MODDIR/log/freq.log"

mkdir -p "$STATE_DIR" "${LOG_FILE%/*}" 2>/dev/null

log() { printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S' 2>/dev/null)" "$1" >> "$LOG_FILE" 2>/dev/null; }

cfg_get() {
    local k="$1" d="$2" ln v=""
    [ -f "$CONF" ] || { printf '%s' "$d"; return 0; }
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in "$k="*) v="${ln#*=}" ;; esac
    done < "$CONF"
    printf '%s' "${v:-$d}"
}

# 单实例：mkdir 是原子操作，比「读 pid → 判断 → 写 pid」可靠。
# WebUI 里连续点两次开关会并发拉起两个实例，用 pid 文件判断存在竞态。
LOCKDIR="$STATE_DIR/freq_watch.lock"
if [ "$1" = "start" ]; then
    if ! mkdir "$LOCKDIR" 2>/dev/null; then
        _old=$(cat "$PIDF" 2>/dev/null)
        case "$_old" in
            ''|*[!0-9]*) _old="" ;;
        esac
        if [ -n "$_old" ] && [ -d "/proc/$_old" ]; then
            exit 0
        fi
        # 持有者已死，回收陈旧锁
        rm -rf "$LOCKDIR" 2>/dev/null
        mkdir "$LOCKDIR" 2>/dev/null || exit 0
    fi
    echo $$ > "$PIDF" 2>/dev/null
fi

# 退出必须还原，否则卸载/停用后一直锁在最高频
cleanup() {
    rm -f "$OWNER_F" 2>/dev/null
    sh "$CTL" restore >/dev/null 2>&1
    echo idle > "$MODE_F" 2>/dev/null
    rm -rf "$LOCKDIR" 2>/dev/null
    rm -f "$PIDF" 2>/dev/null
    log "守护退出，已恢复默认频率"
}
trap 'cleanup; exit 0' TERM INT

# 白名单转空格分隔
apps_list() {
    local a
    a=$(cfg_get apps "")
    printf '%s' "$a" | tr ',' ' '
}

game_alive() {
    local p pid
    for p in $(apps_list); do
        [ -n "$p" ] || continue
        pid=$(pidof "$p" 2>/dev/null)
        [ -n "$pid" ] && return 0
    done
    return 1
}

# 温度（0.1℃ → ℃ 整数）
cur_temp() {
    local t
    t=$(cat "$SYSFS/class/power_supply/battery/temp" 2>/dev/null)
    case "$t" in ''|*[!0-9]*) printf 0; return 0 ;; esac
    [ "$t" -gt 200 ] 2>/dev/null && t=$((t / 10))
    printf '%s' "$t"
}

apply_now() {  # $1=profile $2=lock
    sh "$CTL" apply "$1" "$2" >/dev/null 2>&1
}

restore_now() { sh "$CTL" restore >/dev/null 2>&1; }

run_loop() {
    local mode=idle want src prof lock auto manual enabled
    local temp limit off_ticks=0 hot=0 base_prof base_lock eff_prof eff_lock
    local tick=0 last_sig="" settle=0

    # 上次异常残留：先还原一次，避免带着旧锁跑
    restore_now
    echo idle > "$MODE_F" 2>/dev/null

    while :; do
        [ -f "$MODDIR/disable" ] && { log "检测到 disable，退出"; break; }
        [ -f "$MODDIR/remove" ] && { log "检测到 remove，退出"; break; }

        enabled=$(cfg_get enabled 0)
        prof=$(cfg_get profile perf)
        lock=$(cfg_get lock 0)
        auto=$(cfg_get auto_game 1)
        manual=$(cfg_get manual 0)
        limit=$(cfg_get temp_limit 46)
        case "$limit" in ''|*[!0-9]*) limit=46 ;; esac

        if [ "$enabled" != "1" ]; then
            if [ "$mode" = "locked" ]; then
                rm -f "$OWNER_F" 2>/dev/null
                restore_now
                mode=idle
                echo idle > "$MODE_F"
            fi
            sleep 4
            continue
        fi

        base_prof="$prof"; base_lock="$lock"

        # 触发判定
        if [ "$manual" = "1" ]; then
            want=1; src=manual
        elif [ "$auto" = "1" ] && game_alive; then
            want=1; src=game
        else
            want=0; src=none
        fi

        # 温度兜底：超限直接降到省电并解除锁死，回落后再恢复
        temp=$(cur_temp)
        if [ "$want" = "1" ] && [ "$limit" -gt 0 ] 2>/dev/null && [ "$temp" -ge "$limit" ] 2>/dev/null; then
            if [ "$hot" != "1" ]; then
                log "温度 ${temp}℃ 触及 ${limit}℃，自动降至省电档"
                hot=1
            fi
            eff_prof=eco; eff_lock=0
        elif [ "$hot" = "1" ] && [ "$temp" -le $((limit - 4)) ] 2>/dev/null; then
            hot=0; eff_prof="$base_prof"; eff_lock="$base_lock"
            log "温度回落至 ${temp}℃，恢复 $(cfg_get profile perf) 档"
        else
            eff_prof="$base_prof"; eff_lock="$base_lock"
        fi

        if [ "$want" = "1" ]; then
            off_ticks=0
            if [ "$mode" != "locked" ] || [ "$last_sig" != "${eff_prof}:${eff_lock}" ]; then
                # 先声明控制权，再写节点：温控看到 owner 就会改用 cap 投递
                echo $$ > "$OWNER_F" 2>/dev/null
                apply_now "$eff_prof" "$eff_lock"
                mode=locked
                settle=0
                last_sig="${eff_prof}:${eff_lock}"
                echo "${src}" > "$MODE_F" 2>/dev/null
                log "进入${src}态，档位 ${eff_prof}，锁死=${eff_lock}"
            elif [ "$hot" != "1" ]; then
                # 前 6 轮（约 12s）每轮收敛，让温控刚投递的 cap 立刻生效；
                # 之后每 3 轮（约 6s）守护一次，偏离才重写。过热降档期间不抢回高频。
                if [ "$settle" -lt 6 ] || [ $((tick % 3)) -eq 0 ]; then
                    sh "$CTL" guard >/dev/null 2>&1
                fi
                settle=$((settle + 1))
            fi
        else
            if [ "$mode" = "locked" ]; then
                off_ticks=$((off_ticks + 1))
                # 2s × 4 = 8s 迟滞
                if [ "$off_ticks" -ge 4 ]; then
                    rm -f "$OWNER_F" 2>/dev/null
                    restore_now
                    mode=idle
                    last_sig=""
                    settle=0
                    echo idle > "$MODE_F" 2>/dev/null
                    log "目标进程已退出，恢复默认频率，控制权交还温控"
                    off_ticks=0
                fi
            fi
        fi

        tick=$((tick + 1))
        sleep 2
    done
    cleanup
}

case "$1" in
    start) run_loop ;;
    stop)
        if [ -f "$PIDF" ]; then
            _p=$(cat "$PIDF" 2>/dev/null)
            case "$_p" in ''|*[!0-9]*) ;; *) kill "$_p" 2>/dev/null ;; esac
        fi
        restore_now
        echo "OK:stopped"
        ;;
    once)
        if game_alive; then echo "GAME:1"; else echo "GAME:0"; fi
        echo "TEMP:$(cur_temp)"
        echo "MODE:$(cat "$MODE_F" 2>/dev/null)"
        ;;
    *) echo "ERR:usage start|stop|once" ;;
esac
