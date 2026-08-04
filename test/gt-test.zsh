#!/usr/bin/env zsh
# Test harness for git-stack.
#
#   ./test/gt-test.zsh            run everything
#   ./test/gt-test.zsh -v         also print the output of every case
#
# What it proves, and why it is shaped this way:
#
#  * git-stack is a zsh library that ~/.zshrc sources AND an executable on PATH.
#    Those are two different entry points into one dispatcher, so every
#    behavioural case runs through more than one of:
#      exec     — the installed executable, invoked directly
#      zsh -c   — a NON-interactive shell, i.e. what an agent or CI gets
#      zsh -ic  — an interactive-shaped shell with the library sourced, i.e. what
#                 the human at the keyboard gets; also proves the function still
#                 shadows the PATH executable
#      pty      — a real terminal (see pty_run.py), the only way to exercise the
#                 fzf/numbered pickers and confirm they were left alone
#
#  * Everything happens in one mktemp -d: a throwaway `git init` repo, plus a
#    throwaway install prefix, bin dir and ZDOTDIR. The harness never touches
#    ~/.local/share/git-stack, ~/.local/bin or ~/.zshrc, and never runs gt inside
#    a worktree of a real clone — stack state lives in git config, which git
#    worktrees SHARE, so testing in-place would scribble on the developer's
#    branches.

emulate -L zsh
# Deliberately NOT err_return/no_unset: a failing assertion must be recorded and
# the run must continue, so the report covers every case rather than the first.

typeset -g REPO=${0:A:h:h}
typeset -g VERBOSE=0
[[ "${1:-}" == (-v|--verbose) ]] && VERBOSE=1

typeset -g WORK PREFIX BIN BIN_ALT BIN_PATHED BIN_NOPATH SHADOWBIN ZDOT TESTREPO FAKEBIN PYTHON
typeset -g SUBREPO
typeset -g _out="" _rc=0
typeset -gi PASSED=0 FAILED=0 SKIPPED=0
typeset -ga FAILURES=()

# PATH without homebrew, so fzf is absent and the no-picker paths are reachable.
typeset -g BARE_PATH=/usr/bin:/bin:/usr/sbin:/sbin

# ---------------------------------------------------------------------------
# reporting
# ---------------------------------------------------------------------------

_c() { [[ -t 1 && -z "$NO_COLOR" ]] && print -n -- $'\e['"$1"'m'"$2"$'\e[0m' || print -n -- "$2"; }

pass() {
  (( PASSED++ ))
  print -- "$(_c 32 '  ✓') $1"
  if (( VERBOSE )) && [[ -n "$_out" ]]; then
    print -r -- "${(F)${(f)_out}/#/        }"
  fi
}
fail() {
  (( FAILED++ ))
  FAILURES+=("$1")
  print -- "$(_c 31 '  ✗') $1"
  print -- "      rc=$_rc  output:"
  print -r -- "${(F)${(f)_out}/#/        }"
}
skip() { (( SKIPPED++ )); print -- "$(_c 33 '  ‑') $1 (skipped)" }
group() { print; print -- "$(_c '1;36' "▸ $1")" }

assert_rc() {
  local want=$1 label=$2
  (( _rc == want )) && pass "$label — rc=$want" || fail "$label — expected rc=$want, got rc=$_rc"
}
assert_has() {
  local needle=$1 label=$2
  [[ "$_out" == *"$needle"* ]] && pass "$label — output has '$needle'" \
    || fail "$label — output missing '$needle'"
}
assert_lacks() {
  local needle=$1 label=$2
  [[ "$_out" != *"$needle"* ]] && pass "$label — output free of '$needle'" \
    || fail "$label — output unexpectedly contains '$needle'"
}
assert_branch() {
  local want=$1 label=$2 got
  got=$(git -C "$TESTREPO" rev-parse --abbrev-ref HEAD)
  [[ "$got" == "$want" ]] && pass "$label — on '$want'" \
    || fail "$label — expected branch '$want', on '$got'"
}
assert_eq() {
  local a=$1 b=$2 label=$3
  [[ "$a" == "$b" ]] && pass "$label" || fail "$label — '$a' != '$b'"
}

# ---------------------------------------------------------------------------
# invocation modes — each sets $_out (stdout+stderr) and $_rc
# ---------------------------------------------------------------------------

# The installed executable, run directly. No TTY, no shell rc files.
run_exec() {
  _out=$(cd "$TESTREPO" && PATH="$BARE_PATH" "$BIN/gt" "$@" 2>&1 </dev/null) && _rc=0 || _rc=$?
}

# Non-interactive shell resolving `gt` from PATH. This is the case that used to
# fail outright with "gt: command not found".
run_zshc() {
  _out=$(PATH="$BIN:$BARE_PATH" zsh -c 'cd "$1" || exit 99; shift; gt "$@"' \
    zsh "$TESTREPO" "$@" 2>&1 </dev/null) && _rc=0 || _rc=$?
}

# Interactive-shaped shell with the library sourced from its .zshrc. $BIN is on
# PATH on purpose: if the executable ever won here, the shell function would have
# stopped shadowing it and `gt co` would no longer change the caller's branch.
run_sourced() {
  _out=$(PATH="$BIN:$BARE_PATH" ZDOTDIR="$ZDOT" zsh -ic 'cd "$1" || exit 99; shift; gt "$@"' \
    zsh "$TESTREPO" "$@" 2>&1 </dev/null) && _rc=0 || _rc=$?
}

