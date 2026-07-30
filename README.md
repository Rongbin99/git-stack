# git-stack

A tiny Graphite (`gt`) clone for local stacked branches, wired to **GitHub Stacked PRs** (`gh stack link`) for the stack UI and cascade merge.

```bash
gt c -am "add feature"   # create stacked branch + commit
gt m -a                  # amend + restack upstack
gt ss --ai               # push, link stack, Claude-write PR titles/bodies
gt sync                  # fetch trunk, drop merged/closed, restack
gt co                    # interactive checkout (Graphite-style picker)
```

## Install

**One-liner** (zsh):

```bash
curl -fsSL https://raw.githubusercontent.com/bryanwonggy/git-stack/main/install.sh | bash
```

**From a clone:**

```bash
git clone https://github.com/bryanwonggy/git-stack.git
cd git-stack && ./install.sh
```

The installer will:

1. Install into `~/.local/share/git-stack`
2. Add a sourced block to `~/.zshrc`
3. Check deps (`zsh`, `git`, `gh`, `jq`, `fzf`, `claude`)
4. Offer to install the `gh stack` extension
5. **Prompt you to log in to Claude** (`claude auth login`) so `gt ss --ai` works

Then:

```bash
source ~/.zshrc
gt help
```

### Uninstall

```bash
~/.local/share/git-stack/uninstall.sh
```

## Requirements

| Tool | Required | Notes |
|---|---|---|
| zsh | yes | script is sourced as shell functions |
| git | yes | |
| [gh](https://cli.github.com/) | yes | submit / sync / PR state |
| [jq](https://jqlang.github.io/jq/) | for `--ai` | |
| [fzf](https://github.com/junegunn/fzf) | optional | nicer `gt co` picker |
| [Claude Code](https://claude.ai/code) | for `--ai` | run `claude auth login` |
| [gh-stack](https://github.com/github/gh-stack) | optional | GitHub Stack UI (org preview) |

If Graphite’s `gt` binary is still on your `PATH`, uninstall it first (`brew uninstall graphite`) so this `gt` function wins.

## Graphite → git-stack

| Graphite | git-stack |
|---|---|
| `gt create` / `gt c` | `gt c` |
| `gt modify` / `gt m` | `gt m` |
| `gt submit` / `gt ss` | `gt submit` / `gt ss` |
| `gt sync` | `gt sync` (also drops **closed** PRs) |
| `gt checkout` / `gt co` | `gt co` |
| `gt restack` | `gt restack` |
| `gt up` / `gt down` | `gt up` / `gt down` |

Unknown `gt …` commands fall through to `git` (e.g. `gt status` → `git status`).

## AI PR copy

```bash
gt ss --ai          # whole stack
gt submit --ai      # current + downstack
GT_AI_MODEL=sonnet gt ss --ai   # override default (haiku)
```

Uses the Claude CLI you already have at work. If login fails later:

```bash
claude auth login
claude auth status
```

## How state is stored

Per branch, two git-config keys:

- `branch.<name>.gtparent` — parent branch name
- `branch.<name>.gtbase` — parent tip SHA at last (re)stack

No separate database. Safe to inspect with `git config --get-regexp '^branch\..*\.gt'`.

## Trunk

Defaults to `origin/HEAD` or `main`. Override:

```bash
export GT_TRUNK=master
```
