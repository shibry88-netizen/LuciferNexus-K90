#!/system/bin/sh
# ============================================================
# LOVE 8Gen3 v2.0 Scene 工具函数
# ============================================================

# 环境初始化
export PATH="${PATH}:/data/adb/magisk:/data/adb/ksu/bin:/data/adb/ap/bin"
export TZ="Asia/Shanghai"

if command -v busybox >/dev/null 2>&1; then
    awk() { busybox awk "$@"; }
    sed() { busybox sed "$@"; }
    chattr() { busybox chattr "$@"; }
    grep() { busybox grep "$@"; }
fi

# 识别核心规格 (如 1+3+2+2、2+3+2+1、4+3+1)
Architect=""
if [ -d "/sys/devices/system/cpu/cpufreq" ]; then
    Architect=$(wc -w /sys/devices/system/cpu/cpufreq/*/related_cpus 2>/dev/null | \
        sed -E 's/^[[:space:]]+//g;/total/d;s/(^[0-9]+)([[:space:]].*)/\1/g' | \
        sed ':a;$!N;s/\n/+/g;ta;s/+$//g' 2>/dev/null)
fi

[ -z "$Architect" ] && echo "- 警告: 无法识别核心架构" || true

# 检测 6 核版 8Gen3 (1+2+2+1)
# 标准 8Gen3 为 8 核(0-7)；6核版 1+2+2+1 为 0-5 共 6 个核心
# 返回 0 表示是 6 核 8gen3，非 0 表示否
is_6core_8gen3() {
    # 先确认是 8gen3 (sm8650 + pineapple)
    local soc_model=$(_soc_model_get)
    local soc_platform=$(_soc_platform_get)
    [ "$soc_model" = "sm8650" ] && [ "$soc_platform" = "pineapple" ] || return 1

    local _cpu_max=0 _cpu_count=0 _c
    if [ -r /sys/devices/system/cpu/possible ]; then
        _cpu_max=$(awk -F'-' '{print $NF}' /sys/devices/system/cpu/possible 2>/dev/null)
        _cpu_count=$(awk -F'-' '{n=$NF-$1+1; print n}' /sys/devices/system/cpu/possible 2>/dev/null)
    fi
    [ "$_cpu_max" = "5" ] && [ "$_cpu_count" = "6" ] && return 0
    return 1
}

# 处理器识别
_soc_model_get() {
    getprop "ro.soc.model" 2>/dev/null | tr '[A-Z]' '[a-z]'
}

_soc_platform_get() {
    getprop "ro.board.platform" 2>/dev/null | tr '[A-Z]' '[a-z]'
}

_soc_get_machine_name() {
    tr '[A-Z]' '[a-z]' < "/sys/devices/soc0/machine" 2>/dev/null || echo ""
}

_get_maxfreq() {
    cat "/sys/devices/system/cpu/cpu$1/cpufreq/cpuinfo_max_freq" 2>/dev/null || echo "0"
}

# 根据架构和处理器型号返回SOC名称
_soc_name_info() {
    case "$Architect" in
        1+3+2+2|2+3+2+1)
            local soc_model=$(_soc_model_get)
            local soc_platform=$(_soc_platform_get)
            if [ "$soc_model" = "sm8650" ] && [ "$soc_platform" = "pineapple" ]; then
                echo "8gen3"
            elif [ "$soc_model" = "sm8550" ] && [ "$soc_platform" = "kalama" ]; then
                echo "8gen2"
            elif [ "$soc_model" = "sm8475" ] && [ "$soc_platform" = "taro" ]; then
                echo "8gen1"
            fi
            ;;
        4+3+1)
            local soc_model=$(_soc_model_get)
            local soc_platform=$(_soc_platform_get)
            if [ "$soc_model" = "sm8550" ] && [ "$soc_platform" = "kalama" ]; then
                echo "8gen2"
            elif [ "$soc_model" = "sm8475" ] && [ "$soc_platform" = "taro" ]; then
                echo "8gen1"
            fi
            ;;
        *)
            return 0
            ;;
    esac
}

# 获取应用UID
get_package_uid() {
    local pkg="$1" uid=""
    [ -z "$pkg" ] && return

    # 方法1: 从 packages.list 获取（最快）
    if [ -f "/data/system/packages.list" ]; then
        uid=$(grep -m 1 "^$pkg " /data/system/packages.list 2>/dev/null | cut -d' ' -f2)
    fi

    # 方法2: 使用 cmd package（Android 12+）
    if [ -z "$uid" ]; then
        uid=$(cmd package list package -U "$pkg" 2>/dev/null | grep -Eo "uid:[0-9]+" | cut -d: -f2 | head -1)
    fi

    # 方法3: 使用 dumpsys package
    if [ -z "$uid" ]; then
        uid=$(dumpsys package "$pkg" 2>/dev/null | grep -m 1 "userId=" | cut -d= -f2)
    fi

    # 方法4: 检查应用数据目录权限
    if [ -z "$uid" ]; then
        local data_dir="/data/user/0/$pkg"
        if [ -d "$data_dir" ]; then
            uid=$(stat -c '%U' "$data_dir" 2>/dev/null)
            # 如果返回的是用户名，尝试转换为数字
            if [ -n "$uid" ] && ! echo "$uid" | grep -qE '^[0-9]+$'; then
                uid=$(id -u "$uid" 2>/dev/null)
            fi
        fi
    fi

    [ -n "$uid" ] && echo "${uid%%$'\n'*}" || return
}

# 检查Scene版本
Scene_version_code_check() {
    local Scene_version Scene_version_big Scene_version_lite
    local target_check_version target_check_big Scene_version_check_big

    Scene_version=$(dumpsys package com.omarea.vtools 2>/dev/null | \
        grep -m1 -iEo "versionCode=[0-9]{9,12}" | tr -cd '[0-9]')
    target_check_version="$(echo "${1}" | tr -cd '[0-9]')"

    [ -z "$Scene_version" ] || [ -z "$target_check_version" ] && return 0

    # 安全地提取版本号
    Scene_version_big="${Scene_version%??????}"
    if [ -z "$Scene_version_big" ]; then
        Scene_version_big=$(echo "$Scene_version" | awk '{print substr($0, 1, length($0)-6)}')
    fi

    Scene_version_lite="${Scene_version#$Scene_version_big}"
    if [ -z "$Scene_version_lite" ]; then
        Scene_version_lite=$(echo "$Scene_version" | awk -v big="$Scene_version_big" '{print substr($0, length(big)+1)}')
    fi

    target_check_big=${#target_check_version}
    if [ -z "$target_check_big" ] || [ "$target_check_big" = "0" ]; then
        target_check_big=$(echo -n "$target_check_version" | awk '{print length($0)}')
    fi

    Scene_version_check_big=${#Scene_version_big}
    if [ -z "$Scene_version_check_big" ] || [ "$Scene_version_check_big" = "0" ]; then
        Scene_version_check_big=$(echo -n "$Scene_version_big" | awk '{print length($0)}')
    fi

    # 确保变量是数字
    Scene_version_big="${Scene_version_big:-0}"
    Scene_version="${Scene_version:-0}"
    target_check_version="${target_check_version:-0}"
    target_check_big="${target_check_big:-0}"
    Scene_version_check_big="${Scene_version_check_big:-0}"

    if [ "$target_check_big" -le "$Scene_version_check_big" ] && [ "$Scene_version_big" -ge "$target_check_version" ]; then
        echo "- Scene版本: $Scene_version 通过"
    elif [ "$target_check_big" -gt "$Scene_version_check_big" ] && [ "$Scene_version" -ge "$target_check_version" ]; then
        echo "- Scene版本: $Scene_version 通过"
    else
        echo "- 您的Scene版本为: $Scene_version_big"
        echo "- Scene更新日期为: $Scene_version_lite"
        echo "- 版本太低无法安装"
        # 注意: abort函数只在customize.sh中可用
        # 在service.sh中使用exit 1代替
        return 1
    fi
}

# 重启Scene无障碍服务
restart_scene_accessibility() {
    local target="com.omarea.vtools/com.omarea.vtools.AccessibilitySceneMode"
    local pkg="com.omarea.vtools"
    local script_file="/data/user/0/com.omarea.vtools/files/up.sh"
    local current=$(settings get secure enabled_accessibility_services 2>/dev/null | sed 's/null//g')

    am force-stop "$pkg" 2>/dev/null || true

    local new_list=$(echo "$target:$current" | tr ':' '\n' | grep . | sort -u | tr '\n' ':' | sed 's/:$//g')
    settings put secure accessibility_enabled 1 2>/dev/null || true
    settings put secure enabled_accessibility_services "$new_list" 2>/dev/null || true

    if [ -f "${script_file}" ] && [ -x "${script_file}" ]; then
        nohup "${script_file}" >/dev/null 2>&1 &
    fi
}

# 锁定文件
lock_chattr_file() {
    local Target="${1}"
    [ -e "${Target}" ] && chattr +i "${Target}" 2>/dev/null || true
}

# 解锁文件
un_chattr_file() {
    local Target="${1}"
    [ -e "$Target" ] && chattr -R -i -a "${Target}" 2>/dev/null || true
}

# 同步配置文件
sync_scene_config() {
    local target_dir="/data/user/0/com.omarea.vtools/files"
    local source_dir="${1}"
    local uid=$(get_package_uid "com.omarea.vtools")

    if [ -z "$uid" ] || [ ! -d "$source_dir" ]; then
        [ -z "$uid" ] && echo "- 未安装Scene(或者UID不存在)" || echo "- 目标文件夹不存在 $source_dir"
        # 注意: abort函数只在customize.sh中可用
        return 1
    fi

    local file_count="$(ls -1 "$source_dir"/*.json 2>/dev/null | wc -l)"
    if [ -z "${file_count}" ] || [ "${file_count}" = "0" ]; then
        echo "- 文件夹内不存在任何json文件"
        # 注意: abort函数只在customize.sh中可用
        return 1
    fi

    # 先解锁整个目标目录
    echo "- 解锁Scene配置目录..."
    un_chattr_file "${target_dir}"

    for src in "$source_dir"/*.json; do
        [ -f "${src}" ] || continue
        local file="${src##*/}"
        local dst="${target_dir}/${file}"
        echo "- 替换Scene调度文件 ${file}"
        cp -af "${src}" "${dst}" && echo "- 替换成功 ${file}" || echo "- 替换失败"
        chown "$uid:$uid" "${dst}"
        lock_chattr_file "${dst}"
    done

    chown -R "$uid:$uid" "$source_dir" 2>/dev/null
    return 0
}

# 获取处理器名称
Target_SOC_NAME="$(_soc_name_info)"

# 读取 manifest.json 的 version 字段
get_manifest_version() {
    local f="$1"
    [ -f "$f" ] || return 0
    sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$f" 2>/dev/null | head -1
}

# 依据目录内 manifest.json 的 version 识别配置类型 (hp/lp)
#   version 含 HP/GP -> hp
#   version 含 LP    -> lp
#   无法识别        -> 空
detect_config_type() {
    local dir="$1" f="$1/manifest.json"
    [ -f "$f" ] || return 0
    local ver
    ver=$(get_manifest_version "$f")
    [ -z "$ver" ] && return 0
    ver=$(echo "$ver" | tr '[:upper:]' '[:lower:]')
    case "$ver" in
        *hp*|*gp*) echo "hp" ;;
        *lp*)      echo "lp" ;;
        *)         return 0 ;;
    esac
}
