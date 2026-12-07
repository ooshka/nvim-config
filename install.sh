#!/usr/bin/env bash
# Link this checkout to ~/.config/nvim. Idempotent; an existing real directory
# at the target is left untouched.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET="${XDG_CONFIG_HOME:-$HOME/.config}/nvim"
if [ -e "$TARGET" ] && [ ! -L "$TARGET" ]; then
  echo "$TARGET exists and is not a symlink; move it aside and rerun" >&2
  exit 1
fi
mkdir -p "$(dirname "$TARGET")"
ln -sfn "$REPO" "$TARGET"
echo "linked $TARGET -> $REPO"
