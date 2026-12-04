#!/bin/sh
# baa_disable.sh 离线回归：假 vendor + 假数据目录，不触碰真机
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
SCRIPT="$ROOT/scripts/battery/baa_disable.sh"
TMP=$(mktemp -d)
PASS=0; FAIL=0

ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1  << $2"; }

setup() {
    rm -rf "$TMP/m" "$TMP/v" "$TMP/d"
    mkdir -p "$TMP/m" "$TMP/v/vendor/bin/hw" "$TMP/v/vendor/etc/init" \
             "$TMP/d/vendor/batteryantiaging"
    : > "$TMP/m/module.prop"
    : > "$TMP/v/vendor/bin/hw/battantiaging-service"
    : > "$TMP/v/vendor/etc/init/battantiaging-service.rc"
    echo "profile" > "$TMP/d/vendor/batteryantiaging/battery_profile.dat"
    mkdir -p "$TMP/d/adb/LuciferNexus/config"
}

run() {
    LN_MODDIR="$TMP/m" LN_DATA="$TMP/d/adb/LuciferNexus" \
    VENDOR_ROOT="$TMP/v" BAA_DATA_DIR="$TMP/d/vendor/batteryantiaging" \
    sh "$SCRIPT" "$@" 2>/dev/null
}

x() { echo "IS_XIAOMI=$1" > "$TMP/d/adb/LuciferNexus/config/device.conf"; }

echo "== 1. 非小米拒绝 =="
setup; x 0
out=$(run on); case "$out" in *XIAOMI_ONLY*) ok "非米系拒绝 on";; *) bad "非米系拒绝 on" "$out";; esac
out=$(run status); case "$out" in *"XIAOMI:0"*) ok "status 正确标记非米系";; *) bad "status 标记" "$out";; esac

echo "== 2. 米系但无 BAA =="
setup; x 1; rm -f "$TMP/v/vendor/bin/hw/battantiaging-service"
out=$(run on); case "$out" in *NO_BAA*) ok "无 BAA 报 NO_BAA";; *) bad "无 BAA 报 NO_BAA" "$out";; esac
out=$(run status); case "$out" in *"SUPPORTED:0"*) ok "SUPPORTED=0";; *) bad "SUPPORTED=0" "$out";; esac

echo "== 3. 正常启用 =="
setup; x 1
out=$(run on); case "$out" in OK:on*) ok "启用成功";; *) bad "启用成功" "$out";; esac
[ -f "$TMP/m/system/vendor/bin/hw/battantiaging-service" ] && ok "二进制覆盖文件已建(system布局)" || bad "system布局覆盖" "缺失"
[ -f "$TMP/m/vendor/bin/hw/battantiaging-service" ] && ok "二进制覆盖文件已建(vendor布局)" || bad "vendor布局覆盖" "缺失"
[ -f "$TMP/m/system/vendor/etc/init/battantiaging-service.rc" ] && ok "init rc 覆盖文件已建" || bad "rc 覆盖" "缺失"
sz=$(wc -c < "$TMP/m/system/vendor/bin/hw/battantiaging-service")
[ "$sz" = "0" ] && ok "覆盖文件为 0 字节" || bad "覆盖文件 0 字节" "size=$sz"

echo "== 4. 状态字段 =="
out=$(run status)
case "$out" in *"ENABLED:1"*) ok "ENABLED=1";; *) bad "ENABLED=1" "$out";; esac
case "$out" in *"OVERRIDE:1"*) ok "OVERRIDE=1";; *) bad "OVERRIDE=1" "$out";; esac
case "$out" in *"BACKUP:1"*) ok "BACKUP=1";; *) bad "BACKUP=1" "$out";; esac
case "$out" in *"DANGER:1"*) ok "DANGER=1";; *) bad "DANGER=1" "$out";; esac

echo "== 5. 学习数据已备份并清空 =="
[ -f "$TMP/d/adb/LuciferNexus/backup/baa/baa.tar" ] && ok "baa.tar 已生成" || bad "baa.tar" "缺失"
n=$(ls -A "$TMP/d/vendor/batteryantiaging" 2>/dev/null | wc -l)
[ "$n" = "0" ] && ok "学习数据已清空" || bad "学习数据清空" "剩 $n 项"

echo "== 6. 关闭并恢复 =="
out=$(run off); case "$out" in *OK:off*) ok "off 返回 OK";; *) bad "off 返回 OK" "$out";; esac
if [ -f "$TMP/m/system/vendor/bin/hw/battantiaging-service" ] || [ -f "$TMP/m/vendor/bin/hw/battantiaging-service" ]; then
    bad "覆盖文件应删除" "仍存在"
