#!/system/bin/sh
# 卸载脚本「还原成功才删备份」逻辑测试
# 针对 v5.9.1 独立审查报告 P1-1：
#   uninstall.sh 用 run_to（吞掉退出码）执行 ctl.sh restore，之后无条件
#   rm -rf $DATA_DIR/backup。还原超时/失败时，备份被删 → 厂商温控配置
#   与 BAA 学习数据永久丢失。
#   本测试断言：任一还原失败，备份必须保留。
#
# 做法：把 uninstall.sh 复制一份，把 /data/ 前缀整体重定向到临时目录，
#       用可控返回码的假 ctl.sh / baa_disable.sh 驱动，真实执行整份脚本。
#
# 用法: sh tests/test_uninstall_backup.sh

set -u

BASE=$(cd "$(dirname "$0")/.." && pwd)
SRC="$BASE/uninstall.sh"
WORK=$(mktemp -d 2>/dev/null || echo "/tmp/lnx_uninstall_test_$$")
mkdir -p "$WORK"
PASS=0
FAIL=0

ok()  { PASS=$((PASS + 1)); printf "  [PASS] %s\n" "$1"; }
bad() { FAIL=$((FAIL + 1)); printf "  [FAIL] %s\n" "$1"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1 (期望='$3' 实际='$2')"; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1 (输出中未找到「$3」)" ;; esac; }
hasnt() { case "$2" in *"$3"*) bad "$1 (输出中出现了「$3」)" ;; *) ok "$1" ;; esac; }

[ -f "$SRC" ] || { echo "找不到被测脚本: $SRC"; exit 1; }

# 造一个隔离环境：$1 = baa 返回码, $2 = ctl 返回码, $3 = 1 表示不装 baa 脚本
build_env() {
    _baa="$1"
    _ctl="$2"
    _skip_baa="${3:-0}"
    _no_baa_tar="${4:-0}"
    rm -rf "$WORK/env"
    mkdir -p "$WORK/env/mod/scripts/battery" "$WORK/env/mod/scripts/ui" \
             "$WORK/env/mod/scripts/qingshan" "$WORK/env/mod/scripts/game" \
             "$WORK/env/mod/scripts/freq" "$WORK/env/mod/log"
    # 把 /data/ 全部重定向进 $WORK/env，避免碰到沙箱真实路径
    sed "s|/data/|$WORK/env/data/|g" "$SRC" > "$WORK/env/mod/uninstall.sh"

    if [ "$_skip_baa" = "1" ]; then
        rm -f "$WORK/env/mod/scripts/battery/baa_disable.sh"
    else
        printf '#!/system/bin/sh\nexit %s\n' "$_baa" > "$WORK/env/mod/scripts/battery/baa_disable.sh"
        chmod +x "$WORK/env/mod/scripts/battery/baa_disable.sh"
    fi

    printf '#!/system/bin/sh\nexit %s\n' "$_ctl" > "$WORK/env/mod/scripts/ui/ctl.sh"
    chmod +x "$WORK/env/mod/scripts/ui/ctl.sh"

    # 备份目录里放"原始快照"与 BAA 学习数据包，用来判断是否被误删。
    # 注意文件名必须与真实实现一致：baa_disable.sh 备份的是 backup/baa/baa.tar
    mkdir -p "$WORK/env/data/adb/LuciferNexus/backup"
    printf 'FACTORY\n' > "$WORK/env/data/adb/LuciferNexus/backup/thermal-normal.conf.orig"
    if [ "$_no_baa_tar" = "1" ]; then
        :
    else
        mkdir -p "$WORK/env/data/adb/LuciferNexus/backup/baa"
        printf 'LEARNED\n' > "$WORK/env/data/adb/LuciferNexus/backup/baa/baa.tar"
    fi
}

run_uninstall() {
    # 用 PATH 桩掉会碰到真实系统的命令（本测试可能被人在真机上跑，
    # 直接执行 pkill -f nexus-core / setprop persist.* 会杀掉模块守护进程、改真实属性）
    PATH="$WORK/stub:$PATH" sh "$WORK/env/mod/uninstall.sh" >"$WORK/out.txt" 2>&1
    OUT=$(cat "$WORK/out.txt" 2>/dev/null)
}

