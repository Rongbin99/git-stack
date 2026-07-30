#!/usr/bin/env zsh
# git-stack.zsh — a tiny Graphite (gt) clone with GitHub Stacked PRs integration.
#
# Models a "stack": a chain of branches where each one is based on the branch
# below it. The only state we keep is, per branch, two git-config values:
#   branch.<name>.gtparent : the parent branch's NAME
#   branch.<name>.gtbase   : the parent tip SHA at the last (re)stack
# gtbase is what lets `git rebase --onto` replay exactly a branch's own commits
# onto its parent's new tip, so amending a lower branch cleanly restacks the
# ones above it.
#
# Submit uses `gh stack link` when available so you get Graphite-like local UX
# plus GitHub's Stack UI (stack map, cascade merge). Falls back to plain
# `gh pr create` if the extension isn't installed.
#
# Install (private repo — clone, then run):
#   gh repo clone bryanwonggy/git-stack && cd git-stack && ./install.sh
# Or after install: source ~/.local/share/git-stack/git-stack.zsh
# Trunk defaults to origin/HEAD or `main` (override: export GT_TRUNK=master).
#
# Commands:
#   gt c [name] [-a] -m "msg"     create a branch stacked on current + commit
#   gt c -am "msg"                same (git-style combined -a -m)
#   gt m [-a] [-c] [-m "msg"]     modify current (amend, or -c new commit) then restack
#   gt ss [-p] [--ai]             push + link as GitHub Stack (-p ready, --ai Claude copy)
#   gt sync                       fetch, ff trunk, drop merged/closed, restack
#   gt restack [-u|-d|-o]         rebase onto current parents (Graphite-compatible)
#   gt ls                         print the stack (tips first, trunk last)
#   gt track [parent]             adopt current branch (parent defaults to trunk)
#   gt co [branch]                checkout (interactive picker if no arg)
#   gt continue                   resume restack after rebase conflict
#   gt up / gt down               navigate upstack / downstack
#   gt squash [-m msg]            squash branch commits into one + restack
#   gt fold [-k] [-c]             fold branch into parent (+ restack)
#   gt move [--onto b] [--only]   rebase onto new parent (picker if omitted)

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

_gt_trunk() {
  if [[ -n "$GT_TRUNK" ]]; then print -- "$GT_TRUNK"; return; fi
  local t
  t=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)
  [[ -n "$t" ]] && { print -- "${t#origin/}"; return; }
  print -- main
}

_gt_branches() { git for-each-ref --format='%(refname:short)' refs/heads; }
_gt_cur()      { git rev-parse --abbrev-ref HEAD; }

_gt_children() {
  local p=$1 b
  for b in ${(f)"$(_gt_branches)"}; do
    [[ "$(git config --get branch.$b.gtparent 2>/dev/null)" == "$p" ]] && print -- "$b"
  done
}

_gt_in_list() { local x=$1; shift; local i; for i in "$@"; do [[ "$i" == "$x" ]] && return 0; done; return 1; }

