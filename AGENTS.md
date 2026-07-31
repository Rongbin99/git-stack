# Project agent memory

This file is the project's committed home for project-intrinsic agent knowledge: build, test, release, architecture, and sharp-edge notes that should travel with the code.

## What this project is

A Graphite-lite `gt` for stacked branches, written in **zsh** and deliberately
staying that way — it leans on `${(f)...}`, associative arrays, `print -l` and
`<->` glob qualifiers throughout. Do not port it to bash/Go/Python.

`git-stack.zsh` is a single file that is **both** a sourceable library and an
executable:

- `~/.zshrc` sources it, so `gt` is a shell function — required, because
  `gt co`/`gt up` must change the *caller's* branch.
- `install.sh` symlinks it onto `PATH` as `gt`, so non-interactive callers
  (scripts, CI, agents) get a real command. A sourced function always shadows a
  `PATH` lookup, so the interactive path is unaffected.

The run-vs-source guard is the last block in the file and keys off
`zsh_eval_context[-1]` (`toplevel` when executed, `file` when sourced). Keep it
one implementation — never fork the dispatcher into a second copy.

## Commands

```bash
./test/gt-test.zsh            # the whole suite; -v to see each case's output
# (use ./install.sh from a clone)    # rebuild dist/ after changing an installable file
```

The installable surface is `git-stack.zsh`, `install.sh`,
`uninstall.sh` and `README.md`. Anything else a colleague needs at install time
must be derivable from those four files — that is why the `PATH` entry is a
symlink to `git-stack.zsh` rather than a separate `bin/gt` script.

## Sharp edges

- **Never run `install.sh`/`uninstall.sh` unqualified while developing.** They
  write to `~/.local/share/git-stack`, `~/.local/bin/gt` and `~/.zshrc` — a live
  tool. Point them at a sandbox: `GIT_STACK_DIR=… GIT_STACK_BIN=… ZDOTDIR=…`.
  `test/gt-test.zsh` does exactly this and is the reference.

- **Never run `gt` inside a worktree of a clone you care about.** All stack state
  is per-branch git config (`branch.<name>.gtparent`, `branch.<name>.gtbase`),
  and git worktrees of one clone **share** `.git/config` unless
  `extensions.worktreeConfig` is set. Two agents stacking in two worktrees of the
  same clone corrupt each other's parent pointers. Test in a throwaway
  `git init` repo under `mktemp -d`.

- **`print -l -- $empty_array` emits a blank line, not nothing.** The restack
  queue is a file, so a stray newline once made an empty queue look non-empty
  (`test -s`) and the engine "restacked" a branch named `""`. Guard array
  printers with `(( ${#arr} )) && print -l -- $arr`.

- **`_gt_choose_child` prints its result on stdout** and is read with `$(...)`,
  so every diagnostic in it — and in anything else read that way — must go to
  stderr via `_gt_err`. Its return code is load-bearing: `1` means "stop
  ascending" (no children, or the human dismissed the picker), `3` means
  "ambiguous, abort". Callers must distinguish them, or they silently check out an
  arbitrary branch and report success.

- **Exit codes are a contract** (0 ok, 1 error, 2 needs-input/no-TTY, 3
  ambiguous, 4 restack conflict, 5 restack incomplete). The table lives in the
  `git-stack.zsh` header and the README. Watch for `(( flag )) && cmd` as a
  function's last statement — it returns 1 whenever the flag is 0.

- **Anything that prompts must be gated on `_gt_have_tty`** and fail with an
  actionable message; never guess, never block.

- **`gt sync` deletes branches whose PR is `CLOSED` as well as `MERGED`**
  (`git branch -D`), which can discard unlanded work. Known, deliberately
  untouched — a separate decision, not a bug to fix in passing.

## Testing notes

Interactive paths (fzf, the numbered picker, git's editor) are gated on stdin
being a terminal, which a headless shell cannot fake. `test/pty_run.py` allocates
a real pty and can type into it; the suite uses it to prove the pickers still
work for a human. `script(1)` is not usable for this — it needs a tty of its own.
The suite also stubs `fzf` and trims `PATH` to `/usr/bin:/bin:/usr/sbin:/sbin` to
reach the no-fzf and no-`gh` fallbacks deterministically.

## Maintaining this file

Keep this file for knowledge useful to almost every future agent session in this project.
Do not repeat what the codebase already shows; point to the authoritative file or command instead.
Prefer rewriting or pruning existing entries over appending new ones.
When updating this file, preserve this bar for all agents and keep entries concise.