else
    ok "两种布局的覆盖文件均已删除"
fi
[ -f "$TMP/d/vendor/batteryantiaging/battery_profile.dat" ] && ok "学习数据已还原" || bad "学习数据还原" "缺失"
out=$(run status); case "$out" in *"ENABLED:0"*) ok "ENABLED=0";; *) bad "ENABLED=0" "$out";; esac

echo "== 7. apply 补建丢失的覆盖 =="
setup; x 1
run on >/dev/null
rm -f "$TMP/m/system/vendor/bin/hw/battantiaging-service" "$TMP/m/vendor/bin/hw/battantiaging-service"
run apply >/dev/null
[ -f "$TMP/m/system/vendor/bin/hw/battantiaging-service" ] && ok "apply 重建覆盖文件" || bad "apply 重建" "缺失"
echo "enabled=0" > "$TMP/d/adb/LuciferNexus/config/battery_unlock.conf"
rm -f "$TMP/m/system/vendor/bin/hw/battantiaging-service" "$TMP/m/vendor/bin/hw/battantiaging-service"
run apply >/dev/null
if [ -f "$TMP/m/system/vendor/bin/hw/battantiaging-service" ] || [ -f "$TMP/m/vendor/bin/hw/battantiaging-service" ]; then
    bad "关闭态不应重建" "仍创建"
else
    ok "关闭态不重建"
fi

echo "== 8. 不触碰循环次数节点 =="
if grep -v '^[[:space:]]*#' "$SCRIPT" | grep -q "cyclecount"; then
    bad "不应写 cyclecount" "脚本仍引用"
else
    ok "脚本不引用 cyclecount"
fi

echo "== 9. 备份/恢复幂等 =="
setup; x 1
run on >/dev/null
run backup >/dev/null
run backup >/dev/null
[ -f "$TMP/d/adb/LuciferNexus/backup/baa/baa.tar" ] && ok "重复备份不报错" || bad "重复备份" "失败"
out=$(run restore); case "$out" in *OK:restore*) ok "restore 可执行";; *) bad "restore" "$out";; esac

echo "== 10. 已有原厂备份不被重复开启覆盖 =="
setup; x 1
run on >/dev/null
md5_before=$(md5sum "$TMP/d/adb/LuciferNexus/backup/baa/baa.tar" | cut -d' ' -f1)
# 模拟 BAA 被禁用期间重建了自己的数据
echo "rebuilt-by-baa" > "$TMP/d/vendor/batteryantiaging/rebuilt.dat"
run on >/dev/null
md5_after=$(md5sum "$TMP/d/adb/LuciferNexus/backup/baa/baa.tar" | cut -d' ' -f1)
[ "$md5_before" = "$md5_after" ] && ok "重复 on 不改写原厂备份" || bad "重复 on 覆盖了备份" "$md5_before -> $md5_after"
if tar -tf "$TMP/d/adb/LuciferNexus/backup/baa/baa.tar" 2>/dev/null | grep -q rebuilt.dat; then
    bad "备份被重建数据污染" "含 rebuilt.dat"
else
    ok "备份仍是首次的原厂数据"
fi

echo "== 11. 备份失败时不清空学习数据 =="
setup; x 1
# 把 backup 目录换成普通文件，让 mkdir/tar 必然失败
rm -rf "$TMP/d/adb/LuciferNexus/backup"
: > "$TMP/d/adb/LuciferNexus/backup"
before=$(ls -A "$TMP/d/vendor/batteryantiaging" | wc -l)
out=$(LN_MODDIR="$TMP/m" LN_DATA="$TMP/d/adb/LuciferNexus" \
      VENDOR_ROOT="$TMP/v" BAA_DATA_DIR="$TMP/d/vendor/batteryantiaging" \
      sh "$SCRIPT" on 2>/dev/null)
after=$(ls -A "$TMP/d/vendor/batteryantiaging" | wc -l)
case "$out" in
    *BACKUP_FAIL*) ok "备份失败返回 ERR:BACKUP_FAIL" ;;
    *) bad "备份失败未报错" "$out" ;;
esac
[ "$before" = "$after" ] && ok "数据未被清空（$before 项）" || bad "备份失败仍清空数据" "$before -> $after"
if [ -f "$TMP/m/system/vendor/bin/hw/battantiaging-service" ] || [ -f "$TMP/m/vendor/bin/hw/battantiaging-service" ]; then
    bad "备份失败应回滚覆盖文件" "仍存在"
else
    ok "覆盖文件已回滚"
fi

