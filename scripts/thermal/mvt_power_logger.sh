#!/system/bin/sh
# LOVE_8Gen3 — 充电功耗后台记录守护进程
# 与 Web 页面内的 JS 记录器协同：本进程在页面关闭时持续采样电池功耗，
# 将每次充电会话持久化到 JSONL 文件，供 Web 页面打开时加载（单数据来源）。
#
# 调用方式：
#   mvt_power_logger.sh            # 前台运行守护循环（由 service.sh 以 nohup & 启动）
#   mvt_power_logger.sh append     # 追加一条已完成会话（Web 页面调用，按 start 去重）
#   mvt_power_logger.sh list       # 打印 sessions JSONL（供 Web 读取）
#   mvt_power_logger.sh status     # 打印 current.json（供 Web 读取实时曲线）
#
# 已移入 scripts/thermal/，MODDIR 指向模块根（scripts/thermal/../..）

MODDIR="$(cd "$(dirname "$0")/../.." && pwd)"
DATA_DIR="${MODDIR}/scripts"
SESSIONS_FILE="${DATA_DIR}/mvt_power_sessions.jsonl"
CURRENT_FILE="${DATA_DIR}/mvt_power_current.json"
SAMPLES_TMP="${DATA_DIR}/mvt_power_current_samples.tmp"
META_TMP="${DATA_DIR}/mvt_power_current_meta.tmp"
HEARTBEAT_FILE="${DATA_DIR}/mvt_power_logger.heartbeat"
MAX_SESSIONS=30          # 设备上保留的最大会话数（Web 仅展示最近 5 条）
SAMPLE_INTERVAL=5        # 原生采样间隔（秒）

BATTERY="/sys/class/power_supply/battery"

read_sys() {
  cat "$1" 2>/dev/null
}

# 将数值做安全解析（空/非法 → 0）
num() {
  local v="$1"
  case "$v" in
    ''|*[!0-9-]*) echo 0 ;;
    *) echo "$v" ;;
  esac
}

# 追加一条已完成会话；按 start 时间戳去重，避免 Web 与本进程重复写入
append_session() {
  local json="$1"
  [ -z "$json" ] && return 1
  mkdir -p "$DATA_DIR"
  # 去重：若 sessions 中已存在相同 start，则跳过
  local start_val
  start_val=$(echo "$json" | grep -o '"start"[ ]*:[ ]*[0-9]*' | grep -o '[0-9][0-9]*' | head -n1)
  if [ -n "$start_val" ] && grep -q "\"start\":[ ]*$start_val" "$SESSIONS_FILE" 2>/dev/null; then
    return 0
  fi
  echo "$json" >> "$SESSIONS_FILE"
  # 轮转：仅保留最后 MAX_SESSIONS 行
  local lines
  lines=$(wc -l < "$SESSIONS_FILE" 2>/dev/null | tr -d ' ')
  if [ "${lines:-0}" -gt "$MAX_SESSIONS" ]; then
    local keep=$((lines - MAX_SESSIONS))
    [ "$keep" -gt 0 ] && sed -i "1,${keep}d" "$SESSIONS_FILE" 2>/dev/null
  fi
  return 0
}

