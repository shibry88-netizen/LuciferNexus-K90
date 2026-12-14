#!/system/bin/sh
# ══════════════════════════════════════════════════════════════════════
#  LuciferNexus — 米系电池解容（BAA 电池抗老化服务禁用）
#
#  【为什么会有这个功能】
#  小米的 battantiaging-service / batteryantiaging-service（BAA）会在
#  循环次数上升、SOH 下降后，按预置策略主动下调充电截止电压（配置项
#  叫 FvDown / BasedOnCC-VolDown），表现为「标称 7100mAh，系统只认
#  6800mAh」。这部分容量不是坏了，是被策略压住了。
#
#  【本脚本做什么】
#  用空文件覆盖 BAA 的二进制与 init rc，让服务在下次开机时不再启动，
#  并结束当前已在运行的实例；同时备份它的学习数据以便恢复。
#  不改电芯、不改电量计固件、不伪造循环次数。
#
#  【取材与差异】
#  · ivybridge/disablebaa —— 空文件覆盖 + 杀进程 + 清数据 的原始思路
#  · E3N-glotm/HyperOS-Battery-Cycle-Index-Lock —— 证明 BAA 的
#    BasedOnCC-VolDown / LowSoh-FvDown 才是降压本体，温度与电流表应保留
#  相比 disablebaa 补齐了：米系门禁、存在性检测、可逆开关、卸载恢复、
#  学习数据备份、shell 兼容（原版用 shopt/[[ ]] 在部分机型安装期静默失效）。
#
#  【没做什么】
#  不写 cyclecount。原版按循环数伪造 39/178/225 等值，跟解容无关，
#  且若节点直通 G1 的 NVM 会不可逆，本脚本不做。
#
#  【风险】
#  禁用后电池失去厂商的老化降压保护，长期高温满电会加速衰减，
#  极端情况有鼓包风险。模块自带的 MVT 温控会兜底降温，但不等价。
# ══════════════════════════════════════════════════════════════════════

