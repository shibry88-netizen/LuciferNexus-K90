#!/system/bin/sh
case "$0" in
    */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) ;;
    *)   MODDIR=$(pwd) ;;
esac

# ─────────────────────────────────────────────────────────────
# 模块功能管理：卸载 / 还原 / 禁用 / 启用 单个功能
#   用法: action.sh feature <op> <feature_id>
#   op: uninstall | restore | disable | enable
#   功能文件映射（相对 MODDIR，用 | 分隔文件/目录；# 后为常驻进程名）
#   状态文件: scripts/feature_state.conf  每行 feature_id=enabled|disabled|uninstalled
#   备份目录: scripts/.deploy_backup/<feature_id>/
# ─────────────────────────────────────────────────────────────
# 温控四档快捷入口：action.sh thermal [eco|balance|perf|max]
case "${1:-}" in
    thermal)
        sh "$MODDIR/scripts/thermal/mvt_thermal.sh" profile ${2:-} 2>/dev/null || \
            grep '^thermal_profile=' "$MODDIR/scripts/thermal/thermal_config_mvt.conf" 2>/dev/null
        exit 0
        ;;
esac

FEATURE_MAP="nexus-core:nexus-core|applist.conf|ebpf|bin#nexus-core scene:scripts/scene|scripts/scene/scene_backup#scene_sync mvt:scripts/thermal/mvt_thermal.sh|scripts/thermal/thermal_config_mvt.conf|scripts/thermal#mvt_thermal nexus-cache:nexus-cache|scripts/cache_config.conf#nexus-cache dex2oat:scripts/dex2oat vulkan:scripts/vulkan webui:webroot"
FEATURE_NAME="nexus-core:线程调度 nexus-core scene:Scene 调度 mvt:动态温控 MVT nexus-cache:缓存感知 ALKitro dex2oat:dex2oat 微调 vulkan:Vulkan 渲染 webui:WebUI 界面"

feature_ops() {
    local op="$1" fid="$2"
    local FSTATE="$MODDIR/scripts/feature_state.conf"
    local BAK="$MODDIR/scripts/.deploy_backup/$fid"
    # 解析该功能的文件与进程
    local entry="" ffiles="" fproc=""
    for e in $FEATURE_MAP; do
        if [ "${e%%:*}" = "$fid" ]; then entry="$e"; break; fi
    done
    if [ -z "$entry" ]; then echo "ERROR: 未知功能 $fid"; return 1; fi
    local body="${entry#*:}"
    fproc="${body#*#}"; [ "$fproc" = "$body" ] && fproc=""
    ffiles="${body%%#*}"

    set_state() {
        mkdir -p "$(dirname "$FSTATE")"
        if [ -f "$FSTATE" ] && grep -q "^${fid}=" "$FSTATE" 2>/dev/null; then
            sed -i "s#^${fid}=.*#${fid}=$1#" "$FSTATE"
        else
            echo "$fid=$1" >> "$FSTATE"
        fi
    }
    kill_proc() {
        [ -z "$1" ] && return 0
        pkill -f "$1" 2>/dev/null || true
    }

    case "$op" in
        list)
            for e in $FEATURE_MAP; do
                local id="${e%%:*}"
                local st=$(grep "^${id}=" "$FSTATE" 2>/dev/null | head -n1 | cut -d'=' -f2)
                [ -z "$st" ] && st="enabled"
                echo "${id}=${st}"
            done
            return 0
            ;;
        disable)
            set_state "disabled"
            kill_proc "$fproc"
            echo "OK: $fid 已禁用（进程已停止，重启模块确保彻底生效）"
            ;;
        enable)
            set_state "enabled"
            echo "OK: $fid 已启用（状态已写入，重启模块以启动引擎）"
            ;;
        uninstall)
            # 删除功能文件
            IFS='|'
            for f in $ffiles; do
                IFS=' '
                [ -e "$MODDIR/$f" ] && rm -rf "$MODDIR/$f"
            done
            IFS=' '
            set_state "uninstalled"
            kill_proc "$fproc"
            echo "OK: $fid 已卸载（文件已删除，重启模块以彻底生效）"
            ;;
        restore)
            # 从备份还原文件
            if [ ! -d "$BAK" ]; then echo "ERROR: 无备份可还原 ($BAK)"; return 1; fi
            IFS='|'
            for f in $ffiles; do
                IFS=' '
                local base="${f##*/}"
                if [ -e "$BAK/$base" ]; then
                    cp -a "$BAK/$base" "$MODDIR/$f" 2>/dev/null || true
                fi
            done
            IFS=' '
            set_state "enabled"
            echo "OK: $fid 已还原（来自模块内置备份，重启模块以生效）"
            ;;
        *)
            echo "ERROR: 未知操作 $op"; return 1 ;;
    esac
}

