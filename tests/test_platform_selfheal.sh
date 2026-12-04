#!/bin/sh
# 平台能力声明自愈回归
#
# 真机事故：K90 上 SOC_ID=sm8750 识别正确、sm8750.conf 也在模块目录里，
# 但 device.conf 落成了 DEEP_SUPPORT=0，导致游戏定频静默不启动、
# WebUI 顶栏一直挂「当前平台未收录」。
#
# 修复原则：device.conf 只是安装期缓存，platform conf 才是硬件能力声明。
# 缓存缺失 / 字段为空 / 写 0 时，运行期必须能从声明纠正回来。
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
TMP=$(mktemp -d)
PASS=0; FAIL=0

ok()  { PASS=$((PASS + 1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL  $1  << $2"; }

# 沙箱里没有 getprop，用桩提供真机取值。
# ro.soc.model 可由 $TMP/fake_soc 覆盖，用来模拟「硬件本身也不认识」的设备。
mkdir -p "$TMP/bin"
cat > "$TMP/bin/getprop" <<GP
#!/bin/sh
_soc="SM8750"
[ -f "$TMP/fake_soc" ] && _soc=\$(cat "$TMP/fake_soc")
case "\$1" in
    ro.soc.model)          echo "\$_soc" ;;
    ro.board.platform)     echo "sun" ;;
    ro.hardware)           echo "qcom" ;;
    ro.product.brand)      echo "Redmi" ;;
    ro.product.model)      echo "2510DRK44C" ;;
    ro.mi.os.version.name) echo "OS4.0" ;;
    *)                     echo "" ;;
esac
GP
chmod +x "$TMP/bin/getprop"
PATH="$TMP/bin:$PATH"
export PATH

setup() {
    rm -rf "$TMP/m" "$TMP/d"
    mkdir -p "$TMP/m/scripts/ui" "$TMP/m/scripts/platform" "$TMP/d/config"
    : > "$TMP/m/module.prop"
    cp "$ROOT/scripts/ui/ctl.sh" "$TMP/m/scripts/ui/ctl.sh"
    cp "$ROOT/scripts/platform/sm8750.conf" "$TMP/m/scripts/platform/sm8750.conf"
}

# $1 = DEEP_SUPPORT 值；传空串表示「不写这一行」
dev_conf() {
    {
        echo "SOC_ID=sm8750"
        echo "SOC_NAME=骁龙 8 Elite"
        [ -n "${1:-}" ] && echo "DEEP_SUPPORT=$1"
        echo "IS_XIAOMI=1"
    } > "$TMP/d/config/device.conf"
}

deep_of() {
    LN_DATA="$TMP/d" sh "$TMP/m/scripts/ui/ctl.sh" status 2>/dev/null \
        | grep '^DEEP_SUPPORT:' | cut -d: -f2
}

# 模拟「安装期就判定为未收录」，DEEP 落 0
dev_conf_unknown() {
    {
        echo "SOC_ID=unknown"
        echo "SOC_NAME=未收录处理器"
        echo "DEEP_SUPPORT=0"
        echo "IS_XIAOMI=1"
    } > "$TMP/d/config/device.conf"
}

echo "== 1. ctl.sh：device.conf 写 0 但 platform 声明是 1 → 必须自愈 =="
setup; dev_conf 0
v=$(deep_of)
[ "$v" = "1" ] && ok "从 platform 声明纠正为 1" || bad "未自愈" "得到 ${v:-空}"

echo "== 2. ctl.sh：device.conf 整个缺失 → 仍能判定 =="
setup; rm -f "$TMP/d/config/device.conf"
v=$(deep_of)
[ "$v" = "1" ] && ok "缺文件时按声明判定" || bad "缺文件时未判定" "得到 ${v:-空}"

echo "== 3. ctl.sh：device.conf 正常写 1 → 不误伤 =="
setup; dev_conf 1
v=$(deep_of)
[ "$v" = "1" ] && ok "正常值保持 1" || bad "正常值被改" "得到 ${v:-空}"

echo "== 4. ctl.sh：platform 目录空 + 写 0 → 必须保持 0（真未收录不能误开） =="
setup; dev_conf 0
rm -f "$TMP/m/scripts/platform/"*.conf
v=$(deep_of)
[ "$v" = "0" ] && ok "无声明时保持 0" || bad "无声明时误开" "得到 ${v:-空}"

echo "== 4b. ctl.sh：未知设备 + 多份 conf → 必须拒绝自愈 =="
# 审查抓到的盲点：旧版直接 ls|head -1，会把未知设备当成「可写频」，
# 往不存在的 OPP 档位写。收紧为「恰好剩一份才采纳」。
setup; dev_conf_unknown
cp "$ROOT/scripts/platform/mt6983.conf" "$TMP/m/scripts/platform/mt6983.conf"
echo "SM9999" > "$TMP/fake_soc"
v=$(deep_of)
rm -f "$TMP/fake_soc"
[ "$v" = "0" ] && ok "4b 未知设备多份不猜" || bad "4b 未知设备被误开" "得到 ${v:-空}"

