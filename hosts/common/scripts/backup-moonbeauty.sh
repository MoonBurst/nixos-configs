#!/usr/bin/env bash
set -euo pipefail

SETTINGS="$HOME/.config/moonbeauty/settings.json"
FRIEND_PROFILES="$HOME/.local/share/moonbeauty/friend_profiles.json"
AVATARS="$HOME/.local/share/moonbeauty/avatars"
PASS_DIR="$HOME/.local/share/pass"
FLAKE_PATH="$HOME/nix"
AGE_KEY="$HOME/.config/sops/age/moon_keys.txt"

if [ ! -f "$SETTINGS" ]; then
  echo "No moonbeauty settings found; skipping resources.tar update."
  exit 0
fi

if [ ! -f "$AGE_KEY" ]; then
  echo "Warning: Age key '$AGE_KEY' not found. Skipping resources.tar update."
  exit 1
fi

STAGE="$(mktemp -d)"
TEMP_TAR="$(mktemp)"
trap 'rm -rf "$STAGE" "$TEMP_TAR"' EXIT

mkdir -p "$STAGE/.config/moonbeauty" \
  "$STAGE/.local/share/moonbeauty/avatars"
chmod 700 "$STAGE/.config/moonbeauty" "$STAGE/.local/share/moonbeauty"

cp -a "$SETTINGS" "$STAGE/.config/moonbeauty/settings.json"

if [ -f "$FRIEND_PROFILES" ]; then
  cp -a "$FRIEND_PROFILES" "$STAGE/.local/share/moonbeauty/friend_profiles.json"
fi

if [ -f "$AVATARS/fallback.png" ]; then
  cp -a "$AVATARS/fallback.png" "$STAGE/.local/share/moonbeauty/avatars/fallback.png"
fi

if [ -f "$FRIEND_PROFILES" ]; then
  NAMES_FILE="$FRIEND_PROFILES"
else
  NAMES_FILE="$SETTINGS"
fi

jq -r 'if type == "array" then (.[]?.name // empty) else (.friend_profiles[]?.name // empty) end' "$NAMES_FILE" |
while IFS= read -r name; do
  [ -n "$name" ] || continue
  src="$AVATARS/$name/$name.png"
  if [ -f "$src" ]; then
    mkdir -p "$STAGE/.local/share/moonbeauty/avatars/$name"
    cp -a "$src" "$STAGE/.local/share/moonbeauty/avatars/$name/$name.png"
  fi
done

if [ -d "$PASS_DIR" ]; then
  cp -a "$PASS_DIR" "$STAGE/.local/share/pass"
else
  echo "Warning: Password store '$PASS_DIR' not found; archive will not contain it."
fi

tar -cf "$TEMP_TAR" -C "$STAGE" .config .local
sops --encrypt --age "$(age-keygen -y "$AGE_KEY")" "$TEMP_TAR" > "$FLAKE_PATH/resources.tar"
echo "Moonbeauty settings, avatars, and password store archive backup complete."