# Real terminal. $1 is typed into the pty ("" for none); $2.. are gt's arguments.
# $FAKEBIN is first on PATH so `fzf` is a deterministic stub instead of a UI.
run_pty() {
  local typed=$1; shift
  _out=$(GT_PTY_INPUT="$typed" PATH="$FAKEBIN:$BARE_PATH" \
    "$PYTHON" "$REPO/test/pty_run.py" "$TESTREPO" "$BIN/gt" "$@" 2>&1) && _rc=0 || _rc=$?
}

# Real terminal with NO fzf on PATH, to reach the numbered-picker fallback.
run_pty_nofzf() {
  local typed=$1; shift
  _out=$(GT_PTY_INPUT="$typed" PATH="$BARE_PATH" \
    "$PYTHON" "$REPO/test/pty_run.py" "$TESTREPO" "$BIN/gt" "$@" 2>&1) && _rc=0 || _rc=$?
}

# ---------------------------------------------------------------------------
# fixtures
# ---------------------------------------------------------------------------

g() { git -C "$TESTREPO" "$@" }

# Fresh repo on trunk `main` with a single commit.
fixture_new() {
  rm -rf "$TESTREPO"
  mkdir -p "$TESTREPO"
  g init -q -b main
  g config user.email test@example.com
  g config user.name "git-stack test"
  g config commit.gpgsign false
  print -- L1 > "$TESTREPO/shared.txt"
  g add -A
  g commit -q -m base
}

# main -> lower -> upper (a linear 3-branch stack), left on `upper`.
fixture_linear() {
  fixture_new
  print -- LOWER > "$TESTREPO/shared.txt"
  run_exec c lower -a -m lower
  print -- UPPER > "$TESTREPO/shared.txt"
  run_exec c upper -a -m upper
}

# main -> lower, with a real (bare, local) origin so `gt sync` is reachable.
# Left on `lower`.
fixture_origin() {
  fixture_new
  rm -rf "$WORK/origin.git"
  git init -q --bare "$WORK/origin.git"
  g remote add origin "$WORK/origin.git"
  g push -q origin main
  g remote set-head origin main >/dev/null 2>&1 || true
  print -- LOWER > "$TESTREPO/shared.txt"
  run_exec c lower -a -m lower
}

# main with TWO children, `alpha` and `beta` — the ambiguous shape. Left on main.
fixture_forked() {
  fixture_new
  print -- A > "$TESTREPO/a.txt"
  run_exec c alpha -a -m alpha
  g checkout -q main
  print -- B > "$TESTREPO/b.txt"
  run_exec c beta -a -m beta
  g checkout -q main
}

# ---------------------------------------------------------------------------
# setup
# ---------------------------------------------------------------------------

WORK=$(mktemp -d) || { print -u2 "cannot mktemp"; exit 1 }
PREFIX=$WORK/prefix
BIN=$WORK/bin
BIN_ALT=$WORK/bin-occupied
BIN_PATHED=$WORK/bin-onpath
BIN_NOPATH=$WORK/bin-offpath
SHADOWBIN=$WORK/shadowbin
SUBREPO=$WORK/subrepo
ZDOT=$WORK/zdotdir
TESTREPO=$WORK/repo
FAKEBIN=$WORK/fakebin
mkdir -p "$ZDOT" "$FAKEBIN"

