#!/usr/bin/env bash
# Remove git-stack from this machine.
set -euo pipefail

INSTALL_DIR="${GIT_STACK_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/git-stack}"
ZSHRC="${ZDOTDIR:-$HOME}/.zshrc"
MARKER_BEGIN="# >>> git-stack >>>"
MARKER_END="# <<< git-stack <<<"

ok() { printf '  ✓ %s\n' "$*"; }
info() { printf '  → %s\n' "$*"; }

if [[ -f "$ZSHRC" ]] && grep -Fq "$MARKER_BEGIN" "$ZSHRC"; then
  tmp=$(mktemp)
  awk -v begin="$MARKER_BEGIN" -v end="$MARKER_END" '
    $0 == begin { skip=1; next }
    $0 == end { skip=0; next }
    !skip { print }
  ' "$ZSHRC" > "$tmp"
  mv "$tmp" "$ZSHRC"
  ok "Removed git-stack block from $ZSHRC"
else
  info "No marked git-stack block found in $ZSHRC (check for a manual source line)"
fi

if [[ -d "$INSTALL_DIR" ]]; then
  rm -rf "$INSTALL_DIR"
  ok "Removed $INSTALL_DIR"
fi

info "Open a new shell (or unfunction gt) to drop the loaded function."
