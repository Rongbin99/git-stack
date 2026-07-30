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
  skip=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == "$MARKER_BEGIN" ]]; then skip=1; continue; fi
    if [[ "$line" == "$MARKER_END" ]]; then skip=0; continue; fi
    (( skip )) || printf '%s\n' "$line"
  done < "$ZSHRC" > "$tmp"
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
