#!/system/bin/sh
# ══════════════════════════════════════════════════════════════
#  LuciferNexus — CPU / GPU 定频引擎（freq_ctl）
#
#  设计来源（GitHub 取长补短）：
#   · jun430/g750-boost —— GPU 走 pwrlevel 档位号而非裸频率、频率表降序归一化、
#     与 num_pwrlevels 对齐校验、节点存在性探测（8e5 无 devfreq）、退出恢复原档
#   · nanhe-ovo/nanhe_ovo-module —— 只写真实存在的 OPP（scaling_available_frequencies
#     里挑不超过目标的最高频），标准节点被拒绝时不硬顶
#   · yc9559/uperf —— 频率由用户态接管时，厂商 perfd 会反复改写，必须常驻守护
#
#  与它们的差异：本引擎只做「按档位定频」，不做帧感知动态调速；
#  档位由用户显式选择，游戏只是触发器，避免与系统调度器互相打架。
#
#  子命令：
#    probe                 导出 CPU 簇 / GPU 档位能力
#    status                当前档位与实时频率
#    apply <prof> [lock]   应用档位（lock=1 时 min=max 锁死）
#    restore               恢复系统原始边界
#    guard                 单次守护（偏离期望值才重写，供 watch 循环调用）
#    set <k> <v>           写配置
# ══════════════════════════════════════════════════════════════

