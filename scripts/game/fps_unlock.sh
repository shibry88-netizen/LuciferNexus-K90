#!/system/bin/sh
# ─────────────────────────────────────────────────────────────
# 游戏帧率解锁（和平精英 / 王者荣耀等）
# 思路取自 GitHub 同类方案（ahkehra/GameUnlocker、yadavnikhil03/GameUnlocker）：
#   游戏按「机型白名单」决定开放哪一档帧率，白名单外的机型最高只能选 60 帧。
# 本脚本做三层处理，全部可独立开关，且不依赖 Zygisk：
#   1) 系统层：强制高刷新率，关闭智能切换
#   2) 游戏层：改写 UE4 的 UserCustom.ini，把各画质档的帧率上限拉高
#   3) 伪装层：按机型模板伪装 Build 字段（写入 system.prop，重启后由
#      框架在 zygote 启动前应用），关闭后还原
#
# 伪装模板放在 scripts/game/spoof_templates/*.conf，
# 用户自定义模板放 /data/adb/LuciferNexus/config/spoof_templates/（同名覆盖内置）。
# 用法: fps_unlock.sh status|apply|restore|watch|templates
#       fps_unlock.sh spoof on <模板id> [full] | spoof off
#       fps_unlock.sh set <key> <value>
# ─────────────────────────────────────────────────────────────
SELF=${0%/*}
# 相对路径调用时先取绝对路径，否则 MODDIR 会算成 "scripts"，模板全部读不到
case "$SELF" in
    /*) ;;
    *) SELF=$(cd "$SELF" 2>/dev/null && pwd) ;;
esac
MODDIR=${SELF%/*/*}
# 执行桥下 $0 可能不可靠；以 module.prop 为锚点探测真实模块目录
if [ ! -f "$MODDIR/module.prop" ]; then
    for _c in /data/adb/modules/LuciferNexus /data/adb/modules_update/LuciferNexus; do
        [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
    done
fi
[ -n "$MODDIR" ] && [ -f "$MODDIR/module.prop" ] || MODDIR="/data/adb/modules/LuciferNexus"
LOG_FILE="$MODDIR/log/gamefps.log"
DATA_DIR="/data/adb/LuciferNexus"
CONF_DIR="$DATA_DIR/config"
EXT_CONF="$CONF_DIR/game_fps.conf"
TPL_CONF="$MODDIR/scripts/game/fps_config.conf"
TPL_DIR="$MODDIR/scripts/game/spoof_templates"
USER_TPL_DIR="$CONF_DIR/spoof_templates"
SPOOF_PROP_SRC="$CONF_DIR/spoof.prop"
SPOOF_PROP_DST="$MODDIR/system.prop"
APP_CONF="$CONF_DIR/spoof_app.conf"
ORIG_PROPS="$DATA_DIR/state/spoof_orig.conf"
STATE_SPOOF="$DATA_DIR/state/fps_spoof_on"
STATE_BOOT="$DATA_DIR/state/spoof_boot_id"
DEF_PKGS="com.tencent.tmgp.pubgmhd,com.tencent.tmgp.sgame"

# 配置外置：实际生效的是 /data/adb/LuciferNexus/config/game_fps.conf，
# 模块目录内只保留默认模板。模块目录可能只读 / 重刷被覆盖，写进去会"看似成功、重启丢失"。
resolve_conf() {
    if [ -f "$EXT_CONF" ]; then echo "$EXT_CONF"; return 0; fi
    mkdir -p "$CONF_DIR" 2>/dev/null
    if [ -f "$TPL_CONF" ]; then
        if cp -f "$TPL_CONF" "$EXT_CONF" 2>/dev/null && [ -f "$EXT_CONF" ]; then
            echo "$EXT_CONF"; return 0
        fi
        echo "$TPL_CONF"; return 0
    fi
    echo "$EXT_CONF"
}
CONF=$(resolve_conf)
mkdir -p "$CONF_DIR" "$DATA_DIR/state" "$MODDIR/log" 2>/dev/null

# 纯 shell 取值：从 "key=value" 里取 value，只保留数字字符。
# 零外部命令依赖（不调用 cut/tr/sed/awk）——这是真机 toybox 上"写入失败"的根因。
digits_of() {
    local s="$1" o="" c
    while [ -n "$s" ]; do
        c="${s%${s#?}}"      # 取首字符
        s="${s#?}"           # 去掉首字符
        case "$c" in
            0|1|2|3|4|5|6|7|8|9) o="${o}${c}" ;;
        esac
    done
    printf '%s' "$o"
}

# 不用 grep：用 shell 的 read 逐行读，匹配 key= 开头的行，取最后一个值
cfg_line_val() {
    local file="$1" key="$2" line val=""
    [ -f "$file" ] || { printf ''; return 0; }
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$(printf '\r')}"
        case "$line" in
            "${key}="*) val="${line#${key}=}" ;;
        esac
    done < "$file"
    printf '%s' "$val"
}

# 数字型配置（只提数字，兼容旧调用）
cfgval() { digits_of "${1#*=}"; }
cfg() {
    local v
    v=$(cfgval "$(cfg_line_val "$CONF" "$1")")
    [ -n "$v" ] && echo "$v" || echo "$2"
}

# 字符串型配置（原样返回）
cfg_get() { cfg_line_val "$CONF" "$1"; }