# ── 模块功能管理子命令优先处理（必须位于任何副作用/交互逻辑之前）──
# 调用如: action.sh feature <op> <id>
# 避免后续 am start / sleep 等阻塞使 WebUI exec 超时导致功能操作未执行。
if [ "$1" = "feature" ]; then
    shift
    feature_ops "$@"
    exit $?
fi

# ── reload 子命令：仅热重载对应功能配置，禁止触发任何文件管理器跳转 ──
# 用法: action.sh reload [appopt|scene|nexus-core|all]
# WebUI 在保存配置后调用；模块侧多为配置文件热加载（写文件即生效），
# 此分支仅向对应守护进程发送 SIGHUP 触发重载，或直接返回 OK，绝不 am start。
if [ "$1" = "reload" ]; then
    target="${2:-all}"
    case "$target" in
        appopt)
            pkill -HUP -f "appopt" 2>/dev/null
            echo "OK: appopt 配置已重载"
            ;;
        scene)
            pkill -HUP -f "scene" 2>/dev/null
            echo "OK: scene 配置已重载"
            ;;
        nexus-cache)
            pkill -HUP -f "nexus-cache" 2>/dev/null
            echo "OK: nexus-cache 配置已重载"
            ;;
        *)
            echo "OK: 配置已写入，模块将自动热加载"
            ;;
    esac
    exit 0
fi

CONFIG_FILE="$MODDIR/applist.conf"
MODULE_ID="LuciferNexus"
MODULE_DIR="/data/adb/modules/$MODULE_ID"

if [ ! -f "$CONFIG_FILE" ]; then
    echo "错误: 配置文件不存在"
    echo "路径: $CONFIG_FILE"
    CONFIG_FILE="$MODULE_DIR/applist.conf"
fi

CONFIG_DIR=$(dirname "$CONFIG_FILE")

echo "正在跳转到配置文件目录..."
echo "配置文件路径: $CONFIG_FILE"
echo "模块目录: $MODULE_DIR"
echo ""

# 依次尝试已安装的文件管理器打开配置目录（成功即止，避免连续弹出多个）
# 候选顺序：MT管理器(各渠道包名) → MiXplorer → ES文件浏览器 → 系统通用文件浏览兜底
CONFIG_OPENED="0"
for entry in \
  "bin.mt.plus.canary/bin.mt.plus.Main" \
  "bin.mt.plus/bin.mt.plus.Main" \
  "com.bin.mt.plus/com.bin.mt.plus.Main" \
  "com.mixplorer/com.mixplorer.activities.BrowseActivity" \
  "com.estrongs.android.pop/com.estrongs.android.pop.view.MyMainActivity"; do
  if am start -n "$entry" -d "file://$CONFIG_DIR" >/dev/null 2>&1; then
    CONFIG_OPENED="1"
    break
  fi
done
# 兜底：无任何文件管理器时，用系统通用文件浏览意图打开
if [ "$CONFIG_OPENED" != "1" ]; then
  am start -a android.intent.action.VIEW -d "file://$CONFIG_DIR" -t "resource/folder" >/dev/null 2>&1
fi

echo ""
echo "配置文件: applist.conf"
echo ""
echo "配置格式说明:"
echo "  进程名=CPU核心范围"
echo "  进程名{线程名}=CPU核心范围"
echo ""
echo "示例:"
echo "  com.tencent.mm=0-4"
echo "  com.tencent.mm{RenderThread}=4-7"
echo "  surfaceflinger=0-7"
echo ""
echo "提示: 如果无法跳转，请手动使用文件管理器打开:"
echo "$CONFIG_DIR"
echo ""
echo "配置完成后请重启手机使配置生效"
