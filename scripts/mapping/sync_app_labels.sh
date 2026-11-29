#!/system/bin/sh
# LOVE: sync installed app display names (labels) to cache file
# Called in background by WebUI "Sync app names" button.
# Progress is written to LOG_FILE for frontend polling.
# Usage: sh sync_app_labels.sh <cache_file> <done_file> <log_file>

CACHE_FILE="$1"
DONE_FILE="$2"
LOG_FILE="$3"

# Defaults
[ -z "$CACHE_FILE" ] && CACHE_FILE="/data/adb/modules/LuciferNexus/scripts/mapping/app_labels.cache"
[ -z "$DONE_FILE" ]  && DONE_FILE="$CACHE_FILE.done"
[ -z "$LOG_FILE" ]   && LOG_FILE="/data/adb/modules/LuciferNexus/scripts/mapping/app_labels.log"

echo "BOOT pid=$$ uid=$(id -u) date=$(date '+%F %T')" > "$LOG_FILE"
echo "CACHE=$CACHE_FILE" >> "$LOG_FILE"

rm -f "$DONE_FILE"
: > "$CACHE_FILE"

# List all installed packages (user + system)
PKGS=$(pm list packages 2>>"$LOG_FILE" | sed 's/^package://')
PKG_COUNT=$(printf '%s\n' "$PKGS" | sed '/^$/d' | wc -l)
echo "PKG_COUNT=$PKG_COUNT" >> "$LOG_FILE"

n=0
written=0
for p in $PKGS; do
  [ -z "$p" ] && continue
  n=$((n + 1))
  # Extract label from pm dump (compatible with "ApplicationLabel:" / "applicationLabel="), skip empty labels
  l=$(pm dump "$p" 2>/dev/null | grep -m1 -E 'ApplicationLabel:|applicationLabel=' | sed -E 's/.*(ApplicationLabel:[[:space:]]*|applicationLabel=)"?([^"]*)"?.*/\2/' | tr -d '\n\r\t')
  if [ -n "$l" ]; then
    printf '%s=%s\n' "$p" "$l" >> "$CACHE_FILE"
    written=$((written + 1))
  fi
  # Write progress every 10 packages
  if [ $((n % 10)) -eq 0 ]; then
    echo "PROGRESS n=$n/$PKG_COUNT written=$written" >> "$LOG_FILE"
  fi
done
echo "DONE n=$n/$PKG_COUNT written=$written" >> "$LOG_FILE"
echo done > "$DONE_FILE"
