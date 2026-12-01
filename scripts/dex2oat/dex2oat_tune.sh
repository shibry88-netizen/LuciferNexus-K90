#!/system/bin/sh
MODDIR=${0%/*}/../..
LOG_DIR="$MODDIR/log"
LOG_FILE="$LOG_DIR/dex2oat.log"
PROP_FILE="$MODDIR/system.prop"
CONFIG_FILE="$MODDIR/scripts/dex2oat/dex2oat_config.conf"

mkdir -p "$LOG_DIR"

dex2oat_log() {
    local level="${1:-INFO}"
    local msg="$2"
    [ -z "$msg" ] && level="INFO" && msg="$1"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $msg" >> "$LOG_FILE" 2>/dev/null
    local lines=$(wc -l < "$LOG_FILE" 2>/dev/null || echo "0")
    [ "$lines" -gt 500 ] 2>/dev/null && tail -200 "$LOG_FILE" > "${LOG_FILE}.tmp" 2>/dev/null && mv "${LOG_FILE}.tmp" "$LOG_FILE" 2>/dev/null
}

read_config() {
    local key="$1"
    local default="$2"
    if [ -f "$CONFIG_FILE" ]; then
        local value=$(grep "^${key}=" "$CONFIG_FILE" 2>/dev/null | head -1 | cut -d'=' -f2-)
        if [ -n "$value" ]; then
            echo "$value"
            return
        fi
    fi
    echo "$default"
}

get_cpu_arch() {
    local out=""
    for f in /sys/devices/system/cpu/cpufreq/*/related_cpus; do
        [ -f "$f" ] || continue
        local cpus=$(cat "$f" 2>/dev/null)
        [ -z "$cpus" ] && continue
        local count=0
        for token in $(echo "$cpus" | tr ',' ' '); do
            case $token in
                *-*)
                    local start=${token%-*}
                    local end=${token#*-}
                    count=$((count + end - start + 1))
                    ;;
                *)
                    count=$((count + 1))
                    ;;
            esac
        done
        [ "$count" -gt 0 ] && out="${out}+${count}"
    done
    echo "${out#+}"
}

get_cpu_cores() {
    local arch="$1"
    local custom_cores=$(read_config "dex2oat_cpus" "")
    if [ -n "$custom_cores" ]; then
        echo "$custom_cores"
        return
    fi
    case "$arch" in
        4+3+1|4+4) echo "4,5,6,7" ;;
        3+4+1) echo "3,4,5,6,7" ;;
        2+3+2+1) echo "2,3,4,7" ;;
        6+2) echo "3,4,5,6,7" ;;
        *) cat /sys/devices/system/cpu/present 2>/dev/null | tr '-' ',' ;;
    esac
}

get_core_count() {
    local cores="$1"
    echo "$cores" | tr ',' '\n' | wc -l
}

get_mem_gb() {
    local mem_kb=$(grep "MemTotal:" /proc/meminfo 2>/dev/null | awk '{print $2}')
    echo $(( (mem_kb + 524288) / 1024 / 1024 ))
}

get_zram_algorithm() {
    local ZRAM="/sys/block/zram0"
    if [ -f "$ZRAM/comp_algorithm" ]; then
        while IFS= read -r line; do
            for word in $line; do
                case "$word" in
                    \[*\])
                        local found="${word#\[}"
                        echo "${found%\]}"
                        return
                        ;;
                esac
            done
        done < "$ZRAM/comp_algorithm"
    fi
    echo "lzo"
}