SELF="$0"
case "$SELF" in
    /*) ;;
    *) SELF="${PWD:-.}/$SELF" ;;
esac
_HERE="${SELF%/*}"
MODDIR="${_HERE%/scripts/battery}"
_mod_ok() { [ -n "$1" ] && [ -f "$1/module.prop" ]; }
if ! _mod_ok "$MODDIR"; then
    for _c in /data/adb/modules/LuciferNexus /data/adb/modules_update/LuciferNexus \
              "$_HERE/.." "$_HERE/../.."; do
        _mod_ok "$_c" && { MODDIR="$_c"; break; }
    done
fi
_mod_ok "$MODDIR" || MODDIR="/data/adb/modules/LuciferNexus"
# 离线回归可注入模块根，避免测试写脏真实模块目录
MODDIR="${LN_MODDIR:-$MODDIR}"

DATA_DIR="${LN_DATA:-/data/adb/LuciferNexus}"
CONF_DIR="$DATA_DIR/config"
CONF="$CONF_DIR/battery_unlock.conf"
DEV_CONF="$CONF_DIR/device.conf"
BACKUP_DIR="$DATA_DIR/backup/baa"
LOG_FILE="$MODDIR/log/battery_unlock.log"

# vendor 根可注入，便于离线回归；真机为空（即绝对路径）
VROOT="${VENDOR_ROOT:-}"
BAA_DIR="${BAA_DATA_DIR:-/data/vendor/batteryantiaging}"

# 服务名随 ROM 版本变化，绝不能写死。
# K90 (HyperOS 4.0 / SM8750) 实测为 vendor.xiaomi.hardware.batteryantiaging-service；
# 早期米系 ROM 用短名 batteryantiaging-service / battantiaging-service。
# 三个候选全部列出，按存在性匹配：谁在就覆盖谁，不在的跳过。
BAA_BINS="$VROOT/vendor/bin/hw/vendor.xiaomi.hardware.batteryantiaging-service
$VROOT/vendor/bin/hw/batteryantiaging-service
$VROOT/vendor/bin/hw/battantiaging-service"
BAA_RCS="$VROOT/vendor/etc/init/vendor.xiaomi.hardware.batteryantiaging-service.rc
$VROOT/vendor/etc/init/batteryantiaging-service.rc
$VROOT/vendor/etc/init/battantiaging-service.rc"

mkdir -p "$CONF_DIR" "$BACKUP_DIR" 2>/dev/null

log() {
    mkdir -p "${LOG_FILE%/*}" 2>/dev/null
    printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S' 2>/dev/null)" "$1" >> "$LOG_FILE" 2>/dev/null
}

# ── 配置读写（纯 shell，不依赖 cut/sed）──────────────────────────────
conf_get() {
    _k="$1"; _d="$2"; _v=""
    [ -f "$CONF" ] || { printf '%s' "$_d"; return 0; }
    while IFS= read -r _ln || [ -n "$_ln" ]; do
        case "$_ln" in "$_k="*) _v="${_ln#*=}" ;; esac
    done < "$CONF"
    printf '%s' "${_v:-$_d}"
}

conf_set() {
    _k="$1"; _v="$2"; _tmp="$CONF.$$.tmp"
    mkdir -p "$CONF_DIR" 2>/dev/null
    : > "$_tmp" 2>/dev/null || return 1
    if [ -f "$CONF" ]; then
        while IFS= read -r _ln || [ -n "$_ln" ]; do
            case "$_ln" in "$_k="*) continue ;; esac
            [ -n "$_ln" ] && printf '%s\n' "$_ln" >> "$_tmp"
        done < "$CONF"
    fi
    printf '%s=%s\n' "$_k" "$_v" >> "$_tmp"
    mv -f "$_tmp" "$CONF" 2>/dev/null
}

# ── 米系判定 ─────────────────────────────────────────────────────────
# device.conf 是安装期落盘的唯一真相；缺失时才回退 getprop。
is_xiaomi() {
    _x=""
    [ -f "$DEV_CONF" ] && _x=$(conf_get_from "$DEV_CONF" IS_XIAOMI "")
    if [ -z "$_x" ]; then
        case "$(getprop ro.product.brand 2>/dev/null)" in
            Xiaomi|Redmi|POCO|xiaomi|redmi|poco) _x=1 ;;
        esac
        [ -n "$(getprop ro.miui.ui.version.name 2>/dev/null)" ] && _x=1
        [ -n "$(getprop ro.mi.os.version.name 2>/dev/null)" ] && _x=1
    fi
    [ "$_x" = "1" ]
}

conf_get_from() {
    _f="$1"; _kk="$2"; _dd="$3"; _vv=""
    [ -f "$_f" ] || { printf '%s' "$_dd"; return 0; }
    while IFS= read -r _l || [ -n "$_l" ]; do
        case "$_l" in "$_kk="*) _vv="${_l#*=}" ;; esac
    done < "$_f"
    printf '%s' "${_vv:-$_dd}"
}

# ── BAA 探测 ─────────────────────────────────────────────────────────
# 返回第一个真实存在的二进制路径；没有则空
baa_bin() {
    for _b in $BAA_BINS; do
        [ -e "$_b" ] && { printf '%s' "$_b"; return 0; }
    done
}

baa_rc() {
    for _r in $BAA_RCS; do
        [ -e "$_r" ] && { printf '%s' "$_r"; return 0; }
    done
}

# 运行中的 BAA 进程 PID（可能多个）
#
# 不用 pgrep -f 裸匹配服务名：命令行里只要出现这个词（grep、编辑器、
# 调用本脚本的 shell），就会被当成 BAA 进程 kill 掉——实测能把调用方一起杀掉。
# 改成遍历 /proc，只认 cmdline 以 /vendor/bin/hw/（或 /system/bin/）开头、
# 且名字里含 antiaging 的进程；再排除自身与父进程。
baa_pids() {
    _bpout=""
    for _bpdir in /proc/[0-9]*; do
        _bpid=${_bpdir#/proc/}
        case "$_bpid" in ''|*[!0-9]*) continue ;; esac
        [ "$_bpid" = "$$" ] && continue
        [ "$_bpid" = "$PPID" ] && continue
        _bpcl=$(tr '\0' ' ' < "$_bpdir/cmdline" 2>/dev/null)
        case "$_bpcl" in
            /vendor/bin/hw/*batteryantiaging*|/vendor/bin/hw/*battantiaging*|\
            /system/bin/*batteryantiaging*|/system/bin/*battantiaging*)
                case " $_bpout " in *" $_bpid "*) continue ;; esac
                _bpout="$_bpout $_bpid" ;;
        esac
    done
    printf '%s' "${_bpout# }"
}

# init 里的服务名：通常等于二进制 basename（rc 的 service <name> <path>）。
# 用于 stop/start，让 init 立即停用/恢复服务，而不必等重启。
baa_svc_names() {
    _sn=""
    for _b in $BAA_BINS; do
        [ -e "$_b" ] || continue
        _n="${_b##*/}"
        case " $_sn " in *" $_n "*) continue ;; esac
        _sn="$_sn $_n"
    done
    printf '%s' "${_sn# }"
}

