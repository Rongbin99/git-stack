#!/usr/bin/env bash
# Install git-stack (Graphite-lite + GitHub Stack UI).
#
# From a clone:
#   git clone https://github.com/bryanwonggy/git-stack && cd git-stack && ./install.sh
#
# One-liner:
#   curl -fsSL https://raw.githubusercontent.com/bryanwonggy/git-stack/main/install.sh | bash
set -euo pipefail

REPO_SLUG="${GIT_STACK_REPO:-bryanwonggy/git-stack}"
REPO_URL="${GIT_STACK_URL:-https://github.com/${REPO_SLUG}.git}"
RAW_BASE="${GIT_STACK_RAW:-https://raw.githubusercontent.com/${REPO_SLUG}/main}"
INSTALL_DIR="${GIT_STACK_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/git-stack}"
# Where the `gt` executable lands, for non-interactive callers (scripts, CI,
# coding agents) that never source ~/.zshrc and so never see the shell function.
BIN_DIR="${GIT_STACK_BIN:-$HOME/.local/bin}"
ZSHRC="${ZDOTDIR:-$HOME}/.zshrc"
MARKER_BEGIN="# >>> git-stack >>>"
MARKER_END="# <<< git-stack <<<"

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
ok()   { printf '  ✓ %s\n' "$*"; }
warn() { printf '  ⚠ %s\n' "$*"; }
info() { printf '  → %s\n' "$*"; }

# Non-zero when something a scripted install needs to know about went wrong. The
# install still completes every step; only the final exit status changes.
STATUS=0