generate_dex2oat_props() {
    dex2oat_log "开始生成dex2oat配置..."

    local arch=$(get_cpu_arch)
    local dex2oat_cpus=$(get_cpu_cores "$arch")
    local thread_count=$(get_core_count "$dex2oat_cpus")
    local mem_gb=$(get_mem_gb)
    local zram_algo=$(get_zram_algorithm)

    dex2oat_log "设备信息: 架构=$arch 核心=$dex2oat_cpus 线程=$thread_count 内存=${mem_gb}GB ZRAM=$zram_algo"

    local heap_start heap_min heap_max
    if [ "$mem_gb" -le 6 ]; then
        heap_start="16m"
        heap_min="3m"
        heap_max="12m"
    elif [ "$mem_gb" -le 8 ]; then
        heap_start="24m"
        heap_min="4m"
        heap_max="16m"
    else
        heap_start="32m"
        heap_min="4m"
        heap_max="16m"
    fi

    local odex_size
    if [ "$mem_gb" -le 6 ]; then
        odex_size="157286400"
    elif [ "$mem_gb" -le 8 ]; then
        odex_size="536870912"
    else
        odex_size="2147483647"
    fi

    local stat_interval page_cluster
    case "$zram_algo" in
        lzo|lz4|lz4k|lz4kd)
            stat_interval="10"
            page_cluster="1"
            ;;
        zstd|zstdn*)
            stat_interval="8"
            page_cluster="0"
            ;;
        *)
            stat_interval="20"
            page_cluster="3"
            ;;
    esac

    local vfs_pressure watermark_scale extra_free
    if [ "$mem_gb" -gt 10 ]; then
        vfs_pressure="100"
        watermark_scale="16"
        extra_free="256000"
    elif [ "$mem_gb" -gt 6 ]; then
        vfs_pressure="120"
        watermark_scale="20"
        extra_free="96000"
    elif [ "$mem_gb" -gt 4 ]; then
        vfs_pressure="125"
        watermark_scale="30"
        extra_free="64000"
    else
        vfs_pressure="150"
        watermark_scale="50"
        extra_free="16000"
    fi

    # 读取编译模式配置
    local compile_mode=$(read_config "compile_mode" "speed-profile")

    dex2oat_log "编译模式: $compile_mode"

    # 机型伪装段与本文件共享同一个 system.prop（Magisk 只认模块根目录这个名字）。
    # 重建前先把 spoof 段摘出来，写完再追加回去，避免两个功能互相覆盖。
    local _spoof_seg="${PROP_FILE}.sp"
    : > "$_spoof_seg" 2>/dev/null
    if [ -f "$PROP_FILE" ]; then
        local _ln _in=0
        while IFS= read -r _ln || [ -n "$_ln" ]; do
            case "$_ln" in
                "# >>> spoof >>>") _in=1 ;;
            esac
            [ "$_in" = 1 ] && printf '%s\n' "$_ln" >> "$_spoof_seg" 2>/dev/null
            case "$_ln" in
                "# <<< spoof <<<") _in=0 ;;
            esac
        done < "$PROP_FILE"
    fi

    cat > "$PROP_FILE" << PROPS
# dex2oat编译调整配置 - 由LOVE模块生成
# CPU架构: $arch, 编译核心: $dex2oat_cpus ($thread_count线程)
# 内存: ${mem_gb}GB, ZRAM算法: $zram_algo, 编译模式: $compile_mode

# JVM内存参数
dalvik.vm.heapstartsize=$heap_start
dalvik.vm.heapminfree=$heap_min
dalvik.vm.heapmaxfree=$heap_max
dalvik.vm.jitmaxsize=64m

# 预读取文件大小限制
dalvik.vm.madvise.odexfile.size=$odex_size
dalvik.vm.madvise.vdexfile.size=$odex_size
dalvik.vm.madvise.artfile.size=$odex_size

# 编译过滤器
pm.dexopt.ab-ota=$compile_mode
pm.dexopt.bg-dexopt=$compile_mode
pm.dexopt.boot-after-ota=$compile_mode
pm.dexopt.cmdline=$compile_mode
pm.dexopt.install-fast=verify
pm.dexopt.inactive=verify
pm.dexopt.downgrade_after_inactive_days=15
pm.dexopt.first-boot=verify
pm.dexopt.post-boot=verify
dalvik.vm.dex2oat-filter=$compile_mode

# Profile采样参数
dalvik.vm.ps-min-first-save-ms=10000
dalvik.vm.ps-min-save-period-ms=30000
dalvik.vm.bgdexopt.new-classes-percent=10
dalvik.vm.bgdexopt.new-methods-percent=10

# dex2oat线程配置
dalvik.vm.bg-dex2oat-threads=$thread_count
dalvik.vm.boot-dex2oat-threads=$thread_count
dalvik.vm.dex2oat-threads=$thread_count
dalvik.vm.background-dex2oat-threads=$thread_count
dalvik.vm.image-dex2oat-threads=$thread_count
persist.dalvik.vm.dex2oat-threads=$thread_count
ro.sys.fw.dex2oat_thread_count=$thread_count
system_perf_init.bg-dex2oat-threads=$thread_count
system_perf_init.boot-dex2oat-threads=$thread_count
system_perf_init.dex2oat-threads=$thread_count

# dex2oat CPU核心绑定
dalvik.vm.background-dex2oat-cpu-set=$dex2oat_cpus
dalvik.vm.boot-dex2oat-cpu-set=$dex2oat_cpus
dalvik.vm.default-dex2oat-cpu-set=$dex2oat_cpus
dalvik.vm.dex2oat-cpu-set=$dex2oat_cpus
dalvik.vm.image-dex2oat-cpu-set=$dex2oat_cpus

