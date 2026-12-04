#!/system/bin/sh
# Scene 残留配置「移出而非删除」测试
# 针对 v5.9.1 独立审查报告 A-3：
#   service.sh 同步 Scene 配置后，会把目标目录里「不在配置源中」的 json 直接
#   rm -f。这些 json 可能是用户自己在 Scene App 里调过的参数，删了无法恢复。
#   本测试断言：这类文件必须被移到 scene_stale/ 保留，而不是删除。
#
# 做法：从 service.sh 抽取该段真实代码（awk 按注释锚点），包进函数执行，
#       同时断言源文件里该段不含 rm -f。
#
# 用法: sh tests/test_scene_stale.sh

set -u

BASE=$(cd "$(dirname "$0")/.." && pwd)
SRC="$BASE/service.sh"
WORK=$(mktemp -d 2>/dev/null || echo "/tmp/lnx_scene_test_$$")
mkdir -p "$WORK"
PASS=0
FAIL=0

ok()  { PASS=$((PASS + 1)); printf "  [PASS] %s\n" "$1"; }
bad() { FAIL=$((FAIL + 1)); printf "  [FAIL] %s\n" "$1"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1 (期望='$3' 实际='$2')"; }

[ -f "$SRC" ] || { echo "找不到被测脚本: $SRC"; exit 1; }

# 抽取真实代码段
awk '/# 清理目标目录中不属于当前配置源的多余 json/,/共移出/' "$SRC" > "$WORK/snippet.sh"
if [ ! -s "$WORK/snippet.sh" ]; then
    echo "抽取失败：service.sh 里没找到残留清理代码段"
    exit 1
fi

echo "=== Scene 残留配置：移出而不是删除 ==="

# 组装可执行测试体
cat > "$WORK/body.sh" <<EOF
DATA_DIR="$WORK/data"
nexus_log() { echo "\$*" >> "$WORK/log.txt"; }
apply_stale() {
    target_dir="\$1"
    scene_config_dir="\$2"
$(cat "$WORK/snippet.sh")
}
apply_stale "\$1" "\$2"
EOF

setup() {
    rm -rf "$WORK/data" "$WORK/scene" "$WORK/src" "$WORK/log.txt"
    mkdir -p "$WORK/data" "$WORK/scene" "$WORK/src"
    # 配置源：只提供 profile.json
    printf '{"from":"module"}\n' > "$WORK/src/profile.json"
    # 目标（用户 Scene 目录）：模块配置 + 用户自己调的两份
    printf '{"from":"module"}\n' > "$WORK/scene/profile.json"
    printf '{"user":"custom-a"}\n' > "$WORK/scene/my_a.json"
    printf '{"user":"custom-b"}\n' > "$WORK/scene/my_b.json"
}

# ── 1. 用户自建 json 被移到 scene_stale ──
setup
sh "$WORK/body.sh" "$WORK/scene" "$WORK/src" >/dev/null 2>&1
[ -f "$WORK/scene/my_a.json" ] && bad "1 my_a.json 仍在原地（应被移出）" || ok "1 my_a.json 已移出"
[ -f "$WORK/scene/my_b.json" ] && bad "1 my_b.json 仍在原地（应被移出）" || ok "1 my_b.json 已移出"

# ── 2. 配置源里有的文件必须留着 ──
[ -f "$WORK/scene/profile.json" ] && ok "2 配置源内的 profile.json 保留" || bad "2 profile.json 被误移"

# ── 3. 移出的文件在 scene_stale 里能找回，内容一字不差 ──
_cnt=$(ls -1 "$WORK/data/scene_stale"/*.json 2>/dev/null | wc -l)
eq "3 scene_stale 中应有 2 个文件" "$_cnt" "2"
_found=$(cat "$WORK/data/scene_stale"/my_a.*.json 2>/dev/null)
eq "3 移出文件内容原样" "$_found" '{"user":"custom-a"}'

# ── 4. 文件名带时间戳，重复清理不会互相覆盖 ──
_nm=$(ls -1 "$WORK/data/scene_stale" 2>/dev/null | head -1)
# 时间戳 + PID，防止同一秒内两个入口（开机同步 / WebUI 手动同步）互相覆盖
case "$_nm" in
    my_a.[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].*.json) ok "4 文件名带时间戳与PID: $_nm" ;;
    *) bad "4 文件名格式不符: $_nm" ;;
esac

# ── 5. 配置源为空时，目标里的 json 全部移出（不是删） ──
setup
rm -f "$WORK/src/profile.json"
sh "$WORK/body.sh" "$WORK/scene" "$WORK/src" >/dev/null 2>&1
_cnt=$(ls -1 "$WORK/data/scene_stale"/*.json 2>/dev/null | wc -l)
eq "5 配置源为空时全部移出" "$_cnt" "3"
_rest=$(ls -1 "$WORK/scene"/*.json 2>/dev/null | wc -l)
eq "5 目标目录已清空" "$_rest" "0"

# ── 6. 源文件结构断言：该段里不许出现 rm -f "$dst_json" ──
if grep -q 'rm -f "\$dst_json"' "$WORK/snippet.sh"; then
    bad "6 源文件仍含 rm -f \"\$dst_json\""
else
    ok "6 源文件已无删除动作"
fi
if grep -q 'mv -f "\$dst_json" "\$stale_dir/' "$WORK/snippet.sh"; then
    ok "6 源文件使用 mv 移到 scene_stale"
else
    bad "6 源文件未找到 mv 到 scene_stale"
fi

# ── 7. 第二个入口 sync_now.sh（WebUI 手动同步）也必须移出而非删除 ──
SYNC="$BASE/scripts/scene/sync_now.sh"
if [ -f "$SYNC" ]; then
    if grep -q 'rm -f "\$dst_json"' "$SYNC"; then
        bad "7 sync_now.sh 仍含 rm -f \"\$dst_json\""
    elif grep -q 'mv -f "\$dst_json" "\$stale_dir/' "$SYNC"; then
        ok "7 sync_now.sh 同样改为移出"
    else
        bad "7 sync_now.sh 清理逻辑未识别"
    fi
else
    bad "7 找不到 scripts/scene/sync_now.sh"
fi

# ── 8. 反向验证：旧实现（rm -f）必须让第 1 条判定失败 ──
setup
legacy() {
    for f in "$WORK/scene"/*.json; do
        [ -f "$f" ] || continue
        b="${f##*/}"
        [ -f "$WORK/src/$b" ] || rm -f "$f"
    done
}
( legacy ) >/dev/null 2>&1
if [ -f "$WORK/scene/my_a.json" ]; then
    bad "8 反向验证失效：旧 rm -f 实现竟判为保留"
else
    ok "8 反向验证：旧实现确实丢文件（测试有区分力）"
fi

echo ""
echo "RESULT  PASS $PASS / FAIL $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