cleanup() { [[ -n "$WORK" && "$WORK" == /*/* ]] && rm -rf "$WORK" }
trap cleanup EXIT INT TERM

export GT_TRUNK=main   # no origin in the fixtures; be explicit anyway
export NO_COLOR=1      # stable, comparable output across modes
export GT_NO_UPDATE_CHECK=1  # tests never hit the network for update tips
unset GIT_DIR GIT_WORK_TREE 2>/dev/null || true

PYTHON=$(command -v python3 2>/dev/null) || PYTHON=""

# Deterministic stand-in for fzf: "select the first candidate".
cat > "$FAKEBIN/fzf" <<'STUB'
#!/bin/sh
# Test stub: behave like fzf with the first line already selected.
head -n 1
STUB
chmod +x "$FAKEBIN/fzf"
ln -sf /usr/bin/git "$FAKEBIN/git" 2>/dev/null || true

print -- "$(_c 1 'git-stack test suite')"
print -- "  repo:      $REPO"
print -- "  sandbox:   $WORK"
print -- "  python3:   ${PYTHON:-(absent — pty cases will skip)}"

# ---------------------------------------------------------------------------
group "install into a throwaway prefix"
# ---------------------------------------------------------------------------

# $BIN is on PATH here so this is the fully-reachable happy path: the installer
# reports success only when `gt` actually resolves to the link it just made.
_out=$(PATH="$BIN:$BARE_PATH" GIT_STACK_DIR="$PREFIX" GIT_STACK_BIN="$BIN" ZDOTDIR="$ZDOT" \
  bash "$REPO/install.sh" </dev/null 2>&1) && _rc=0 || _rc=$?
assert_rc 0 "install.sh runs non-interactively"
assert_has "Linked $BIN/gt" "install.sh links the executable"

[[ -L "$BIN/gt" ]] && pass "gt is a symlink (one implementation, no copy to drift)" \
  || fail "gt is not a symlink"
assert_eq "$(readlink "$BIN/gt")" "$PREFIX/git-stack.zsh" "symlink points at the installed library"
[[ -x "$BIN/gt" ]] && pass "gt is executable" || fail "gt is not executable"

_out=$(<"$ZDOT/.zshrc"); _rc=0
assert_has "source $PREFIX/git-stack.zsh" "install.sh wires the sourced block into .zshrc"

# Nothing may exist outside the sandbox.
_out=""; _rc=0
[[ ! -e "$WORK/../git-stack" ]] && pass "install stayed inside the sandbox" || fail "install escaped the sandbox"

# A foreign `gt` (Graphite, say) must survive an install.
mkdir -p "$BIN_ALT"
printf '#!/bin/sh\necho graphite\n' > "$BIN_ALT/gt"; chmod +x "$BIN_ALT/gt"
_out=$(GIT_STACK_DIR="$PREFIX" GIT_STACK_BIN="$BIN_ALT" ZDOTDIR="$ZDOT" \
  bash "$REPO/install.sh" </dev/null 2>&1) && _rc=0 || _rc=$?
assert_has "already exists and is not ours" "install.sh refuses to clobber a foreign gt"
[[ ! -L "$BIN_ALT/gt" ]] && pass "foreign gt left in place" || fail "foreign gt was replaced"

# "$BIN_DIR is on PATH" is not the same as "gt resolves to our link". With the bin
# dir on PATH and nothing shadowing it, the installer confirms it and exits 0.
_out=$(PATH="$BIN_PATHED:$BARE_PATH" GIT_STACK_DIR="$PREFIX" GIT_STACK_BIN="$BIN_PATHED" \
  ZDOTDIR="$ZDOT" bash "$REPO/install.sh" </dev/null 2>&1) && _rc=0 || _rc=$?
assert_rc 0 "install.sh exits 0 when gt really resolves to its own link"
assert_has "$BIN_PATHED is on PATH" "install.sh confirms the link is reachable"

# The mirror of the case above: a foreign `gt` EARLIER on PATH than our bin dir.
# Graphite would do exactly this, and it silently wins for the scripted callers
# this link exists for — so the installer must name it and exit non-zero, while
# still finishing every install step.
mkdir -p "$SHADOWBIN"
printf '#!/bin/sh\necho graphite\n' > "$SHADOWBIN/gt"; chmod +x "$SHADOWBIN/gt"
rm -f "$BIN_PATHED/gt"
_out=$(PATH="$SHADOWBIN:$BIN_PATHED:$BARE_PATH" GIT_STACK_DIR="$PREFIX" GIT_STACK_BIN="$BIN_PATHED" \
  ZDOTDIR="$ZDOT" bash "$REPO/install.sh" </dev/null 2>&1) && _rc=0 || _rc=$?
assert_rc 1 "install.sh exits non-zero when another gt shadows the new link"
assert_has "resolves to $SHADOWBIN/gt" "install.sh names the shadowing path"
assert_has "will win" "install.sh says the shadow wins over the link"
assert_lacks "$BIN_PATHED is on PATH" "install.sh drops the reassuring PATH line when shadowed"
[[ -L "$BIN_PATHED/gt" ]] && pass "install.sh still linked gt despite the shadow" \
  || fail "install.sh skipped linking"
_out=$(<"$ZDOT/.zshrc"); _rc=0
assert_has "source $PREFIX/git-stack.zsh" "install.sh still wired .zshrc despite the shadow"

# The other way the link ends up unreachable: its dir is not on PATH at all. Same
# consequence for a scripted caller, so it reports the same way — but with its own
# message, because the remedy is different.
_out=$(PATH="$BARE_PATH" GIT_STACK_DIR="$PREFIX" GIT_STACK_BIN="$BIN_NOPATH" \
  ZDOTDIR="$ZDOT" bash "$REPO/install.sh" </dev/null 2>&1) && _rc=0 || _rc=$?
assert_rc 1 "install.sh exits non-zero when its bin dir is not on PATH"
assert_has "$BIN_NOPATH is not on your PATH" "install.sh names the directory to add"
assert_lacks "comes earlier on your PATH" "install.sh keeps it distinct from the shadowed case"
[[ -L "$BIN_NOPATH/gt" ]] && pass "install.sh still linked gt when its dir is off PATH" \
  || fail "install.sh skipped linking"
_out=$(<"$ZDOT/.zshrc"); _rc=0
assert_has "source $PREFIX/git-stack.zsh" "install.sh still wired .zshrc when its dir is off PATH"

# ---------------------------------------------------------------------------
group "entry points: the executable, and the function that must still win"
# ---------------------------------------------------------------------------

print -- "source $PREFIX/git-stack.zsh" > "$ZDOT/.zshrc"
fixture_new

run_exec help
assert_rc 0 "exec: gt help"
assert_has "Graphite-lite" "exec: gt help prints usage"
assert_has "gt update" "exec: help lists gt update"

# The original bug: a zsh function is invisible to a non-interactive shell.
run_zshc help
assert_rc 0 "zsh -c: gt help resolves from PATH"
assert_has "Graphite-lite" "zsh -c: gt help prints usage"

_out=$(PATH="$BIN:$BARE_PATH" zsh -c 'command -v gt' 2>&1 </dev/null) && _rc=0 || _rc=$?
assert_rc 0 "zsh -c: command -v gt succeeds (was 'command not found')"
assert_has "$BIN/gt" "zsh -c: resolves to the installed executable"

_out=$(PATH="$BIN:$BARE_PATH" ZDOTDIR="$ZDOT" zsh -ic 'whence -w gt' 2>&1 </dev/null) && _rc=0 || _rc=$?
assert_has "gt: function" "zsh -ic: gt is still a FUNCTION, shadowing the PATH executable"

run_sourced help
assert_rc 0 "zsh -ic: gt help"
assert_has "Graphite-lite" "zsh -ic: gt help prints usage"

# Same dispatcher, so the two entry points must not disagree.
fixture_linear
typeset -g exec_ls src_ls
run_exec ls; exec_ls=$_out
run_sourced ls; src_ls=$_out
assert_eq "$exec_ls" "$src_ls" "exec and sourced agree on 'gt ls'"

run_exec status
assert_rc 0 "exec: unknown subcommand still falls through to git"
assert_has "On branch" "exec: gt status reached git"

# ---------------------------------------------------------------------------
group "gt co without a TTY must demand an explicit branch"
# ---------------------------------------------------------------------------

fixture_linear
g checkout -q main

run_exec co
assert_rc 2 "exec: bare 'gt co' refuses"
assert_has "a branch argument is required" "exec: bare 'gt co' explains why"
assert_has "lower" "exec: bare 'gt co' lists the candidates"
assert_lacks "Cancelled." "exec: bare 'gt co' does not read EOF as a cancel"
assert_branch main "exec: bare 'gt co' did not move HEAD"

run_zshc co
assert_rc 2 "zsh -c: bare 'gt co' refuses"

run_exec co lower
assert_rc 0 "exec: 'gt co lower' works"
assert_branch lower "exec: 'gt co lower' moved HEAD"

# The picker itself must be untouched for the human.
if [[ -n "$PYTHON" ]]; then
  # With fzf present, gt co must still use it.
  g checkout -q main
  run_pty "" co
  assert_rc 0 "pty+fzf: 'gt co' still uses the fzf picker"
  [[ "$(g rev-parse --abbrev-ref HEAD)" != main ]] && pass "pty+fzf: selection checked out" \
    || fail "pty+fzf: branch did not change"

  # Without fzf, the numbered picker must still prompt and read a choice.
  g checkout -q main
  run_pty_nofzf $'2\n' co
  assert_rc 0 "pty: numbered picker accepts a choice"
  assert_has "Checkout [1-" "pty: numbered picker still prompts"
  [[ "$(g rev-parse --abbrev-ref HEAD)" != main ]] && pass "pty: picker checked a branch out" \
    || fail "pty: picker did not change branch"

  g checkout -q main
  run_pty_nofzf $'99\n' co
  assert_rc 1 "pty: an out-of-range choice cancels"
  assert_has "Cancelled." "pty: cancel message preserved"
  assert_branch main "pty: cancel left HEAD alone"
else
  skip "pty: gt co pickers"
fi

# ---------------------------------------------------------------------------
group "ambiguous upstack must fail, never guess (the silent-wrong-branch bug)"
# ---------------------------------------------------------------------------

fixture_forked

run_exec up
assert_rc 3 "exec: 'gt up' with two children fails as ambiguous"
assert_has "refusing to guess" "exec: 'gt up' says why"
assert_has "alpha" "exec: 'gt up' lists alpha"
assert_has "beta" "exec: 'gt up' lists beta"
assert_branch main "exec: 'gt up' did NOT move HEAD to an arbitrary child"

run_zshc up
assert_rc 3 "zsh -c: 'gt up' ambiguous"
assert_branch main "zsh -c: 'gt up' did not move HEAD"

run_sourced up
assert_rc 3 "zsh -ic: 'gt up' ambiguous (same answer sourced)"
assert_branch main "zsh -ic: 'gt up' did not move HEAD"

run_exec top
assert_rc 3 "exec: 'gt top' with two children fails as ambiguous"
assert_branch main "exec: 'gt top' did NOT move HEAD"

run_exec bottom
assert_rc 3 "exec: 'gt bottom' from trunk with two children is ambiguous"
assert_branch main "exec: 'gt bottom' did NOT move HEAD"

# With a terminal and a picker, the human still gets to choose.
if [[ -n "$PYTHON" ]]; then
  g checkout -q main
  run_pty "" up
  assert_rc 0 "pty: 'gt up' uses the fzf picker when there IS a tty"
  assert_branch alpha "pty: picker's selection was honoured"
else
  skip "pty: gt up picker"
fi

# Unambiguous navigation is unaffected.
fixture_linear
g checkout -q main
run_exec up
assert_rc 0 "exec: 'gt up' with one child moves"
assert_branch lower "exec: 'gt up' landed on lower"
run_exec up
assert_branch upper "exec: second 'gt up' landed on upper"
run_exec up
assert_rc 1 "exec: 'gt up' at the top reports it"
assert_has "Already at the top" "exec: top-of-stack message"
run_exec down 2
assert_rc 0 "exec: 'gt down 2' works"
assert_branch main "exec: 'gt down 2' reached trunk"
run_exec down
assert_rc 1 "exec: 'gt down' at the bottom reports it"
run_exec top
assert_rc 0 "exec: 'gt top' climbs a linear stack"
assert_branch upper "exec: 'gt top' reached upper"
run_exec bottom
assert_rc 0 "exec: 'gt bottom' descends"
assert_branch lower "exec: 'gt bottom' reached lower"

# ---------------------------------------------------------------------------
group "commit paths must not reach for an editor"
# ---------------------------------------------------------------------------

fixture_new
print -- CHANGED > "$TESTREPO/shared.txt"
g add -A
run_exec c newbranch
assert_rc 2 "exec: 'gt c' with staged changes and no -m refuses"
assert_has "without a message" "exec: 'gt c' explains"
assert_branch main "exec: 'gt c' did not create/switch branches before failing"
[[ -z "$(g branch --list newbranch)" ]] && pass "exec: no half-created branch left behind" \
  || fail "exec: branch was created anyway"
_out=$(g diff --cached --name-only); _rc=0
assert_has "shared.txt" "exec: staged changes survived the refusal"

run_zshc c newbranch
assert_rc 2 "zsh -c: 'gt c' with staged changes and no -m refuses"

run_exec c newbranch -m "a real message"
assert_rc 0 "exec: 'gt c -m' commits"
assert_branch newbranch "exec: 'gt c -m' switched to the new branch"
_out=$(g log -1 --format=%s); _rc=0
assert_has "a real message" "exec: commit message applied"

# Deliberately still allowed: an empty branch to commit into later.
fixture_new
run_exec c empties
assert_rc 0 "exec: 'gt c <name>' with nothing staged still makes an empty branch"
assert_branch empties "exec: empty-branch workflow preserved"

# ...but passing -m says you meant to commit, so committing nothing is a failure.
# The branch and its metadata are still created — only the status changes.
fixture_new
run_exec c wanted -m "nothing to commit here"
assert_rc 1 "exec: 'gt c -m' that commits nothing exits non-zero"
assert_has "no commit" "exec: 'gt c -m' still prints the same note"
assert_branch wanted "exec: 'gt c -m' still created and switched to the branch"
_out=$(g config --get branch.wanted.gtparent); _rc=0
assert_has main "exec: 'gt c -m' still wrote the stack metadata"

# A refusal must not stage anything: -a is applied only after the guard passes.
fixture_new
print -- UNSTAGED > "$TESTREPO/shared.txt"
run_exec c staged-by-a -a
assert_rc 2 "exec: 'gt c -a' without -m refuses (worktree, not just index, is checked)"
assert_has "without a message" "exec: 'gt c -a' explains"
_out=$(g diff --cached --name-only); _rc=0
assert_eq "$_out" "" "exec: refused 'gt c -a' left the index empty (nothing staged)"
_out=$(g status --porcelain); _rc=0
assert_has " M shared.txt" "exec: refused 'gt c -a' left the worktree change unstaged"

# Untracked files and deletions ARE staged by `git add -A`, so they must refuse too.
fixture_new
print -- BRAND_NEW > "$TESTREPO/untracked.txt"
run_exec c untracked-by-a -a
assert_rc 2 "exec: 'gt c -a' refuses for an untracked file"
fixture_new
rm "$TESTREPO/shared.txt"
run_exec c deleted-by-a -a
assert_rc 2 "exec: 'gt c -a' refuses for a deletion"

# ...but the guard must only count what `git add -A` could actually stage. A
# submodule with dirty CONTENT and an unchanged gitlink shows up in
# `git status --porcelain` while staging nothing, so `git commit` would report
# "nothing to commit" without ever opening an editor — refusing there would break
# the preserved empty-branch workflow.
fixture_new
rm -rf "$SUBREPO"
git init -q -b main "$SUBREPO"
git -C "$SUBREPO" config user.email test@example.com
git -C "$SUBREPO" config user.name "git-stack test"
git -C "$SUBREPO" config commit.gpgsign false
print -- SUB > "$SUBREPO/sub.txt"
git -C "$SUBREPO" add -A
git -C "$SUBREPO" commit -q -m sub
if g -c protocol.file.allow=always submodule add -q "$SUBREPO" sub >/dev/null 2>&1; then
  g commit -q -m "add submodule"
  print -- DIRTY >> "$TESTREPO/sub/sub.txt"
  _out=$(g status --porcelain); _rc=0
  assert_has "M sub" "fixture: submodule content is dirty with its gitlink unchanged"
  _out=$(g add -A -n); _rc=0
  assert_eq "$_out" "" "fixture: 'git add -A' would stage nothing for it"
  run_exec c withsub -a
  assert_rc 0 "exec: 'gt c -a' does not refuse when nothing is actually stageable"
  assert_branch withsub "exec: empty-branch workflow survives a dirty submodule"
else
  skip "dirty-submodule guard case (this git refused a local-path submodule)"
fi

# gt m: amend needs no message (--no-edit), -c always does.
fixture_linear
print -- MORE >> "$TESTREPO/shared.txt"
run_exec m -a
assert_rc 0 "exec: 'gt m -a' amends without -m (uses --no-edit)"

print -- EVENMORE >> "$TESTREPO/shared.txt"
run_exec m -c -a
assert_rc 2 "exec: 'gt m -c' without -m refuses"
assert_has "a message is required" "exec: 'gt m -c' explains"
# Same rule for gt m: the refusal happens before `git add -A`. If it staged
# first, a retry as `gt m -m msg` would silently AMEND instead of erroring.
_out=$(g diff --cached --name-only); _rc=0
assert_eq "$_out" "" "exec: refused 'gt m -c -a' left the index empty"
_out=$(g status --porcelain); _rc=0
assert_has " M shared.txt" "exec: refused 'gt m -c -a' left the worktree change unstaged"

run_exec m -c -a -m "brand new commit"
assert_rc 0 "exec: 'gt m -c -m' commits"
_out=$(g log -1 --format=%s); _rc=0
assert_has "brand new commit" "exec: 'gt m -c -m' message applied"

run_exec m
assert_rc 1 "exec: 'gt m' with nothing staged errors"
assert_has "No staged changes" "exec: 'gt m' explains"

# ---------------------------------------------------------------------------
group "-n/--no-verify skips commit hooks on gt c and gt m"
# ---------------------------------------------------------------------------

# A pre-commit hook that always fails blocks a normal commit; -n must bypass it.
# Pin core.hooksPath so a developer's global hooksPath cannot mask the hook and
# make the test pass vacuously.
fixture_new
g config core.hooksPath .git/hooks
printf '#!/bin/sh\nexit 1\n' > "$TESTREPO/.git/hooks/pre-commit"
chmod +x "$TESTREPO/.git/hooks/pre-commit"

print -- HOOKED > "$TESTREPO/shared.txt"
run_exec c blocked -a -m "should be blocked"
assert_rc 1 "exec: 'gt c' is blocked by a failing pre-commit hook"

run_exec c bypass -a -m "hook bypassed" -n
assert_rc 0 "exec: 'gt c -n' skips the failing hook"
assert_branch bypass "exec: 'gt c -n' created and switched to the branch"
_out=$(g log -1 --format=%s); _rc=0
assert_has "hook bypassed" "exec: 'gt c -n' committed despite the hook"

# Combined git-style bundle: -anm "msg" must set all + no-verify + message.
print -- HOOKED_BUNDLE > "$TESTREPO/shared.txt"
run_exec c bundled -anm "bundled flags"
assert_rc 0 "exec: 'gt c -anm' bundles -a -n -m past the hook"
assert_branch bundled "exec: 'gt c -anm' created and switched to the branch"
_out=$(g log -1 --format=%s); _rc=0
assert_has "bundled flags" "exec: 'gt c -anm' applied the message"

# gt m amend also honours --no-verify.
print -- HOOKED_MORE >> "$TESTREPO/shared.txt"
run_exec m -a
assert_rc 1 "exec: 'gt m' amend is blocked by the failing hook"

run_exec m -a --no-verify
assert_rc 0 "exec: 'gt m --no-verify' amends past the hook"

# gt m -c (new commit) path is threaded too: blocked without -n, ok with it.
print -- HOOKED_NEWC >> "$TESTREPO/shared.txt"
run_exec m -c -a -m "new commit blocked"
assert_rc 1 "exec: 'gt m -c' new commit is blocked by the failing hook"

run_exec m -c -a -m "new commit bypassed" -n
assert_rc 0 "exec: 'gt m -c -n' writes a new commit past the hook"
_out=$(g log -1 --format=%s); _rc=0
assert_has "new commit bypassed" "exec: 'gt m -c -n' applied the message"

# ---------------------------------------------------------------------------
group "restack exit codes"
# ---------------------------------------------------------------------------

# Amending the tip of a stack has nothing above it. This used to warn about a
# branch named '' and still exit 0.
fixture_linear
print -- TIP >> "$TESTREPO/shared.txt"
run_exec m -a
assert_rc 0 "exec: amending the stack tip succeeds"
assert_lacks "has no parent" "exec: no phantom empty-branch warning"
assert_has "Nothing above to restack" "exec: correctly reports nothing above"

# Amending the bottom restacks the branch above it.
fixture_linear
g checkout -q lower
print -- LOWER2 > "$TESTREPO/lower-only.txt"
g add -A
run_exec m
assert_rc 0 "exec: amending lower restacks upper"
assert_has "Restacked upper on lower" "exec: restack ran for upper"
assert_has "Stack restacked" "exec: success banner"

run_exec restack
assert_rc 0 "exec: 'gt restack' on a clean stack"
run_exec restack --bogus
assert_rc 1 "exec: unknown restack flag errors"
assert_has "unknown restack flag" "exec: names the bad flag"

# A skipped branch means the stack is not fully restacked.
fixture_linear
g checkout -q upper
g config branch.upper.gtparent ghostbranch
run_exec restack
assert_rc 5 "exec: a skipped branch reports 'incomplete', not success"
assert_has "partially restacked" "exec: partial-restack warning"
assert_lacks "✅ Stack restacked." "exec: does not claim full success"

run_exec continue
assert_rc 1 "exec: 'gt continue' with nothing pending errors"
assert_has "Nothing to continue" "exec: says so"

# A genuine conflict: exit 4, then resume.
fixture_linear
g checkout -q lower
print -- LOWER_CONFLICT > "$TESTREPO/shared.txt"
g add -A
run_exec m
assert_rc 4 "exec: a restack conflict reports 'conflict'"
assert_has "Conflict restacking 'upper'" "exec: names the conflicting branch"
assert_has "gt continue" "exec: tells the caller how to resume"

print -- RESOLVED > "$TESTREPO/shared.txt"
g add shared.txt
run_exec continue
assert_rc 0 "exec: 'gt continue' finishes the restack"
assert_has "Stack restacked" "exec: resumed to success"

# ---------------------------------------------------------------------------
group "gt sync"
# ---------------------------------------------------------------------------

# The other fixtures have no origin, so sync was previously unreachable here.
# `gh` is absent under $BARE_PATH, which makes _gt_pr_state report NONE and keeps
# the branch-deletion path (deliberately out of scope) out of these cases.
fixture_origin
run_exec sync
assert_rc 0 "exec: 'gt sync' succeeds when trunk is already up to date"
assert_branch lower "exec: 'gt sync' put us back on the branch we started from"

# Local trunk DIVERGED from origin's (someone committed straight to main while
# something else landed): the ff-only merge fails. Sync must warn, do the rest of
# its job anyway, and only then report. Merely being ahead is not enough — git
# calls that "Already up to date" and exits 0.
fixture_origin
g checkout -q main
print -- REMOTE > "$TESTREPO/remote.txt"
g add -A
g commit -q -m "landed on origin"
g push -q origin main
g reset -q --hard HEAD~1
print -- SIDE > "$TESTREPO/side.txt"
g add -A
g commit -q -m "straight to main"
g checkout -q lower
run_exec sync
assert_rc 1 "exec: 'gt sync' reports non-zero when trunk will not fast-forward"
assert_has "not a fast-forward" "exec: 'gt sync' explains the trunk problem"
assert_has "Restacked lower on main" "exec: 'gt sync' still restacked the stack"
assert_branch lower "exec: 'gt sync' still restored the original branch"
_out=$(g log --oneline lower | head -n 20); _rc=0
assert_has "straight to main" "exec: 'gt sync' rebased lower onto the newer trunk"

# GT_EX_INCOMPLETE (5) must still restore the caller's branch: unlike a conflict,
# the queue is fully drained and no rebase is in progress. An orphan branch
# claiming `lower` as its parent has no gtbase AND no merge-base with it, which is
# the skip the engine reports as incomplete.
fixture_origin
g checkout -q --orphan orphan
print -- ORPHAN > "$TESTREPO/orphan.txt"
g add -A
g commit -q -m orphan
g config branch.orphan.gtparent lower
g checkout -q lower
run_exec sync
assert_rc 5 "exec: 'gt sync' propagates 'incomplete' from the restack"
assert_has "partially restacked" "exec: 'gt sync' surfaces the skipped branch"
assert_branch lower "exec: 'gt sync' restored the original branch even on rc=5"

# ---------------------------------------------------------------------------
group "interactive experience preserved on a real terminal"
# ---------------------------------------------------------------------------

if [[ -n "$PYTHON" ]]; then
  # The daily flow: amend the bottom of a stack and let the rest restack.
  fixture_linear
  g checkout -q lower
  print -- LOWERX > "$TESTREPO/lower-only.txt"
  g add -A
  run_pty "" m
  assert_rc 0 "pty: 'gt m' amend-and-restack succeeds on a tty"
assert_has "Restacked upper on lower" "pty: restack still reported"
assert_has "Stack restacked" "pty: success banner unchanged"
  assert_branch lower "pty: 'gt m' returned to the starting branch"

  # Colour is emitted when stdout is a terminal (and only then).
  fixture_linear
  _out=$(PATH="$BARE_PATH" TERM=xterm-256color \
    env -u NO_COLOR "$PYTHON" "$REPO/test/pty_run.py" "$TESTREPO" "$BIN/gt" ls 2>&1) \
    && _rc=0 || _rc=$?
  assert_rc 0 "pty: 'gt ls' on a tty"
  [[ "$_out" == *$'\e['* ]] && pass "pty: 'gt ls' still emits ANSI colour on a tty" \
    || fail "pty: 'gt ls' lost its colour"

  run_exec ls
  [[ "$_out" != *$'\e['* ]] && pass "exec: 'gt ls' stays plain when piped" \
    || fail "exec: 'gt ls' coloured a non-tty"
else
  skip "pty: interactive experience cases"
fi

# ---------------------------------------------------------------------------
group "misc dispatcher exit codes"
# ---------------------------------------------------------------------------

fixture_new
g checkout -q -b loose
run_exec track
assert_rc 0 "exec: 'gt track' adopts a branch under trunk"
assert_has "tracked 'loose'" "exec: track confirms"
run_exec untrack
assert_rc 0 "exec: 'gt untrack' removes metadata"
g checkout -q main
run_exec track
assert_rc 1 "exec: 'gt track' refuses trunk"
assert_has "Refusing to track trunk" "exec: explains the refusal"
run_exec track nope-not-a-branch
assert_rc 1 "exec: 'gt track' rejects a missing parent"

run_exec submit
assert_rc 1 "exec: 'gt submit' on trunk refuses"
assert_has "Cannot submit trunk" "exec: explains"

# ---------------------------------------------------------------------------
group "gt update"
# ---------------------------------------------------------------------------

# Stub curl + gh so update never hits the network. curl is preferred for public
# repos; gh remains as a fallback stub for the same payload.
typeset -g UPDATE_PAYLOAD=$WORK/update-payload.zsh
cat > "$FAKEBIN/curl" <<'STUB'
#!/bin/sh
payload="${GT_UPDATE_PAYLOAD:?}"
out=""
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
case "$url" in
  *contents/git-stack.zsh*)
    sha=$(git hash-object "$payload") || exit 1
    body=$(printf '{"sha":"%s","name":"git-stack.zsh"}\n' "$sha")
    if [ -n "$out" ]; then printf '%s' "$body" > "$out"; else printf '%s' "$body"; fi
    exit 0
    ;;
  */git-stack.zsh)
    if [ -n "$out" ]; then cat "$payload" > "$out"; else cat "$payload"; fi
    exit 0
    ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$FAKEBIN/curl"
cat > "$FAKEBIN/gh" <<'STUB'
#!/bin/sh
payload="${GT_UPDATE_PAYLOAD:?}"
raw=0
want_sha=0
target=""
for a in "$@"; do
  case "$a" in
    *vnd.github.raw*) raw=1 ;;
    .sha|-q|--jq) want_sha=1 ;;
    *contents/git-stack.zsh*) target=stack ;;
    *contents/uninstall.sh*|*contents/README.md*) target=other ;;
  esac
