#!/bin/sh
# 验证安装期平台裁剪：只保留匹配的 conf，未收录平台删除 8E 专属目录
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
SNIP=$(mktemp)
sed -n '/^_keep="${SOC_ID:-unknown}"$/,/^log_info "平台裁剪/p' "$ROOT/customize.sh" > "$SNIP"

run_trim() {
    sid="$1"; folder="$2"; tmp="$3"
    rm -rf "$tmp"; mkdir -p "$tmp/scripts/platform"
    cp "$ROOT"/scripts/platform/*.conf "$tmp/scripts/platform/"
    mkdir -p "$tmp/scripts/config/8E" "$tmp/scripts/config/8gen3" \
             "$tmp/scripts/config/d9300" "$tmp/scripts/scene/8E"
    MODPATH="$tmp" SOC_ID="$sid" SOC_FOLDER="$folder" SOC_NAME=test SOC_CLUSTERS=2+6 \
      DEEP_SUPPORT=1 IS_XIAOMI=1 DEVICE_BRAND=Redmi DEVICE_MODEL=K90 \
      MARKET_NAME=K90 HYPEROS_VERSION=3 \
      sh -c 'log_info() { :; }; . "$1"' sh "$SNIP" >/dev/null 2>&1
}

echo "== 已知平台：只留一个 conf =="
run_trim sm8650 8gen3 /tmp/trim1
n=$(ls -1 /tmp/trim1/scripts/platform/*.conf 2>/dev/null | wc -l)
[ "$n" = "1" ] && [ -f /tmp/trim1/scripts/platform/sm8650.conf ] && { PASS=$((PASS+1)); echo "  PASS  只剩 sm8650.conf"; } || { FAIL=$((FAIL+1)); echo "  FAIL  剩余 $n 个 conf"; }

echo "== 未收录平台：删光 conf 并清 8E 目录 =="
run_trim unknown "" /tmp/trim2
n=$(ls -1 /tmp/trim2/scripts/platform/*.conf 2>/dev/null | wc -l)
cfg=$(ls -d /tmp/trim2/scripts/config/*/ 2>/dev/null | wc -l)
if [ "$n" = "0" ] && [ "$cfg" = "0" ] && [ ! -d /tmp/trim2/scripts/scene/8E ]; then
    PASS=$((PASS+1)); echo "  PASS  conf 清空、config 目录清空、scene 已删"
else
    FAIL=$((FAIL+1)); echo "  FAIL  conf=$n config目录=$cfg scene=$([ -d /tmp/trim2/scripts/scene/8E ] && echo 有 || echo 无)"
fi

echo "== 8 Elite 平台：8E 目录保留 =="
run_trim sm8750 8E /tmp/trim3
cfg=$(ls -d /tmp/trim3/scripts/config/*/ 2>/dev/null | wc -l)
if [ -f /tmp/trim3/scripts/platform/sm8750.conf ] && [ "$cfg" = "1" ] && [ -d /tmp/trim3/scripts/config/8E ]; then
    PASS=$((PASS+1)); echo "  PASS  sm8750.conf + 仅 8E 目录保留"
else
    FAIL=$((FAIL+1)); echo "  FAIL  sm8750 裁剪异常（config 目录 $cfg 个）"
fi

rm -rf /tmp/trim1 /tmp/trim2 /tmp/trim3 "$SNIP"
echo; echo "RESULT  PASS $PASS / FAIL $FAIL"
[ "$FAIL" -eq 0 ]
