#!/system/bin/sh
# 电池锁容解除脚本（已移入 scripts/battery/）
# MODDIR 指向模块根目录：scripts/battery/ → ../.. → scripts → ../../.. → 模块根
MODDIR=${0%/*}/../../..
LOG_DIR="/data/adb/modules/LuciferNexus/log"
LOG_FILE="$LOG_DIR/battery_unlock.log"

mkdir -p "$LOG_DIR"

ts() { date '+%Y-%m-%d %H:%M:%S'; }

log() {
    local level="${1:-INFO}"
    local msg="$2"
    [ -z "$msg" ] && level="INFO" && msg="$1"
    echo "[$(ts)] [$level] $msg" >> "$LOG_FILE"
    local n=$(wc -l < "$LOG_FILE" 2>/dev/null || echo "0")
    [ "$n" -gt 500 ] 2>/dev/null && tail -200 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
}

log "INFO" "电池锁容解除脚本启动"
log "INFO" "MODDIR: $MODDIR"

# 获取电池信息
BAT="/sys/class/power_supply/battery"
if [ -d "$BAT" ]; then
    CAP=$(cat "$BAT/capacity" 2>/dev/null || echo "未知")
    TEMP=$(cat "$BAT/temp" 2>/dev/null || echo "0")
    TEMP_C=$((TEMP / 10))
    STATUS=$(cat "$BAT/status" 2>/dev/null || echo "未知")
    log "INFO" "电池信息: 电量=${CAP}% 温度=${TEMP_C}°C 状态=$STATUS"
fi

# 查找电池循环次数节点（支持多种节点路径）
NODE=""
METHOD=""

log "INFO" "开始检测电池循环次数节点..."

# 方法1：高通fake_cycle节点
if [ -f "/sys/class/qcom-battery/fake_cycle" ]; then
    NODE="/sys/class/qcom-battery/fake_cycle"
    METHOD="fake_cycle"
    log "INFO" "检测到fake_cycle节点"
# 方法2：通用cycle_count节点
elif [ -f "/sys/class/power_supply/battery/cycle_count" ]; then
    NODE="/sys/class/power_supply/battery/cycle_count"
    METHOD="cycle_count"
    log "INFO" "检测到cycle_count节点"
# 方法3：batt_cycle_count节点
elif [ -f "/sys/class/power_supply/battery/batt_cycle_count" ]; then
    NODE="/sys/class/power_supply/battery/batt_cycle_count"
    METHOD="batt_cycle_count"
    log "INFO" "检测到batt_cycle_count节点"
# 方法4：batt_charge_cycles节点
elif [ -f "/sys/class/power_supply/battery/batt_charge_cycles" ]; then
    NODE="/sys/class/power_supply/battery/batt_charge_cycles"
    METHOD="batt_charge_cycles"
    log "INFO" "检测到batt_charge_cycles节点"
fi

if [ -z "$NODE" ]; then
    log "ERROR" "未找到电池循环次数节点"
    log "INFO" "尝试的节点路径:"
    log "INFO" "  - /sys/class/qcom-battery/fake_cycle"
    log "INFO" "  - /sys/class/power_supply/battery/cycle_count"
    log "INFO" "  - /sys/class/power_supply/battery/batt_cycle_count"
    log "INFO" "  - /sys/class/power_supply/battery/batt_charge_cycles"
    echo "ERROR:node not found"
    exit 1
fi

log "INFO" "使用节点: $NODE (方法: $METHOD)"

# 设置节点权限
log "INFO" "检查节点写入权限..."
if [ ! -w "$NODE" ] && [ ! -w "$(dirname "$NODE")" ]; then
    log "INFO" "尝试设置节点权限 (chmod 777)"
    chmod 777 "$NODE" 2>/dev/null
fi

if [ ! -w "$NODE" ]; then
    log "ERROR" "节点不可写: $NODE"
    echo "ERROR:node not writable"
    exit 1
fi

log "INFO" "节点可写，继续执行"

# 读取当前循环次数
val=$(cat "$NODE" 2>/dev/null | tr -cd '0-9')
[ -z "$val" ] && val=0

log "INFO" "当前循环次数: $val"

# 计算新的循环次数
CUSTOM_CYCLE="${1:-0}"
if [ "$CUSTOM_CYCLE" -gt 0 ] 2>/dev/null; then
    new=$CUSTOM_CYCLE
    log "INFO" "使用自定义循环次数: $new"
else
    log "INFO" "使用自动映射模式"
    if [ "$val" -lt 100 ]; then new=1
    elif [ "$val" -le 300 ]; then new=10
    elif [ "$val" -le 500 ]; then new=20
    elif [ "$val" -le 700 ]; then new=50
    elif [ "$val" -le 900 ]; then new=80
    elif [ "$val" -le 1000 ]; then new=100
    elif [ "$val" -ge 1001 ]; then new=200
    fi
    log "INFO" "自动映射结果: $val -> $new"
fi

# 写入新的循环次数
log "INFO" "开始写入新的循环次数: $new"
chmod 777 "$NODE" 2>/dev/null
if echo "$new" > "$NODE" 2>/dev/null; then
    log "INFO" "写入成功: $val -> $new"
    echo "OK:$val:$new"
else
    log "ERROR" "写入失败: $val -> $new"
    chmod 644 "$NODE" 2>/dev/null
    echo "ERROR:modify failed"
    exit 1
fi
chmod 644 "$NODE" 2>/dev/null

# 验证写入结果
verify_val=$(cat "$NODE" 2>/dev/null | tr -cd '0-9')
if [ "$verify_val" = "$new" ]; then
    log "INFO" "验证通过: 循环次数已更新为 $new"
else
    log "WARN" "验证结果: 期望=$new 实际=$verify_val"
fi

# 清理电池性能数据
log "INFO" "清理powerkeeper缓存..."
pm clear com.miui.powerkeeper 2>/dev/null
log "INFO" "powerkeeper缓存已清理"

log "INFO" "电池锁容解除完成"