echo "== 12. 无备份时 off 不报错（卸载流程可能先于首次开启） =="
setup; x 1
out=$(run off)
case "$out" in *OK:off*) ok "无备份时 off 返回 OK:off";; *) bad "无备份时 off" "$out";; esac
out=$(run off)
case "$out" in *OK:off*) ok "重复 off 幂等";; *) bad "重复 off" "$out";; esac

echo "== 13. 备份损坏时 off 必须报失败（否则卸载会删掉唯一备份） =="
setup; x 1
run on >/dev/null
printf 'not-a-tar' > "$TMP/d/adb/LuciferNexus/backup/baa/baa.tar"
out=$(run off); rc=$?
case "$out" in
    *ERR:RESTORE_FAIL*) ok "tar 损坏返回 ERR:RESTORE_FAIL" ;;
    *) bad "tar 损坏未报错" "$out" ;;
esac
[ "$rc" -ne 0 ] && ok "off 退出码非 0 (rc=$rc)" || bad "off 退出码为 0" "$rc"
[ -f "$TMP/d/adb/LuciferNexus/backup/baa/baa.tar" ] && ok "备份包仍在" || bad "备份包被自己删了" "缺失"
if [ -f "$TMP/m/system/vendor/bin/hw/battantiaging-service" ]; then
    bad "覆盖文件未移除（功能应先关）" "仍存在"
else
    ok "覆盖文件已移除（功能先关，数据后还原）"
fi

echo "== 14. K90 真名 vendor.xiaomi.hardware.* 必须能识别 =="
# 真机事故：v5.9.2 只认 battantiaging-service / batteryantiaging-service 两个短名，
# 而 K90 (HyperOS 4.0 / SM8750) 的服务叫 vendor.xiaomi.hardware.batteryantiaging-service，
# 结果 SUPPORTED=0 → WebUI 锁死开关 → 整条解容链一次都没跑过。
setup; x 1
rm -f "$TMP/v/vendor/bin/hw/battantiaging-service" "$TMP/v/vendor/etc/init/battantiaging-service.rc"
: > "$TMP/v/vendor/bin/hw/vendor.xiaomi.hardware.batteryantiaging-service"
: > "$TMP/v/vendor/etc/init/vendor.xiaomi.hardware.batteryantiaging-service.rc"
out=$(run status)
case "$out" in *"SUPPORTED:1"*) ok "长名服务可识别";; *) bad "长名服务可识别" "$out";; esac
out=$(run on)
case "$out" in OK:on*) ok "长名服务可启用";; *) bad "长名服务可启用" "$out";; esac
[ -f "$TMP/m/system/vendor/bin/hw/vendor.xiaomi.hardware.batteryantiaging-service" ] \
    && ok "长名二进制已覆盖" || bad "长名二进制覆盖" "缺失"
[ -f "$TMP/m/system/vendor/etc/init/vendor.xiaomi.hardware.batteryantiaging-service.rc" ] \
    && ok "长名 rc 已覆盖" || bad "长名 rc 覆盖" "缺失"

echo "== 15. 长短名共存时必须全部覆盖 =="
# do_on 旧实现取 baa_bin 的「第一个」，多命名共存时只挡一个，
# 另一个仍能被 init 拉起，表现为「开了但没用」。
setup; x 1
: > "$TMP/v/vendor/bin/hw/vendor.xiaomi.hardware.batteryantiaging-service"
run on >/dev/null
[ -f "$TMP/m/system/vendor/bin/hw/battantiaging-service" ] && ok "短名已覆盖" || bad "短名已覆盖" "缺失"
[ -f "$TMP/m/system/vendor/bin/hw/vendor.xiaomi.hardware.batteryantiaging-service" ] \
    && ok "长名已覆盖" || bad "长名已覆盖" "缺失"

echo "== 16. 开机自愈 apply 也要补齐长名覆盖 =="
setup; x 1
: > "$TMP/v/vendor/bin/hw/vendor.xiaomi.hardware.batteryantiaging-service"
run on >/dev/null
rm -f "$TMP/m/system/vendor/bin/hw/vendor.xiaomi.hardware.batteryantiaging-service" \
      "$TMP/m/vendor/bin/hw/vendor.xiaomi.hardware.batteryantiaging-service"
run apply >/dev/null
[ -f "$TMP/m/system/vendor/bin/hw/vendor.xiaomi.hardware.batteryantiaging-service" ] \
    && ok "apply 补齐长名覆盖" || bad "apply 补齐长名" "缺失"

rm -rf "$TMP"
echo
echo "RESULT  PASS $PASS / FAIL $FAIL"
[ "$FAIL" -eq 0 ]