# Follow symlinks to the real file. Not `readlink -f`: that is GNU-only, and the
# macOS this installs on ships the BSD readlink without it.
resolve_path() {
  local p=$1 t n=0
  while [[ -L "$p" ]] && (( n++ < 32 )); do
    t="$(readlink "$p")"
    case "$t" in
      /*) p=$t ;;
      *)  p="$(cd "$(dirname "$p")" && pwd)/$t" ;;
    esac
  done
  printf '%s\n' "$p"
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"

need_cmd() {
  local cmd=$1 tip=$2
  if command -v "$cmd" >/dev/null 2>&1; then
    ok "$cmd found ($(command -v "$cmd"))"
    return 0
  fi
  warn "$cmd missing — $tip"
  return 1
}

download_raw() {
  local path=$1 dest=$2
  if curl -fsSL "$RAW_BASE/$path" -o "$dest"; then
    return 0
  fi
  if command -v gh >/dev/null 2>&1; then
    gh api -H "Accept: application/vnd.github.raw" "repos/${REPO_SLUG}/contents/${path}" > "$dest"
    return
  fi
  return 1
}

install_files() {
  mkdir -p "$INSTALL_DIR"
  if [[ -n "${SCRIPT_DIR:-}" && -f "$SCRIPT_DIR/git-stack.zsh" ]]; then
    info "Installing from local checkout ($SCRIPT_DIR)"
    cp "$SCRIPT_DIR/git-stack.zsh" "$INSTALL_DIR/git-stack.zsh"
    [[ -f "$SCRIPT_DIR/uninstall.sh" ]] && cp "$SCRIPT_DIR/uninstall.sh" "$INSTALL_DIR/uninstall.sh"
    [[ -f "$SCRIPT_DIR/README.md" ]] && cp "$SCRIPT_DIR/README.md" "$INSTALL_DIR/README.md"
  else
    info "Downloading from $REPO_SLUG"
    download_raw git-stack.zsh "$INSTALL_DIR/git-stack.zsh"
    download_raw uninstall.sh "$INSTALL_DIR/uninstall.sh" 2>/dev/null || true
    download_raw README.md "$INSTALL_DIR/README.md" 2>/dev/null || true
  fi
  chmod +x "$INSTALL_DIR/git-stack.zsh" 2>/dev/null || true
  [[ -f "$INSTALL_DIR/uninstall.sh" ]] && chmod +x "$INSTALL_DIR/uninstall.sh"
  ok "Installed to $INSTALL_DIR"
}

# git-stack.zsh is both a library and an executable, so the PATH entry is a
# symlink to the one installed copy rather than a wrapper that could drift.
install_bin() {
  local link="$BIN_DIR/gt" target="$INSTALL_DIR/git-stack.zsh"

  if [[ -e "$link" || -L "$link" ]]; then
    local existing=""
    existing="$(readlink "$link" 2>/dev/null || true)"
    if [[ "$existing" != "$target" ]]; then
      # Could be Graphite's real `gt`, or someone else's script. Never clobber it.
      warn "$link already exists and is not ours — leaving it alone"
      info "Remove it (or set GIT_STACK_BIN=<dir>) to get the gt executable"
      info "Non-interactive callers can still use: $target"
      return 0
    fi
  fi

  mkdir -p "$BIN_DIR"
  ln -sfn "$target" "$link"
  ok "Linked $link -> $target"

  case ":$PATH:" in
    *":$BIN_DIR:"*) ;;
    *) # Off PATH leaves `gt` exactly as unreachable for scripts and agents as a
       # shadowed link, so it reports the same way — with its own message, since
       # the remedy is different.
       warn "$BIN_DIR is not on your PATH — scripts and agents cannot run gt yet"
       info "Add it: echo 'export PATH=\"\$PATH:$BIN_DIR\"' >> $ZSHRC"
       info "Until then, scripts must call this tool by path: $link"
       STATUS=1
       return 0 ;;
  esac

  # On PATH is not the same as reachable. An earlier PATH entry — Graphite's own
  # `gt`, most likely — silently wins for exactly the scripted callers this link
  # exists for, so check what `gt` actually resolves to. Compare resolved paths:
  # our own entry is a symlink whose name says nothing about its target.
  local winner=""
  winner="$(command -v gt 2>/dev/null || true)"
  if [[ -z "$winner" ]]; then
    warn "'gt' still does not resolve on PATH even though $BIN_DIR is on it"
    info "Check that $BIN_DIR and $target are readable and executable"
    info "Scripts can call it directly meanwhile: $link"
    STATUS=1
  elif [[ "$(resolve_path "$winner")" != "$(resolve_path "$link")" ]]; then
    warn "'gt' resolves to $winner, NOT the link just made at $link"
    info "$winner comes earlier on your PATH, so it will win for scripts and agents"
    info "Fix: put $BIN_DIR first — export PATH=\"$BIN_DIR:\$PATH\" — or remove $winner"
    info "(Graphite installs a 'gt' of its own: brew uninstall graphite)"
    info "Until then, scripts must call this tool by path: $link"
    STATUS=1
  else
    ok "$BIN_DIR is on PATH"
  fi
  return 0
}

wire_zshrc() {
  local block
  block=$(cat <<EOF
$MARKER_BEGIN
# git-stack — Graphite-lite + GitHub Stack UI
#   gt c / m / ss / sync / ls / track / co / up / down
source $INSTALL_DIR/git-stack.zsh
$MARKER_END
EOF
)

  touch "$ZSHRC"
  if grep -Fq "$MARKER_BEGIN" "$ZSHRC" 2>/dev/null; then
    # Refresh existing block in place. Done in bash rather than awk because BSD
    # awk rejects newlines in -v assignments.
    local tmp line skip=0
    tmp=$(mktemp)
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ "$line" == "$MARKER_BEGIN" ]]; then
        printf '%s\n' "$block"
        skip=1
        continue
      fi
      if [[ "$line" == "$MARKER_END" ]]; then
        skip=0
        continue
      fi
      (( skip )) || printf '%s\n' "$line"
    done < "$ZSHRC" > "$tmp"
    mv "$tmp" "$ZSHRC"
    ok "Updated existing git-stack block in $ZSHRC"
  elif grep -Eq 'source .*/git-stack\.zsh' "$ZSHRC" 2>/dev/null; then
    ok "Existing source of git-stack.zsh found in $ZSHRC (left as-is)"
  else
    printf '\n%s\n' "$block" >> "$ZSHRC"
    ok "Appended git-stack block to $ZSHRC"
  fi
}