# 配置里是否存在该键（区分「没有这个键」和「键值为空」）
cfg_has() {
    local key="$1" line
    [ -f "$CONF" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in "$key="*) return 0 ;; esac
    done < "$CONF"
    return 1
}

# 通用写配置：保留其它键，只替换目标键，写完回读校验
cfg_set() {
    local k="$1" v="$2" f="$CONF" tmp="${CONF}.tmp" ln found=0
    mkdir -p "${f%/*}" 2>/dev/null
    if [ ! -f "$f" ]; then
        printf '# game fps config\n' > "$f" 2>/dev/null || return 1
    fi
    : > "$tmp" 2>/dev/null || return 1
    while IFS= read -r ln || [ -n "$ln" ]; do
        ln="${ln%$(printf '\r')}"
        case "$ln" in
            "$k="*) printf '%s=%s\n' "$k" "$v" >> "$tmp"; found=1 ;;
            *) printf '%s\n' "$ln" >> "$tmp" ;;
        esac
    done < "$f"
    [ "$found" = 1 ] || printf '%s=%s\n' "$k" "$v" >> "$tmp"
    mv -f "$tmp" "$f" 2>/dev/null || { rm -f "$tmp"; return 1; }
    [ "$(cfg_line_val "$f" "$k")" = "$v" ]
}

logf() {
    mkdir -p "$MODDIR/log" 2>/dev/null
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$1] $2" >> "$LOG_FILE" 2>/dev/null
}

# ── 模板库 ──────────────────────────────────────────────────
tpl_file() {
    local id="$1"
    [ -n "$id" ] || return 1
    case "$id" in *[!A-Za-z0-9_-]*) return 1 ;; esac
    [ -f "$USER_TPL_DIR/$id.conf" ] && { echo "$USER_TPL_DIR/$id.conf"; return 0; }
    [ -f "$TPL_DIR/$id.conf" ] && { echo "$TPL_DIR/$id.conf"; return 0; }
    return 1
}

tpl_field() { cfg_line_val "$1" "$2"; }

tpl_default() { echo "k90ultra"; }

tpl_ids() {
    local f id seen=""
    for f in "$USER_TPL_DIR"/*.conf "$TPL_DIR"/*.conf; do
        [ -f "$f" ] || continue
        # id 一律以文件名为准，保证 tpl_file <id> 能反查到同一文件
        id="${f##*/}"
        id="${id%.conf}"
        case "$id" in *[!A-Za-z0-9_-]*) continue ;; esac
        case " $seen " in *" $id "*) continue ;; esac
        seen="$seen $id"
        echo "$id"
    done
}

# UI 用：id|label|group|risk|model|device|brand|full_default|note
tpl_list() {
    local id f
    for id in $(tpl_ids); do
        f=$(tpl_file "$id") || continue
        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$id" \
            "$(tpl_field "$f" label)" \
            "$(tpl_field "$f" group)" \
            "$(tpl_field "$f" risk)" \
            "$(tpl_field "$f" model)" \
            "$(tpl_field "$f" device)" \
            "$(tpl_field "$f" brand)" \
            "$(tpl_field "$f" full_default)" \
            "$(tpl_field "$f" note)"
    done
}

# ── 自定义模板 ─────────────────────────────────────────────
# 字段由 WebUI 以 base64 传入：机型名常带空格（"REDMAGIC 10 Pro"），
# 直接拼进 sh -c 会被拆成多个参数，base64 能彻底避开引号与空格问题。
b64dec() { printf '%s' "$1" | base64 -d 2>/dev/null | tr -d '\r\n'; }

tpl_save() {
    local id="" label="" model="" device="" brand="" mf="" mk="" risk="high" full="0" kv
    for kv in "$@"; do
        case "$kv" in
            id=*)           id="${kv#id=}" ;;
            label=*)        label=$(b64dec "${kv#label=}") ;;
            model=*)        model=$(b64dec "${kv#model=}") ;;
            device=*)       device=$(b64dec "${kv#device=}") ;;
            brand=*)        brand=$(b64dec "${kv#brand=}") ;;
            manufacturer=*) mf=$(b64dec "${kv#manufacturer=}") ;;
            marketname=*)   mk=$(b64dec "${kv#marketname=}") ;;
            risk=*)         risk="${kv#risk=}" ;;
            full=*)         full="${kv#full=}" ;;
        esac
    done

    case "$id" in ''|*[!A-Za-z0-9_-]*) echo "ERR:bad-id"; return 1 ;; esac
    [ ${#id} -le 32 ] || { echo "ERR:bad-id"; return 1; }
    [ -n "$model" ] || { echo "ERR:model-required"; return 1; }
    [ -n "$label" ] || label="$model"
    case "$risk" in low|high) ;; *) risk="high" ;; esac
    case "$full" in 0|1) ;; *) full=0 ;; esac

    mkdir -p "$USER_TPL_DIR" 2>/dev/null || { echo "ERR:mkdir"; return 1; }
    {
        echo "# 用户自定义模板（WebUI 创建）"
        echo "id=$id"
        echo "label=$label"
        echo "group=custom"
        echo "risk=$risk"
        echo "full_default=$full"
        echo "brand=$brand"
        echo "manufacturer=$mf"
        echo "model=$model"
        echo "device=$device"
        echo "product=$device"
        echo "marketname=$mk"
        echo "note=自定义"
    } > "$USER_TPL_DIR/$id.conf" 2>/dev/null || { echo "ERR:write"; return 1; }

    logf "INFO" "自定义模板已保存: $id"
    echo "OK:tpl-saved:$id"
}

