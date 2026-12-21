#!/usr/bin/env bash
# Author: Ruben Lopez (Logon84)
# Description: A shell script to switch pipewire sinks (outputs). Optinally it requires notify-send.sh for showing notifications.

# Sink names that match this regex are skipped while switching.
SINKS_TO_SKIP_REGEX='other_sink_name1|Blue_Microphones|iec958-stereo'

status=$(wpctl status -n)

declare -a SINK_IDS=()
declare -a SINK_NAMES=()
ACTIVE_SINK_NAME=''

while IFS=$'\t' read -r id active name; do
  [ -n "$id" ] || continue
  if [[ "$name" =~ $SINKS_TO_SKIP_REGEX ]]; then
    continue
  fi
  SINK_IDS+=("$id")
  SINK_NAMES+=("$name")
  if [ "$active" = "1" ]; then
    ACTIVE_SINK_NAME="$name"
  fi
done < <(printf '%s\n' "$status" | awk '
  /Sinks:/ { in_sinks = 1; next }
  in_sinks && /^[[:space:]]*[├└]─/ { in_sinks = 0 }
  in_sinks && match($0, /[0-9]+\. [^[]+/) {
    text = substr($0, RSTART, RLENGTH)
    sub(/[[:space:]]+$/, "", text)
    name = text
    sub(/^[0-9]+\. /, "", name)
    id = text
    sub(/\. .*$/, "", id)
    active = ($0 ~ /\*/) ? 1 : 0
    print id "\t" active "\t" name
  }')

SINK_ELEMENTS=${#SINK_NAMES[@]}
if [ "$SINK_ELEMENTS" -eq 0 ]; then
  exit 0
fi

NEXT_ARRAY_INDEX=0
for i in "${!SINK_NAMES[@]}"; do
  if [ "${SINK_NAMES[$i]}" = "$ACTIVE_SINK_NAME" ]; then
    NEXT_ARRAY_INDEX=$(((i + 1) % SINK_ELEMENTS))
    break
  fi
done

wpctl set-default "${SINK_IDS[$NEXT_ARRAY_INDEX]}"
