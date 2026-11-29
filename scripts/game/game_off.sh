#!/system/bin/sh
MODDIR=${0%/*}/../..
LOG_DIR="$MODDIR/log"
LOG_FILE="$LOG_DIR/game_speed.log"

mkdir -p "$LOG_DIR"

ts=$(date '+%Y-%m-%d %H:%M:%S')

setprop debug.game.video.support false 2>/dev/null
setprop debug.game.video.speed false 2>/dev/null

support_val=$(getprop debug.game.video.support 2>/dev/null)
speed_val=$(getprop debug.game.video.speed 2>/dev/null)

echo "[$ts] [OFF] 游戏三倍速已关闭" >> "$LOG_FILE"
echo "[$ts] [OFF] video.support=$support_val video.speed=$speed_val" >> "$LOG_FILE"