tpl_del() {
    local id="$1"
    case "$id" in ''|*[!A-Za-z0-9_-]*) echo "ERR:bad-id"; return 1 ;; esac
    [ -f "$USER_TPL_DIR/$id.conf" ] || { echo "ERR:not-custom"; return 1; }
    rm -f "$USER_TPL_DIR/$id.conf" 2>/dev/null || { echo "ERR:remove"; return 1; }
    if [ "$(cfg_get spoof_template)" = "$id" ]; then
        cfg_set spoof_template "$(tpl_default)" >/dev/null 2>&1
    fi
    logf "INFO" "自定义模板已删除: $id"
    echo "OK:tpl-deleted:$id"
}

# 目标属性当前是否已存在
prop_exists() { [ -n "$(getprop "$1" 2>/dev/null)" ]; }

# 由模板生成属性行。只覆盖设备上真实存在的键，避免新增属性被属性服务拒绝。
spoof_gen() {
    local id="$1" full="$2" f m d n b mf mk ch soc fp part
    f=$(tpl_file "$id") || return 1
    m=$(tpl_field "$f" model)
    [ -n "$m" ] || return 1
    d=$(tpl_field "$f" device)
    n=$(tpl_field "$f" product)
    b=$(tpl_field "$f" brand)
    mf=$(tpl_field "$f" manufacturer)
    mk=$(tpl_field "$f" marketname)
    ch=$(tpl_field "$f" characteristics)
    soc=$(tpl_field "$f" soc)
    fp=$(tpl_field "$f" fingerprint)
    [ -n "$n" ] || n="$d"
    [ -n "$n" ] || n="$m"

    echo "ro.product.model=$m"
    [ -n "$d" ] && echo "ro.product.device=$d"
    [ -n "$n" ] && echo "ro.product.name=$n"
    [ -n "$d" ] && echo "ro.build.product=$d"
    [ -n "$mk" ] && echo "ro.product.marketname=$mk"
    if [ "$full" = 1 ]; then
        [ -n "$b" ] && echo "ro.product.brand=$b"
        [ -n "$mf" ] && echo "ro.product.manufacturer=$mf"
    fi

    # 分区属性族：游戏会交叉校验 model 与 device，能覆盖就一起覆盖
    for part in system system_ext product vendor odm bootimage; do
        prop_exists "ro.product.$part.model" && echo "ro.product.$part.model=$m"
        if [ -n "$d" ] && prop_exists "ro.product.$part.device"; then
            echo "ro.product.$part.device=$d"
        fi
        if [ -n "$n" ] && prop_exists "ro.product.$part.name"; then
            echo "ro.product.$part.name=$n"
        fi
        if [ "$full" = 1 ] && [ -n "$b" ] && prop_exists "ro.product.$part.brand"; then
            echo "ro.product.$part.brand=$b"
        fi
        if [ "$full" = 1 ] && [ -n "$mf" ] && prop_exists "ro.product.$part.manufacturer"; then
            echo "ro.product.$part.manufacturer=$mf"
        fi
    done

    if [ "$full" = 1 ]; then
        [ -n "$fp" ] && echo "ro.build.fingerprint=$fp"
        [ -n "$ch" ] && echo "ro.build.characteristics=$ch"
        [ -n "$soc" ] && echo "ro.soc.model=$soc"
    fi
    return 0
}

# ── 属性落盘 / 快照 ────────────────────────────────────────
# system.prop 与 dex2oat 调优共用（Magisk 只认模块根目录这一个文件名），
# 用标记段隔离：写入/移除时只动自己的段，另一段原样保留。
spoof_write_prop() {
    local tmp="${SPOOF_PROP_DST}.tmp" ln inside=0
    [ -f "$SPOOF_PROP_SRC" ] || return 1
    : > "$tmp" 2>/dev/null || return 1
    if [ -f "$SPOOF_PROP_DST" ]; then
        while IFS= read -r ln || [ -n "$ln" ]; do
            case "$ln" in
                "# >>> spoof >>>") inside=1; continue ;;
                "# <<< spoof <<<") inside=0; continue ;;
            esac
            [ "$inside" = 0 ] && printf '%s\n' "$ln" >> "$tmp" 2>/dev/null
        done < "$SPOOF_PROP_DST"
    fi
    {
        echo "# >>> spoof >>>"
        cat "$SPOOF_PROP_SRC"
        echo "# <<< spoof <<<"
    } >> "$tmp" 2>/dev/null
    mv -f "$tmp" "$SPOOF_PROP_DST" 2>/dev/null
}

spoof_drop_prop() {
    local tmp="${SPOOF_PROP_DST}.tmp" ln inside=0 keep=0
    [ -f "$SPOOF_PROP_DST" ] || return 0
    : > "$tmp" 2>/dev/null || return 1
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in
            "# >>> spoof >>>") inside=1; continue ;;
            "# <<< spoof <<<") inside=0; continue ;;
        esac
        [ "$inside" = 0 ] && printf '%s\n' "$ln" >> "$tmp" 2>/dev/null
    done < "$SPOOF_PROP_DST"
    # 摘掉后是否还有有效属性（dex2oat 段）？没有就删文件
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in
            ''|'#'*) continue ;;
            *=*) keep=1 ;;
        esac
    done < "$tmp"
    if [ "$keep" = 1 ]; then
        mv -f "$tmp" "$SPOOF_PROP_DST" 2>/dev/null
    else
        rm -f "$tmp" "$SPOOF_PROP_DST" 2>/dev/null
    fi
    return 0
}