# 由当前进行中会话的元信息 + 采样文件组装完整会话 JSON
assemble_current_session() {
  local end_ts="$1"
  local start_val peak avg_sum avg_cnt start_level cap_mah dur
  start_val=$(grep '^start=' "$META_TMP" 2>/dev/null | cut -d'=' -f2)
  start_level=$(grep '^startLevel=' "$META_TMP" 2>/dev/null | cut -d'=' -f2)
  cap_mah=$(grep '^capacityMah=' "$META_TMP" 2>/dev/null | cut -d'=' -f2)
  peak=$(grep '^peak=' "$META_TMP" 2>/dev/null | cut -d'=' -f2)
  avg_sum=$(grep '^avgSum=' "$META_TMP" 2>/dev/null | cut -d'=' -f2)
  avg_cnt=$(grep '^avgCnt=' "$META_TMP" 2>/dev/null | cut -d'=' -f2)
  [ -z "$start_val" ] && return 1
  [ -z "$peak" ] && peak=0
  [ -z "$avg_sum" ] && avg_sum=0
  [ -z "$avg_cnt" ] && avg_cnt=0
  [ -z "$start_level" ] && start_level=0
  [ -z "$cap_mah" ] && cap_mah=0
  dur=$(( (end_ts - start_val) / 1000 ))
  # samples 全部读出（每行一个 {t,w,temp,level}），拼成数组
  local samples=""
  if [ -f "$SAMPLES_TMP" ]; then
    samples=$(awk 'BEGIN{first=1; printf "["} { if(!first) printf ","; printf "%s", $0; first=0 } END{ printf "]" }' "$SAMPLES_TMP" 2>/dev/null)
  fi
  [ -z "$samples" ] && samples="[]"
  printf '{"start":%s,"end":%s,"peak":%s,"avgSum":%s,"avgCnt":%s,"startLevel":%s,"capacityMah":%s,"durationSec":%s,"samples":%s}' \
    "$start_val" "$end_ts" "$peak" "$avg_sum" "$avg_cnt" "$start_level" "$cap_mah" "$dur" "$samples"
}

case "$1" in
  append)
    append_session "$2"
    exit $?
    ;;
  list)
    cat "$SESSIONS_FILE" 2>/dev/null
    exit 0
    ;;
  status)
    cat "$CURRENT_FILE" 2>/dev/null
    exit 0
    ;;
esac

# ===== 守护循环 =====
mkdir -p "$DATA_DIR"
touch "$SESSIONS_FILE" 2>/dev/null

charging_now=0
last_charging=0
not_charging_count=0