# 模块内用于覆盖的空文件路径（对应 vendor 相对路径）
# Magisk 在 system-as-root 设备上会把 system/vendor 重定向到 /vendor，
# 但不同版本行为不一致；两处都建，任一生效即可。
ov_path() {
    printf '%s/system%s' "$MODDIR" "$1"
}
ov_path_alt() {
    printf '%s%s' "$MODDIR" "$1"
}
# 在两种布局下各建一个 0 字节覆盖文件
ov_make() {
    _p1=$(ov_path "$1"); _p2=$(ov_path_alt "$1")
    mkdir -p "${_p1%/*}" "${_p2%/*}" 2>/dev/null
    : > "$_p1" 2>/dev/null
    : > "$_p2" 2>/dev/null
    [ -f "$_p1" ] || [ -f "$_p2" ]
}
ov_drop() {
    rm -f "$(ov_path "$1")" "$(ov_path_alt "$1")" 2>/dev/null
}
ov_exists() {
    [ -f "$(ov_path "$1")" ] || [ -f "$(ov_path_alt "$1")" ]
}

# ── 状态 ─────────────────────────────────────────────────────────────
# 输出一行 key:value 集合，供 ctl.sh 与 WebUI 解析
do_status() {
    _bin=$(baa_bin)
    _rc=$(baa_rc)
    _pids=$(baa_pids)
    _en=$(conf_get enabled 0)
    _sup=0; _ov=0; _data=0

    [ -n "$_bin" ] && _sup=1
    # 覆盖文件是否已就位（重启后才真正阻断服务）
    # 注意：ov_path 接收的是去掉 VROOT 的相对路径，不能直接传绝对路径
    if [ -n "$_bin" ]; then
        _rel="${_bin#$VROOT}"
        ov_exists "$_rel" && _ov=1
    fi
    [ -d "$BAA_DIR" ] && [ -n "$(ls -A "$BAA_DIR" 2>/dev/null)" ] && _data=1

    _active=0
    [ "$_en" = "1" ] && [ -z "$_pids" ] && [ "$_ov" = "1" ] && _active=1

    if is_xiaomi; then _xm=1; else _xm=0; fi

    echo "XIAOMI:$_xm"
    echo "SUPPORTED:$_sup"
    echo "ENABLED:$_en"
    echo "OVERRIDE:$_ov"
    echo "ACTIVE:$_active"
    echo "BIN:${_bin:-无}"
    echo "RC:${_rc:-无}"
    echo "PIDS:${_pids:-无}"
    echo "DATA:$_data"
    echo "BACKUP:$([ -f "$BACKUP_DIR/baa.tar" ] && echo 1 || echo 0)"
    echo "DANGER:1"
}

# ── 备份 / 恢复学习数据 ───────────────────────────────────────────────
# 默认不覆盖已有备份：BAA 被禁用后会重建自己的数据，
# 重复开启若覆盖 tar，第一次的原厂参数就永久丢了。
# 只有用户显式 `backup` 才强制刷新。
do_backup() {
    _force="${1:-0}"
    [ -d "$BAA_DIR" ] || return 0
    [ -n "$(ls -A "$BAA_DIR" 2>/dev/null)" ] || return 0
    if [ "$_force" != "1" ] && [ -f "$BACKUP_DIR/baa.tar" ]; then
        log "INFO 已有备份，跳过覆盖"
        return 0
    fi
    mkdir -p "$BACKUP_DIR" 2>/dev/null
    tar -cf "$BACKUP_DIR/baa.tar" -C "$BAA_DIR" . 2>/dev/null || return 1
    log "INFO 已备份 BAA 学习数据到 $BACKUP_DIR/baa.tar"
}