spoof_prop_present() {
    local ln
    [ -f "$SPOOF_PROP_DST" ] || return 1
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in "# >>> spoof >>>") return 0 ;; esac
    done < "$SPOOF_PROP_DST"
    return 1
}

# 首次开启时记录将被覆盖属性的真机值（只记一次，切模板不覆盖）
save_orig_props() {
    local gen="$1" ln p v
    [ -f "$ORIG_PROPS" ] && return 0
    mkdir -p "${ORIG_PROPS%/*}" 2>/dev/null
    : > "$ORIG_PROPS" 2>/dev/null || return 1
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in
            *=*) p="${ln%%=*}" ;;
            *) continue ;;
        esac
        [ -n "$p" ] || continue
        v=$(getprop "$p" 2>/dev/null)
        [ -n "$v" ] && printf '%s=%s\n' "$p" "$v" >> "$ORIG_PROPS"
    done < "$gen"
    return 0
}

# ── per-app 伪装（Zygisk 伴生模块） ────────────────────────
# 伴生模块读 $APP_CONF，在 preAppSpecialize（root）加载，
# 只对 pkg= 白名单里的进程 hook 属性读取与 Build 字段，其它应用无感。
spoof_mode() {
    local m
    m=$(cfg_get spoof_mode)
    [ "$m" = "app" ] && echo app || echo global
}

zygisk_ready() {
    [ -f "$MODDIR/zygisk/arm64-v8a.so" ] || return 1
    return 0
}

# Zygisk 本体是否启用：官方 Magisk 查 settings，Zygisk Next 看模块目录
zygisk_on() {
    local v
    if command -v magisk >/dev/null 2>&1; then
        v=$(magisk --sqlite "SELECT value FROM settings WHERE key='zygisk'" 2>/dev/null)
        case "$v" in *1*) return 0 ;; esac
    fi
    if [ -d /data/adb/modules/zygisksu ] && [ ! -f /data/adb/modules/zygisksu/disable ]; then
        return 0
    fi
    return 1
}

spoof_pkgs() {
    local v out=""
    v=$(cfg_get spoof_pkgs)
    while [ -n "$v" ]; do
        case "$v" in
            *,*) out="$out ${v%%,*}"; v="${v#*,}" ;;
            *)   out="$out $v"; v="" ;;
        esac
    done
    echo "$out"
}

# 由当前模板生成 per-app 配置。属性行加 prop= 前缀，值里允许空格。
spoof_app_sync() {
    local id="$1" full="$2" ln
    mkdir -p "$CONF_DIR" 2>/dev/null
    : > "$APP_CONF.tmp" 2>/dev/null || return 1
    {
        echo "# 由 fps_unlock.sh 生成，请勿手工编辑"
        echo "enabled=1"
        for ln in $(spoof_pkgs); do
            [ -n "$ln" ] && echo "pkg=$ln"
        done
        spoof_gen "$id" "$full" | while IFS= read -r ln; do
            case "$ln" in
                ''|'#'*) continue ;;
                *=*) echo "prop=$ln" ;;
            esac
        done
    } >> "$APP_CONF.tmp" 2>/dev/null
    mv -f "$APP_CONF.tmp" "$APP_CONF" 2>/dev/null
}

spoof_app_disable() {
    [ -f "$APP_CONF" ] || return 0
    printf '# 已关闭\nenabled=0\n' > "$APP_CONF.tmp" 2>/dev/null &&
        mv -f "$APP_CONF.tmp" "$APP_CONF" 2>/dev/null
    return 0
}