# BFS over descendants of $1 (parents before children -> valid restack order)
_gt_descendants() {
  local root=$1 queue node child out=()
  queue=(${(f)"$(_gt_children "$root")"})
  while (( ${#queue} )); do
    node=$queue[1]; queue=(${queue[2,-1]})
    out+=("$node")
    for child in ${(f)"$(_gt_children "$node")"}; do queue+=("$child"); done
  done
  print -l -- $out
}

# Downstack to trunk (exclusive), bottom → … → current.
_gt_downstack_chain() {
  local trunk cur b chain=()
  trunk=$(_gt_trunk); cur=$(_gt_cur)
  b=$cur
  while [[ -n "$b" && "$b" != "$trunk" ]]; do
    chain=("$b" $chain)
    b=$(git config --get branch.$b.gtparent 2>/dev/null)
  done
  print -l -- $chain
}

# Whole stack: downstack through current, then all descendants.
_gt_chain() {
  local cur=$(_gt_cur) chain=() d
  chain=(${(f)"$(_gt_downstack_chain)"})
  for d in ${(f)"$(_gt_descendants "$cur")"}; do chain+=("$d"); done
  print -l -- $chain
}

# ---------------------------------------------------------------------------
# restack engine (resumable across conflicts via a queue file)
# ---------------------------------------------------------------------------

_gt_dirty() {
  [[ -n "$(git status --porcelain 2>/dev/null)" ]]
}

# Stash once per restack session so uncommitted work doesn't block rebase.
# Marker: $git_dir/gt-restack-stash — left in place across conflicts; popped on success.
_gt_restack_stash_save() {
  local gd=$1
  [[ -f "$gd/gt-restack-stash" ]] && return 0
  _gt_dirty || return 0
  print -- "→ stashing uncommitted changes"
  git stash push -u -m "gt-restack-autostash" >/dev/null || {
    print -- "⚠️  Failed to stash uncommitted changes; aborting restack."
    return 1
  }
  print -n -- 1 > "$gd/gt-restack-stash"
}

_gt_restack_stash_restore() {
  local gd=$1
  [[ -f "$gd/gt-restack-stash" ]] || return 0
  rm -f "$gd/gt-restack-stash"
  print -- "→ restoring stashed changes"
  if ! git stash pop >/dev/null; then
    print -- "⚠️  stash pop had conflicts — resolve them, then: git stash drop"
    return 1
  fi
}

_gt_process_queue() {
  local gd statef D P oldbase newtip orig
  gd=$(git rev-parse --git-dir)
  statef="$gd/gt-restack-queue"
  _gt_restack_stash_save "$gd" || return 1
  while [[ -s "$statef" ]]; do
    D=$(head -n1 "$statef")
    P=$(git config --get branch.$D.gtparent 2>/dev/null)
    oldbase=$(git config --get branch.$D.gtbase 2>/dev/null)
    if [[ -z "$P" ]]; then
      print -- "⚠️  '$D' has no parent — skipping. Fix with: gt track"
      tail -n +2 "$statef" > "$statef.tmp" && mv "$statef.tmp" "$statef"
      continue
    fi
    newtip=$(git rev-parse "$P" 2>/dev/null) || {
      print -- "⚠️  parent '$P' of '$D' is missing — skipping."
      tail -n +2 "$statef" > "$statef.tmp" && mv "$statef.tmp" "$statef"
      continue
    }
    if [[ -z "$oldbase" ]]; then
      oldbase=$(git merge-base "$P" "$D" 2>/dev/null)
      if [[ -z "$oldbase" ]]; then
        print -- "⚠️  '$D' has no gtbase and no merge-base with '$P' — skipping."
        tail -n +2 "$statef" > "$statef.tmp" && mv "$statef.tmp" "$statef"
        continue
      fi
    fi
    if [[ "$oldbase" != "$newtip" ]]; then
      print -- "  restacking $D onto $P"
      if ! git rebase --onto "$P" "$oldbase" "$D"; then
        print -- "⚠️  Conflict restacking '$D'. Fix it, 'git add' the files, then run: gt continue"
        print -- "   (your uncommitted changes stay stashed until restack finishes)"
        return 1
      fi
    else
      print -- "  $D already based on $P"
    fi
    git config branch.$D.gtbase "$newtip"
    tail -n +2 "$statef" > "$statef.tmp" && mv "$statef.tmp" "$statef"
  done
  orig=$(cat "$gd/gt-restack-orig" 2>/dev/null)
  rm -f "$statef" "$gd/gt-restack-orig"
  [[ -n "$orig" ]] && git checkout -q "$orig"
  _gt_restack_stash_restore "$gd"
  print -- "✅ Stack restacked."
}

_gt_restack_from() {
  local root=$1 gd statef
  gd=$(git rev-parse --git-dir)
  statef="$gd/gt-restack-queue"
  _gt_cur > "$gd/gt-restack-orig"
  _gt_descendants "$root" > "$statef"
  if [[ ! -s "$statef" ]]; then
    rm -f "$statef" "$gd/gt-restack-orig"
    _gt_restack_stash_restore "$gd"
    print -- "✅ Nothing above to restack."
    return 0
  fi
  _gt_process_queue
}

# Graphite-compatible scopes:
#   gt restack           whole stack through current (downstack + upstack)
#   gt restack -u        current + descendants
#   gt restack -d        ancestors + current
#   gt restack -o        current only
_gt_restack() {
  local mode=stack arg cur trunk
  while (( $# )); do
    arg=$1
    case "$arg" in
      -u|--upstack) mode=upstack ;;
      -d|--downstack) mode=downstack ;;
      -o|--only) mode=only ;;
      -h|--help)
        print -- "Usage: gt restack [-u|--upstack|-d|--downstack|-o|--only]"
        return 0
        ;;
      *) print -- "unknown restack flag: $arg"; return 1 ;;
    esac
    shift
  done

  cur=$(_gt_cur)
  trunk=$(_gt_trunk)
  [[ "$cur" != "$trunk" ]] || {
    # Restacking from trunk = restack everything tracked under trunk
    mode=upstack
  }

  local -a queue=()
  case "$mode" in
    only)
      [[ "$cur" == "$trunk" ]] && { print -- "Nothing to restack on trunk."; return 0; }
      queue=("$cur")
      ;;
    upstack)
      if [[ "$cur" == "$trunk" ]]; then
        queue=(${(f)"$(_gt_descendants "$trunk")"})
      else
        queue=("$cur" ${(f)"$(_gt_descendants "$cur")"})
      fi
      ;;
    downstack)
      queue=(${(f)"$(_gt_downstack_chain)"})
      ;;
    stack)
      queue=(${(f)"$(_gt_chain)"})
      ;;
  esac

  (( ${#queue} )) || { print -- "✅ Nothing to restack."; return 0; }

  local gd statef b
  gd=$(git rev-parse --git-dir)
  statef="$gd/gt-restack-queue"
  print -n -- "$cur" > "$gd/gt-restack-orig"
  : > "$statef"
  for b in $queue; do
    print -- "$b" >> "$statef"
  done
  print -- "→ restacking ${(j: → :)queue}"
  _gt_process_queue
}

_gt_continue() {
  local gd statef D newtip
  gd=$(git rev-parse --git-dir)
  if [[ -d "$gd/rebase-merge" || -d "$gd/rebase-apply" ]]; then
    GIT_EDITOR=true git rebase --continue || {
      print -- "Still conflicts — resolve, git add, then: gt continue"
      return 1
    }
  fi
  statef="$gd/gt-restack-queue"
  if [[ -s "$statef" ]]; then
    D=$(head -n1 "$statef")
    newtip=$(git rev-parse "$(git config --get branch.$D.gtparent 2>/dev/null)" 2>/dev/null)
    [[ -n "$newtip" ]] && git config branch.$D.gtbase "$newtip"
    tail -n +2 "$statef" > "$statef.tmp" && mv "$statef.tmp" "$statef"
    _gt_process_queue
  else
    print -- "Nothing to continue."
  fi
}

# ---------------------------------------------------------------------------
# create / modify
# ---------------------------------------------------------------------------

_gt_slug() {
  print -- "${1:l}" | sed -E 's/[^a-z0-9]+/_/g; s/^_+//; s/_+$//; s/_+/_/g' | cut -c1-60
}

# Parse Graphite/git-style flags into globals: _gt_all _gt_newc _gt_msg _gt_msg_set _gt_pos
_gt_parse_flags() {
  _gt_all=0
  _gt_newc=0
  _gt_msg=""
  _gt_msg_set=0
  _gt_pos=()
  local a
  while (( $# )); do
    a=$1
    case "$a" in
      -a|--all) _gt_all=1; shift ;;
      -c|--create) _gt_newc=1; shift ;;
      -m|--message)
        (( $# >= 2 )) || { print -- "$a requires a message"; return 1; }
        _gt_msg=$2; _gt_msg_set=1; shift 2 ;;
      -m*)
        _gt_msg=${a#-m}; _gt_msg_set=1; shift ;;
      --message=*)
        _gt_msg=${a#--message=}; _gt_msg_set=1; shift ;;
      -am|--all-message)
        _gt_all=1
        (( $# >= 2 )) || { print -- "-am requires a message"; return 1; }
        _gt_msg=$2; _gt_msg_set=1; shift 2 ;;
      -am*)
        _gt_all=1; _gt_msg=${a#-am}; _gt_msg_set=1; shift ;;
      -ma|--message-all)
        _gt_all=1
        (( $# >= 2 )) || { print -- "-ma requires a message"; return 1; }
        _gt_msg=$2; _gt_msg_set=1; shift 2 ;;
      -ma*)
        _gt_all=1; _gt_msg=${a#-ma}; _gt_msg_set=1; shift ;;
      -acm|-amc|-cam|-cma|-mac|-mca)
        _gt_all=1; _gt_newc=1
        (( $# >= 2 )) || { print -- "$a requires a message"; return 1; }
        _gt_msg=$2; _gt_msg_set=1; shift 2 ;;
      --) shift; _gt_pos+=("$@"); break ;;
      -*)
        print -- "unknown flag: $a"; return 1 ;;
      *)
        _gt_pos+=("$a"); shift ;;
    esac
  done
  return 0
}

_gt_create() {
  _gt_parse_flags "$@" || return 1

  local name="" parent auto_name=0
  (( ${#_gt_pos} )) && name=$_gt_pos[1]
  parent=$(_gt_cur)

  (( _gt_all )) && git add -A
  if [[ -z "$name" && $_gt_msg_set -eq 1 ]]; then
    name=$(_gt_slug "$_gt_msg")
    auto_name=1
  fi
  [[ -n "$name" ]] || { print -- "Need a branch name or -m message."; return 1; }

  if (( auto_name )); then
    name="$(date +%m-%d)-$name"
  fi
  if git show-ref --verify --quiet "refs/heads/$name"; then
    name="$(date +%m-%d)-$name"
  fi

  git checkout -b "$name" || return 1
  if (( _gt_msg_set )); then
    if ! git commit -m "$_gt_msg"; then
      print -- "(no commit — branch '$name' created empty; add changes and 'gt m' later)"
    fi
  else
    if ! git commit; then
      print -- "(no commit — branch '$name' created; add changes and 'gt m' later)"
    fi
  fi
  git config branch.$name.gtparent "$parent"
  git config branch.$name.gtbase "$(git rev-parse "$parent")"
  print -- "◉ created '$name' on top of '$parent'"
}

_gt_modify() {
  _gt_parse_flags "$@" || return 1
  (( ${#_gt_pos} == 0 )) || { print -- "gt modify does not take a branch name"; return 1; }

  (( _gt_all )) && git add -A

  local cur; cur=$(_gt_cur)
  if (( _gt_newc )); then
    if (( _gt_msg_set )); then
      git commit -m "$_gt_msg" || return 1
    else
      git commit || return 1
    fi
  else
    if git diff --cached --quiet; then
      print -- "No staged changes (stage files or pass -a)."
      return 1
    fi
    if (( _gt_msg_set )); then
      git commit --amend -m "$_gt_msg" || return 1
    else
      git commit --amend --no-edit || return 1
    fi
  fi
  _gt_restack_from "$cur"
}

# ---------------------------------------------------------------------------
# squash / fold / move
# ---------------------------------------------------------------------------

_gt_squash() {
  local msg="" msg_set=0 arg
  while (( $# )); do
    arg=$1
    case "$arg" in
      -m|--message)
        (( $# >= 2 )) || { print -- "$arg requires a message"; return 1; }
        msg=$2; msg_set=1; shift 2 ;;
      -m*)
        msg=${arg#-m}; msg_set=1; shift ;;
      --message=*)
        msg=${arg#--message=}; msg_set=1; shift ;;
      -h|--help)
        print -- "Usage: gt squash [-m message]"
        return 0 ;;
      *) print -- "unknown squash flag: $arg"; return 1 ;;
    esac
  done

  local cur trunk parent base n
  cur=$(_gt_cur)
  trunk=$(_gt_trunk)
  [[ "$cur" != "$trunk" ]] || { print -- "Cannot squash trunk."; return 1; }
  parent=$(git config --get branch.$cur.gtparent 2>/dev/null)
  [[ -n "$parent" ]] || {
    print -- "'$cur' isn't tracked. Run: gt track"
    return 1
  }
  base=$(git config --get branch.$cur.gtbase 2>/dev/null)
  [[ -n "$base" ]] || base=$(git merge-base "$parent" "$cur" 2>/dev/null)
  [[ -n "$base" ]] || { print -- "No base for '$cur'."; return 1; }

  n=$(git rev-list --count "$base..$cur" 2>/dev/null)
  (( n > 0 )) || { print -- "Nothing to squash on '$cur'."; return 0; }
  if (( n == 1 )); then
    print -- "'$cur' already has a single commit."
    return 0
  fi

  if (( !msg_set )); then
    msg=$(git log --reverse --format=%s "$base..$cur" | head -n1)
  fi
  [[ -n "$msg" ]] || { print -- "Need a commit message (-m)."; return 1; }

  print -- "→ squashing $n commits on '$cur'"
  git reset --soft "$base" || return 1
  git commit -m "$msg" || return 1
  git config branch.$cur.gtbase "$(git rev-parse "$parent")"
  print -- "◉ squashed into: $msg"
  _gt_restack_from "$cur"
}

_gt_fold() {
  local keep=0 close=0 arg
  while (( $# )); do
    arg=$1
    case "$arg" in
      -k|--keep) keep=1 ;;
      -c|--close) close=1 ;;
      -h|--help)
        print -- "Usage: gt fold [-k|--keep] [-c|--close]"
        return 0 ;;
      *) print -- "unknown fold flag: $arg"; return 1 ;;
    esac
    shift
  done

  local cur trunk parent result old_cur c
  local -a kids
  cur=$(_gt_cur)
  trunk=$(_gt_trunk)
  [[ "$cur" != "$trunk" ]] || { print -- "Cannot fold trunk."; return 1; }
  parent=$(git config --get branch.$cur.gtparent 2>/dev/null)
  [[ -n "$parent" ]] || {
    print -- "'$cur' isn't tracked. Run: gt track"
    return 1
  }
  _gt_branch_exists "$parent" || { print -- "Parent '$parent' is missing."; return 1; }

  if ! git merge-base --is-ancestor "$parent" "$cur"; then
    print -- "Cannot fold: '$parent' is not an ancestor of '$cur'. Run: gt restack"
    return 1
  fi

  kids=(${(f)"$(_gt_children "$cur")"})
  old_cur=$cur
  result=$parent

  local gd
  gd=$(git rev-parse --git-dir)
  _gt_restack_stash_save "$gd" || return 1

  print -- "→ folding '$cur' into '$parent'"
  for c in $kids; do
    git config branch.$c.gtparent "$parent"
    git config branch.$c.gtbase "$(git rev-parse "$cur")"
  done

  if (( close )) && command -v gh >/dev/null 2>&1; then
    if gh pr view "$cur" >/dev/null 2>&1; then
      gh pr close "$cur" >/dev/null && print -- "  closed PR for '$cur'"
    fi
  fi

  git checkout -q "$parent" || {
    _gt_restack_stash_restore "$gd"
    return 1
  }
  if ! git merge --ff-only "$cur"; then
    print -- "⚠️  Fast-forward fold failed. Restoring stash; try: gt restack && gt fold"
    git checkout -q "$cur" 2>/dev/null
    _gt_restack_stash_restore "$gd"
    return 1
  fi

  if (( keep )); then
    git branch -D "$cur" || {
      _gt_restack_stash_restore "$gd"
      return 1
    }
    git config --remove-section branch.$cur 2>/dev/null
    git branch -m "$parent" "$old_cur" || return 1
    result=$old_cur
    for c in $kids; do
      git config branch.$c.gtparent "$result"
      git config branch.$c.gtbase "$(git rev-parse "$result")"
    done
    print -- "◉ folded into '$result' (--keep)"
  else
    git branch -D "$cur" || {
      _gt_restack_stash_restore "$gd"
      return 1
    }
    git config --remove-section branch.$cur 2>/dev/null
    for c in $kids; do
      git config branch.$c.gtbase "$(git rev-parse "$result")"
    done
    print -- "◉ folded '$old_cur' into '$result'"
  fi

  _gt_restack_from "$result"
}

_gt_is_upstack_of() {
  # True if $1 is upstack of $2 (i.e. $2 is a stack ancestor of $1).
  local node=$1 ancestor=$2 p
  p=$(git config --get branch.$node.gtparent 2>/dev/null)
  while [[ -n "$p" ]]; do
    [[ "$p" == "$ancestor" ]] && return 0
    p=$(git config --get branch.$p.gtparent 2>/dev/null)
  done
  return 1
}

_gt_pick_move_target() {
  local cur=$1 trunk=$(_gt_trunk) b target name
  local -a candidates=("$trunk")
  local -A ok
  for b in ${(f)"$(_gt_tracked_branches)"}; do
    [[ "$b" == "$cur" ]] && continue
    _gt_is_upstack_of "$b" "$cur" && continue
    candidates+=("$b")
  done
  (( ${#candidates} )) || {
    print -- "No valid move targets." >&2
    return 1
  }
  for b in $candidates; do ok[$b]=1; done

  if command -v fzf >/dev/null 2>&1 && [[ -t 0 ]]; then
    target=$(_gt_checkout_rows | while IFS= read -r line; do
      name=${line%%$'\t'*}
      [[ -n "$ok[$name]" ]] && print -r -- "$line"
    done | fzf \
      --layout=reverse --height=~50% --no-info --no-scrollbar --cycle \
      --ansi --delimiter=$'\t' --with-nth=2.. \
      --pointer='❯' --prompt="? Move '$cur' onto › ")
    [[ -n "$target" ]] || return 1
    print -- "${target%%$'\t'*}"
    return 0
  fi

  local i=1 choice
  print -- "Move '$cur' onto:" >&2
  for b in $candidates; do
    print -- "  $i) $b" >&2
    (( i++ ))
  done
  print -n -- "Choose [1-$(( ${#candidates} ))]: " >&2
  read -r choice
  [[ "$choice" == <-> && choice -ge 1 && choice -le ${#candidates} ]] || return 1
  print -- "$candidates[$choice]"
}

_gt_move() {
  local onto="" only=0 arg
  while (( $# )); do
    arg=$1
    case "$arg" in
      -o|--onto)
        (( $# >= 2 )) || { print -- "$arg requires a branch"; return 1; }
        onto=$2; shift 2 ;;
      --onto=*)
        onto=${arg#--onto=}; shift ;;
      --only) only=1; shift ;;
      -h|--help)
        print -- "Usage: gt move [--onto branch] [--only]"
        return 0 ;;
      *)
        # bare branch name as onto (Graphite allows gt move <branch> in some versions)
        if [[ -z "$onto" && "$arg" != -* ]]; then
          onto=$arg; shift
        else
          print -- "unknown move flag: $arg"
          return 1
        fi ;;
    esac
  done

  local cur trunk old_parent c
  local -a kids
  cur=$(_gt_cur)
  trunk=$(_gt_trunk)
  [[ "$cur" != "$trunk" ]] || { print -- "Cannot move trunk."; return 1; }
  old_parent=$(git config --get branch.$cur.gtparent 2>/dev/null)
  [[ -n "$old_parent" ]] || {
    print -- "'$cur' isn't tracked. Run: gt track"
    return 1
  }

  if [[ -z "$onto" ]]; then
    onto=$(_gt_pick_move_target "$cur") || {
      print -- "Cancelled."
      return 1
    }
  fi

  _gt_branch_exists "$onto" || { print -- "No such branch: '$onto'"; return 1; }
  [[ "$onto" != "$cur" ]] || { print -- "Already on '$onto'."; return 1; }
  if _gt_is_upstack_of "$onto" "$cur"; then
    print -- "Refusing to move onto upstack branch '$onto' (would create a cycle)."
    return 1
  fi
  if [[ "$onto" == "$old_parent" ]]; then
    print -- "'$cur' is already on '$onto'."
    return 0
  fi

  kids=(${(f)"$(_gt_children "$cur")"})
  if (( only )); then
    for c in $kids; do
      git config branch.$c.gtparent "$old_parent"
      # gtbase stays at tip of cur; restack onto old_parent will replay kids without cur
    done
    print -- "→ moving only '$cur' onto '$onto' (leaving ${#kids} descendant(s) on '$old_parent')"
  else
    print -- "→ moving '$cur' (and upstack) onto '$onto'"
  fi

  # Keep gtbase so restack replays only this branch's commits onto the new parent.
  git config branch.$cur.gtparent "$onto"

  local gd statef
  local -a queue=("$cur")
  gd=$(git rev-parse --git-dir)
  statef="$gd/gt-restack-queue"
  if (( !only )); then
    local d
    for d in ${(f)"$(_gt_descendants "$cur")"}; do
      queue+=("$d")
    done
  fi
  print -n -- "$cur" > "$gd/gt-restack-orig"
  print -l -- $queue > "$statef"
  print -- "→ restacking ${(j: → :)queue}"
  _gt_process_queue || return 1

  if (( only )) && (( ${#kids} )); then
    _gt_restack_from "$old_parent" || return 1
  fi
  print -- "◉ moved '$cur' onto '$onto'"
}

# ---------------------------------------------------------------------------
# submit → gh stack link (GitHub Stack UI)
# ---------------------------------------------------------------------------

_gt_ai_pr_copy() {
  # Generate title/body for $1 into globals _gt_ai_title / _gt_ai_body via Claude CLI.
  local br=$1 parent commits stat patch prompt out model
  _gt_ai_title=""; _gt_ai_body=""

  command -v claude >/dev/null 2>&1 || {
    print -- "claude CLI not found. Install/login Claude Code, then retry."
    return 1
  }

  parent=$(git config --get branch.$br.gtparent 2>/dev/null)
  [[ -n "$parent" ]] || parent=$(_gt_trunk)
  commits=$(git log --oneline "$parent..$br" 2>/dev/null)
  stat=$(git diff --stat "$parent...$br" 2>/dev/null)
  patch=$(git diff "$parent...$br" 2>/dev/null | head -c 12000)
  [[ -n "$commits$stat$patch" ]] || {
    print -- "   no commits for $br — skipping AI copy"
    return 1
  }

  model=${GT_AI_MODEL:-haiku}
  prompt=$(cat <<EOF
Write a GitHub pull request title and body for this stacked branch.

Branch: $br
Base: $parent

Commits:
$commits

Diffstat:
$stat

Diff (truncated):
$patch

Rules:
- Title: imperative, concise, <= 72 chars, no trailing period
- Body markdown with:
  ## Summary
  - 1-3 bullets of what changed and why
  ## Test plan
  - 2-4 concrete verification bullets
- No stack/PR process chatter; focus on the code change
- Return only the structured fields
EOF
)

  # claude exits non-zero on API errors but still prints its reason as JSON on
  # stdout, so read that before falling back to the raw stderr text.
  local errf rc claude_err
  errf=$(mktemp)
  out=$(claude -p \
    --model "$model" \
    --tools "" \
    --effort low \
    --output-format json \
    --json-schema '{"type":"object","properties":{"title":{"type":"string"},"body":{"type":"string"}},"required":["title","body"]}' \
    --system-prompt 'You write concise, accurate GitHub PR titles and descriptions from git diffs.' \
    "$prompt" 2>"$errf")
  rc=$?

  claude_err=$(print -r -- "$out" | jq -r 'select(.is_error == true) | .result // "unknown error"' 2>/dev/null)
  if [[ -n "$claude_err" ]]; then
    print -- "   Claude error: $claude_err"
    if [[ "$claude_err" == *"Not logged in"* ]]; then
      print -- "   Fix: run 'claude' and /login, or export ANTHROPIC_API_KEY"
    fi
    rm -f "$errf"
    return 1
  fi
  if (( rc != 0 )); then
    print -- "   Claude call failed (exit $rc): $(head -c 300 "$errf")"
    rm -f "$errf"
    return 1
  fi
  rm -f "$errf"

  _gt_ai_title=$(print -r -- "$out" | jq -r '.structured_output.title // empty')
  _gt_ai_body=$(print -r -- "$out" | jq -r '.structured_output.body // empty')
  if [[ -z "$_gt_ai_title" || -z "$_gt_ai_body" ]]; then
    # Fallback if the CLI put JSON in .result instead
    _gt_ai_title=$(print -r -- "$out" | jq -r '(.result | fromjson? | .title) // empty')
    _gt_ai_body=$(print -r -- "$out" | jq -r '(.result | fromjson? | .body) // empty')
  fi
  [[ -n "$_gt_ai_title" && -n "$_gt_ai_body" ]] || {
    print -- "   Claude returned empty title/body for $br"
    return 1
  }
}

_gt_ai_fill_prs() {
  local br
  for br in "$@"; do
    if ! gh pr view "$br" >/dev/null 2>&1; then
      print -- "   no PR for $br — skipping AI copy"
      continue
    fi
    print -- "→ AI writing PR copy for $br"
    _gt_ai_pr_copy "$br" || continue
    if gh pr edit "$br" --title "$_gt_ai_title" --body "$_gt_ai_body" >/dev/null; then
      print -- "   ✓ $_gt_ai_title"
    else
      print -- "   failed to update PR for $br"
    fi
  done
}

# 0 only if every branch has a PR whose base already equals its gtparent.
_gt_bases_already_correct() {
  local br want got
  for br in "$@"; do
    want=$(git config --get branch.$br.gtparent 2>/dev/null)
    [[ -n "$want" ]] || return 1
    got=$(gh pr view "$br" --json baseRefName -q .baseRefName 2>/dev/null) || return 1
    [[ "$got" == "$want" ]] || return 1
  done
  return 0
}

_gt_gh_owner_repo() {
  gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null
}

# Print "STACKNUM\tSIZE" for the GitHub stack containing PR/branch $1, or empty.
_gt_pr_stack_number() {
  local ref=$1 owner_repo owner name prn json
  owner_repo=$(_gt_gh_owner_repo) || return 1
  owner=${owner_repo%%/*}
  name=${owner_repo#*/}

  if [[ "$ref" == <-> ]]; then
    prn=$ref
  else
    prn=$(gh pr view "$ref" --json number -q .number 2>/dev/null) || return 1
  fi
  [[ -n "$prn" ]] || return 1

  json=$(gh api graphql -f query='
    query($owner:String!,$name:String!,$number:Int!){
      repository(owner:$owner,name:$name){
        pullRequest(number:$number){
          stack { number size }
        }
      }
    }' -F owner="$owner" -F name="$name" -F number="$prn" 2>/dev/null) || return 1

  print -r -- "$json" | jq -r '
    .data.repository.pullRequest.stack
    | select(. != null)
    | "\(.number)\t\(.size)"
  ' 2>/dev/null
}

# Resolve the GitHub stack number covering this local chain (prefer open PRs).
_gt_resolve_stack_number() {
  local link_out=$1; shift
  local br n info
  for br in "$@"; do
    info=$(_gt_pr_stack_number "$br" 2>/dev/null)
    [[ -n "$info" ]] && { print -- "${info%%$'\t'*}"; return 0; }
  done
  for n in ${(f)"$(print -r -- "$link_out" | grep -o 'would remove #[0-9][0-9]*' | grep -o '[0-9][0-9]*')"}; do
    info=$(_gt_pr_stack_number "$n" 2>/dev/null)
    [[ -n "$info" ]] && { print -- "${info%%$'\t'*}"; return 0; }
  done
  return 1
}

# True if none of the given branches currently belong to a GitHub stack.
_gt_chain_unstacked() {
  local br
  for br in "$@"; do
    [[ -n "$(_gt_pr_stack_number "$br" 2>/dev/null)" ]] && return 1
  done
  return 0
}

# When link refuses to shrink a stack (merged/closed PR still listed), unstack
# the remote object and relink the local chain — Graphite's sync+submit equivalent.
_gt_repair_stack_drift() {
  local link_out=$1; shift
  local -a chain=("$@")
  local -a extras
  local n info stack_num trunk

  extras=(${(f)"$(print -r -- "$link_out" | grep -o 'would remove #[0-9][0-9]*' | grep -o '[0-9][0-9]*')"})
  stack_num=$(_gt_resolve_stack_number "$link_out" $chain)

  print -- "⚠️  GitHub's stack contains PR(s) that aren't in your local stack:"
  for n in $extras; do
    info=$(gh pr view "$n" --json state,headRefName -q '.state + "  " + .headRefName' 2>/dev/null)
    print -- "     #$n  ${info:-unknown}"
  done
  [[ -n "$stack_num" ]] && print -- "   Remote stack: #$stack_num"

  # If our open PRs are already free of stack membership, just relink them.
  if _gt_chain_unstacked $chain; then
    print -- "→ local chain PRs are already unstacked; relinking"
  elif [[ -n "$stack_num" ]]; then
    print -- "→ unstacking GitHub stack #$stack_num (keeps PRs; drops stale stack membership)"
    if ! gh stack unstack "$stack_num"; then
      if _gt_chain_unstacked $chain; then
        print -- "   (unstack warned, but chain PRs are free — continuing)"
      else
        print -- "⚠️  gh stack unstack $stack_num failed."
        print -- "   Retry manually:  gh stack unstack $stack_num && gt ss"
        return 1
      fi
    fi
  else
    print -- "   Couldn't resolve the GitHub stack number automatically."
    print -- "   Find it on any PR's stack UI, then:  gh stack unstack <number> && gt ss"
    return 1
  fi

  trunk=$(_gt_trunk)
  print -- "→ relinking stack (bottom → top): ${(j: :)chain}"
  if gh stack link --base "$trunk" -- "${chain[@]}"; then
    print -- "✅ Stack rebuilt on GitHub without the stale PR(s)."
    return 0
  fi
  print -- "⚠️  Relink failed after repair. Bases may still be correct; check with: gh pr view"
  return 1
}

_gt_submit_fallback_prs() {
  local publish=$1; shift
  local br base out rc
  for br in "$@"; do
    base=$(git config --get branch.$br.gtparent)
    if gh pr view "$br" >/dev/null 2>&1; then
      out=$(gh pr edit "$br" --base "$base" 2>&1)
      rc=$?
      if (( rc == 0 )); then
        (( publish )) && gh pr ready "$br" >/dev/null 2>&1
        print -- "↻ updated PR for $br (base $base)"
      elif print -r -- "$out" | grep -q 'part of a stack'; then
        print -- "⚠️  $br: PR belongs to a GitHub stack — its base can't be set with 'gh pr edit'."
      else
        print -- "⚠️  $br: could not set base to '$base' — $(print -r -- "$out" | head -n1)"
      fi
    else
      if (( publish )); then
        gh pr create --head "$br" --base "$base" --fill
      else
        gh pr create --head "$br" --base "$base" --fill --draft
      fi
    fi
  done
}

_gt_submit() {
  local include_upstack=$1
  shift
  local publish=0 ai=0 arg
  while (( $# )); do
    arg=$1
    case "$arg" in
      -p|--publish|--open) publish=1 ;;
      --ai) ai=1 ;;
      -s|--stack) include_upstack=1 ;;
      --no-stack) include_upstack=0 ;;
      *) print -- "unknown submit flag: $arg"; return 1 ;;
    esac
    shift
  done

  if (( ai )); then
    command -v claude >/dev/null 2>&1 || {
      print -- "gt ss --ai requires the Claude CLI (claude). Install/login, then retry."
      return 1
    }
    command -v jq >/dev/null 2>&1 || {
      print -- "gt ss --ai requires jq."
      return 1
    }
  fi

  local trunk cur; trunk=$(_gt_trunk); cur=$(_gt_cur)
  [[ "$cur" != "$trunk" ]] || {
    print -- "Cannot submit trunk. Check out a tracked branch first."
    return 1
  }
  local -a chain
  if (( include_upstack )); then
    chain=(${(f)"$(_gt_chain)"})
  else
    chain=(${(f)"$(_gt_downstack_chain)"})
  fi
  (( ${#chain} )) || {
    print -- "Current branch isn't tracked. Run 'gt track' first."
    return 1
  }

  local br lease
  for br in $chain; do
    print -- "→ pushing $br"
    # Lease against the remote-tracking ref explicitly. Bare --force-with-lease
    # implies --force-if-includes, which needs a reflog for refs/remotes/origin/<br>;
    # fetch doesn't always write one, and a missing reflog is an automatic reject.
    if lease=$(git rev-parse --verify --quiet "refs/remotes/origin/$br"); then
      git push -u --force-with-lease="$br:$lease" origin "$br" || {
        print -- "   rejected — remote moved. Run 'gt sync' then retry."
        return 1
      }
    else
      git push -u origin "$br" || return 1
    fi
  done

  if ! command -v gh >/dev/null 2>&1; then
    print -- "gh CLI not found — branches pushed; open PRs yourself."
    return 0
  fi

  # Prefer GitHub Stacked PRs UI via gh stack link (BYO local tooling)
  if gh stack link --help >/dev/null 2>&1 && (( ${#chain} >= 2 )); then
    print -- "→ linking GitHub Stack (bottom → top): ${(j: :)chain}"
    local -a link_args=()
    (( publish )) && link_args+=(--open)
    link_args+=(--base "$trunk")
    local link_out link_rc
    link_out=$(gh stack link "${link_args[@]}" -- "${chain[@]}" 2>&1)
    link_rc=$?
    [[ -n "$link_out" ]] && print -r -- "$link_out"
    if (( link_rc == 0 )); then
      print -- "✅ Stack linked on GitHub. Open any PR to see the stack map."
      (( ai )) && _gt_ai_fill_prs $chain
      return 0
    fi
    if print -r -- "$link_out" | grep -q 'would remove #'; then
      if _gt_repair_stack_drift "$link_out" $chain; then
        (( ai )) && _gt_ai_fill_prs $chain
        return 0
      fi
      (( ai )) && _gt_ai_fill_prs $chain
      return 1
    fi
    print -- "⚠️  gh stack link failed — falling back to plain PRs."
  elif (( ${#chain} < 2 )); then
    print -- "(single branch — no stack to link)"
  else
    print -- "(gh stack not installed — using plain PRs; install: gh extension install github/gh-stack)"
  fi

  _gt_submit_fallback_prs $publish $chain
  (( ai )) && _gt_ai_fill_prs $chain
}

# ---------------------------------------------------------------------------
# sync
# ---------------------------------------------------------------------------

_gt_pr_state() {
  # Prints MERGED / CLOSED / OPEN / NONE for branch $1.
  local b=$1 st
  command -v gh >/dev/null 2>&1 || { print -- NONE; return; }
  st=$(gh pr view "$b" --json state -q .state 2>/dev/null) || { print -- NONE; return; }
  [[ -n "$st" ]] && print -- "$st" || print -- NONE
}

_gt_sync() {
  local trunk cur; trunk=$(_gt_trunk); cur=$(_gt_cur)
  git fetch --prune origin || return 1
  git checkout "$trunk" && git merge --ff-only "origin/$trunk"

  local finished=() b st
  local -A why
  for b in ${(f)"$(_gt_branches)"}; do
    [[ "$b" == "$trunk" ]] && continue
    [[ -z "$(git config --get branch.$b.gtparent)" ]] && continue
    st=$(_gt_pr_state "$b")
    if [[ "$st" == MERGED || "$st" == CLOSED ]]; then
      finished+=("$b")
      why[$b]=${st:l}
    elif [[ "$st" == NONE ]] && git merge-base --is-ancestor "$b" "origin/$trunk" 2>/dev/null; then
      finished+=("$b")
      why[$b]=merged
    fi
  done

  for b in $finished; do
    local newp c
    newp=$(git config --get branch.$b.gtparent 2>/dev/null)
    while [[ -n "$newp" ]] && _gt_in_list "$newp" $finished; do
      newp=$(git config --get branch.$newp.gtparent 2>/dev/null)
    done
    [[ -z "$newp" ]] && newp=$trunk
    for c in ${(f)"$(_gt_children "$b")"}; do
      _gt_in_list "$c" $finished && continue
      git config branch.$c.gtparent "$newp"
      git config branch.$c.gtbase "$(git rev-parse "$newp")"
    done
    if [[ "$cur" == "$b" ]]; then cur=$trunk; fi
    git branch -D "$b" 2>/dev/null && print -- "🗑  dropped ${why[$b]} branch '$b'"
    git config --remove-section branch.$b 2>/dev/null
  done

  _gt_restack_from "$trunk"
  git checkout -q "$cur" 2>/dev/null || git checkout -q "$trunk"
}

# ---------------------------------------------------------------------------
# log / track / navigation
# ---------------------------------------------------------------------------

# Graphite's short log prints stack tips first and trunk last.
_gt_stack_order_from() {
  local node=$1 c
  for c in ${(f)"$(_gt_children "$node")"}; do
    _gt_stack_order_from "$c"
  done
  print -- "$node"
}

_gt_stack_order() { _gt_stack_order_from "$(_gt_trunk)"; }

_gt_color() {
  local code=$1 text=$2
  if [[ -t 1 && -z "$NO_COLOR" && "$TERM" != dumb ]]; then
    print -n -- $'\e['"$code"'m'"$text"$'\e[0m'
  else
    print -n -- "$text"
  fi
}

_gt_print_branch() {
  local branch=$1 cur=$2
  if [[ "$branch" == "$cur" ]]; then
    _gt_color "1;32" "◉  $branch"
  else
    _gt_color "2" "◯  $branch"
  fi
  print
}

_gt_ls() {
  local cur=$(_gt_cur) b
  for b in ${(f)"$(_gt_stack_order)"}; do
    _gt_print_branch "$b" "$cur"
  done
}

_gt_log() {
  case "$1" in
    short) shift; _gt_ls "$@" ;;
    long)
      shift
      git log --graph --oneline --decorate --all "$@"
      ;;
    *)
      local cur=$(_gt_cur) b json number state title commits subject
      for b in ${(f)"$(_gt_stack_order)"}; do
        _gt_print_branch "$b" "$cur"
        [[ "$b" == "$(_gt_trunk)" ]] && continue
        commits=$(git rev-list --count "$(git config --get branch.$b.gtparent 2>/dev/null)..$b" 2>/dev/null)
        subject=$(git log -1 --format=%s "$b" 2>/dev/null)
        print -- "│  ${commits:-?} commit(s) · $subject"
        if command -v gh >/dev/null 2>&1; then
          json=$(gh pr view "$b" --json number,state,isDraft,title 2>/dev/null)
          if [[ -n "$json" ]]; then
            number=$(print -r -- "$json" | jq -r .number)
            state=$(print -r -- "$json" | jq -r 'if .isDraft then "DRAFT" else .state end')
            title=$(print -r -- "$json" | jq -r .title)
            print -- "│  PR #$number · $state · $title"
          fi
        fi
        print -- "│"
      done
  esac
}

_gt_branch_exists() { git show-ref --verify --quiet "refs/heads/$1"; }

# gt track [parent]            -> track current branch under <parent> (default trunk)
# gt track <branch> <parent>   -> track <branch> under <parent>
_gt_track() {
  local trunk branch parent base
  trunk=$(_gt_trunk)

  if (( $# >= 2 )); then
    branch=$1
    parent=$2
  else
    branch=$(_gt_cur)
    parent=${1:-$trunk}
  fi

  [[ -n "$branch" ]] || { print -- "Detached HEAD — checkout a branch first."; return 1; }

  if [[ "$branch" == "$trunk" ]]; then
    print -- "Refusing to track trunk ('$trunk')."
    print -- "  Checkout the feature branch first:  gt co <branch> && gt track"
    print -- "  Or be explicit:                     gt track <branch> [parent]"
    return 1
  fi

  _gt_branch_exists "$branch" || { print -- "No such branch: '$branch'"; return 1; }
  _gt_branch_exists "$parent" || { print -- "No such parent branch: '$parent'"; return 1; }

  if [[ "$branch" == "$parent" ]]; then
    print -- "A branch can't be its own parent."
    return 1
  fi

  # Prevent cycles: parent must not be a descendant of branch
  local p=$parent
  while [[ -n "$p" && "$p" != "$trunk" ]]; do
    if [[ "$p" == "$branch" ]]; then
      print -- "Refusing to create a cycle ('$parent' is already above '$branch')."
      return 1
    fi
    p=$(git config --get branch.$p.gtparent 2>/dev/null)
  done

  base=$(git merge-base "$parent" "$branch" 2>/dev/null)
  [[ -n "$base" ]] || { print -- "No common ancestor between '$branch' and '$parent'."; return 1; }

  git config branch.$branch.gtparent "$parent"
  git config branch.$branch.gtbase "$base"
  print -- "tracked '$branch' with parent '$parent'"
}

_gt_untrack() {
  local branch=${1:-$(_gt_cur)}
  [[ -n "$branch" ]] || { print -- "Detached HEAD."; return 1; }
  git config --unset branch.$branch.gtparent 2>/dev/null
  git config --unset branch.$branch.gtbase 2>/dev/null
  print -- "untracked '$branch'"
}

_gt_choose_child() {
  local parent=$1 kids target
  kids=(${(f)"$(_gt_children "$parent")"})
  (( ${#kids} )) || return 1
  if (( ${#kids} == 1 )); then
    print -- "$kids[1]"
    return 0
  fi
  if command -v fzf >/dev/null 2>&1 && [[ -t 0 ]]; then
    target=$(print -l -- $kids | fzf \
      --layout=reverse --height=~40% --no-info --no-scrollbar --cycle \
      --pointer='❯' --prompt='? Select an upstack branch › ')
    [[ -n "$target" ]] || return 1
    print -- "$target"
    return 0
  fi
  print -- "$kids[1]"
}

_gt_up() {
  local count=${1:-1} cur target i
  [[ "$count" == <-> && "$count" -gt 0 ]] || { print -- "Usage: gt up [steps]"; return 1; }
  cur=$(_gt_cur)
  for (( i=1; i<=count; i++ )); do
    target=$(_gt_choose_child "$cur") || {
      print -- "Already at the top of the stack."
      return 1
    }
    cur=$target
  done
  git checkout "$cur"
}

_gt_down() {
  local count=${1:-1} cur parent i
  [[ "$count" == <-> && "$count" -gt 0 ]] || { print -- "Usage: gt down [steps]"; return 1; }
  cur=$(_gt_cur)
  for (( i=1; i<=count; i++ )); do
    parent=$(git config --get branch.$cur.gtparent 2>/dev/null)
    [[ -n "$parent" ]] || {
      print -- "Already at the bottom of the stack."
      return 1
    }
    cur=$parent
  done
  git checkout "$cur"
}

_gt_top() {
  local cur target
  cur=$(_gt_cur)
  while target=$(_gt_choose_child "$cur"); do cur=$target; done
  [[ "$cur" != "$(_gt_cur)" ]] || { print -- "Already at the top of the stack."; return 1; }
  git checkout "$cur"
}

_gt_bottom() {
  local trunk=$(_gt_trunk) cur=$(_gt_cur) parent
  if [[ "$cur" == "$trunk" ]]; then
    cur=$(_gt_choose_child "$trunk") || { print -- "No stack above trunk."; return 1; }
  else
    while true; do
      parent=$(git config --get branch.$cur.gtparent 2>/dev/null)
      [[ -z "$parent" || "$parent" == "$trunk" ]] && break
      cur=$parent
    done
  fi
  [[ "$cur" != "$(_gt_cur)" ]] || { print -- "Already at the bottom of the stack."; return 1; }
  git checkout "$cur"
}

_gt_tracked_branches() {
  local b trunk; trunk=$(_gt_trunk)
  for b in ${(f)"$(_gt_branches)"}; do
    [[ "$b" == "$trunk" ]] && continue
    [[ -n "$(git config --get branch.$b.gtparent 2>/dev/null)" ]] && print -- "$b"
  done
}

_gt_checkout_rows() {
  local cur trunk b node parent root marker style prefix segment
  local column i
  local -a colors=(32 33 31 35 34 36)
  local -a roots
  local -A stack_columns stack_colors
  cur=$(_gt_cur)
  trunk=$(_gt_trunk)
  roots=(${(f)"$(_gt_children "$trunk")"})

  for (( i=1; i<=${#roots}; i++ )); do
    stack_columns[$roots[$i]]=$i
    stack_colors[$roots[$i]]=$colors[$(( (i - 1) % ${#colors} + 1 ))]
  done

  for b in ${(f)"$(_gt_stack_order)"}; do
    if [[ "$b" == "$trunk" ]]; then
      prefix=""
      for (( i=1; i<=${#roots}; i++ )); do
        if [[ -z "$NO_COLOR" && "$TERM" != dumb ]]; then
          printf -v segment '\e[%sm┴\e[36m─\e[0m' "$stack_colors[$roots[$i]]"
        else
          segment="┴─"
        fi
        prefix+=$segment
      done
      [[ "$b" == "$cur" ]] && marker=◉ || marker=◯
      if [[ -z "$NO_COLOR" && "$TERM" != dumb ]]; then
        printf '%s\t%s\e[1;36m%s  %s\e[0m\n' "$b" "$prefix" "$marker" "$b"
      else
        printf '%s\t%s%s  %s\n' "$b" "$prefix" "$marker" "$b"
      fi
      continue
    fi

    node=$b
    while [[ "$node" != "$trunk" ]]; do
      parent=$(git config --get branch.$node.gtparent 2>/dev/null)
      [[ -n "$parent" ]] || break
      [[ "$parent" == "$trunk" ]] && break
      node=$parent
    done
    root=$node
    column=$stack_columns[$root]
    style=$stack_colors[$root]
    prefix=""
    for (( i=1; i<column; i++ )); do
      if [[ -z "$NO_COLOR" && "$TERM" != dumb ]]; then
        printf -v segment '\e[%sm│ \e[0m' "$stack_colors[$roots[$i]]"
        prefix+=$segment
      else
        prefix+="│ "
      fi
    done
    [[ "$b" == "$cur" ]] && marker=◉ || marker=◯
    [[ "$b" == "$cur" ]] && style="1;$style"

    if [[ -z "$NO_COLOR" && "$TERM" != dumb ]]; then
      printf '%s\t%s\e[%sm%s  %s\e[0m\n' "$b" "$prefix" "$style" "$marker" "$b"
    else
      printf '%s\t%s%s  %s\n' "$b" "$prefix" "$marker" "$b"
    fi
  done
}

_gt_checkout() {
  local target=$1
  if [[ -n "$target" ]]; then
    git checkout "$target"
    return $?
  fi

  local -a tracked
  tracked=(${(f)"$(_gt_stack_order)"})
  (( ${#tracked} )) || {
    print -- "No tracked stack branches. Use: gt co <branch>  or  gt track"
    return 1
  }

  if command -v fzf >/dev/null 2>&1 && [[ -t 0 ]]; then
    target=$(_gt_checkout_rows | fzf \
      --layout=reverse --height=~50% --no-info --no-scrollbar --cycle \
      --ansi --delimiter=$'\t' --with-nth=2.. \
      --pointer='❯' --prompt='? Checkout a branch (autocomplete or arrow keys) › ')
    [[ -n "$target" ]] || return 1
    target=${target%%$'\t'*}
    git checkout "$target"
    return $?
  fi

  # Simple numbered picker
  local i=1 choice
  print -- "Tracked stack branches:"
  for target in $tracked; do
    print -- "  $i) $target"
    (( i++ ))
  done
  print -n -- "Checkout [1-$(( ${#tracked} ))]: "
  read -r choice
  [[ "$choice" == <-> && choice -ge 1 && choice -le ${#tracked} ]] || {
    print -- "Cancelled."
    return 1
  }
  git checkout "$tracked[$choice]"
}

# ---------------------------------------------------------------------------
# dispatcher
# ---------------------------------------------------------------------------

gt() {
  local cmd=$1; shift 2>/dev/null
  case "$cmd" in
    c|create)    _gt_create "$@" ;;
    m|modify)    _gt_modify "$@" ;;
    ss)          _gt_submit 1 "$@" ;;
    submit)      _gt_submit 0 "$@" ;;
    sync)        _gt_sync "$@" ;;
    ls)          _gt_ls "$@" ;;
    log)         _gt_log "$@" ;;
    ll)          _gt_log long "$@" ;;
    track)       _gt_track "$@" ;;
    restack|r)   _gt_restack "$@" ;;
    continue)    _gt_continue "$@" ;;
    up|u)        _gt_up "$@" ;;
    down|d)      _gt_down "$@" ;;
    top|t)       _gt_top "$@" ;;
    bottom|b)    _gt_bottom "$@" ;;
    trunk)       git checkout "$(_gt_trunk)" ;;
    co|checkout) _gt_checkout "$@" ;;
    squash|sq)   _gt_squash "$@" ;;
    fold)        _gt_fold "$@" ;;
    move)        _gt_move "$@" ;;
    untrack)     _gt_untrack "$@" ;;
    pr)          gh pr view "${1:-$(_gt_cur)}" --web ;;
    info)        _gt_log ;;
    ""|help|-h|--help)
      cat <<EOF
gt — Graphite-lite + GitHub Stack UI (trunk=$(_gt_trunk))

  gt c [name] -am "msg"       create stacked branch + commit
  gt m [-a] [-c] [-m msg]     amend (or -c new commit) + restack upstack
  gt submit [-p] [--ai]       submit current branch and downstack
  gt ss [-p] [--ai]           submit the whole stack (-p ready, --ai Claude copy)
  gt sync                     fetch trunk, drop merged/closed, restack
  gt restack [-u|-d|-o]       rebase stack onto current parents
  gt squash [-m msg]          squash this branch into one commit + restack
  gt fold [-k] [-c]           fold into parent (-k keep name, -c close PR)
  gt move [--onto b] [--only] move onto another branch (picker if omitted)
  gt ls / gt log short        compact stack view
  gt log / gt ll              detailed stack / git history
  gt co [branch]              checkout branch (picker if omitted)
  gt track [parent]           adopt current branch into stack
  gt track <branch> <parent>  adopt a specific branch
  gt untrack [branch]         remove from stack metadata
  gt u / d [steps]            navigate upstack / downstack
  gt t / b / trunk            checkout stack top / bottom / trunk
  gt pr                       open current PR in GitHub
  gt continue                 resume after restack conflict

  Unknown commands fall through to git (e.g. gt status → git status).
EOF
      ;;
    *) git "$cmd" "$@" ;;
  esac
}