do_restore() {
    [ -f "$BACKUP_DIR/baa.tar" ] || return 0
    mkdir -p "$BAA_DIR" 2>/dev/null
    tar -xf "$BACKUP_DIR/baa.tar" -C "$BAA_DIR" 2>/dev/null || return 1
    # tar 还原会丢掉 SELinux 标签，vendor 服务读不到就会重建数据
    command -v restorecon >/dev/null 2>&1 && restorecon -R "$BAA_DIR" 2>/dev/null
    log "INFO 已恢复 BAA 学习数据"
}

# ── 启用 ─────────────────────────────────────────────────────────────
do_on() {
    is_xiaomi || { echo "ERR:XIAOMI_ONLY"; return 1; }

    _bin=$(baa_bin)
    if [ -z "$_bin" ]; then
        echo "ERR:NO_BAA"
        return 1
    fi

    # 1) 空文件覆盖「所有存在」的二进制与 init rc：重启后由 Magisk/KSU 挂载生效。
    #    只覆盖第一个会让多命名共存的 ROM（如 K90 同时存在 vendor.xiaomi.hardware.*
    #    与短名）漏掉真正被 init 拉起的那个，功能看起来开了实际没挡住。
    _made=""
    for _b in $BAA_BINS; do
        [ -e "$_b" ] || continue
        _r="${_b#$VROOT}"
        ov_make "$_r" && _made="$_made $_r"
    done
    [ -n "$_made" ] || { echo "ERR:OVERRIDE_FAIL"; return 1; }

    for _rcp in $BAA_RCS; do
        [ -e "$_rcp" ] || continue
        _r="${_rcp#$VROOT}"
        ov_make "$_r" && _made="$_made $_r"
    done

    # 2) 先确认备份成功，再清空学习数据。
    #    备份失败就中止：宁可解容不生效，也不能把原厂参数删了没法回滚。
    if ! do_backup; then
        # 回滚已建的全部覆盖，避免"备份失败但 BAA 已被挡住"的半吊子状态
        for _r in $_made; do
            ov_drop "$_r"
        done
        echo "ERR:BACKUP_FAIL"
        return 1
    fi
    if [ -d "$BAA_DIR" ]; then
        find "$BAA_DIR" -mindepth 1 -delete 2>/dev/null
    fi

    # 3) 让 init 立即停止服务并禁止其自启（内存态）：
    #    · 立即生效，无需重启；
    #    · AOSP init 规定「class_start 不启动被显式 disabled 的服务」，
    #      因此软重启 (stop; start / 重启 zygote) 时 BAA 不会被重新拉起；
    #    · 完整重启后 init 重新解析 rc，disabled 丢失 —— 由第 1 步的
    #      覆盖文件负责持久阻断。两者配合：软重启靠 stop，硬重启靠覆盖。
    _svcs=$(baa_svc_names)
    if command -v stop >/dev/null 2>&1; then
        for _svc in $_svcs; do stop "$_svc" 2>/dev/null; done
    fi

    # 3.1) 结束当前实例（init 非 oneshot 时会重拉，覆盖文件重启后才真正阻断）
    _pids=$(baa_pids)
    for _p in $_pids; do
        kill "$_p" 2>/dev/null
    done
    sleep 3
    _pids=$(baa_pids)
    for _p in $_pids; do
        kill -9 "$_p" 2>/dev/null
    done

    # 4) 删持久化属性，避免下次开机按旧策略恢复。
    #    先存原值，off 时写回，避免不可逆。
    _bp=$(getprop persist.vendor.batteryantiaging 2>/dev/null)
    [ -n "$_bp" ] && conf_set prop_backup "$_bp"
    resetprop --delete persist.vendor.batteryantiaging 2>/dev/null

    conf_set enabled 1
    log "WARN 已启用解容：覆盖${_made}，结束进程 ${_pids:-无}"

    if [ -n "$(baa_pids)" ]; then
        echo "OK:on:partial"
    else
        echo "OK:on"
    fi
}

