#!/system/bin/sh
# LuciferNexus 卸载脚本
# 在模块卸载时由管理器调用：停止全部常驻进程、清理运行时文件、恢复被本模块改动的系统配置。

MODDIR=${0%/*}
MODULE_PROP="$MODDIR/module.prop"

# 安全校验：确保 MODDIR 确实指向一个有效的模块目录，避免误删（防止异常环境导致 rm -rf 作用在错误路径）
if [ -z "$MODDIR" ] || [ "$MODDIR" = "/" ] || [ "$MODDIR" = "/data" ]; then
    echo " [!] 模块目录异常，中止卸载清理 (MODDIR=$MODDIR)"
    exit 1
fi

echo "LuciferNexus 开始卸载清理..."

# ===================== 停止常驻进程 =====================
# 线程调度
pkill -f "nexus-core" 2>/dev/null || true
pkill -f "applist" 2>/dev/null || true
# 动态温控
pkill -f "mvt_thermal" 2>/dev/null || true
# 充电功耗后台记录（与动态温控同生命周期）
pkill -f "mvt_power_logger" 2>/dev/null || true
# ALKitro 缓存感知调度
pkill -f "nexus-cache" 2>/dev/null || true
# 游戏三倍速 / 电池锁容（若仍在后台运行）
pkill -f "game_on" 2>/dev/null || true
pkill -f "battery_unlock" 2>/dev/null || true
# 青山护眼 / UI 流畅度（按脚本卸载挂载与复位，避免 /product bind mount 残留）
if [ -f "$MODDIR/scripts/qingshan/qingshan.sh" ]; then
    echo "正在卸载青山护眼挂载..."
    sh "$MODDIR/scripts/qingshan/qingshan.sh" stop >/dev/null 2>&1 || true
fi
if [ -f "$MODDIR/scripts/UIboost/uiboost.sh" ]; then
    echo "正在复位 UI 流畅度优化..."
    sh "$MODDIR/scripts/UIboost/uiboost.sh" stop >/dev/null 2>&1 || true
fi

# ===================== 清理运行时 PID/状态文件 =====================
# 动态温控与充电记录 PID 文件（残留会导致下次误判存活）
rm -f "$MODDIR/mvt_thermal.pid" 2>/dev/null || true
rm -f "$MODDIR/mvt_power_logger.json" 2>/dev/null || true
# 线程分配运行开关状态（ebpf_state 等，随模块目录一并删除，此处仅清理遗留）
rm -f "$MODDIR/ebpf_state" 2>/dev/null || true
# 各功能运行态快照/开关
rm -f "$MODDIR/applist_active.conf" 2>/dev/null || true
rm -f "$MODDIR/scripts/soc_type.conf" 2>/dev/null || true
rm -f "$MODDIR/scripts/scene/.active_scene_config" 2>/dev/null || true
rm -f "$MODDIR/scripts/scene/scene_mode.conf" 2>/dev/null || true
rm -f "$MODDIR/scripts/takeover_love_scene.conf" 2>/dev/null || true
rm -f "$MODDIR/scripts/game/game_speed_state" 2>/dev/null || true
rm -f "$MODDIR/scripts/battery/battery_unlock_state" 2>/dev/null || true
rm -f "$MODDIR/scripts/cache_config.conf" 2>/dev/null || true

# ===================== 恢复 Scene 配置 =====================
SCENE_BACKUP="$MODDIR/scripts/scene/scene_backup"
SCENE_TARGET="/data/user/0/com.omarea.vtools/files"

if [ -d "$SCENE_BACKUP" ] && [ -d "$SCENE_TARGET" ]; then
    echo "正在恢复 Scene 配置..."

    # 获取 Scene UID
    uid=""
    uid=$(grep -m 1 "^com.omarea.vtools " /data/system/packages.list 2>/dev/null | cut -d' ' -f2)
    if [ -z "$uid" ]; then
        uid=$(cmd package list package -U com.omarea.vtools 2>/dev/null | grep -Eo "uid:[0-9]+" | cut -d: -f2 | head -1)
    fi

    # 用模块自带的原始配置覆盖（恢复为用户安装模块前的 Scene 调度）
    mkdir -p "$SCENE_TARGET" 2>/dev/null
    cp -f "$SCENE_BACKUP"/*.json "$SCENE_TARGET/" 2>/dev/null

    # 设置权限
    if [ -n "$uid" ]; then
        chown -R "$uid:$uid" "$SCENE_TARGET" 2>/dev/null
        chmod -R 644 "$SCENE_TARGET"/*.json 2>/dev/null
    fi

    restored_count=$(ls -1 "$SCENE_TARGET"/*.json 2>/dev/null | wc -l)
    echo "  已恢复 Scene 配置: $restored_count 个文件"
fi

# ===================== 还原系统参数 =====================
# 用开机时记录的原始快照，把 governor / 频率 / 温控配置写回
if [ -f "$MODDIR/scripts/ui/ctl.sh" ]; then
    echo "正在还原系统参数..."
    sh "$MODDIR/scripts/ui/ctl.sh" restore 2>/dev/null | sed 's/^/  /'
fi

# ===================== 清理 dex2oat 编译状态 =====================
rm -f "$MODDIR/scripts/dex2oat/compile_state.conf" 2>/dev/null || true
rm -f "$MODDIR/scripts/dex2oat/last_compile.conf" 2>/dev/null || true

# ===================== 清理功能管理与运行时配置 =====================
# 功能状态 / 功能快照备份 / 各运行时开关，随模块目录整体删除；此处显式清理避免残留
rm -f "$MODDIR/scripts/feature_state.conf" 2>/dev/null || true
rm -rf "$MODDIR/scripts/.deploy_backup" 2>/dev/null || true

# ===================== 还原云控设置 =====================
if [ -f "$MODDIR/scripts/cloud/cloud_ctl.sh" ]; then
    sh "$MODDIR/scripts/cloud/cloud_ctl.sh" freeze off >/dev/null 2>&1 || true
    echo "  已恢复云控拉取"
fi

# ===================== 还原游戏帧率解锁 =====================
if [ -f "$MODDIR/scripts/game/fps_unlock.sh" ]; then
    sh "$MODDIR/scripts/game/fps_unlock.sh" restore >/dev/null 2>&1 || true
    pkill -f "[f]ps_unlock.sh watch" 2>/dev/null || true
    echo "  已还原游戏帧率设置与机型属性"
fi

# ===================== 还原 CPU / GPU 定频 =====================
# 定频会改写 scaling_min/max 与 GPU pwrlevel，卸载必须还原，否则设备一直锁频发热
if [ -f "$MODDIR/scripts/freq/freq_ctl.sh" ]; then
    pkill -f "[f]req_watch.sh start" 2>/dev/null || true
    sh "$MODDIR/scripts/freq/freq_ctl.sh" restore >/dev/null 2>&1 || true
    echo "  已还原 CPU/GPU 频率边界"
fi
# 移除伪装段：本模块写入的机型伪装不能让它在卸载后继续生效
rm -f "$MODDIR/system.prop" 2>/dev/null || true

# ===================== 清理日志目录 =====================
rm -rf "$MODDIR/log" 2>/dev/null || true

# 复位 module.prop 描述（模块目录将被管理器删除，此处仅保证最后一次可见状态干净）
if [ -f "$MODULE_PROP" ]; then
    sed -i 's/^description=.*/description=LuciferNexus（已卸载）/' "$MODULE_PROP" 2>/dev/null || true
fi

# ===================== 用户配置 =====================
# 外置配置默认保留，重装后可直接复用；只清掉已失效的原始快照
DATA_DIR="/data/adb/LuciferNexus"
rm -rf "$DATA_DIR/backup" 2>/dev/null || true
if [ -d "$DATA_DIR/config" ]; then
    echo "  用户配置已保留: $DATA_DIR/config"
    echo "  （如需彻底清除，请手动删除 $DATA_DIR）"
fi

echo "LuciferNexus 已卸载"
