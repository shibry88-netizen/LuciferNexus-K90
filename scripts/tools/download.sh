#!/system/bin/sh
# ============================================================
# 云端配置下载脚本（由 WebUI 调用，已移入 scripts/tools/）
# 用法: sh download.sh <URL_base64> <目标文件>
# 功能: 接收 base64 编码的 URL（避免 & 等特殊字符被 shell 截断），
#       自动探测 curl/wget/toybox wget，下载到临时文件后
#       复制到目标文件，避免目标目录写入失败。
# 输出: 成功 "OK"；失败 "FAIL:<退出码>:<工具>"
# ============================================================

B64="$1"
DEST="$2"

[ -z "$B64" ] || [ -z "$DEST" ] && { echo "FAIL:ARGS:none"; exit 0; }

URL=$(echo "$B64" | base64 -d 2>/dev/null)
[ -z "$URL" ] && URL=$(printf '%s' "$B64" | base64 -d 2>/dev/null)
[ -z "$URL" ] && { echo "FAIL:URLDECODE:none"; exit 0; }

# 与 cloudShellGet 一致：优先 $TMPDIR（设备通常设置），兜底 /tmp
TMPF="${TMPDIR:-/tmp}/cloud_dl.tmp"
rm -f "$TMPF"

TOOL="none"
if command -v curl >/dev/null 2>&1; then
    TOOL="curl"
    curl -sk -o "$TMPF" "$URL" 2>&1
elif command -v wget >/dev/null 2>&1; then
    TOOL="wget"
    wget --no-check-certificate -q -O "$TMPF" "$URL" 2>&1
elif command -v toybox >/dev/null 2>&1; then
    TOOL="toybox"
    toybox wget -q -O "$TMPF" "$URL" 2>&1
else
    echo "NO_TOOL"
    exit 0
fi

CODE=$?
if [ "$CODE" -eq 0 ] && [ -s "$TMPF" ]; then
    # 目标目录不存在则创建
    D="${DEST%/*}"
    [ -n "$D" ] && mkdir -p "$D" 2>/dev/null
    if cp -f "$TMPF" "$DEST" 2>/dev/null; then
        echo "OK"
    else
        echo "FAIL:CP:$CODE"
    fi
    rm -f "$TMPF"
else
    echo "FAIL:$CODE:$TOOL"
    rm -f "$TMPF"
fi

exit 0
