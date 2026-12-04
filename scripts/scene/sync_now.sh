#!/system/bin/sh
# ============================================================
# LOVE 8Gen3 v2.0 - Scene 配置即时同步
# 用途: 无需重启，立即把模块最新 Scene 配置推送到 Scene 应用
# 用法: sh sync_now.sh            (自动按模式选择源目录)
#       sh sync_now.sh force      (忽略锁文件, 强制重新同步)
# 调用方: WebUI 切换 HP/LP 模式后, 或用户手动执行
# ============================================================
MODDIR=${MODDIR:-${0%/*}/../..}
# 标准化 MODDIR 为绝对路径
MODDIR=$(cd "$MODDIR" 2>/dev/null && pwd)
UTIL_FUNC="$MODDIR/scripts/scene/util_func.sh"

if [ ! -f "$UTIL_FUNC" ]; then
    echo "错误: 找不到工具函数 $UTIL_FUNC"
    exit 1
fi

# 载入工具函数 (含 get_package_uid / get_manifest_version / detect_config_type / sync_scene_config)
. "$UTIL_FUNC"

TARGET_DIR="/data/user/0/com.omarea.vtools/files"
SCENE_MODE_CONF="$MODDIR/scripts/scene/scene_mode.conf"

# SOC 目录 (默认 8gen3, 可由 scripts/soc_type.conf 覆盖)
soc_folder="8gen3"
if [ -f "$MODDIR/scripts/soc_type.conf" ]; then
    soc_folder=$(grep "^soc=" "$MODDIR/scripts/soc_type.conf" 2>/dev/null | cut -d'=' -f2 | tr -d ' ')
    [ -z "$soc_folder" ] && soc_folder="8gen3"
fi

# 6 核版 8Gen3 (1+2+2+1) 使用专用 scene_config_hp_6c 配置
hp_dir="$MODDIR/scripts/scene/$soc_folder/scene_config_hp"
if is_6core_8gen3 2>/dev/null; then
    if [ -d "$MODDIR/scripts/scene/$soc_folder/scene_config_hp_6c" ]; then
        hp_dir="$MODDIR/scripts/scene/$soc_folder/scene_config_hp_6c"
    fi
fi
# 6 核版 8Gen3 (1+2+2+1) 使用专用 scene_config_lp_6c 配置
lp_dir="$MODDIR/scripts/scene/$soc_folder/scene_config_lp"
if is_6core_8gen3 2>/dev/null; then
    if [ -d "$MODDIR/scripts/scene/$soc_folder/scene_config_lp_6c" ]; then
        lp_dir="$MODDIR/scripts/scene/$soc_folder/scene_config_lp_6c"
    fi
fi

# ---- 选择源目录 (与 service.sh start_scene 一致) ----
scene_config_dir=""

# 1) WebUI 显式模式
ui_mode=""
ui_import=""
if [ -f "$SCENE_MODE_CONF" ]; then
    ui_mode=$(grep "^mode=" "$SCENE_MODE_CONF" 2>/dev/null | cut -d'=' -f2 | tr '[:upper:]' '[:lower:]')
    ui_import=$(grep "^import=" "$SCENE_MODE_CONF" 2>/dev/null | cut -d'=' -f2 | tr -d ' ')
fi

# 1a) 用户导入配置优先
if [ -n "$ui_import" ]; then
    import_dir="$MODDIR/scripts/scene/import scene/$ui_import"
    if [ -d "$import_dir" ] && [ -f "$import_dir/manifest.json" ]; then
        scene_config_dir="$import_dir"
        echo "源目录(导入): $scene_config_dir"
    else
        echo "警告: 导入配置目录不存在或缺少 manifest: $import_dir"
    fi
fi

# 1b) 内置模式
if [ -z "$scene_config_dir" ]; then
    if [ "$ui_mode" = "hp" ] && [ -d "$hp_dir" ]; then
        scene_config_dir="$hp_dir"
    elif [ "$ui_mode" = "lp" ] && [ -d "$lp_dir" ]; then
        scene_config_dir="$lp_dir"
    fi
fi

# 2) 已安装 Scene manifest 判定
if [ -z "$scene_config_dir" ] && [ -f "$TARGET_DIR/manifest.json" ]; then
    installed_version=$(get_manifest_version "$TARGET_DIR/manifest.json" | tr '[:upper:]' '[:lower:]')
    if echo "$installed_version" | grep -qi "lp"; then
        [ -d "$lp_dir" ] && scene_config_dir="$lp_dir"
    elif echo "$installed_version" | grep -qi "hp\|gp"; then
        [ -d "$hp_dir" ] && scene_config_dir="$hp_dir"
    fi
fi

# 3) 模块自带 manifest 识别
if [ -z "$scene_config_dir" ]; then
    if [ -d "$hp_dir" ] && [ "$(detect_config_type "$hp_dir")" = "hp" ]; then
        scene_config_dir="$hp_dir"
    elif [ -d "$lp_dir" ] && [ "$(detect_config_type "$lp_dir")" = "lp" ]; then
        scene_config_dir="$lp_dir"
    fi
fi

if [ -z "$scene_config_dir" ] || [ ! -d "$scene_config_dir" ]; then
    echo "错误: 无法确定 Scene 配置源目录 (soc=$soc_folder)"
    exit 1
fi

echo "源目录: $scene_config_dir"
echo "目标目录: $TARGET_DIR"

# ---- 同步 ----
sync_scene_config "$scene_config_dir"
sync_ret=$?

if [ "$sync_ret" -ne 0 ]; then
    echo "同步失败 (Scene 可能未安装或未就绪)"
    exit $sync_ret
fi

# ---- 清理目标目录中不属于当前配置源的多余 json (防模式切换残留) ----
# 移出而非删除：这些可能是用户自己在 Scene 里调过的参数，删了无法恢复。
# 逻辑与 service.sh 同名段保持一致（WebUI 手动同步 / 开机自动同步两个入口）。
DATA_DIR="${DATA_DIR:-/data/adb/LuciferNexus}"
stale_dir="$DATA_DIR/scene_stale"
stale_stamp=$(date '+%Y%m%d-%H%M%S')
stale_cnt=0
for dst_json in "$TARGET_DIR"/*.json; do
    [ -f "$dst_json" ] || continue
    fname="${dst_json##*/}"
    if [ ! -f "$scene_config_dir/$fname" ]; then
        mkdir -p "$stale_dir" 2>/dev/null
        # sync_scene_config 会给拷入的 json 加 immutable，直接 mv 会 EPERM
        command -v chattr >/dev/null 2>&1 && chattr -i "$dst_json" 2>/dev/null
        if mv -f "$dst_json" "$stale_dir/${fname%.json}.$stale_stamp.$$.json" 2>/dev/null; then
            stale_cnt=$((stale_cnt + 1))
            echo "已移出非当前配置: $fname → $stale_dir/"
        else
            echo "移出失败，保留原地未动: $fname"
        fi
    fi
done
[ "$stale_cnt" -gt 0 ] && echo "共移出 $stale_cnt 个非当前配置到 $stale_dir (可从该目录找回)" || echo "无残留配置"

echo "Scene 配置即时同步完成"
exit 0
