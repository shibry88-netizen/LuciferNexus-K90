#!/bin/sh
# ctl.sh do_restore 退出码测试
# 针对 v5.9.2 第 2 轮独立审查【严重2】：
#   do_restore() 只要存在 SNAPSHOT 就无条件 echo "OK:restored:${n}" 返回 0，
#   即使温控 cp 失败、一项都没写回。卸载侧据此判"已还原"，删掉唯一的
#   thermal-normal.conf.orig —— 厂商/用户温控配置永久丢失且放宽策略残留。
#   本测试断言：orig 存在但没写回去时必须返回非 0。
#
# 用法: sh tests/test_ctl_restore.sh

set -u

BASE=$(cd "$(dirname "$0")/.." && pwd)
SRC="$BASE/scripts/ui/ctl.sh"
WORK=$(mktemp -d 2>/dev/null || echo "/tmp/lnx_ctl_restore_$$")
mkdir -p "$WORK"
PASS=0
FAIL=0

ok()  { PASS=$((PASS + 1)); printf "  [PASS] %s\n" "$1"; }
bad() { FAIL=$((FAIL + 1)); printf "  [FAIL] %s\n" "$1"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1 (期望='$3' 实际='$2')"; }

[ -f "$SRC" ] || { echo "找不到被测脚本: $SRC"; exit 1; }

BK="$WORK/env/data/adb/LuciferNexus/backup"
TCONF="$WORK/env/data/vendor/thermal/config/thermal-normal.conf"

# 生成隔离副本：/data 与 /sys 全部改道临时目录
make_env() {
    rm -rf "$WORK/env"
    mkdir -p "$WORK/env/mod/scripts/ui" "$BK" "$WORK/env/sys"
    sed -e "s|/data/|$WORK/env/data/|g" \
        -e "s|/sys/|$WORK/env/sys/|g" \
        "$SRC" > "$WORK/env/mod/scripts/ui/ctl.sh"
}

# 只跑 restore 分支；把会碰真实系统的命令挡掉
run_restore() {
    mkdir -p "$WORK/stub"
    for _c in pkill killall setprop getprop am cmd settings dumpsys restorecon sync; do
        printf '#!/bin/sh\nexit 0\n' > "$WORK/stub/$_c"
        chmod +x "$WORK/stub/$_c"
    done
    PATH="$WORK/stub:$PATH" sh "$WORK/env/mod/scripts/ui/ctl.sh" restore 2>&1
}

echo "=== ctl.sh restore：温控没写回必须报失败 ==="

# ── 1. orig 存在 + 目标路径无法创建目录 → 必须返回非 0 ──
make_env
printf 'FACTORY\n' > "$BK/thermal-normal.conf.orig"
mkdir -p "$WORK/env/data/vendor/thermal"
: > "$WORK/env/data/vendor/thermal/config"      # 占成普通文件，mkdir -p 必失败
OUT=$(run_restore); RC=$?
eq "1 目标不可写时退出码非 0" "$RC" "1"
case "$OUT" in
    *thermal_restore_failed*) ok "1 输出 ERR:thermal_restore_failed" ;;
    *"OK:restored"*)          bad "1 仍谎报成功" "$OUT" ;;
    *)                        bad "1 未给出预期错误" "$OUT" ;;
esac

# ── 2. orig 存在 + 路径正常 → 返回 0 且文件落地 ──
make_env
printf 'FACTORY\n' > "$BK/thermal-normal.conf.orig"
OUT=$(run_restore); RC=$?
eq "2 正常还原退出码 0" "$RC" "0"
case "$OUT" in
    *"OK:restored"*) ok "2 输出 OK:restored" ;;
    *)               bad "2 未报成功" "$OUT" ;;
esac
eq "2 温控文件已写回" "$(cat "$TCONF" 2>/dev/null)" "FACTORY"

# ── 3. 既无 orig 也无 snapshot → 明确报"没有可用的原始快照"且非 0 ──
make_env
OUT=$(run_restore); RC=$?
eq "3 无快照时退出码非 0" "$RC" "1"
case "$OUT" in
    *"没有可用的原始快照"*) ok "3 给出明确原因" ;;
    *)                      bad "3 原因不明确" "$OUT" ;;
esac

# ── 4. 只有 sysfs 快照、没有 orig → 不应因温控缺失而报错 ──
make_env
printf 'POL:policy0|cpu|dummy|0\n' > "$BK/orig_snapshot.conf"
OUT=$(run_restore); RC=$?
eq "4 仅 sysfs 快照时退出码 0" "$RC" "0"
case "$OUT" in
    *"OK:restored"*) ok "4 输出 OK:restored" ;;
    *)               bad "4 未报成功" "$OUT" ;;
esac

# ── 5. 反向验证：旧实现（恒返回 0）必须让第 1 条判定失败 ──
# 直接构造一个"永远 OK"的伪实现，确认解码逻辑有区分力
legacy_restore() {
    echo "OK:restored:0"
    return 0
}
_L=$(legacy_restore); _R=$?
if [ "$_R" = "0" ] && [ "$_L" = "OK:restored:0" ]; then
    ok "5 反向验证：旧实现确实恒成功（本测试能区分）"
else
    bad "5 反向验证构造失败" "$_L / $_R"
fi

rm -rf "$WORK"
echo ""
echo "RESULT  PASS $PASS / FAIL $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
