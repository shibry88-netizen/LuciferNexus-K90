#!/bin/sh
# 验证平台线程配置的选择优先级：
#   1) 完整 applist 必须优先于 *_new list/*.prop 说明文件
#   2) 8 Elite 不能只加载到 38 条规则
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1  << $2"; }

# 复刻 customize.sh 现行选择顺序
pick() {
    d="$1"; f=""
    for c in "$d/applist.conf" "$d"/applist\ V*.conf; do
        [ -f "$c" ] && { f="$c"; break; }
    done
    if [ -z "$f" ]; then
        for c in "$d"/*LOVE*.conf; do
            [ -f "$c" ] && { f="$c"; break; }
        done
    fi
    printf '%s' "$f"
}

rules() {
    grep -v '^#' "$1" 2>/dev/null | grep -v '^$' | grep -v '^!' | wc -l
}

echo "== 1. 每个平台都能选到配置 =="
for d in "$ROOT"/scripts/config/*/; do
    base="${d%/}"; base="${base##*/}"
    case "$base" in
        "8E_new list") continue ;;
    esac
    f=$(pick "$d")
    if [ -n "$f" ] && [ -f "$f" ]; then
        ok "$base -> ${f##*/}（$(rules "$f") 条）"
    else
        bad "$base 选不到配置" "${f:-空}"
    fi
done

echo "== 2. 8 Elite 必须拿到完整规则，不能是 38 条说明文件 =="
f=$(pick "$ROOT/scripts/config/8E/")
n=$(rules "$f")
if [ "$n" -gt 600 ]; then
    ok "8E 规则数 $n（>600）"
else
    bad "8E 规则数不足" "$n 条，文件 ${f##*/}"
fi

echo "== 3. 其他平台规则数下限 =="
for d in "$ROOT"/scripts/config/*/; do
    base="${d%/}"; base="${base##*/}"
    case "$base" in "8E"|"8E_new list") continue ;; esac
    f=$(pick "$d")
    n=$(rules "$f")
    if [ "$n" -ge 20 ]; then
        ok "$base 规则数 $n"
    else
        bad "$base 规则数不足" "$n 条"
    fi
done

echo "== 4. *_new list 不应被选中 =="
case "$(pick "$ROOT/scripts/config/8E/")" in
    *"_new list"*) bad "仍选中 _new list" "$(pick "$ROOT/scripts/config/8E/")" ;;
    *) ok "_new list 未参与选择" ;;
esac

echo
echo "RESULT  PASS $PASS / FAIL $FAIL"
[ "$FAIL" -eq 0 ]
