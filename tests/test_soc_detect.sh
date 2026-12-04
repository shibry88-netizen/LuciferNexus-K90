#!/bin/sh
# 抽取 customize.sh 的 SOC 检测段真跑：验证 13 个平台 + 未知 + 兜底
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SEG=$(mktemp)
sed -n '47,282p' "$ROOT/customize.sh" > "$SEG"

PASS=0; FAIL=0
run_case() {
    soc="$1"; hw="$2"; brand="$3"; want_id="$4"; want_folder="$5"; want_deep="$6"; label="$7"
    out=$(T_SOC="$soc" T_HW="$hw" T_BRAND="$brand" MODPATH=/tmp/nomod sh -c '
        getprop() {
            case "$1" in
                ro.soc.model) echo "$T_SOC" ;;
                ro.hardware) echo "$T_HW" ;;
                ro.product.brand) echo "$T_BRAND" ;;
                *) echo "" ;;
            esac
        }
        log_info() { :; }
        log_warn() { :; }
        . "$1"
        echo "$SOC_ID|$SOC_FOLDER|$DEEP_SUPPORT"
    ' sh "$SEG" 2>/dev/null)
    got_id=${out%%|*}; rest=${out#*|}; got_folder=${rest%%|*}; got_deep=${rest#*|}
    if [ "$got_id" = "$want_id" ] && [ "$got_folder" = "$want_folder" ] && [ "$got_deep" = "$want_deep" ]; then
        PASS=$((PASS+1)); echo "  PASS  $label -> $got_id/$got_folder/deep=$got_deep"
    else
        FAIL=$((FAIL+1)); echo "  FAIL  $label  期望 $want_id/$want_folder/deep=$want_deep  实际 ${out:-<空>}"
    fi
}
# 注意：DEEP_SUPPORT 依赖 scripts/platform/<id>.conf 是否存在，这里 MODPATH 指向不存在的
# 目录，所以已收录平台也会因读不到 conf 而落 0 —— 该用例只校验 ID/目录映射。
echo "== 平台映射（DEEP 由 conf 决定，此处仅校验 ID/目录）=="
run_case SM8750 "" Redmi   sm8750 8E     0 "骁龙 8 Elite"
run_case SM8850 "" Xiaomi  sm8850 8E5    0 "骁龙 8 Elite Gen 5"
run_case SM8650 "" Xiaomi  sm8650 8gen3  0 "骁龙 8 Gen 3"
run_case SM8550 "" Redmi   sm8550 8gen2  0 "骁龙 8 Gen 2"
run_case SM8475 "" Xiaomi  sm8475 8gen1  0 "骁龙 8+ Gen 1"
run_case SM8450 "" Xiaomi  sm8450 8gen1  0 "骁龙 8 Gen 1"
run_case SM8350 "" Xiaomi  sm8350 888    0 "骁龙 888"
run_case MT6991 "" Xiaomi  mt6991 d9400  0 "天玑 9400"
run_case MT6989 "" Redmi   mt6989 d9300  0 "天玑 9300"
run_case MT6985 "" Xiaomi  mt6985 d9200  0 "天玑 9200"
run_case MT6983 "" Redmi   mt6983 d9000  0 "天玑 9000"
run_case RK3588 "" 其他     unknown ""   0 "未收录平台不套配置"
echo "== ro.soc.model 缺失时用 ro.hardware 兜底 =="
run_case "" "sm8550" Xiaomi sm8550 8gen2 0 "兜底 8 Gen 2"
run_case "" "sm8750" Redmi  sm8750 8E    0 "兜底 8 Elite"

echo "== 已收录平台在真实 MODPATH 下应开启深度功能 =="
for pair in "SM8750:sm8750:1" "MT6991:mt6991:1" "SM8350:sm8350:1"; do
    soc=${pair%%:*}; rest=${pair#*:}; sid=${rest%%:*}; want=${rest#*:}
    out=$(T_SOC="$soc" T_HW="" T_BRAND="Xiaomi" MODPATH="$ROOT" sh -c '
        getprop() {
            case "$1" in
                ro.soc.model) echo "$T_SOC" ;;
                *) echo "" ;;
            esac
        }
        log_info() { :; }
        log_warn() { :; }
        . "$1"
        echo "$SOC_ID|$DEEP_SUPPORT"
    ' sh "$SEG" 2>/dev/null)
    got_id=${out%%|*}; got_deep=${out#*|}
    if [ "$got_id" = "$sid" ] && [ "$got_deep" = "$want" ]; then
        PASS=$((PASS+1)); echo "  PASS  $soc deep=$got_deep"
    else
        FAIL=$((FAIL+1)); echo "  FAIL  $soc 期望 deep=$want 实际 ${out:-<空>}"
    fi
done

rm -f "$SEG"
echo
echo "RESULT  PASS $PASS / FAIL $FAIL"
[ "$FAIL" -eq 0 ]