# ── resetprop 探测 ──────────────────────────────────────────
find_resetprop() {
    local c
    for c in /data/adb/magisk/resetprop /data/adb/ksu/bin/resetprop /data/adb/ap/bin/resetprop; do
        [ -x "$c" ] && { echo "$c"; return 0; }
    done
    for c in /data/adb/modules/*/system/bin/resetprop; do
        [ -x "$c" ] && { echo "$c"; return 0; }
    done
    c=$(command -v resetprop 2>/dev/null)
    [ -n "$c" ] && { echo "$c"; return 0; }
    command -v magisk >/dev/null 2>&1 && { echo "magisk"; return 0; }
    return 1
}

setprop_via() {
    local rp="$1" p="$2" v="$3"
    if [ "$rp" = "magisk" ]; then
        magisk --resetprop "$p" "$v" >/dev/null 2>&1
    else
        "$rp" "$p" "$v" >/dev/null 2>&1
    fi
}

# 运行期同步（getprop 立即变化，对已启动的游戏无效）
spoof_apply_live() {
    local rp p v ln n=0
    [ -f "$SPOOF_PROP_SRC" ] || return 1
    rp=$(find_resetprop) || return 1
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in
            ''|'#'*) continue ;;
            ro.*=*)
                p="${ln%%=*}"; v="${ln#*=}"
                [ -n "$v" ] || continue
                setprop_via "$rp" "$p" "$v"
                n=$((n + 1))
                ;;
        esac
    done < "$SPOOF_PROP_SRC"
    [ "$n" -gt 0 ]
}

# 把运行期 resetprop 改过的属性写回真机值（切到 per-app 时用）
spoof_live_restore() {
    local rp ln p v
    rp=$(find_resetprop) || return 0
    [ -f "$ORIG_PROPS" ] || return 0
    while IFS= read -r ln || [ -n "$ln" ]; do
        case "$ln" in
            *=*) p="${ln%%=*}"; v="${ln#*=}" ;;
            *) continue ;;
        esac
        [ -n "$p" ] && [ -n "$v" ] && setprop_via "$rp" "$p" "$v"
    done < "$ORIG_PROPS"
    return 0
}

# ── 伪装开关 ────────────────────────────────────────────────
spoof_on() {
    local id="$1" full="$2" tmp same=0 mode
    [ -n "$id" ] || id=$(cfg_get spoof_template)
    [ -n "$id" ] || id=$(tpl_default)
    tpl_file "$id" >/dev/null || { echo "ERR:template:$id"; return 1; }

    case "$full" in
        0|1) ;;
        *) full=$(cfg_get spoof_full) ;;
    esac
    case "$full" in 0|1) ;; *) full=0 ;; esac

    mode=$(spoof_mode)
    tmp="${SPOOF_PROP_SRC}.new"
    spoof_gen "$id" "$full" > "$tmp" 2>/dev/null || { rm -f "$tmp"; echo "ERR:gen"; return 1; }
    [ -s "$tmp" ] || { rm -f "$tmp"; echo "ERR:empty"; return 1; }
    # 内容与已落盘一致且段仍在：说明只是开机自愈重复调用，不刷新 boot_id，
    # 否则 UI 会把"已生效"误判成"等待重启"。
    if [ -f "$SPOOF_PROP_SRC" ] && cmp -s "$tmp" "$SPOOF_PROP_SRC" && spoof_prop_present; then
        same=1
    fi
    save_orig_props "$tmp"
    mv -f "$tmp" "$SPOOF_PROP_SRC" 2>/dev/null || { rm -f "$tmp"; echo "ERR:write"; return 1; }

    # 配置先落盘：即使后面的属性写入失败，UI 也不会把用户刚选的模板/开关回退。
    cfg_set fps_spoof 1 >/dev/null 2>&1
    cfg_set spoof_template "$id" >/dev/null 2>&1
    cfg_set spoof_full "$full" >/dev/null 2>&1
    mkdir -p "${STATE_SPOOF%/*}" 2>/dev/null

    if [ "$mode" = "app" ]; then
        # 仅游戏进程：撤回全局属性段与运行期改动，交给 Zygisk 在进程内改。
        # 只有确实写过全局段时才逐个 resetprop 还原，纯 app 模式秒完成，
        # 避免 WebUI 写操作被十几次 resetprop 拖到超时。
        if spoof_prop_present; then
            spoof_live_restore
        fi
        spoof_drop_prop
        spoof_app_sync "$id" "$full" || { echo "ERR:appconf"; return 1; }
    else
        spoof_write_prop || { echo "ERR:systemprop"; return 1; }
        spoof_apply_live
        spoof_app_disable
    fi
    # 记录本次开机的 boot_id：同 id 说明还没重启，属性只写进了下次开机。
    # 放在写入成功之后，避免写失败时仍显示「已写入 · 重启后生效」。
    [ "$same" = 1 ] || cat /proc/sys/kernel/random/boot_id > "$STATE_BOOT" 2>/dev/null
    touch "$STATE_SPOOF" 2>/dev/null
    logf "INFO" "机型伪装已开启: $id (full=$full mode=$mode)"
    echo "OK:spoof-on:$id:$full:$mode"
}

spoof_off() {
    spoof_drop_prop
    spoof_app_disable
    spoof_live_restore
    cfg_set fps_spoof 0 >/dev/null 2>&1
    rm -f "$STATE_SPOOF" "$STATE_BOOT" 2>/dev/null
    logf "INFO" "机型伪装已关闭"
    echo "OK:spoof-off"
}

# ── 帧率三层 ────────────────────────────────────────────────
PKG_MAIN="com.tencent.tmgp.pubgmhd"
PKG_QQ="com.tencent.tmgp.sgame"
BACKUP_DIR="$MODDIR/scripts/game/.backup"

find_game_ini() {
    local pkg="$1"
    local base="/sdcard/Android/data/$pkg/files"
    [ -d "$base" ] || return 0
    # 限深：配置只会在 .../Saved/Config/Android/ 下（8 层内），
    # 不限深时游戏资源目录会把 find 拖到十几秒，WebUI 的 status 跟着超时。
    find "$base" -maxdepth 9 \( -name "UserCustom.ini" -o -name "UserSettings.ini" \) 2>/dev/null
}

ini_to_utf8() {
    local f="$1"
    if head -c 2 "$f" 2>/dev/null | od -An -tx1 | grep -qi "ff fe"; then
        iconv -f UTF-16LE -t UTF-8 "$f" 2>/dev/null
    else
        cat "$f" 2>/dev/null
    fi
}

utf8_to_ini() {
    local f="$1" src="$2"
    if head -c 2 "$f" 2>/dev/null | od -An -tx1 | grep -qi "ff fe"; then
        iconv -f UTF-8 -t UTF-16LE "$src" > "$f" 2>/dev/null
    else
        cat "$src" > "$f" 2>/dev/null
    fi
}

patch_ini() {
    local in="$1" out="$2"
    local tmp
    tmp=$(mktemp 2>/dev/null || echo "/data/local/tmp/fps_ini_$$.txt")
    ini_to_utf8 "$in" > "$tmp" 2>/dev/null
    cp -f "$tmp" "$out" 2>/dev/null
    local keys="r.PUBGDeviceFPSLow r.PUBGDeviceFPSMid r.PUBGDeviceFPSHigh r.PUBGDeviceFPSHDR r.PUBGDeviceFPSUltralHigh r.PUBGDeviceFPSDef"
    local k
    for k in $keys; do
        if grep -q "+CVars=${k}=" "$out" 2>/dev/null; then
            sed -i "s|+CVars=${k}=[0-9.]*|+CVars=${k}=120|g" "$out" 2>/dev/null
        fi
    done
    if ! grep -q "r.PUBGDeviceFPSUltralHigh" "$out" 2>/dev/null; then
        printf '\n[DeviceProfile]\n+CVars=r.PUBGDeviceFPSUltralHigh=120\n+CVars=r.PUBGDeviceFPSHigh=120\n' >> "$out" 2>/dev/null
    fi
    rm -f "$tmp" 2>/dev/null
}

apply_system_refresh() {
    settings put system peak_refresh_rate 120.0 2>/dev/null
    settings put system min_refresh_rate 120.0 2>/dev/null
    settings put secure miui_refresh_rate 120 2>/dev/null
    settings put system speed_mode_status 0 2>/dev/null
    logf "INFO" "系统刷新率已锁定 120Hz"
}

apply_game_ini() {
    local n=0
    local f
    for f in $(find_game_ini "$PKG_MAIN"); do
        mkdir -p "$BACKUP_DIR" 2>/dev/null
        local bkp="$BACKUP_DIR/$(echo "$f" | tr '/' '_').bak"
        if [ ! -f "$bkp" ]; then
            cp -f "$f" "$bkp" 2>/dev/null
            # 记下原始路径，关闭时才回得去（文件名里的下划线无法无损反解）
            printf '%s' "$f" > "${bkp}.path" 2>/dev/null
        fi
        local out="${f}.nexus_tmp"
        patch_ini "$f" "$out" 2>/dev/null
        utf8_to_ini "$f" "$out" 2>/dev/null
        rm -f "$out" 2>/dev/null
        n=$((n + 1))
    done
    [ "$n" -gt 0 ] && logf "OK" "已改写游戏帧率配置 $n 个文件" || logf "INFO" "未找到游戏配置文件（游戏未安装或未首次启动）"
    echo "$n"
}

# 关闭时把游戏配置文件还原。只清属性不改 ini，游戏里依旧跑在 120 帧，
# 用户看到的就是「开关关了但没关掉」。
restore_game_ini() {
    local bkp name orig n=0 c s o
    [ -d "$BACKUP_DIR" ] || { echo 0; return 0; }
    for bkp in "$BACKUP_DIR"/*.bak; do
        [ -f "$bkp" ] || continue
        orig=""
        [ -f "${bkp}.path" ] && orig=$(cat "${bkp}.path" 2>/dev/null)
        if [ -z "$orig" ]; then
            # 旧备份没有 sidecar：把文件名里的 _ 还原成 /（纯 shell，不依赖 tr）
            name="${bkp##*/}"; name="${name%.bak}"; name="${name#_}"
            s="$name"; o=""
            while [ -n "$s" ]; do
                c="${s%${s#?}}"; s="${s#?}"
                [ "$c" = "_" ] && c="/"
                o="$o$c"
            done
            orig="/$o"
        fi
        if [ -n "$orig" ] && [ -f "$orig" ]; then
            cp -f "$bkp" "$orig" 2>/dev/null && n=$((n + 1))
        fi
        rm -f "$bkp" "${bkp}.path" 2>/dev/null
    done
    echo "$n"
}