done
# Only git-stack.zsh is stubbed; companion files stay untouched.
if [ "$raw" = 1 ]; then
  [ "$target" = stack ] || exit 1
  cat "$payload"
  exit 0
fi
[ "$target" = stack ] || exit 1
sha=$(git hash-object "$payload") || exit 1
if [ "$want_sha" = 1 ]; then
  printf '%s\n' "$sha"
else
  printf '{"sha":"%s","name":"git-stack.zsh"}\n' "$sha"
fi
STUB
chmod +x "$FAKEBIN/gh"

# Already up to date: remote sha == installed file.
cp "$PREFIX/git-stack.zsh" "$UPDATE_PAYLOAD"
_out=$(cd "$TESTREPO" && PATH="$FAKEBIN:$BARE_PATH" \
  GIT_STACK_DIR="$PREFIX" GIT_STACK_REPO=test/git-stack \
  GT_UPDATE_PAYLOAD="$UPDATE_PAYLOAD" \
  XDG_CACHE_HOME="$WORK/cache" \
  "$BIN/gt" update 2>&1 </dev/null) && _rc=0 || _rc=$?
assert_rc 0 "exec: gt update when already current"
assert_has "Already up to date" "exec: update says already current"

# Newer remote: payload is the installed script plus a unique marker.
cp "$PREFIX/git-stack.zsh" "$UPDATE_PAYLOAD"
print -- "# gt-update-marker-$RANDOM" >> "$UPDATE_PAYLOAD"
_out=$(cd "$TESTREPO" && PATH="$FAKEBIN:$BARE_PATH" \
  GIT_STACK_DIR="$PREFIX" GIT_STACK_REPO=test/git-stack \
  GT_UPDATE_PAYLOAD="$UPDATE_PAYLOAD" \
  XDG_CACHE_HOME="$WORK/cache" \
  "$BIN/gt" update 2>&1 </dev/null) && _rc=0 || _rc=$?
