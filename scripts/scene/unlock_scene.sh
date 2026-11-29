#!/system/bin/sh
# ============================================================
# LOVE 模块 - Scene调度配置文件解锁脚本
# 功能: 解除Scene配置文件的chattr +i锁定并设置正确权限
# ============================================================

export PATH="${PATH}:/data/adb/magisk:/data/adb/ksu/bin:/data/adb/ap/bin"
export TZ="Asia/Shanghai"

# 路径初始化
SCENE_DIRS="/data/user/0/com.omarea.vtools/files /data/user_de/0/com.omarea.vtools/files /data/data/com.omarea.vtools/files"

# 获取 Scene UID
get_scene_uid() {
    local uid=""
    uid=$(grep -m 1 "^com.omarea.vtools " /data/system/packages.list 2>/dev/null | cut -d' ' -f2)
    if [ -z "$uid" ]; then
        uid=$(cmd package list package -U com.omarea.vtools 2>/dev/null | grep -Eo "uid:[0-9]+" | cut -d: -f2 | head -1)
    fi
    if [ -z "$uid" ]; then
        uid=$(dumpsys package com.omarea.vtools 2>/dev/null | grep -m 1 "userId=" | cut -d= -f2)
    fi
    echo "$uid"
}

# 解锁单个目录
unlock_dir() {
    local dir="$1"
    local uid="$2"
    [ -d "$dir" ] || return
    
    echo "  解锁目录: $dir"
    
    # 设置目录权限
    chmod 755 "$dir" 2>/dev/null
    [ -n "$uid" ] && chown "$uid:$uid" "$dir" 2>/dev/null
    
    # 逐个文件设置权限和所有权
    for f in "$dir"/*; do
        [ -f "$f" ] || continue
        chmod 644 "$f" 2>/dev/null
        [ -n "$uid" ] && chown "$uid:$uid" "$f" 2>/dev/null
    done
    
    echo "  [OK] 所有文件权限已设置"
}

# 主程序
main() {
    echo "=========================================="
    echo "  Scene调度 配置文件解锁"
    echo "=========================================="
    echo ""
    
    # 获取 Scene UID
    local uid=$(get_scene_uid)
    echo "  Scene UID: ${uid:-未获取到}"
    echo ""
    
    local found=0
    
    for dir in $SCENE_DIRS; do
        if [ -d "$dir" ]; then
            found=1
            echo "  发现目录: $dir"
            echo "  文件数量: $(ls -1 "$dir"/*.json 2>/dev/null | wc -l)"
            unlock_dir "$dir" "$uid"
            echo ""
        fi
    done
    
    if [ "$found" -eq 0 ]; then
        echo "  [错误] 未找到 Scene 配置目录"
        echo "  尝试的路径:"
        for dir in $SCENE_DIRS; do
            echo "    $dir"
        done
        echo "=========================================="
        return 1
    fi
    
    echo "=========================================="
    echo "  解锁完成! 现在可以修改或删除 Scene 配置文件"
    echo "=========================================="
}

# 执行
main