game_running() {
    pgrep -f "$PKG_MAIN" >/dev/null 2>&1 && echo 1 || echo 0
}

do_apply() {
    apply_system_refresh
    apply_game_ini >/dev/null 2>&1
    setprop debug.game.video.support true 2>/dev/null
    setprop debug.game.video.speed true 2>/dev/null
    logf "OK" "帧率解锁已应用"
    echo "OK:applied"
}

do_restore() {
    # 先停守护，否则它可能在还原完成后再把伪装重放回来
    pkill -f "[f]ps_unlock.sh watch" 2>/dev/null
    spoof_off >/dev/null 2>&1
    # 撤销运行期注入的调试属性
    setprop debug.game.video.support "" 2>/dev/null
    setprop debug.game.video.speed "" 2>/dev/null
    # 回滚游戏配置文件：这是「关了还在高帧率」的主因
    local n
    n=$(restore_game_ini)
    # 刷新率交还系统自适应：删掉覆盖项，而不是硬写 60/120（144Hz 屏会被压到 120）
    settings delete system min_refresh_rate >/dev/null 2>&1
    settings delete system peak_refresh_rate >/dev/null 2>&1
    settings delete secure miui_refresh_rate >/dev/null 2>&1
    logf "INFO" "帧率解锁已还原（游戏配置回滚 ${n} 个）"
    echo "OK:restored:$n"
}