while true; do
  echo "$(date +%s)" > "$HEARTBEAT_FILE" 2>/dev/null

  status=$(read_sys "$BATTERY/status")
  current=$(num "$(read_sys "$BATTERY/current_now")")
  voltage=$(num "$(read_sys "$BATTERY/voltage_now")")
  temp=$(num "$(read_sys "$BATTERY/temp")")
  level=$(num "$(read_sys "$BATTERY/capacity")")
  full=$(num "$(read_sys "$BATTERY/charge_full")")
  [ "$full" = "0" ] && full=$(num "$(read_sys "$BATTERY/charge_full_design")")

  case "$status" in
    # 充电态含 Charging 与 Full（已充满仍连接）：避免满电时 status 在二者间抖动被误判结束
    Charging|"Fast Charging"|"Wireless Charging"|"Full") charging_now=1 ;;
    *) charging_now=0 ;;
  esac

  now=$(date +%s)000   # 毫秒时间戳，与 Web 端一致

  if [ "$charging_now" = "1" ]; then
    power_w="0"
    if [ "$current" -gt 0 ] && [ "$voltage" -gt 0 ]; then
      cur_a=$(awk "BEGIN{ if ($current>100000) print $current/1000000; else print $current/1000 }")
      vol_v=$(awk "BEGIN{ if ($voltage>100000) print $voltage/1000000; else print $voltage/1000 }")
      power_w=$(awk "BEGIN{ printf \"%.4f\", $cur_a*$vol_v }")
    fi
    temp_c=$(awk "BEGIN{ if ($temp>1000) print $temp/1000; else print ($temp>0?$temp/10:0) }")
    cap_mah=$(awk "BEGIN{ if ($full>1000) print int($full/1000); else print 0 }")

    if [ "$last_charging" = "0" ]; then
      # 充电开始：新建会话
      : > "$SAMPLES_TMP"
      : > "$META_TMP"
      echo "start=$now" > "$META_TMP"
      echo "startLevel=$level" >> "$META_TMP"
      echo "capacityMah=$cap_mah" >> "$META_TMP"
      echo "peak=0" >> "$META_TMP"
      echo "avgSum=0" >> "$META_TMP"
      echo "avgCnt=0" >> "$META_TMP"
    fi

    # 追加采样点
    echo "{\"t\":$now,\"w\":$power_w,\"temp\":$temp_c,\"level\":$level}" >> "$SAMPLES_TMP"
    # 更新峰值/均值
    cur_peak=$(grep '^peak=' "$META_TMP" | cut -d'=' -f2)
    cur_sum=$(grep '^avgSum=' "$META_TMP" | cut -d'=' -f2)
    cur_cnt=$(grep '^avgCnt=' "$META_TMP" | cut -d'=' -f2)
    cur_peak=$(awk "BEGIN{ if ($power_w+0 > $cur_peak+0) print $power_w+0; else print $cur_peak+0 }")
    cur_sum=$(awk "BEGIN{ print $cur_sum+0 + $power_w+0 }")
    cur_cnt=$((cur_cnt + 1))
    {
      echo "start=$(grep '^start=' "$META_TMP" | cut -d'=' -f2)"
      echo "startLevel=$(grep '^startLevel=' "$META_TMP" | cut -d'=' -f2)"
      echo "capacityMah=$(grep '^capacityMah=' "$META_TMP" | cut -d'=' -f2)"
      echo "peak=$cur_peak"
      echo "avgSum=$cur_sum"
      echo "avgCnt=$cur_cnt"
    } > "$META_TMP"

    # 写当前会话快照供 Web 实时读取（仅充电中）
    assembled=$(assemble_current_session "$now")
    echo "$assembled" > "$CURRENT_FILE"
    last_charging=1
  else
    # 充电结束判定加去抖：单帧 status 非 Charging 不直接固化会话。
    # 原因：满电时 status 会在 Charging/Full 间抖动、拔线瞬间 status 也可能瞬态跳变，
    # 单帧误判会掐断正在记录的会话（表现为「结束充电瞬间就停止了记录」）。
    # 需连续 N 个采样（默认 3×5s=15s）非充电才确认为真正结束。
    if [ "$last_charging" = "1" ] && [ -f "$META_TMP" ]; then
      not_charging_count=$((not_charging_count + 1))
      if [ "$not_charging_count" -ge 3 ]; then
        # 确认结束：先补采一个结束帧（电量/温度为最后一刻真实值，功率记为 0 表示停止充电）
        # 使曲线平滑闭环、不丢失结束瞬间数据，再固化会话
        lvl=$(num "$(read_sys "$BATTERY/capacity")")
        tp=$(num "$(read_sys "$BATTERY/temp")")
        tpc=$(awk "BEGIN{ if ($tp>1000) print $tp/1000; else print ($tp>0?$tp/10:0) }")
        if [ -f "$SAMPLES_TMP" ]; then
          last_line=$(tail -n 1 "$SAMPLES_TMP" 2>/dev/null)
          last_temp=$(echo "$last_line" | grep -o '"temp":[ ]*[0-9.]*' | grep -o '[0-9.][0-9.]*' | head -n1)
        fi
        [ -z "$last_temp" ] && last_temp=0
        echo "{\"t\":$now,\"w\":0,\"temp\":$tpc,\"level\":$lvl}" >> "$SAMPLES_TMP"
        final=$(assemble_current_session "$now")
        if [ -n "$final" ]; then
          append_session "$final"
        fi
        rm -f "$CURRENT_FILE" "$SAMPLES_TMP" "$META_TMP"
        not_charging_count=0
      fi
      # 未达阈值：保持当前会话（可能是满电抖动/瞬态），继续等待下一帧恢复充电
    else
      # 本就不是充电态或会话已空：复位计数，避免遗留脏状态
      not_charging_count=0
    fi
    # 仅在确认结束时才置 last_charging=0；抖动期间保持 1，避免新建会话时丢失起始信息
    if [ "$last_charging" = "1" ] && [ ! -f "$META_TMP" ]; then
      last_charging=0
    fi
  fi

  sleep "$SAMPLE_INTERVAL"
done
