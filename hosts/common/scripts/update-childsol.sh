#!/usr/bin/env bash
# Pull the latest config on childsol and switch to it.
# Run from moonbeauty: hosts/common/scripts/update-childsol.sh
set -euo pipefail

HOST="${1:-childsol}"

ssh -t "$HOST" 'bash -s' <<'EOF'
set -euo pipefail
cd "$HOME/nix"

git fetch origin

if [ -n "$(git status --porcelain)" ]; then
  echo "Saving local uncommitted changes to a stash..."
  git stash push --include-untracked -m "auto-stash before update $(date +%F-%H%M)"
fi

git pull --ff-only origin main
echo "Config is now at: $(git log -1 --oneline)"

sudo nixos-rebuild switch --flake .#childsol
EOF