check_deps() {
  bold "Checking dependencies"
  local missing=0
  need_cmd zsh  "required (brew install zsh)" || missing=1
  need_cmd git  "required (xcode-select --install / brew install git)" || missing=1
  need_cmd gh   "required for submit/sync (brew install gh)" || missing=1
  need_cmd jq   "required for gt ss --ai (brew install jq)" || true
  need_cmd fzf  "recommended — without it gt co falls back to a numbered list (brew install fzf)" || true
  need_cmd claude "required for gt ss --ai — install Claude Code: https://claude.ai/code" || true

  if ! command -v fzf >/dev/null 2>&1 && command -v brew >/dev/null 2>&1 && [[ -t 0 ]]; then
    read -r -p "  Install fzf now for the fuzzy gt co picker? [Y/n] " ans
    ans=${ans:-Y}
    if [[ "$ans" =~ ^[Yy]$ ]]; then
      brew install fzf || warn "fzf install failed — gt co will use the numbered picker"
    fi
  fi

  if command -v gh >/dev/null 2>&1; then
    if gh stack link --help >/dev/null 2>&1; then
      ok "gh stack extension present"
    else
      warn "gh stack not installed — plain PRs will work; for GitHub Stack UI:"
      info "gh extension install github/gh-stack"
      if [[ -t 0 ]]; then
        read -r -p "  Install gh-stack now? [Y/n] " ans
        ans=${ans:-Y}
        if [[ "$ans" =~ ^[Yy]$ ]]; then
          gh extension install github/gh-stack || warn "gh-stack install failed (may need org preview access)"
        fi
      fi
    fi
  fi

  # Graphite collision. Resolve symlinks before judging: our own PATH entry is a
  # symlink whose name says nothing about where it points.
  if command -v gt >/dev/null 2>&1 && [[ "$(type -t gt 2>/dev/null || true)" != "function" ]]; then
    local gt_path gt_real
    gt_path=$(command -v gt)
    gt_real="$(readlink "$gt_path" 2>/dev/null || true)"
    [[ -n "$gt_real" ]] || gt_real="$gt_path"
    if [[ "$gt_real" != *git-stack* ]]; then
      warn "A 'gt' binary already exists at $gt_path"
      info "Uninstall Graphite first if you want this tool: brew uninstall graphite"
    fi
  fi

  return 0
}

ensure_claude_login() {
  bold "Claude login (needed for gt ss --ai)"
  if ! command -v claude >/dev/null 2>&1; then
    warn "Claude CLI not found."
    info "Install Claude Code, then run: claude auth login"
    info "Download: https://claude.ai/code"
    return 0
  fi

  local status logged_in email
  status=$(claude auth status 2>/dev/null || true)
  logged_in=$(printf '%s' "$status" | jq -r '.loggedIn // false' 2>/dev/null || echo false)
  email=$(printf '%s' "$status" | jq -r '.email // empty' 2>/dev/null || true)

  if [[ "$logged_in" == "true" ]]; then
    ok "Claude logged in${email:+ as $email}"
    return 0
  fi

  warn "Claude is not logged in."
  info "gt ss --ai needs Claude to generate PR titles/descriptions."
  if [[ ! -t 0 ]]; then
    warn "Non-interactive install — after this finishes, run: claude auth login"
    return 0
  fi

  read -r -p "  Log in to Claude now? [Y/n] " ans
  ans=${ans:-Y}
  if [[ "$ans" =~ ^[Yy]$ ]]; then
    claude auth login || {
      warn "Login did not complete. Run later: claude auth login"
      return 0
    }
    status=$(claude auth status 2>/dev/null || true)
    email=$(printf '%s' "$status" | jq -r '.email // empty' 2>/dev/null || true)
    if printf '%s' "$status" | jq -e '.loggedIn == true' >/dev/null 2>&1; then
      ok "Claude logged in${email:+ as $email}"
    else
      warn "Still not logged in. Run: claude auth login"
    fi
  else
    warn "Skipped. Before using --ai, run: claude auth login"
  fi
}

main() {
  bold "Installing git-stack"
  install_files
  install_bin
  wire_zshrc
  echo
  check_deps
  echo
  ensure_claude_login
  echo
  bold "Done"
  info "Reload your shell:  source $ZSHRC"
  info "Then try:           gt help"
  info "Update later:       gt update"
  info "Submit with AI:     gt ss --ai"
  info "For scripts/agents: $BIN_DIR/gt help  (no shell setup needed)"
  info "Uninstall:          $INSTALL_DIR/uninstall.sh"
  if [[ "$STATUS" != 0 ]]; then
    echo
    warn "Installed, but 'gt' is not reachable for scripts (see above) — exiting $STATUS"
  fi
  return "$STATUS"
}

main "$@"