# ── 关闭 ─────────────────────────────────────────────────────────────
do_off() {
    # 删覆盖文件（含历史遗留的两种命名）
    for _b in $BAA_BINS; do
        _rel="${_b#$VROOT}"
        ov_drop "$_rel"
    done
    for _r in $BAA_RCS; do
        _rel="${_r#$VROOT}"
        ov_drop "$_rel"
    done

    # 还原学习数据；失败必须把码交出去。
    # 卸载流程靠这个码决定「删不删 backup/baa.tar」——这里吞掉失败，
    # 卸载侧就会以为已还原而删掉唯一备份，学习数据永久丢失。
    do_restore
    _rst=$?

    # 重新启用服务：与 do_on 的 stop 对称。
    # 若本会话只用 stop 停过（没经历完整重启），start 可立即恢复 BAA；
    # 若已完整重启、rc 被空文件覆盖，init 里已没有该服务定义，start 会
    # 失败（无害），此时仍需再完整重启一次才能让 rc 恢复——属固有限制。
    _svcs=$(baa_svc_names)
    if command -v start >/dev/null 2>&1; then
        for _svc in $_svcs; do start "$_svc" 2>/dev/null; done
    fi

    # 还原持久化属性（开启时备份过才写回）
    _pb=$(conf_get prop_backup "")
    [ -n "$_pb" ] && setprop persist.vendor.batteryantiaging "$_pb" 2>/dev/null

    conf_set enabled 0

    # 覆盖文件已移除、功能已关闭，这部分不可回退；只是数据没还原成功
    if [ "$_rst" -ne 0 ]; then
        log "ERR 学习数据还原失败，备份保留在 $BACKUP_DIR/baa.tar"
        echo "ERR:RESTORE_FAIL"
        return 1
    fi

    log "INFO 已关闭解容：覆盖文件已移除，重启后 BAA 恢复"
    echo "OK:off"
}

# ── 开机应用（service.sh 调用）────────────────────────────────────────
# 覆盖文件在磁盘上持久存在，重启后自动生效；这里只处理「已启用但覆盖丢失」
# 的异常情况（用户清理模块目录、OTA 后路径变化等）。
do_apply() {
    [ "$(conf_get enabled 0)" = "1" ] || return 0
    is_xiaomi || return 0

    _bin=$(baa_bin)
    [ -n "$_bin" ] || return 0

    # 与 do_on 一致：逐个检查所有存在的二进制/rc，缺哪个补哪个。
    # 只补第一个会导致「主二进制覆盖在、rc 覆盖丢了」这类半失效状态查不出来。
    for _b in $BAA_BINS; do
        [ -e "$_b" ] || continue
        _rel="${_b#$VROOT}"
        if ! ov_exists "$_rel"; then
            ov_make "$_rel" && log "WARN 覆盖文件缺失，已重建：$_rel"
        fi
    done
    for _rcp in $BAA_RCS; do
        [ -e "$_rcp" ] || continue
        _rel="${_rcp#$VROOT}"
        if ! ov_exists "$_rel"; then
            ov_make "$_rel" && log "WARN 覆盖文件缺失，已重建：$_rel"
        fi
    done

    # 兜底杀一次：覆盖生效前 init 可能已拉起
    _pids=$(baa_pids)
    if [ -n "$_pids" ]; then
        for _p in $_pids; do kill "$_p" 2>/dev/null; done
        log "INFO 开机兜底结束 BAA 进程：$_pids"
    fi
}

# ── 入口 ─────────────────────────────────────────────────────────────
case "$1" in
    status) do_status ;;
    on)     do_on ;;
    off)    do_off ;;
    apply)  do_apply ;;
    backup) do_backup 1 && echo "OK:backup" ;;
    restore) do_restore && echo "OK:restore" ;;
    *)
        echo "用法: $0 status|on|off|apply|backup|restore"
        exit 1
        ;;
esac
