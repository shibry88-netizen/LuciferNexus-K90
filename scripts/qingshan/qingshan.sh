#!/system/bin/sh
# ─────────────────────────────────────────────────────────────
# 青山护眼 (小米节律护眼2.0 / 蓝光波形) 启停脚本
# 移植自「青山护眼−小米14移植包1.5−303」
# 原理：将模块内的护眼特性/资源文件以 bind mount 方式挂载到
#       /product 对应路径（可动态挂载/卸载，从而实现运行时开关），
#       随后清显示缓存并重启 feature_manager 服务使特性生效。
# 用法: qingshan.sh start | stop | status
# 开关: 同目录 qingshan.conf 的 qingshan_switch (1=开启 / 0=关闭，缺省关闭)
# ─────────────────────────────────────────────────────────────
QS_DIR=${0%/*}
QS_CONF="$QS_DIR/qingshan.conf"
QS_SRC="$QS_DIR/system/product"
QS_STATE="$QS_DIR/.mounted_state"

# 系统目标文件（模块内源文件对应覆盖到 /product 同路径）
QS_MOUNTS="
/etc/device_features/houji.xml
/etc/displayconfig/display_features.xml.xml
/overlay/MiuiFrameworkResOverlay.apk
"

is_mounted() {
    # 判断源路径是否已被 bind 到目标（通过比较 mount 输出）
    mount | grep -q "on $1 "
}

# 卸载全部护眼 bind mount
do_stop() {
    IFS='
'
    for rel in $QS_MOUNTS; do
        [ -z "$rel" ] && continue
        IFS=' '
        target="/product${rel}"
        if is_mounted "$target"; then
            umount "$target" 2>/dev/null
        fi
        IFS='
'
    done
    IFS=' '
    # 清理缓存，恢复原生显示特性
    rm -rf /data/system/display_features_cache 2>/dev/null
    rm -rf /data/system/device_features_cache 2>/dev/null
    rm -f /data/system/package_cache/* 2>/dev/null
    return 0
}

# 挂载护眼文件并激活
do_start() {
    local mounted_any=0
    IFS='
'
    for rel in $QS_MOUNTS; do
        [ -z "$rel" ] && continue
        IFS=' '
        local src="$QS_SRC${rel}"
        local target="/product${rel}"
        # 目标文件必须已存在于系统，才能 bind 覆盖（Magisk 挂载后 /product 文件可读）
        if [ ! -f "$src" ]; then
            echo "WARN: 源文件缺失 $src"
        elif [ ! -f "$target" ]; then
            echo "WARN: 系统目标不存在，跳过 $target (可能非小米14机型)"
        elif is_mounted "$target"; then
            mounted_any=1
        else
            mount --bind "$src" "$target" 2>/dev/null && mounted_any=1
        fi
        IFS='
'
    done
    IFS=' '
    if [ "$mounted_any" = "1" ]; then
        # 清显示/特性缓存，重启特性服务，强制加载新配置
        rm -rf /data/system/display_features_cache 2>/dev/null
        rm -rf /data/system/device_features_cache 2>/dev/null
        rm -f /data/system/package_cache/* 2>/dev/null
        # 不清 /data/dalvik-cache：本功能覆盖的是 RRO 资源包（只有 resources.arsc，
        # 无 classes.dex），dalvik 里没有它的产物，清了收益为零，只会触发全量
        # dex2oat 重编译（8E 上 3~8 分钟满载 + 1~3GB 写入）。v5.9.2 移除。
        killall feature_manager 2>/dev/null
        echo "OK: 青山护眼已启用 (建议重启设备以完整生效 Overlay)"
    else
        echo "INFO: 无可用挂载点，青山护眼未启用"
    fi
}

get_switch() {
    local v=0
    [ -f "$QS_CONF" ] && v=$(grep '^qingshan_switch=' "$QS_CONF" 2>/dev/null | head -1 | cut -d'=' -f2)
    [ -z "$v" ] && v=0
    echo "$v"
}

case "$1" in
    stop)
        do_stop
        echo "OK: 青山护眼已关闭"
        ;;
    status)
        if mount | grep -q "on /product/etc/device_features/houji.xml "; then
            echo "RUNNING"
        else
            echo "STOPPED"
        fi
        ;;
    start)
        # 开关关闭时即使被调用也保持关闭（WebUI 开关关闭后 service 不会拉起）
        if [ "$(get_switch)" = "1" ]; then
            do_start
        else
            do_stop
            echo "INFO: 青山护眼开关关闭，保持停用"
        fi
        ;;
    *)
        # 无参数：按开关状态启停（开机/看门狗调用）
        if [ "$(get_switch)" = "1" ]; then
            do_start
        else
            do_stop
        fi
        ;;
esac
exit 0