do_status() {
    local enabled spoof tpl f full tmodel tdev tbrand tlabel risk model brand fp refresh ini_n prop_on active
    local cur_boot saved_boot need_reboot=0 pkgs
    enabled=$(cfg_get fps_unlock); [ -n "$enabled" ] || enabled=1
    spoof=$(cfg_get fps_spoof);   [ -n "$spoof" ]   || spoof=0
    tpl=$(cfg_get spoof_template); [ -n "$tpl" ]    || tpl=$(tpl_default)
    full=$(cfg_get spoof_full);   [ -n "$full" ]    || full=0
    # 旧版配置没有 spoof_pkgs 键：迁移一次默认包名，之后空列表就是真的空
    pkgs=$(cfg_get spoof_pkgs)
    if [ -z "$pkgs" ] && ! cfg_has spoof_pkgs; then
        pkgs="$DEF_PKGS"
        cfg_set spoof_pkgs "$pkgs" >/dev/null 2>&1
    fi
    f=$(tpl_file "$tpl" 2>/dev/null)
    tmodel=""; tdev=""; tbrand=""; tlabel=""; risk=""
    if [ -n "$f" ]; then
        tmodel=$(tpl_field "$f" model)
        tdev=$(tpl_field "$f" device)
        tbrand=$(tpl_field "$f" brand)
        tlabel=$(tpl_field "$f" label)
        risk=$(tpl_field "$f" risk)
    fi
    model=$(getprop ro.product.model 2>/dev/null)
    brand=$(getprop ro.product.brand 2>/dev/null)
    fp=$(getprop ro.build.fingerprint 2>/dev/null)
    refresh=$(settings get system peak_refresh_rate 2>/dev/null)
    prop_on=0; spoof_prop_present && prop_on=1
    active=0
    if [ -n "$tmodel" ] && [ "$model" = "$tmodel" ]; then active=1; fi
    if [ "$(spoof_mode)" = "app" ]; then
        # per-app 不动全局属性，"生效"看伴生配置是否开着
        active=0
        [ "$(cfg_line_val "$APP_CONF" enabled)" = "1" ] && active=1
    fi
    cur_boot=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
    saved_boot=$(cat "$STATE_BOOT" 2>/dev/null)
    if [ "$(spoof_mode)" != "app" ] && [ -n "$cur_boot" ] && [ "$cur_boot" = "$saved_boot" ]; then
        need_reboot=1
    fi

    ini_n=0
    for f in $(find_game_ini "$PKG_MAIN"); do ini_n=$((ini_n + 1)); done

    echo "ENABLED:${enabled}"
    echo "SPOOF_CFG:${spoof}"
    echo "SPOOF_PROP:${prop_on}"
    echo "SPOOF_ACTIVE:${active}"
    echo "SPOOF_ON:${prop_on}"
    echo "SPOOF_TPL:${tpl}"
    echo "SPOOF_TPL_LABEL:${tlabel}"
    echo "SPOOF_FULL:${full}"
    echo "SPOOF_NEED_REBOOT:${need_reboot}"
    echo "SPOOF_MODE:$(spoof_mode)"
    echo "ZYGISK_READY:$(zygisk_ready && echo 1 || echo 0)"
    echo "ZYGISK_ON:$(zygisk_on && echo 1 || echo 0)"
    echo "APP_CONF:$([ -f "$APP_CONF" ] && echo 1 || echo 0)"
    echo "APP_PKGS:${pkgs}"
    echo "SPOOF_RISK:${risk}"
    echo "SPOOF_TARGET_MODEL:${tmodel}"
    echo "SPOOF_TARGET_DEVICE:${tdev}"
    echo "SPOOF_TARGET_BRAND:${tbrand}"
    echo "SPOOF_MODEL:${tlabel} (${tmodel})"
    echo "MODEL:${model:-未知}"
    echo "BRAND:${brand:-未知}"
    echo "FINGERPRINT:${fp:-未知}"
    echo "REFRESH:${refresh}"
    echo "INI_COUNT:${ini_n}"
    echo "GAME_RUNNING:$(game_running)"
    echo "RESETPROP:$([ -n "$(find_resetprop)" ] && echo 1 || echo 0)"
    echo "ORIG_SNAPSHOT:$([ -s "$ORIG_PROPS" ] && echo 1 || echo 0)"
    echo "TEMPLATE_COUNT:$(tpl_ids | wc -l | tr -d ' ')"
}

# 包名变更后重建 per-app 配置。放后台执行，保证 add/del 立即回 OK，
# 不会被十来次 resetprop / 属性写入拖到 WebUI 桥超时。
spoof_app_replay() {
    [ "$(cfg_get fps_spoof)" = "1" ] || return 0
    [ "$(spoof_mode)" = "app" ] || return 0
    [ -f "$SELF/fps_unlock.sh" ] || return 0
    local id full
    id=$(cfg_get spoof_template); [ -n "$id" ] || id=$(tpl_default)
    full=$(cfg_get spoof_full);   [ -n "$full" ] || full=0
    ( sh "$SELF/fps_unlock.sh" spoof on "$id" "$full" >/dev/null 2>&1 & )
    return 0
}