echo "== 5. ctl.sh：platform 目录空 + device.conf 缺失 → 0 =="
setup; rm -f "$TMP/d/config/device.conf"
rm -f "$TMP/m/scripts/platform/"*.conf
v=$(deep_of)
[ "$v" = "0" ] && ok "全缺失时 0" || bad "全缺失时判定错" "得到 ${v:-空}"

# ── service.sh 的 platform_deep()：与 ctl.sh 同源判定 ──
echo "== 6. service.sh platform_deep 同源自愈 =="
awk '/^platform_deep\(\) \{/{f=1} f{print} f && /^\}$/{exit}' "$ROOT/service.sh" > "$TMP/pd.sh"
# 上界校验：锚点一旦失配，awk 会一路 print 到 EOF，把 service.sh 的 main 也 source 进来
# （会真的拉起看门狗进程）。行数超界一律判失败，绝不进入 source。
PDL=$(wc -l < "$TMP/pd.sh" 2>/dev/null || echo 0)
if [ "$PDL" -ge 3 ] && [ "$PDL" -le 45 ]; then
    pd() { ( CONF_DIR="$TMP/d/config" MODDIR="$TMP/m"; . "$TMP/pd.sh"; platform_deep ); }

    setup; dev_conf 0
    [ "$(pd)" = "1" ] && ok "6a 写 0 时纠正为 1" || bad "6a 未自愈" "$(pd)"

    setup; rm -f "$TMP/d/config/device.conf"
    [ "$(pd)" = "1" ] && ok "6b 缺文件时按声明" || bad "6b 缺文件判定错" "$(pd)"

    setup; dev_conf 0; rm -f "$TMP/m/scripts/platform/"*.conf
    [ "$(pd)" = "0" ] && ok "6c 无声明时保持 0" || bad "6c 误开" "$(pd)"

    setup; dev_conf_unknown
    cp "$ROOT/scripts/platform/mt6983.conf" "$TMP/m/scripts/platform/mt6983.conf"
    echo "SM9999" > "$TMP/fake_soc"
    _v=$(pd)
    rm -f "$TMP/fake_soc"
    [ "$_v" = "0" ] && ok "6d 未知设备多份不猜" || bad "6d 未知设备被误开" "$_v"
else
    bad "抽取 platform_deep 失败" "pd.sh 为空"
fi

# ── customize.sh 安装期兜底：精确文件名没命中时取目录里唯一一份 ──
echo "== 7. customize.sh 不依赖精确文件名 =="
awk '/^# 平台能力声明：只允许已收录平台写频/{f=1} f{print} f && /DEEP_SUPPORT" \] && DEEP_SUPPORT=0/{exit}' \
    "$ROOT/customize.sh" > "$TMP/cap.sh"
# 同样的上界保护：锚点失配会把 customize.sh 后两千行（含 rm -rf、写 /data/adb）
# 整段 source 进来，跑在开发机上会真的删文件。
CL=$(wc -l < "$TMP/cap.sh" 2>/dev/null || echo 0)
if [ "$CL" -ge 5 ] && [ "$CL" -le 80 ]; then
    cap() {
        ( SOC_ID="$1" MODPATH="$TMP/m" DEEP_SUPPORT=0; . "$TMP/cap.sh"; printf '%s' "$DEEP_SUPPORT" )
    }

    setup
    [ "$(cap sm8750)" = "1" ] && ok "7a 精确命中" || bad "7a 精确命中失败" "$(cap sm8750)"

    setup
    mv "$TMP/m/scripts/platform/sm8750.conf" "$TMP/m/scripts/platform/LN-custom.conf"
    [ "$(cap sm8750)" = "1" ] && ok "7b 文件名不符时兜底读取" || bad "7b 兜底失败" "$(cap sm8750)"

    setup
    [ "$(cap unknown)" = "0" ] && ok "7c unknown 不误开" || bad "7c unknown 误开" "$(cap unknown)"

    # 目录里有多份 conf 时不能猜：head -1 可能取到别的平台，
    # 取值来源错了会让"精确文件为何缺失"这个真问题一直藏着。
    setup
    mv "$TMP/m/scripts/platform/sm8750.conf" "$TMP/m/scripts/platform/other.conf"
    cp "$ROOT/scripts/platform/mt6983.conf" "$TMP/m/scripts/platform/mt6983.conf"
    [ "$(cap sm8750)" = "0" ] && ok "7d 多份 conf 时不猜" || bad "7d 多份时猜错来源" "$(cap sm8750)"
else
    bad "抽取能力声明段失败" "cap.sh 为空"
fi

rm -rf "$TMP"
echo
echo "RESULT  PASS $PASS / FAIL $FAIL"
[ "$FAIL" -eq 0 ]