# VM内存优化（说明：vm.* 为内核 sysctl 参数，resetprop 无法直接设置，
# 由 apply_sysctl() 在运行时写入 /proc/sys/vm/*，见下方 sys.vm 文件持久化）
PROPS

    # 追加回机型伪装段
    if [ -s "$_spoof_seg" ]; then
        printf '\n' >> "$PROP_FILE"
        cat "$_spoof_seg" >> "$PROP_FILE"
    fi
    rm -f "$_spoof_seg" 2>/dev/null

    # 生成内核 sysctl 持久化文件（供开机/服务重应用，避免重启后 VM 参数丢失）
    local SYSVM_FILE="$MODDIR/system/etc/sys.vm"
    mkdir -p "$MODDIR/system/etc" 2>/dev/null
    {
        echo "# LOVE dex2oat VM 内核参数（由 dex2oat_tune.sh 生成，apply_sysctl 应用）"
        echo "vm.stat_interval=$stat_interval"
        echo "vm.page-cluster=$page_cluster"
        echo "vm.vfs_cache_pressure=$vfs_pressure"
        echo "vm.watermark_scale_factor=$watermark_scale"
        echo "vm.extra_free_kbytes=$extra_free"
        echo "vm.swap_ratio_enable=0"
        echo "vm.oom_kill_allocating_task=0"
        echo "vm.oom_dump_task=0"
        echo "vm.compact_unevictable_allowed=0"
        echo "vm.overcommit_ratio=30"
        echo "vm.overcommit_memory=0"
        echo "vm.panic_on_oom=0"
        echo "vm.dirty_background_ratio=10"
        echo "vm.dirty_ratio=20"
        echo "vm.dirty_expire_centisecs=3000"
        echo "vm.dirty_writeback_centisecs=500"
    } > "$SYSVM_FILE" 2>/dev/null

    dex2oat_log "已生成dex2oat配置: 架构=$arch 核心=$dex2oat_cpus 内存=${mem_gb}GB (sys.vm=$SYSVM_FILE)"
}

# 写入内核 sysctl 参数（参考 dex2oat微调v13 的 set_value）
# 说明：vm.* 是内核参数而非 Android 属性，resetprop 无法直接设置，
# 必须通过 /proc/sys 写入才能真正生效。
set_sys_value() {
    local value="$1"
    local path="$2"
    [ -f "$path" ] || return 0
    chmod a+w "$path" 2>/dev/null
    echo "$value" > "$path" 2>/dev/null
}

# 应用 VM 内存调优（内核参数，按内存档位调整）
apply_sysctl() {
    dex2oat_log "开始应用 VM 内核参数..."

    local mem_gb=$(get_mem_gb)

    # 按 ZRAM 算法调整统计/预读（与参考模块 vm.sh 一致）
    local zram_algo=$(get_zram_algorithm)
    case "$zram_algo" in
        lzo|lz4|lz4k|lz4kd)
            set_sys_value '10' /proc/sys/vm/stat_interval
            set_sys_value '1'  /proc/sys/vm/page-cluster
            ;;
        zstd|zstdn*)
            set_sys_value '8'  /proc/sys/vm/stat_interval
            set_sys_value '0'  /proc/sys/vm/page-cluster
            ;;
        deflate|lzo-rle)
            set_sys_value '20' /proc/sys/vm/stat_interval
            set_sys_value '3'  /proc/sys/vm/page-cluster
            ;;
        *)
            set_sys_value '20' /proc/sys/vm/stat_interval
            set_sys_value '3'  /proc/sys/vm/page-cluster
            ;;
    esac

    # 缓存回收压力 & 水位线（与参考模块 per-mem 分支一致）
    local vfs_pressure watermark_scale
    if [ "$mem_gb" -gt 10 ]; then
        vfs_pressure="100"; watermark_scale="16"
    elif [ "$mem_gb" -gt 6 ]; then
        vfs_pressure="120"; watermark_scale="20"
    elif [ "$mem_gb" -gt 4 ]; then
        vfs_pressure="125"; watermark_scale="30"
    else
        vfs_pressure="150"; watermark_scale="50"
    fi
    set_sys_value "$vfs_pressure"     /proc/sys/vm/vfs_cache_pressure
    set_sys_value "$watermark_scale"  /proc/sys/vm/watermark_scale_factor

    # extra_free_kbytes：保持编译时有充足空闲内存，减少卡顿
    local efk
    if [ "$mem_gb" -gt 10 ]; then
        efk="256000"
    elif [ "$mem_gb" -gt 6 ]; then
        efk="96000"
    elif [ "$mem_gb" -gt 4 ]; then
        efk="64000"
    else
        efk="16000"
    fi
    set_sys_value "$efk" /proc/sys/vm/extra_free_kbytes

    # min_free_kbytes：避免编译大应用时内存紧张触发 OOM/回收抖动
    local mfk
    case "$efk" in
        256000) mfk="98304" ;;
        96000)  mfk="65536" ;;
        64000)  mfk="49152" ;;
        *)      mfk="32768" ;;
    esac
    set_sys_value "$mfk" /proc/sys/vm/min_free_kbytes

    # 其他 VM 参数（与参考模块 other_vm 一致）
    set_sys_value '0' /proc/sys/vm/swap_ratio_enable
    set_sys_value '0' /proc/sys/vm/oom_kill_allocating_task
    set_sys_value '0' /proc/sys/vm/oom_dump_task
    set_sys_value '0' /proc/sys/vm/compact_unevictable_allowed
    set_sys_value '30' /proc/sys/vm/overcommit_ratio
    set_sys_value '0' /proc/sys/vm/overcommit_memory
    set_sys_value '0' /proc/sys/vm/panic_on_oom
    # 脏页回写（dirty_ratio 不宜过高，避免编译期大量写入阻塞）
    set_sys_value '10' /proc/sys/vm/dirty_background_ratio
    set_sys_value '20' /proc/sys/vm/dirty_ratio
    set_sys_value '3000' /proc/sys/vm/dirty_expire_centisecs
    set_sys_value '500'  /proc/sys/vm/dirty_writeback_centisecs

    dex2oat_log "VM 内核参数已应用 (内存=${mem_gb}GB)"
}