# 造命令桩
mkdir -p "$WORK/stub"
for _c in pkill killall setprop getprop am cmd settings restorecon chattr sync; do
    printf '#!/bin/sh\nexit 0\n' > "$WORK/stub/$_c"
    chmod +x "$WORK/stub/$_c"
done

BACKUP_DIR="$WORK/env/data/adb/LuciferNexus/backup"

echo "=== 卸载：还原失败必须保留备份 ==="

# ── 1. 两个还原都成功 → 备份按设计清掉 ──
build_env 0 0
run_uninstall
[ -d "$BACKUP_DIR" ] && bad "1 全部成功时备份应被清理" || ok "1 全部成功时备份已清理"

# ── 2. BAA 还原失败 → 备份保留，且不许报"已还原" ──
build_env 1 0
run_uninstall
[ -f "$BACKUP_DIR/thermal-normal.conf.orig" ] && ok "2 BAA 失败：温控快照保留" || bad "2 BAA 失败：温控快照被删"
[ -f "$BACKUP_DIR/baa/baa.tar" ] && ok "2 BAA 失败：学习数据保留" || bad "2 BAA 失败：学习数据被删"
hasnt "2 BAA 失败：不谎报已还原" "$OUT" "已移除 BAA 覆盖文件"
has "2 BAA 失败：提示备份已保留" "$OUT" "备份已保留"

# ── 3. ctl.sh 还原失败 → 备份保留 ──
build_env 0 1
run_uninstall
[ -f "$BACKUP_DIR/thermal-normal.conf.orig" ] && ok "3 温控还原失败：快照保留" || bad "3 温控还原失败：快照被删"
hasnt "3 温控还原失败：不谎报已还原" "$OUT" "已还原 CPU/GPU 调度参数与温控配置"
has "3 温控还原失败：提示备份已保留" "$OUT" "备份已保留"

# ── 4. 两个都失败 → 备份完整保留 ──
build_env 1 1
run_uninstall
[ -f "$BACKUP_DIR/thermal-normal.conf.orig" ] && [ -f "$BACKUP_DIR/baa/baa.tar" ] \
    && ok "4 双失败：备份完整保留" || bad "4 双失败：备份被删"

# ── 5. baa 脚本缺失但 baa.tar 还在 → 必须保留（v5.9.2 审查抓到的默认值陷阱） ──
build_env 0 0 1
run_uninstall
[ -f "$BACKUP_DIR/baa/baa.tar" ] && ok "5 脚本缺失：学习数据未被白删" || bad "5 脚本缺失：学习数据被删"
has "5 脚本缺失：提示备份已保留" "$OUT" "备份已保留"

# ── 5b. baa 脚本缺失且没有 baa.tar（功能从没用过）→ 备份可清 ──
build_env 0 0 1 1
run_uninstall
[ -d "$BACKUP_DIR" ] && bad "5b 无工件时备份应可清理" || ok "5b 无工件时备份已清理"

# ── 6. 结构断言：备份删除必须在 RESTORE_OK/BAA_OK 判断之内 ──
if grep -q 'if \[ "$RESTORE_OK" = "1" \] && \[ "$BAA_OK" = "1" \]' "$SRC"; then
    ok "6 源文件：备份删除受双开关保护"
else
    bad "6 源文件：未找到双开关保护"
fi
if grep -q 'run_to_rc 12 sh "$MODDIR/scripts/ui/ctl.sh" restore' "$SRC"; then
    ok "6 源文件：ctl.sh restore 走 run_to_rc 且超时 12s"
else
    bad "6 源文件：ctl.sh restore 未用 run_to_rc 12"
fi
if grep -q 'run_to_rc 12 sh "$MODDIR/scripts/battery/baa_disable.sh" off' "$SRC"; then
    ok "6 源文件：baa off 走 run_to_rc 且超时 12s"
else
    bad "6 源文件：baa off 未用 run_to_rc 12"
fi

echo ""
echo "RESULT  PASS $PASS / FAIL $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