assert_rc 0 "exec: gt update replaces an outdated install"
assert_has "Updated $PREFIX/git-stack.zsh" "exec: update reports the install path"
grep -q 'gt-update-marker-' "$PREFIX/git-stack.zsh" \
  && pass "install file received the new payload" \
  || fail "install file was not updated"

# Missing curl + gh → clear error. Keep /bin so `#!/usr/bin/env zsh` can find
# zsh; omit /usr/bin so the real curl is off PATH.
mkdir -p "$WORK/onlygit"
ln -sf "$(command -v git)" "$WORK/onlygit/git"
_out=$(cd "$TESTREPO" && PATH="$WORK/onlygit:/bin" \
  GIT_STACK_DIR="$PREFIX" "$BIN/gt" update 2>&1 </dev/null) && _rc=0 || _rc=$?
assert_rc 1 "exec: gt update without curl/gh fails"
assert_has "curl or gh required" "exec: update names the missing dependency"

# ---------------------------------------------------------------------------
group "uninstall cleans up only what it owns"
# ---------------------------------------------------------------------------

# The installed copy uninstalls itself, symlink included.
_out=$(GIT_STACK_DIR="$PREFIX" GIT_STACK_BIN="$BIN" ZDOTDIR="$ZDOT" \
  bash "$PREFIX/uninstall.sh" </dev/null 2>&1) && _rc=0 || _rc=$?
