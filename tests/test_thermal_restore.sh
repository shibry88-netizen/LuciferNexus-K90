#!/system/bin/sh
# 温控配置恢复逻辑测试
# 针对 v5.9.1 独立审查报告 P0-1 / A-1：
#   restore_default_thermal() 原本用 rm -f 冒充"恢复默认"，
#   删掉了原主（厂商/其他温控模块）放在 /data/vendor/thermal/config 的配置。
#   本测试断言：有 .orig 快照时必须"还原"，无快照时才允许删。
#
# 用法: sh tests/test_thermal_restore.sh

set -u

BASE=$(cd "$(dirname "$0")/.." && pwd)
SRC="$BASE/scripts/thermal/mvt_thermal.sh"
WORK=$(mktemp -d 2>/dev/null || echo "/tmp/mvt_thermal_test_$$")
mkdir -p "$WORK"
PASS=0
FAIL=0
SKIP=0

ok()  { PASS=$((PASS + 1)); printf "  [PASS] %s\n" "$1"; }
bad() { FAIL=$((FAIL + 1)); printf "  [FAIL] %s\n" "$1"; }
skip(){ SKIP=$((SKIP + 1)); printf "  [SKIP] %s\n" "$1"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1 (期望='$3' 实际='$2')"; }

[ -f "$SRC" ] || { echo "找不到被测脚本: $SRC"; exit 1; }

# 生成可 source 的桩：路径指向临时目录，末尾的 main 调用注释掉
make_stub() {
    _td="$1"
    _dd="$2"
    mkdir -p "$_dd"
    sed -e "s|^THERMAL_DIR=.*|THERMAL_DIR=\"$_td\"|" \
        -e "s|^DATA_DIR=.*|DATA_DIR=\"$_dd\"|" \
        -e "s|^MODDIR=.*|MODDIR=\"$_dd/mod\"|" \
        -e "s|^LOG_FILE=.*|LOG_FILE=\"$_dd/mvt.log\"|" \
        -e "s|^main$|SCRIPT_DIR=\"$BASE/scripts/thermal\"|" \
        "$SRC" > "$_dd/stub.sh"
}

# 每轮重置工作区
reset_ws() {
    rm -rf "$WORK/ws"
    mkdir -p "$WORK/ws/thermal" "$WORK/ws/data"
    make_stub "$WORK/ws/thermal" "$WORK/ws/data"
}

TD() { printf '%s' "$WORK/ws/thermal/thermal-normal.conf"; }
ORIG() { printf '%s' "$WORK/ws/data/backup/thermal-normal.conf.orig"; }

echo "=== 温控配置恢复：还原优先于删除 ==="

# ── 1. 无快照 + 无目标文件：不报错，不创建 ──
reset_ws
( . "$WORK/ws/data/stub.sh"; restore_default_thermal ) >/dev/null 2>&1
eq "1 无快照无目标：退出码 0" "$?" "0"
[ -f "$(TD)" ] && bad "1 不该创建目标文件" || ok "1 未创建目标文件"

# ── 2. 无快照 + 有目标文件：删掉模块写入的（回落到系统默认） ──
reset_ws
printf 'MODULE_WRITTEN\n' > "$(TD)"
( . "$WORK/ws/data/stub.sh"; restore_default_thermal ) >/dev/null 2>&1
[ -f "$(TD)" ] && bad "2 无快照时应删除模块写入的配置" || ok "2 无快照时已删除模块写入的配置"

# ── 3. 有快照 + 目标被改成模块内容：必须还原成快照内容 ──
reset_ws
mkdir -p "$(dirname "$(ORIG)")"
printf 'FACTORY_ORIGINAL\n' > "$(ORIG)"
printf 'MODULE_WRITTEN\n' > "$(TD)"
( . "$WORK/ws/data/stub.sh"; restore_default_thermal ) >/dev/null 2>&1
eq "3 有快照时还原内容" "$(cat "$(TD)" 2>/dev/null)" "FACTORY_ORIGINAL"

# ── 4. 有快照 + 目标被删过：应重新写回 ──
reset_ws
mkdir -p "$(dirname "$(ORIG)")"
printf 'FACTORY_ORIGINAL\n' > "$(ORIG)"
rm -f "$(TD)"
( . "$WORK/ws/data/stub.sh"; restore_default_thermal ) >/dev/null 2>&1
eq "4 目标缺失时补写" "$(cat "$(TD)" 2>/dev/null)" "FACTORY_ORIGINAL"

# ── 5. 有快照 + 目标已是原样：幂等，内容不变 ──
reset_ws
mkdir -p "$(dirname "$(ORIG)")"
printf 'FACTORY_ORIGINAL\n' > "$(ORIG)"
printf 'FACTORY_ORIGINAL\n' > "$(TD)"
( . "$WORK/ws/data/stub.sh"; restore_default_thermal ) >/dev/null 2>&1
eq "5 已是原样时内容不变" "$(cat "$(TD)" 2>/dev/null)" "FACTORY_ORIGINAL"
eq "5 快照本身不被删" "$([ -f "$(ORIG)" ] && echo yes || echo no)" "yes"

# ── 5b. cmp 判定相等时必须跳过重写（否则主循环每 3 秒白写一次盘） ──
# 用 mtime 判断：重写会刷新时间戳，跳过则保持原值
_mt_before=$(stat -c %y "$(TD)" 2>/dev/null)
[ -z "$_mt_before" ] && _mt_before=$(stat -c %Y "$(TD)" 2>/dev/null)
if [ -z "$_mt_before" ]; then
    # 拿不到时间戳就没法区分"没重写"和"重写了但精度不够"，
    # 不能拿两个空串相等冒充通过
    skip "5b 本机 stat 不支持时间戳格式，跳过重写检测"
else
    sleep 1
    ( . "$WORK/ws/data/stub.sh"; restore_default_thermal ) >/dev/null 2>&1
    _mt_after=$(stat -c %y "$(TD)" 2>/dev/null)
    [ -z "$_mt_after" ] && _mt_after=$(stat -c %Y "$(TD)" 2>/dev/null)
    eq "5b cmp 相等时不重写目标" "$_mt_after" "$_mt_before"
fi

# ── 5c. 环境里没有 cmp（返回 127）时必须安全回退到"还原"，不能误判成"已一致" ──
reset_ws
mkdir -p "$(dirname "$(ORIG)")"
printf 'FACTORY_ORIGINAL\n' > "$(ORIG)"
printf 'MODULE_WRITTEN\n' > "$(TD)"
mkdir -p "$WORK/nocmp"
printf '#!/bin/sh\nexit 127\n' > "$WORK/nocmp/cmp"
chmod +x "$WORK/nocmp/cmp"
PATH="$WORK/nocmp:$PATH" sh -c ". \"$WORK/ws/data/stub.sh\"; restore_default_thermal" >/dev/null 2>&1
eq "5c 无 cmp 时仍能还原" "$(cat "$(TD)" 2>/dev/null)" "FACTORY_ORIGINAL"

# ── 6. 主循环反复调用不产生重复写（内容稳定） ──
reset_ws
mkdir -p "$(dirname "$(ORIG)")"
printf 'FACTORY_ORIGINAL\n' > "$(ORIG)"
printf 'MODULE_WRITTEN\n' > "$(TD)"
for _i in 1 2 3; do
    ( . "$WORK/ws/data/stub.sh"; restore_default_thermal; restore_default_thermal; restore_default_thermal ) >/dev/null 2>&1
done
eq "6 反复调用后内容仍正确" "$(cat "$(TD)" 2>/dev/null)" "FACTORY_ORIGINAL"

# ── 7. thermal_snapshot：首次覆盖前生成快照 ──
reset_ws
printf 'FACTORY_ORIGINAL\n' > "$(TD)"
( . "$WORK/ws/data/stub.sh"; thermal_snapshot ) >/dev/null 2>&1
eq "7 覆盖前生成快照" "$(cat "$(ORIG)" 2>/dev/null)" "FACTORY_ORIGINAL"

# ── 8. thermal_snapshot：已有快照不被第二次覆盖 ──
reset_ws
mkdir -p "$(dirname "$(ORIG)")"
printf 'FACTORY_ORIGINAL\n' > "$(ORIG)"
printf 'SOMETHING_ELSE\n' > "$(TD)"
( . "$WORK/ws/data/stub.sh"; thermal_snapshot ) >/dev/null 2>&1
eq "8 已有快照不被覆盖" "$(cat "$(ORIG)" 2>/dev/null)" "FACTORY_ORIGINAL"

# ── 9. thermal_snapshot：目标不存在时不造空快照 ──
reset_ws
( . "$WORK/ws/data/stub.sh"; thermal_snapshot ) >/dev/null 2>&1
[ -f "$(ORIG)" ] && bad "9 不该凭空生成快照" || ok "9 无目标时未生成快照"

# ── 10. 反向验证：旧实现（无脑 rm -f）必须让第 3 条判定失败 ──
# 若本测试连旧逻辑都放行，说明断言没有区分力。
reset_ws
mkdir -p "$(dirname "$(ORIG)")"
printf 'FACTORY_ORIGINAL\n' > "$(ORIG)"
printf 'MODULE_WRITTEN\n' > "$(TD)"
legacy_restore() {
    [ -d "$WORK/ws/thermal" ] && [ -f "$(TD)" ] && rm -f "$(TD)"
}
( legacy_restore ) >/dev/null 2>&1
_got=$(cat "$(TD)" 2>/dev/null)
if [ "$_got" = "FACTORY_ORIGINAL" ]; then
    bad "10 反向验证失效：旧 rm -f 实现竟被判为通过"
else
    ok "10 反向验证：旧 rm -f 实现确实丢文件（测试有区分力）"
fi

# ── 11. 快照来源判定：模块自己写进去的配置不能被当成原厂 ──
# 某些 ROM 出厂没有 thermal-normal.conf：模块写入后，快照函数若不做来源判定，
# 会把模块配置存成 orig，之后 restore/卸载再把它当"原厂"写回去（反向污染）。
echo ""
echo "=== 快照来源判定 ==="
_MODFILE=$(ls "$BASE"/scripts/thermal/*/thermal-scene.conf 2>/dev/null | head -1)
if [ -n "$_MODFILE" ]; then
    reset_ws
    cp -f "$_MODFILE" "$(TD)"
    ( . "$WORK/ws/data/stub.sh"; thermal_snapshot ) >/dev/null 2>&1
    [ -f "$(ORIG)" ] && bad "11 把模块配置当成原厂存了" || ok "11 模块自己的配置未被当原厂快照"

    reset_ws
    printf 'FACTORY_FROM_ROM\n' > "$(TD)"
    ( . "$WORK/ws/data/stub.sh"; thermal_snapshot ) >/dev/null 2>&1
    eq "11 非模块内容照常快照" "$(cat "$(ORIG)" 2>/dev/null)" "FACTORY_FROM_ROM"
else
    skip "11 找不到模块自带的 thermal-scene.conf"
fi

echo ""
echo "RESULT  PASS $PASS / FAIL $FAIL / SKIP $SKIP"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