do_watch() {
    # 常驻守护：system.prop 是持久化的，这里只兜「段被手工删掉」和
    # 「配置开着但属性没写入」两种情况，避免重启后静默失效。
    local spoof tpl full
    while true; do
        spoof=$(cfg_get fps_spoof)
        if [ "$spoof" = "1" ] && ! spoof_prop_present; then
            tpl=$(cfg_get spoof_template); [ -n "$tpl" ] || tpl=$(tpl_default)
            full=$(cfg_get spoof_full);   [ -n "$full" ] || full=0
            spoof_on "$tpl" "$full" >/dev/null 2>&1
        fi
        sleep 15
    done
}

case "${1:-}" in
    status)      do_status ;;
    apply)       do_apply ;;
    restore)     do_restore ;;
    watch)       do_watch ;;
    templates)   tpl_list ;;
    mode)
        case "${2:-}" in
            app|global)
                if cfg_set spoof_mode "$2"; then
                    # 切模式后按当前开关重放一次，避免"配置说 app、实际还留着全局段"
                    if [ "$(cfg_get fps_spoof)" = "1" ]; then
                        spoof_on "$(cfg_get spoof_template)" "$(cfg_get spoof_full)" >/dev/null 2>&1
                    fi
                    echo "OK:mode-$2"
                else
                    echo "ERR:write-failed"
                fi ;;
            *) echo "ERR:usage mode app|global"; exit 1 ;;
        esac ;;
    pkgs)
        _act="${2:-list}"
        _pkg="${3:-}"
        _cur=$(cfg_get spoof_pkgs)
        # 与 status 相同的迁移规则：只在键缺失时带入默认包名
        if [ -z "$_cur" ] && ! cfg_has spoof_pkgs; then _cur="$DEF_PKGS"; fi
        case "$_act" in
            list)
                for _p in $(spoof_pkgs); do echo "$_p"; done ;;
            add)
                case "$_pkg" in
                    ''|*[!A-Za-z0-9._]*) echo "ERR:bad-pkg"; exit 1 ;;
                esac
                case ",$_cur," in
                    *",$_pkg,"*) echo "OK:exists" ;;
                    *)
                        # 空列表时不要拼出前导逗号
                        if [ -n "$_cur" ]; then _cur="$_cur,$_pkg"; else _cur="$_pkg"; fi
                        if cfg_set spoof_pkgs "$_cur"; then
                            spoof_app_replay
                            echo "OK:added"
                        else
                            echo "ERR:write-failed"
                        fi ;;
                esac ;;
            del)
                [ -n "$_pkg" ] || { echo "ERR:bad-pkg"; exit 1; }
                _new=""
                for _p in $(spoof_pkgs); do
                    [ "$_p" = "$_pkg" ] || _new="$_new,$_p"
                done
                _new="${_new#,}"
                if cfg_set spoof_pkgs "$_new"; then
                    spoof_app_replay
                    echo "OK:removed"
                else
                    echo "ERR:write-failed"
                fi ;;
            *) echo "ERR:usage pkgs list|add|del" ; exit 1 ;;
        esac ;;
    spoof)
        case "${2:-}" in
            on)  spoof_on "$3" "$4" ;;
            off) spoof_off ;;
            *)   echo "ERR:usage spoof on <id> [full] | spoof off"; exit 1 ;;
        esac ;;
    full)
        # 单独保存「完整伪装」开关：UI 点一下就要记住，不必等「应用所选模板」
        _fv="${2:-}"
        case "$_fv" in
            0|1) ;;
            *) echo "ERR:usage gamefps full 0|1"; exit 1 ;;
        esac
        if cfg_set spoof_full "$_fv"; then
            if [ "$(cfg_get fps_spoof)" = "1" ]; then
                _rep=$(spoof_on "$(cfg_get spoof_template)" "$_fv" 2>&1)
                case "$_rep" in
                    OK:*) ;;
                    *) logf "WARN" "完整伪装重放失败: $_rep" ;;
                esac
            fi
            echo "OK:full-$_fv"
        else
            echo "ERR:write-failed"
        fi ;;
    spoof-on)    spoof_on "$2" "$3" ;;
    spoof-off)   spoof_off ;;
    tpl-save)    shift; tpl_save "$@" ;;
    tpl-del)     tpl_del "${2:-}" ;;
    confpath)    echo "$CONF" ;;
    set)
        if cfg_set "${2:-}" "${3:-}"; then
            echo "OK:set-$2"
        else
            echo "ERR:write-failed:$2 EXT=$([ -f "$EXT_CONF" ] && echo 1 || echo 0)/$([ -w "$EXT_CONF" ] && echo 1 || echo 0) TPL=$([ -f "$TPL_CONF" ] && echo 1 || echo 0)/$([ -w "$TPL_CONF" ] && echo 1 || echo 0) DIR=$([ -w "$CONF_DIR" ] && echo 1 || echo 0)"
            exit 1
        fi ;;
    start-watch)
        pkill -f "[f]ps_unlock.sh watch" 2>/dev/null
        nohup sh "$0" watch >/dev/null 2>&1 &
        echo "OK:watch-started" ;;
    *) echo "ERR:usage status|apply|restore|watch|templates|spoof|full|mode|pkgs|tpl-save|tpl-del|set|confpath|start-watch" ; exit 1 ;;
esac
