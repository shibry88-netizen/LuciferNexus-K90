#!/system/bin/sh
# LuciferNexus 卸载脚本
#
# ⚠️ 执行时机：Magisk / KernelSU / SukiSU 都会在 post-fs-data 阶段
#    （zygote 启动之前）运行本脚本。此时 system_server 还没起来，
#    任何 settings / cmd / am 调用都会阻塞等待，把开机卡在第二屏。
#    所以这里只做：文件操作、精确 kill、umount、sysfs 写回。
#    需要系统服务的还原动作，统一写进 /data/adb/service.d/，
#    等开机完成后再执行一次。

MODDIR=${0%/*}
MODULE_PROP="$MODDIR/module.prop"

# 安全校验：确保 MODDIR 确实指向有效模块目录，避免误删
if [ -z "$MODDIR" ] || [ "$MODDIR" = "/" ] || [ "$MODDIR" = "/data" ]; then
    echo " [!] 模块目录异常，中止卸载清理 (MODDIR=$MODDIR)"
    exit 1
fi

echo "LuciferNexus 开始卸载清理..."

# 带超时执行：post-fs-data 阶段任何卡住的调用都会直接拖死开机
run_to() {
    _secs="$1"; shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$_secs" "$@" >/dev/null 2>&1 || true
    else
        "$@" >/dev/null 2>&1 || true
    fi
}

# ===================== 停止常驻进程 =====================
# kill 不依赖系统服务，可以安全执行
pkill -f "nexus-core" 2>/dev/null || true
pkill -f "applist" 2>/dev/null || true
pkill -f "mvt_thermal" 2>/dev/null || true
pkill -f "mvt_power_logger" 2>/dev/null || true
pkill -f "nexus-cache" 2>/dev/null || true
pkill -f "game_on" 2>/dev/null || true
pkill -f "battery_unlock" 2>/dev/null || true
pkill -f "[f]ps_unlock.sh watch" 2>/dev/null || true
pkill -f "[f]req_watch.sh start" 2>/dev/null || true

# 青山护眼：脚本支持 stop，只卸载 bind mount 与清缓存
if [ -f "$MODDIR/scripts/qingshan/qingshan.sh" ]; then
    echo "正在卸载青山护眼挂载..."
    run_to 5 sh "$MODDIR/scripts/qingshan/qingshan.sh" stop
fi
# UI 流畅度：uiboost.sh 没有 stop 子命令，传参等于启动守护并永久阻塞，
# 这是旧版卸载卡开机的直接原因。这里只按进程名 kill。
if [ -f "$MODDIR/scripts/UIboost/uiboost.sh" ]; then
    echo "正在停止 UI 流畅度守护..."
    pkill -f "uiboost.sh" 2>/dev/null || true
fi

# ===================== 清理运行时状态文件 =====================
rm -f "$MODDIR/mvt_thermal.pid" 2>/dev/null || true
rm -f "$MODDIR/mvt_power_logger.json" 2>/dev/null || true
rm -f "$MODDIR/ebpf_state" 2>/dev/null || true
rm -f "$MODDIR/applist_active.conf" 2>/dev/null || true
rm -f "$MODDIR/scripts/soc_type.conf" 2>/dev/null || true
rm -f "$MODDIR/scripts/scene/.active_scene_config" 2>/dev/null || true
rm -f "$MODDIR/scripts/scene/scene_mode.conf" 2>/dev/null || true
rm -f "$MODDIR/scripts/takeover_love_scene.conf" 2>/dev/null || true
rm -f "$MODDIR/scripts/game/game_speed_state" 2>/dev/null || true
rm -f "$MODDIR/scripts/battery/battery_unlock_state" 2>/dev/null || true
rm -f "$MODDIR/scripts/cache_config.conf" 2>/dev/null || true

# ===================== 恢复 Scene 配置 =====================
# UID 从 packages.list 直接读文件，不用 cmd package（那需要 system_server）
SCENE_BACKUP="$MODDIR/scripts/scene/scene_backup"
SCENE_TARGET="/data/user/0/com.omarea.vtools/files"

if [ -d "$SCENE_BACKUP" ] && [ -d "$SCENE_TARGET" ]; then
    echo "正在恢复 Scene 配置..."
    uid=""
    if [ -f /data/system/packages.list ]; then
        while IFS=' ' read -r pkg _uid _rest; do
            [ "$pkg" = "com.omarea.vtools" ] && { uid="$_uid"; break; }
        done < /data/system/packages.list
    fi

    mkdir -p "$SCENE_TARGET" 2>/dev/null
    cp -f "$SCENE_BACKUP"/*.json "$SCENE_TARGET/" 2>/dev/null

    if [ -n "$uid" ]; then
        chown -R "$uid:$uid" "$SCENE_TARGET" 2>/dev/null
        chmod -R 644 "$SCENE_TARGET"/*.json 2>/dev/null
    fi

    restored_count=$(ls -1 "$SCENE_TARGET"/*.json 2>/dev/null | wc -l)
    echo "  已恢复 Scene 配置: $restored_count 个文件"
fi

# ===================== 还原系统参数 =====================
# ctl.sh restore 只写 sysfs（governor / 频率）与温控配置文件，不碰系统服务
if [ -f "$MODDIR/scripts/ui/ctl.sh" ]; then
    echo "正在还原系统参数..."
    run_to 8 sh "$MODDIR/scripts/ui/ctl.sh" restore
    echo "  已还原 CPU/GPU 调度参数"
fi

# ===================== 清理 dex2oat 编译状态 =====================
rm -f "$MODDIR/scripts/dex2oat/compile_state.conf" 2>/dev/null || true
rm -f "$MODDIR/scripts/dex2oat/last_compile.conf" 2>/dev/null || true

# ===================== 清理功能管理与运行时配置 =====================
rm -f "$MODDIR/scripts/feature_state.conf" 2>/dev/null || true
rm -rf "$MODDIR/scripts/.deploy_backup" 2>/dev/null || true

# ===================== 还原云控设置 =====================
# 只改配置与属性；am force-stop 会阻塞开机，交给 service.d
CLOUD_CONF="/data/adb/LuciferNexus/config/cloud.conf"
if [ -f "$CLOUD_CONF" ]; then
    sed -i 's/^freeze=1/freeze=0/' "$CLOUD_CONF" 2>/dev/null || true
fi
setprop persist.sys.sc_allow_conn 1 2>/dev/null || true
echo "  已恢复云控拉取（Joyose 重启交由开机后处理）"

# ===================== 还原游戏帧率解锁 =====================
# restore-files：只回滚游戏 ini、摘属性段，不做 settings（会阻塞）
if [ -f "$MODDIR/scripts/game/fps_unlock.sh" ]; then
    run_to 10 sh "$MODDIR/scripts/game/fps_unlock.sh" restore-files
    echo "  已还原游戏帧率设置与机型属性"
fi

# ===================== 还原 CPU / GPU 定频 =====================
if [ -f "$MODDIR/scripts/freq/freq_ctl.sh" ]; then
    run_to 5 sh "$MODDIR/scripts/freq/freq_ctl.sh" restore
    echo "  已还原 CPU/GPU 频率边界"
fi
# 移除伪装段：不能让机型伪装在卸载后继续生效
rm -f "$MODDIR/system.prop" 2>/dev/null || true
# 移除 Zygisk 组件：避免下次开机 Zygisk Next 仍加载本模块的 so
rm -rf "$MODDIR/zygisk" 2>/dev/null || true

# ===================== 延迟还原：需要系统服务的部分 =====================
# post-fs-data 阶段 SystemServer 未启动，settings / am 必须等开机后执行。
# 写到 service.d，开机完成由 root 管理器拉起脚本，执行一次即自删。
SD="/data/adb/service.d"
if mkdir -p "$SD" 2>/dev/null; then
    _clean="$SD/nexus_uninstall_restore.sh"
    cat > "$_clean" <<'EOS'
#!/system/bin/sh
# 由 LuciferNexus 卸载流程生成：post-fs-data 阶段无法调用系统服务，
# 这里在开机完成后补做一次还原，执行完自删。
settings delete system min_refresh_rate >/dev/null 2>&1
settings delete system peak_refresh_rate >/dev/null 2>&1
settings delete secure miui_refresh_rate >/dev/null 2>&1
am force-stop com.xiaomi.joyose >/dev/null 2>&1
rm -f "$0"
EOS
    chmod 0755 "$_clean" 2>/dev/null || true
    echo "  已登记开机后还原任务: $_clean"
fi

# ===================== 清理日志目录 =====================
rm -rf "$MODDIR/log" 2>/dev/null || true

# 复位 module.prop 描述（模块目录将被管理器删除，仅保证最后一次可见状态干净）
if [ -f "$MODULE_PROP" ]; then
    sed -i 's/^description=.*/description=LuciferNexus（已卸载）/' "$MODULE_PROP" 2>/dev/null || true
fi

# ===================== 用户配置 =====================
# 外置配置默认保留，重装后可直接复用；只清掉已失效的原始快照
DATA_DIR="/data/adb/LuciferNexus"
rm -rf "$DATA_DIR/backup" 2>/dev/null || true
# per-app 已移除，清掉旧版残留的伴生配置，避免残留文件被误读
rm -f "$DATA_DIR/config/spoof_app.conf" 2>/dev/null || true
if [ -d "$DATA_DIR/config" ]; then
    echo "  用户配置已保留: $DATA_DIR/config"
    echo "  （如需彻底清除，请手动删除 $DATA_DIR）"
fi

echo "LuciferNexus 已卸载"
