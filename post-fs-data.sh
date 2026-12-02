#!/system/bin/sh
# ─────────────────────────────────────────────────────────────
# post-fs-data：在 zygote 启动之前执行
#
# 为什么必须在这一阶段：
#   Build.MODEL / Build.DEVICE 等字段由 zygote 在启动时从系统属性读取，
#   并缓存为静态 final。之后无论怎么 resetprop，已启动的 App 进程
#   读到的仍是开机时的旧值 —— 这就是"运行期伪装永远不生效"的根因。
#   Magisk / KernelSU 会在本阶段把模块根目录的 system.prop
#   用 resetprop 写进属性区，因此只要在此时让 spoof 段就位即可。
#
# 本脚本负责：按外置配置，同步 system.prop 里的 spoof 标记段。
# 该文件与 dex2oat 调优共享，所以只动 "# >>> spoof >>>" 段，其余原样保留。
# ─────────────────────────────────────────────────────────────
MODDIR=${0%/*}
[ -f "$MODDIR/module.prop" ] || exit 0

CONF="/data/adb/LuciferNexus/config/game_fps.conf"
SPOOF="0"
MODE="global"
if [ -f "$CONF" ]; then
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in
            fps_spoof=*) SPOOF="${ln#*=}" ;;
            spoof_mode=*) MODE="${ln#*=}" ;;
        esac
    done < "$CONF"
fi

# 只取首字符，避开 CR / 空格干扰（零外部命令）
FIRST="${SPOOF%"${SPOOF#?}"}"
[ "$FIRST" = "1" ] || SPOOF="0"

# v5.7.0 起移除 per-app（Zygisk 注入会被检测到匿名可执行映射），
# 一律按整机处理。旧配置里残留的 spoof_mode=app 不再生效。
[ -n "$MODE" ] || MODE="global"

# 优先用 WebUI 按模板生成的外置属性文件；升级/首次安装时回退模块内示例
SRC="/data/adb/LuciferNexus/config/spoof.prop"
[ -f "$SRC" ] || SRC="$MODDIR/scripts/game/spoof.prop"
DST="$MODDIR/system.prop"
TMP="${DST}.pfstmp"
[ -f "$SRC" ] || exit 0

# 摘出非 spoof 段
: > "$TMP" 2>/dev/null || exit 0
if [ -f "$DST" ]; then
    INSIDE=0
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in
            "# >>> spoof >>>") INSIDE=1; continue ;;
            "# <<< spoof <<<") INSIDE=0; continue ;;
        esac
        [ "$INSIDE" = 0 ] && printf '%s\n' "$ln" >> "$TMP" 2>/dev/null
    done < "$DST"
fi

if [ "$SPOOF" = "1" ]; then
    {
        echo "# >>> spoof >>>"
        cat "$SRC"
        echo "# <<< spoof <<<"
    } >> "$TMP" 2>/dev/null
    mv -f "$TMP" "$DST" 2>/dev/null
else
    # 关闭状态：没有其他有效属性就删文件，避免 dex2oat 误判
    KEEP=0
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in
            ''|'#'*) continue ;;
            *=*) KEEP=1 ;;
        esac
    done < "$TMP"
    if [ "$KEEP" = "1" ]; then
        mv -f "$TMP" "$DST" 2>/dev/null
    else
        rm -f "$TMP" "$DST" 2>/dev/null
    fi
fi

exit 0