apply_dex2oat_props() {
    dex2oat_log "开始应用dex2oat属性..."

    if [ -f "$PROP_FILE" ]; then
        local prop_count=$(grep -v "^#" "$PROP_FILE" 2>/dev/null | grep -v "^$" | grep -v "^!" | wc -l)
        dex2oat_log "配置文件: $PROP_FILE ($prop_count 个属性)"

        resetprop --file "$PROP_FILE" 2>/dev/null
        local result=$?

        if [ $result -eq 0 ]; then
            dex2oat_log "INFO dex2oat属性已成功应用"
        else
            dex2oat_log "ERROR resetprop执行失败"
        fi

        # vm.* 是内核参数，resetprop 无法直接设置，需单独写 /proc/sys
        apply_sysctl

        if [ $result -eq 0 ]; then
            echo "1"
        else
            echo "0"
        fi
    else
        dex2oat_log "ERROR system.prop不存在: $PROP_FILE"
        echo "0"
    fi
}

get_dex2oat_status() {
    local arch=$(get_cpu_arch)
    local default_cores=$(get_cpu_cores "$arch")
    local custom_cores=$(read_config "dex2oat_cpus" "")
    local active_cores="${custom_cores:-$default_cores}"
    local thread_count=$(get_core_count "$active_cores")
    local mem_gb=$(get_mem_gb)

    local running="0"
    local pid=""
    # 精确匹配dex2oat64/dex2oat32编译进程
    pid=$(pgrep -x "dex2oat64" 2>/dev/null || pgrep -x "dex2oat32" 2>/dev/null)
    [ -n "$pid" ] && running="1" && pid=$(echo "$pid" | head -1)

    printf '{"ok":true,"arch":"%s","cores":"%s","threads":%s,"mem":"%sGB","running":"%s","pid":"%s","custom":"%s"}' \
        "$arch" "$active_cores" "$thread_count" "$mem_gb" "$running" "${pid:-0}" "${custom_cores:-}"
}

get_available_cores() {
    local present=$(cat /sys/devices/system/cpu/present 2>/dev/null)
    echo "$present"
}

get_compile_progress() {
    local running="0"
    local pid=$(pgrep -f "dex2oat" 2>/dev/null | head -1)
    [ -n "$pid" ] && running="1"

    local dex2oat_count=$(pgrep -c "dex2oat" 2>/dev/null || echo "0")

    printf '{"running":"%s","pid":"%s","count":"%s"}' "$running" "${pid:-0}" "$dex2oat_count"
}

case "${1:-}" in
    generate)
        generate_dex2oat_props
        echo "1"
        ;;
    apply)
        apply_dex2oat_props
        ;;
    status)
        get_dex2oat_status
        ;;
    cores)
        get_available_cores
        ;;
    progress)
        get_compile_progress
        ;;
    sysvm)
        apply_sysctl
        ;;
    *)
        echo "Usage: $0 {generate|apply|status|cores|progress|sysvm}"
        ;;
esac
