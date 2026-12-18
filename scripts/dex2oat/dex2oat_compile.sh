#!/system/bin/sh
# dex2oat 已安装应用批量重编译（后台任务）
# 用法: dex2oat_compile.sh run <third|all>
# 状态文件: $DATA_DIR/dex2oat/compile.state（ctl.sh dex compile status 读取）
# 参考项目: zerxfox/DexOptimizer（防重入锁/进度日志）、iamlooper/dex2oat-optimizer（--full）、
#           anorin527/Dex2oatRUN（系统/三方分类）、DeveshTone/Dexor（cmd package compile）

MODDIR="${MODDIR:-${0%/*}/../..}"
DATA_DIR="${LN_DATA:-/data/adb/LuciferNexus}"
WORK_DIR="$DATA_DIR/dex2oat"
STATE_FILE="$WORK_DIR/compile.state"
LOCK_DIR="$WORK_DIR/compile.lock"
STOP_FILE="$WORK_DIR/compile.stop"
LOG_FILE="$WORK_DIR/compile.log"
CONF="$MODDIR/scripts/dex2oat/dex2oat_config.conf"

mkdir -p "$WORK_DIR" 2>/dev/null

# $1 running $2 total $3 done $4 ok $5 fail $6 current $7 scope $8 mode $9 start ${10} finish ${11} stopped
write_state() {
    {
        echo "RUNNING:$1"
        echo "TOTAL:$2"
        echo "DONE:$3"
        echo "OK:$4"
        echo "FAIL:$5"
        echo "CURRENT:$6"
        echo "SCOPE:$7"
        echo "MODE:$8"
        echo "START:$9"
        echo "FINISH:${10}"
        echo "STOPPED:${11}"
        echo "PID:$$"
    } > "$STATE_FILE.tmp" 2>/dev/null && mv "$STATE_FILE.tmp" "$STATE_FILE" 2>/dev/null
}

log_line() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE" 2>/dev/null
    local n
    n=$(wc -l < "$LOG_FILE" 2>/dev/null | tr -d ' ')
    if [ -n "$n" ] && [ "$n" -gt 1000 ]; then
        tail -500 "$LOG_FILE" > "$LOG_FILE.tmp" 2>/dev/null && mv "$LOG_FILE.tmp" "$LOG_FILE" 2>/dev/null
    fi
}

lock_alive() {
    local p
    p=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    [ -n "$p" ] && kill -0 "$p" 2>/dev/null
}

do_run() {
    local scope="${1:-third}"
    case "$scope" in third|all) ;; *) scope=third ;; esac

    # 原子锁：防止重复点击 / 多次触发并行编译
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        if lock_alive; then exit 3; fi
        rm -rf "$LOCK_DIR" 2>/dev/null
        mkdir "$LOCK_DIR" 2>/dev/null || exit 3
    fi
    echo $$ > "$LOCK_DIR/pid" 2>/dev/null
    rm -f "$STOP_FILE" 2>/dev/null

    local mode sdk total=0 done=0 ok=0 fail=0 stopped=0 start pkg out rc res pkgs fin
    mode=$(grep '^compile_mode=' "$CONF" 2>/dev/null | head -1 | cut -d= -f2 | tr -d ' \r')
    [ -n "$mode" ] || mode=speed-profile
    case "$mode" in speed|speed-profile|everything) ;; *) mode=speed-profile ;; esac
    sdk=$(getprop ro.build.version.sdk 2>/dev/null)
    case "$sdk" in ''|*[!0-9]*) sdk=34 ;; esac
    start=$(date +%s)

    if [ "$scope" = "all" ]; then
        pkgs=$(pm list packages 2>/dev/null | sed 's/^package://')
    else
        pkgs=$(pm list packages -3 2>/dev/null | sed 's/^package://')
    fi
    for pkg in $pkgs; do
        [ -n "$pkg" ] && total=$((total + 1))
    done

    log_line "开始编译 scope=$scope mode=$mode sdk=$sdk total=$total"
    write_state 1 "$total" 0 0 0 "" "$scope" "$mode" "$start" "" 0

    for pkg in $pkgs; do
        [ -n "$pkg" ] || continue
        if [ -f "$STOP_FILE" ]; then stopped=1; break; fi
        write_state 1 "$total" "$done" "$ok" "$fail" "$pkg" "$scope" "$mode" "$start" "" 0
        if [ "$sdk" -ge 34 ] 2>/dev/null; then
            out=$(cmd package compile -m "$mode" -f --full "$pkg" 2>&1)
            rc=$?
            case "$out" in
                *"Unknown option"*|*"unknown option"*|*"Usage:"*)
                    out=$(cmd package compile -m "$mode" -f "$pkg" 2>&1)
                    rc=$?
                    ;;
            esac
        else
            out=$(cmd package compile -m "$mode" -f "$pkg" 2>&1)
            rc=$?
        fi
        res=FAIL
        case "$out" in
            *Success*|*success*) res=OK ;;
            *)
                if [ "$rc" -eq 0 ] && ! printf '%s' "$out" | grep -qiE 'error|fail|exception|unknown'; then
                    res=OK
                fi
                ;;
        esac
        if [ "$res" = "OK" ]; then ok=$((ok + 1)); else fail=$((fail + 1)); fi
        done=$((done + 1))
        log_line "$res $pkg"
        write_state 1 "$total" "$done" "$ok" "$fail" "" "$scope" "$mode" "$start" "" 0
    done

    fin=$(date +%s)
    [ "$stopped" = "1" ] && log_line "已手动停止 done=$done ok=$ok fail=$fail"
    log_line "结束 scope=$scope mode=$mode total=$total ok=$ok fail=$fail stopped=$stopped"
    write_state 0 "$total" "$done" "$ok" "$fail" "" "$scope" "$mode" "$start" "$fin" "$stopped"
    rm -rf "$LOCK_DIR" 2>/dev/null
    rm -f "$STOP_FILE" 2>/dev/null
}

case "${1:-run}" in
    run) do_run "$2" ;;
    *) echo "usage: $0 run <third|all>"; exit 2 ;;
esac