SELF="$0"
case "$SELF" in
    /*) ;;
    *) SELF="${PWD:-.}/$SELF" ;;
esac
_HERE="${SELF%/*}"
MODDIR="${_HERE%/scripts/freq}"
_mod_ok() { [ -n "$1" ] && [ -f "$1/module.prop" ]; }
if ! _mod_ok "$MODDIR"; then
    for _c in /data/adb/modules/LuciferNexus /data/adb/modules_update/LuciferNexus "$_HERE/.." "$_HERE/../.."; do
        _mod_ok "$_c" && { MODDIR="$_c"; break; }
    done
fi
_mod_ok "$MODDIR" || MODDIR="/data/adb/modules/LuciferNexus"

DATA_DIR=/data/adb/LuciferNexus
CONF_DIR="$DATA_DIR/config"
STATE_DIR="$DATA_DIR/state"
CONF="$CONF_DIR/game_freq.conf"
ORIG="$STATE_DIR/freq_orig.conf"
CUR="$STATE_DIR/freq_cur.conf"
CAP="$STATE_DIR/freq_cap.conf"
OWNER="$STATE_DIR/freq_owner"
LOG_FILE="$MODDIR/log/freq.log"
SYSFS="${SYSFS:-/sys}"
CPU_ROOT="$SYSFS/devices/system/cpu"

mkdir -p "$CONF_DIR" "$STATE_DIR" "${LOG_FILE%/*}" 2>/dev/null

log() {
    [ -d "${LOG_FILE%/*}" ] || return 0
    printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S' 2>/dev/null)" "$1" >> "$LOG_FILE" 2>/dev/null
}

# ── 配置（纯 shell，无 cut/sed）────────────────────────────────
cfg_get() {
    local k="$1" d="$2" ln v=""
    [ -f "$CONF" ] || { printf '%s' "$d"; return 0; }
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in "$k="*) v="${ln#*=}" ;; esac
    done < "$CONF"
    printf '%s' "${v:-$d}"
}

cfg_set() {
    local k="$1" v="$2" ln tmp="$CONF.tmp" kk vv
    mkdir -p "$CONF_DIR" 2>/dev/null
    : > "$tmp" 2>/dev/null || return 1
    if [ -f "$CONF" ]; then
        while IFS= read -r ln || [ -n "$ln" ]; do
            case "$ln" in "$k="*) continue ;; esac
            [ -n "$ln" ] && printf '%s\n' "$ln" >> "$tmp"
        done < "$CONF"
    fi
    printf '%s=%s\n' "$k" "$v" >> "$tmp"
    mv -f "$tmp" "$CONF" 2>/dev/null
}

# ── 温控上限（mvt_thermal 投递）────────────────────────────────
# 语义：温控是安全天花板，用户档位是性能意图，实际生效取两者较小值。
# 这样既不会让定频突破温度保护，也不会让温控把用户选的档位悄悄改掉。
cap_get() {  # $1=键  $2=默认
    [ -f "$CAP" ] || { printf '%s' "$2"; return 0; }
    local ln v=""
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in "$1="*) v="${ln#*=}" ;; esac
    done < "$CAP"
    case "$v" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$v" ;; esac
}

cap_min() {  # $1=档位百分比  $2=cap 键
    local want="$1" cap
    cap=$(cap_get "$2" 100)
    if [ "$cap" -ge 1 ] 2>/dev/null && [ "$cap" -lt "$want" ] 2>/dev/null; then
        printf '%s' "$cap"
    else
        printf '%s' "$want"
    fi
}

# ── 档位定义 ───────────────────────────────────────────────────
# prime = 最高频那簇（8 Elite 是 2×4.32G，不是小核）；perf = 其余簇
# 8 Elite 无小核，若沿用「第一簇=小核」的旧假设会把 4.32G 砍到 55%。
prof_prime_pct() {
    case "$1" in
        eco)     echo 55 ;;
        balance) echo 75 ;;
        perf)    echo 90 ;;
        max)     echo 100 ;;
        *)       echo 90 ;;
    esac
}
prof_perf_pct() {
    case "$1" in
        eco)     echo 50 ;;
        balance) echo 70 ;;
        perf)    echo 88 ;;
        max)     echo 100 ;;
        *)       echo 88 ;;
    esac
}
prof_gpu_pct() {
    case "$1" in
        eco)     echo 40 ;;
        balance) echo 65 ;;
        perf)    echo 85 ;;
        max)     echo 100 ;;
        *)       echo 85 ;;
    esac
}
prof_name() {
    case "$1" in
        eco)     echo "省电" ;;
        balance) echo "平衡" ;;
        perf)    echo "性能" ;;
        max)     echo "极致" ;;
        *)       echo "性能" ;;
    esac
}

# ── 频率工具 ───────────────────────────────────────────────────
# 把 "384000 518400 ..." 归一化成降序，去非数字
freq_norm() {
    local x out=""
    for x in $1; do
        case "$x" in ''|*[!0-9]*) continue ;; esac
        out="$out $x"
    done
    # 纯 shell 插入排序（簇内 OPP 一般 < 30 个，开销可忽略）
    local a b
    [ -n "$out" ] || { printf ''; return 0; }
    local sorted=""
    for a in $out; do
        local placed=""
        local inserted=0
        for b in $sorted; do
            if [ "$inserted" = "0" ] && [ "$a" -gt "$b" ] 2>/dev/null; then
                placed="$placed $a"
                inserted=1
            fi
            placed="$placed $b"
        done
        [ "$inserted" = "0" ] && placed="$placed $a"
        sorted="$placed"
    done
    printf '%s' "${sorted# }"
}

# 取 <= target 的最高频（target 不在表里时避免写非法 OPP）
freq_le() {
    local list="$1" target="$2" f best=0
    for f in $list; do
        [ "$f" -le "$target" ] 2>/dev/null || continue
        [ "$f" -gt "$best" ] 2>/dev/null && best=$f
    done
    [ "$best" -gt 0 ] || best="$target"
    printf '%s' "$best"
}

# 簇角色：按 cpuinfo_max_freq 最大的那一簇视为 prime（8 Elite 的 4.32G 双核）
# 输出 prime 簇的 policy 序号；其余簇按 perf 处理
cluster_roles() {
    local pol mx best=-1 best_pol="" idx=0
    for pol in "$CPU_ROOT"/cpufreq/policy*; do
        [ -d "$pol" ] || continue
        mx=$(cat "$pol/cpuinfo_max_freq" 2>/dev/null)
        case "$mx" in ''|*[!0-9]*) idx=$((idx+1)); continue ;; esac
        if [ "$mx" -gt "$best" ] 2>/dev/null; then best=$mx; best_pol=$idx; fi
        idx=$((idx+1))
    done
    printf '%s' "$best_pol"
}

# ── GPU 能力探测 ───────────────────────────────────────────────
# 输出：GP_CLASS / GP_DF / GP_NUM / GP_FREQS（降序 Hz）/ GP_SRC
gpu_probe() {
    GP_CLASS=""; GP_DF=""; GP_NUM=0; GP_FREQS=""; GP_SRC=none
    local c
    for c in "$SYSFS"/class/kgsl/kgsl-3d0 "$SYSFS"/class/kgsl/kgsl-* "$SYSFS"/devices/platform/*/kgsl/kgsl-*; do
        [ -d "$c" ] || continue
        [ -f "$c/num_pwrlevels" ] || [ -f "$c/devfreq/available_frequencies" ] || continue
        GP_CLASS="$c"; break
    done
    # devfreq 目录可能独立于 class 节点
    for c in "$GP_CLASS"/devfreq "$SYSFS"/class/devfreq/*gpu* "$SYSFS"/class/devfreq/*.gpu; do
        [ -d "$c" ] && { GP_DF="$c"; break; }
    done
    [ -f "$GP_CLASS/num_pwrlevels" ] && GP_NUM=$(cat "$GP_CLASS/num_pwrlevels" 2>/dev/null)
    case "$GP_NUM" in ''|*[!0-9]*) GP_NUM=0 ;; esac

    local raw=""
    [ -n "$GP_DF" ] && raw=$(cat "$GP_DF/available_frequencies" 2>/dev/null)
    [ -z "$raw" ] && [ -n "$GP_CLASS" ] && raw=$(cat "$GP_CLASS/available_frequencies" 2>/dev/null)
    [ -z "$raw" ] && [ -n "$GP_DF" ] && raw=$(cat "$GP_DF/freq_table" 2>/dev/null)
    if [ -n "$raw" ]; then
        local first
        first="${raw%% *}"
        case "$first" in
            ''|*[!0-9]*) raw="" ;;
        esac
        # 单位归一：< 100000 视为 MHz
        if [ -n "$raw" ] && [ "$first" -lt 100000 ] 2>/dev/null; then
            local x o=""
            for x in $raw; do
                case "$x" in ''|*[!0-9]*) continue ;; esac
                o="$o $((x * 1000000))"
            done
            raw="$o"
        fi
        [ -n "$raw" ] && { GP_FREQS=$(freq_norm "$raw"); GP_SRC=freq; }
    fi
    [ -z "$GP_FREQS" ] && [ "$GP_NUM" -gt 0 ] && GP_SRC=level
    [ -n "$GP_SRC" ] && [ "$GP_SRC" != "none" ] || GP_SRC=none
}

# 目标百分比 → pwrlevel 档位号（0=最高）
gpu_level_of_pct() {
    local pct="$1"
    [ "$GP_NUM" -gt 1 ] 2>/dev/null || { printf '0'; return 0; }
    local lvl=$(( (100 - pct) * (GP_NUM - 1) / 100 ))
    [ "$lvl" -lt 0 ] && lvl=0
    [ "$lvl" -ge "$GP_NUM" ] && lvl=$((GP_NUM - 1))
    printf '%s' "$lvl"
}

# 档位号 → 频率（Hz），拿不到返回 0
gpu_level_hz() {
    local want="$1" i=0 f
    [ "$GP_SRC" = "freq" ] || { printf '0'; return 0; }
    for f in $GP_FREQS; do
        [ "$i" -eq "$want" ] && { printf '%s' "$f"; return 0; }
        i=$((i+1))
    done
    printf '0'
}

# ── 原始边界快照（只在首次 apply 时写，restore 用它）──────────
save_orig() {
    [ -f "$ORIG" ] && return 0
    local pol idx=0 mn mx gov f
    local out="$ORIG.tmp"
    : > "$out" 2>/dev/null || return 1
    for pol in "$CPU_ROOT"/cpufreq/policy*; do
        [ -d "$pol" ] || continue
        mn=$(cat "$pol/scaling_min_freq" 2>/dev/null)
        mx=$(cat "$pol/scaling_max_freq" 2>/dev/null)
        gov=$(cat "$pol/scaling_governor" 2>/dev/null)
        printf 'cpu%d.min=%s\ncpu%d.max=%s\ncpu%d.gov=%s\n' "$idx" "$mn" "$idx" "$mx" "$idx" "$gov" >> "$out"
        idx=$((idx+1))
    done
    gpu_probe
    if [ -n "$GP_CLASS" ]; then
        for f in min_pwrlevel max_pwrlevel min_gpuclk max_gpuclk; do
            [ -f "$GP_CLASS/$f" ] && printf 'gpu.%s=%s\n' "$f" "$(cat "$GP_CLASS/$f" 2>/dev/null)" >> "$out"
        done
        if [ -n "$GP_DF" ]; then
            for f in min_freq max_freq governor; do
                [ -f "$GP_DF/$f" ] && printf 'gdf.%s=%s\n' "$f" "$(cat "$GP_DF/$f" 2>/dev/null)" >> "$out"
            done
        fi
        [ -f "$GP_CLASS/force_clk_on" ] && printf 'gpu.force_clk_on=%s\n' "$(cat "$GP_CLASS/force_clk_on" 2>/dev/null)" >> "$out"
    fi
    mv -f "$out" "$ORIG" 2>/dev/null
    log "已保存系统原始频率边界"
}

orig_get() {
    local k="$1" d="$2" ln v=""
    [ -f "$ORIG" ] || { printf '%s' "$d"; return 0; }
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in "$k="*) v="${ln#*=}" ;; esac
    done < "$ORIG"
    printf '%s' "${v:-$d}"
}

# ── 写入 ───────────────────────────────────────────────────────
# 安全顺序：先把 min 压到不超过新 max，再写 max，最后抬 min。
# 直接写 min > max 会被内核拒绝（EINVAL），表现为「改了但没生效」。
write_policy() {
    local pol="$1" fmax="$2" fmin="$3"
    local cmin cmax
    cmin=$(cat "$pol/scaling_min_freq" 2>/dev/null)
    cmax=$(cat "$pol/scaling_max_freq" 2>/dev/null)
    [ -n "$fmax" ] || return 0

    if [ -n "$cmin" ] && [ "$fmax" -lt "$cmin" ] 2>/dev/null; then
        echo "$fmax" > "$pol/scaling_min_freq" 2>/dev/null
    fi
    echo "$fmax" > "$pol/scaling_max_freq" 2>/dev/null
    [ -n "$fmin" ] && echo "$fmin" > "$pol/scaling_min_freq" 2>/dev/null
}

write_governor() {
    local pol="$1" gov="$2" avail
    [ -n "$gov" ] || return 0
    avail=$(cat "$pol/scaling_available_governors" 2>/dev/null)
    case " $avail " in
        *" $gov "*) echo "$gov" > "$pol/scaling_governor" 2>/dev/null ;;
    esac
}

# ── 应用档位 ───────────────────────────────────────────────────
apply_profile() {
    local prof="$1" lock="$2"
    local p_prime p_perf g_pct prime_idx idx=0
    # 叠加温控天花板：温控投递的 cap 更低时以 cap 为准
    p_prime=$(cap_min "$(prof_prime_pct "$prof")" cpu_prime)
    p_perf=$(cap_min "$(prof_perf_pct "$prof")" cpu_perf)
    g_pct=$(cap_min "$(prof_gpu_pct "$prof")" gpu)
    prime_idx=$(cluster_roles)

    local pol mx avail cmin target fmax fmin pct
    for pol in "$CPU_ROOT"/cpufreq/policy*; do
        [ -d "$pol" ] || continue
        mx=$(cat "$pol/cpuinfo_max_freq" 2>/dev/null)
        case "$mx" in ''|*[!0-9]*) idx=$((idx+1)); continue ;; esac
        if [ "$idx" = "$prime_idx" ]; then pct=$p_prime; else pct=$p_perf; fi
        avail=$(cat "$pol/scaling_available_frequencies" 2>/dev/null)
        [ -n "$avail" ] && avail=$(freq_norm "$avail")
        target=$(( mx * pct / 100 ))
        if [ -n "$avail" ]; then
            fmax=$(freq_le "$avail" "$target")
        else
            fmax=$target
        fi
        cmin=$(cat "$pol/cpuinfo_min_freq" 2>/dev/null)
        case "$cmin" in ''|*[!0-9]*) cmin=0 ;; esac
        if [ "$lock" = "1" ]; then
            fmin=$fmax
            write_governor "$pol" performance
        else
            fmin=$cmin
        fi
        write_policy "$pol" "$fmax" "$fmin"
        idx=$((idx+1))
    done

    # GPU
    gpu_probe
    local lvl fhz
    if [ -n "$GP_CLASS" ]; then
        lvl=$(gpu_level_of_pct "$g_pct")
        fhz=$(gpu_level_hz "$lvl")
        if [ -f "$GP_CLASS/max_pwrlevel" ]; then
            echo "$lvl" > "$GP_CLASS/max_pwrlevel" 2>/dev/null
        fi
        if [ "$lock" = "1" ] && [ -f "$GP_CLASS/min_pwrlevel" ]; then
            echo "$lvl" > "$GP_CLASS/min_pwrlevel" 2>/dev/null
        elif [ -f "$GP_CLASS/min_pwrlevel" ]; then
            local omin
            omin=$(orig_get gpu.min_pwrlevel "")
            case "$omin" in ''|*[!0-9]*) ;; *) echo "$omin" > "$GP_CLASS/min_pwrlevel" 2>/dev/null ;; esac
        fi
        if [ -n "$GP_DF" ]; then
            [ -f "$GP_DF/max_freq" ] && [ "$fhz" != "0" ] && echo "$fhz" > "$GP_DF/max_freq" 2>/dev/null
            if [ "$lock" = "1" ] && [ -f "$GP_DF/min_freq" ] && [ "$fhz" != "0" ]; then
                echo "$fhz" > "$GP_DF/min_freq" 2>/dev/null
            fi
        fi
        # 仅锁死时打开强制时钟，避免空闲关断造成频率读数跳变
        if [ -f "$GP_CLASS/force_clk_on" ]; then
            echo "$([ "$lock" = "1" ] && echo 1 || echo 0)" > "$GP_CLASS/force_clk_on" 2>/dev/null
        fi
        # 镜像节点（部分内核只认这些）
        if [ "$lock" = "1" ] && [ "$fhz" != "0" ]; then
            [ -f "$GP_CLASS/min_gpuclk" ] && echo "$fhz" > "$GP_CLASS/min_gpuclk" 2>/dev/null
            [ -f "$GP_CLASS/min_clock_mhz" ] && echo "$((fhz / 1000000))" > "$GP_CLASS/min_clock_mhz" 2>/dev/null
            [ -f "$SYSFS/kernel/gpu/gpu_min_clock" ] && echo "$((fhz / 1000000))" > "$SYSFS/kernel/gpu/gpu_min_clock" 2>/dev/null
        fi
        [ -f "$SYSFS/kernel/gpu/gpu_max_clock" ] && [ "$fhz" != "0" ] && \
            echo "$((fhz / 1000000))" > "$SYSFS/kernel/gpu/gpu_max_clock" 2>/dev/null
    fi

    printf 'prof=%s\nlock=%s\ngpu_lvl=%s\n' "$prof" "$lock" "${lvl:-}" > "$CUR" 2>/dev/null
    if [ -f "$CAP" ]; then
        log "应用档位 $(prof_name "$prof") 锁死=$lock prime=${p_prime}% perf=${p_perf}% gpu=${g_pct}%（已叠加温控上限）"
    else
        log "应用档位 $(prof_name "$prof") 锁死=$lock prime=${p_prime}% perf=${p_perf}% gpu=${g_pct}%"
    fi
}

# ── 恢复 ───────────────────────────────────────────────────────
restore_all() {
    local pol idx=0 k min max gov
    for pol in "$CPU_ROOT"/cpufreq/policy*; do
        [ -d "$pol" ] || continue
        min=$(orig_get "cpu${idx}.min" "")
        max=$(orig_get "cpu${idx}.max" "")
        gov=$(orig_get "cpu${idx}.gov" "")
        # 先抬 max 再写 min，避免 min > max
        [ -n "$max" ] && echo "$max" > "$pol/scaling_max_freq" 2>/dev/null
        [ -n "$min" ] && echo "$min" > "$pol/scaling_min_freq" 2>/dev/null
        write_governor "$pol" "$gov"
        idx=$((idx+1))
    done

    gpu_probe
    if [ -n "$GP_CLASS" ]; then
        for k in min_pwrlevel max_pwrlevel min_gpuclk max_gpuclk force_clk_on; do
            [ -f "$GP_CLASS/$k" ] || continue
            local v
            v=$(orig_get "gpu.$k" "")
            [ -n "$v" ] && echo "$v" > "$GP_CLASS/$k" 2>/dev/null
        done
        if [ -n "$GP_DF" ]; then
            for k in min_freq max_freq governor; do
                [ -f "$GP_DF/$k" ] || continue
                local v
                v=$(orig_get "gdf.$k" "")
                [ -n "$v" ] && echo "$v" > "$GP_DF/$k" 2>/dev/null
            done
        fi
    fi
    rm -f "$CUR" 2>/dev/null
    # 交还控制权：先撤 owner 再删 cap，温控引擎下一轮就会重新接管节点
    rm -f "$OWNER" "$CAP" 2>/dev/null
    log "已恢复系统默认频率边界，控制权交还温控"
}

# ── 状态 ───────────────────────────────────────────────────────
do_status() {
    local prof lock mode tmp
    prof=$(cfg_get profile perf)
    lock=$(cfg_get lock 0)
    mode=$(cat "$STATE_DIR/freq_mode" 2>/dev/null)
    tmp=$(cat "$SYSFS/class/power_supply/battery/temp" 2>/dev/null)
    echo "ENABLED:$(cfg_get enabled 0)"
    echo "AUTO:$(cfg_get auto_game 1)"
    echo "MANUAL:$(cfg_get manual 0)"
    echo "APPS:$(cfg_get apps '')"
    echo "PROF:${prof}"
    echo "PROF_NAME:$(prof_name "$prof")"
    echo "LOCK:${lock}"
    echo "MODE:${mode:-idle}"
    echo "LIMIT:$(cfg_get temp_limit 46)"
    # 温控是否在限制定频：cap 存在且低于档位时，界面要显式说明「被温控压住」
    local owner_pid=""
    [ -f "$OWNER" ] && owner_pid=$(cat "$OWNER" 2>/dev/null)
    case "$owner_pid" in ''|*[!0-9]*) owner_pid="" ;; esac
    [ -n "$owner_pid" ] && [ -d "/proc/$owner_pid" ] || owner_pid=""
    echo "OWNER:${owner_pid:+1}"
    echo "CAP_PRIME:$(cap_get cpu_prime 0)"
    echo "CAP_PERF:$(cap_get cpu_perf 0)"
    echo "CAP_GPU:$(cap_get gpu 0)"
    echo "EFF_PRIME:$(cap_min "$(prof_prime_pct "$prof")" cpu_prime)"
    echo "EFF_PERF:$(cap_min "$(prof_perf_pct "$prof")" cpu_perf)"
    echo "EFF_GPU:$(cap_min "$(prof_gpu_pct "$prof")" gpu)"
    echo "TEMP:${tmp}"
    local pol idx=0 mx mn cur
    for pol in "$CPU_ROOT"/cpufreq/policy*; do
        [ -d "$pol" ] || continue
        mx=$(cat "$pol/scaling_max_freq" 2>/dev/null)
        mn=$(cat "$pol/scaling_min_freq" 2>/dev/null)
        cur=$(cat "$pol/scaling_cur_freq" 2>/dev/null)
        echo "CPU:${idx}:${mn}:${mx}:${cur}"
        idx=$((idx+1))
    done
    gpu_probe
    if [ -n "$GP_CLASS" ]; then
        local _glv
        _glv=$(cat "$GP_CLASS/max_pwrlevel" 2>/dev/null)
        echo "GPU_LVL:${_glv}:$(cat "$GP_CLASS/min_pwrlevel" 2>/dev/null)"
        echo "GPU_NUM:${GP_NUM}"
        echo "GPU_TOP:$(gpu_level_hz 0)"
        # 当前 max_pwrlevel 对应的频率：界面要能看出「档位 4 到底是 1.00 还是 0.8 GHz」
        echo "GPU_HZ:$(gpu_level_hz "$_glv")"
    fi
}

# ── 守护：偏离期望就重写 ───────────────────────────────────────
do_guard() {
    local prof lock p_prime p_perf g_pct prime_idx
    prof=$(cfg_get profile perf)
    lock=$(cfg_get lock 0)
    # 叠加温控天花板：温控投递的 cap 更低时以 cap 为准
    p_prime=$(cap_min "$(prof_prime_pct "$prof")" cpu_prime)
    p_perf=$(cap_min "$(prof_perf_pct "$prof")" cpu_perf)
    g_pct=$(cap_min "$(prof_gpu_pct "$prof")" gpu)
    prime_idx=$(cluster_roles)

    local pol mx avail cmin target want idx=0 cur
    for pol in "$CPU_ROOT"/cpufreq/policy*; do
        [ -d "$pol" ] || continue
        mx=$(cat "$pol/cpuinfo_max_freq" 2>/dev/null)
        case "$mx" in ''|*[!0-9]*) idx=$((idx+1)); continue ;; esac
        local pct
        if [ "$idx" = "$prime_idx" ]; then pct=$p_prime; else pct=$p_perf; fi
        avail=$(cat "$pol/scaling_available_frequencies" 2>/dev/null)
        [ -n "$avail" ] && avail=$(freq_norm "$avail")
        target=$(( mx * pct / 100 ))
        if [ -n "$avail" ]; then want=$(freq_le "$avail" "$target"); else want=$target; fi
        cur=$(cat "$pol/scaling_max_freq" 2>/dev/null)
        local wmin
        if [ "$lock" = "1" ]; then wmin=$want; else wmin=$(cat "$pol/cpuinfo_min_freq" 2>/dev/null); fi
        [ "$cur" != "$want" ] && write_policy "$pol" "$want" "$wmin"
        if [ "$lock" = "1" ]; then
            cur=$(cat "$pol/scaling_min_freq" 2>/dev/null)
            [ "$cur" != "$want" ] && echo "$want" > "$pol/scaling_min_freq" 2>/dev/null
        else
            # 解除锁死后必须把下限还给系统，否则会一直卡在锁死时的地板
            local omin
            omin=$(orig_get "cpu${idx}.min" "")
            cur=$(cat "$pol/scaling_min_freq" 2>/dev/null)
            if [ -n "$omin" ] && [ "$cur" != "$omin" ] && [ "$omin" -le "$want" ] 2>/dev/null; then
                echo "$omin" > "$pol/scaling_min_freq" 2>/dev/null
            fi
        fi
        idx=$((idx+1))
    done

    gpu_probe
    [ -n "$GP_CLASS" ] || return 0
    local lvl cur_lvl
    lvl=$(gpu_level_of_pct "$g_pct")
    if [ -f "$GP_CLASS/max_pwrlevel" ]; then
        cur_lvl=$(cat "$GP_CLASS/max_pwrlevel" 2>/dev/null)
        [ "$cur_lvl" != "$lvl" ] && echo "$lvl" > "$GP_CLASS/max_pwrlevel" 2>/dev/null
    fi
    if [ -f "$GP_CLASS/min_pwrlevel" ]; then
        cur_lvl=$(cat "$GP_CLASS/min_pwrlevel" 2>/dev/null)
        if [ "$lock" = "1" ]; then
            [ "$cur_lvl" != "$lvl" ] && echo "$lvl" > "$GP_CLASS/min_pwrlevel" 2>/dev/null
        else
            local omin
            omin=$(orig_get gpu.min_pwrlevel "")
            case "$omin" in
                ''|*[!0-9]*) ;;
                *) [ "$cur_lvl" != "$omin" ] && echo "$omin" > "$GP_CLASS/min_pwrlevel" 2>/dev/null ;;
            esac
        fi
    fi
}

# ── probe ─────────────────────────────────────────────────────
do_probe() {
    local pol idx=0 mx mn gov avail
    echo "SOC:$(getprop ro.soc.model 2>/dev/null)"
    echo "PLATFORM:$(getprop ro.board.platform 2>/dev/null)"
    echo "PRIME_IDX:$(cluster_roles)"
    for pol in "$CPU_ROOT"/cpufreq/policy*; do
        [ -d "$pol" ] || continue
        mx=$(cat "$pol/cpuinfo_max_freq" 2>/dev/null)
        mn=$(cat "$pol/cpuinfo_min_freq" 2>/dev/null)
        gov=$(cat "$pol/scaling_governor" 2>/dev/null)
        avail=$(cat "$pol/scaling_available_frequencies" 2>/dev/null)
        echo "CLU:${idx}:${mn}:${mx}:${gov}"
        echo "OPP:${idx}:${avail}"
        idx=$((idx+1))
    done
    gpu_probe
    echo "GPU_CLASS:${GP_CLASS}"
    echo "GPU_DF:${GP_DF}"
    echo "GPU_NUM:${GP_NUM}"
    echo "GPU_SRC:${GP_SRC}"
    echo "GPU_OPP:${GP_FREQS}"
    echo "GPU_GOV:$(cat "$GP_DF/governor" 2>/dev/null)"
    echo "GPU_MODEL:$(cat "$GP_CLASS/gpu_model" 2>/dev/null)"
}

# ── 入口 ───────────────────────────────────────────────────────
case "$1" in
    probe)   do_probe ;;
    status)  do_status ;;
    apply)
        # 不带参数时按当前配置应用，避免 WebUI「立即应用」把档位写回默认值
        _p="${2:-}"; _l="${3:-}"
        [ -n "$_p" ] || _p=$(cfg_get profile perf)
        [ -n "$_l" ] || _l=$(cfg_get lock 0)
        save_orig
        apply_profile "$_p" "$_l"
        echo "OK:${_p}:${_l}"
        ;;
    restore) restore_all; echo "OK:restored" ;;
    guard)   do_guard ;;
    set)
        case "$2" in
            profile|lock|temp_limit|enabled|auto_game|manual|apps)
                cfg_set "$2" "$3" && echo "OK:$2=$3" ;;
            *) echo "ERR:unknown-key" ;;
        esac
        ;;
    *)
        echo "ERR:usage probe|status|apply <prof> [lock]|restore|guard|set <k> <v>"
        ;;
esac