assert_rc 0 "uninstall.sh runs"
assert_has "Removed $BIN/gt" "uninstall.sh removes its symlink"
[[ ! -e "$BIN/gt" ]] && pass "symlink gone" || fail "symlink still present"
[[ ! -d "$PREFIX" ]] && pass "install prefix gone" || fail "install prefix still present"

# A foreign gt is never ours to delete.
_out=$(GIT_STACK_DIR="$WORK/absent" GIT_STACK_BIN="$BIN_ALT" ZDOTDIR="$ZDOT" \
  bash "$REPO/uninstall.sh" </dev/null 2>&1) && _rc=0 || _rc=$?
assert_has "not a git-stack symlink" "uninstall.sh leaves a foreign gt alone"
[[ -e "$BIN_ALT/gt" ]] && pass "foreign gt survived uninstall" || fail "foreign gt was deleted"

# ---------------------------------------------------------------------------
# summary
# ---------------------------------------------------------------------------

print
print -- "$(_c 1 'summary')  $(_c 32 "$PASSED passed")  $(_c 31 "$FAILED failed")  $(_c 33 "$SKIPPED skipped")"
if (( FAILED )); then
  print
  print -- "$(_c 31 'failures:')"
  for f in $FAILURES; do print -- "  - $f"; done
  exit 1
fi
exit 0
