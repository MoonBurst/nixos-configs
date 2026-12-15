#!/usr/bin/env bash

# Centralized binary hooks injected via Nix build contexts with local fallbacks
SWAY_MSG="${NIXOS_SWAYMSG_PATH:-swaymsg}"

# Fall back to standard PATH lookups if running raw source file directly
if [[ "@jqBin@" =~ ^@.*@$ ]]; then
    JQ="jq"
else
    JQ="@jqBin@/bin/jq"
fi

EXCLUSION_LIST="gamescope|geany"

# Verify jq exists before continuing
if ! command -v "$JQ" &> /dev/null; then
    notify-send "Error" "jq command-line parser tool not found"
    exit 1
fi

# 1. Confirm a Sway session is active
if [ -z "$SWAYSOCK" ] && ! pgrep -x "sway" > /dev/null; then
    notify-send "Error" "No active Sway session detected."
    exit 1
fi

if ! command -v "$SWAY_MSG" &> /dev/null && [ ! -f "$SWAY_MSG" ]; then
    notify-send "Error" "swaymsg not found"
    exit 1
fi

# 2. Fetch focused window class parameters under Sway
TARGET_ID=$($SWAY_MSG -t get_tree | $JQ -r '.. | select(.focused?) | (.app_id // .window_properties.class)')

if [ -z "$TARGET_ID" ] || [ "$TARGET_ID" = "null" ]; then
    exit 0
fi

if echo "$TARGET_ID" | grep -qvE "^($EXCLUSION_LIST)$"; then
    $SWAY_MSG [ con_id=__focused__ ] kill
else
    notify-send "Sway" "Cannot kill excluded app: $TARGET_ID"
    exit 0
fi
