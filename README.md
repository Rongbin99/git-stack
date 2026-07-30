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

Repo is **private** (this repo was originally private), so colleagues need access first: invite them under the repo's Settings → Collaborators, or ask an org admin to transfer it into `your-org`.

### From a local checkout

From a clone of this repo:

```bash
# (use ./install.sh from a clone)

```

Then run:

```bash
./install.sh
```



### From a clone

```bash
gh repo clone bryanwonggy/git-stack
cd git-stack && ./install.sh
```

### Authenticated one-liner

```bash
gh api -H "Accept: application/vnd.github.raw" repos/bryanwonggy/git-stack/contents/install.sh | bash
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
| `gt squash` / `gt sq` | `gt squash` |
| `gt fold` | `gt fold` |
| `gt move` | `gt move` (interactive `--onto` picker) |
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

## Contributing

`main` is protected:

- No direct pushes
- No force-pushes
- Changes land via pull request (approvals optional)

```bash
gh repo clone bryanwonggy/git-stack
cd git-stack
git checkout -b your-change
# edit git-stack.zsh / install.sh / …
# (use ./install.sh from a clone)   # if you changed installable files
git add -A && git commit -m "describe the change"
git push -u origin HEAD
gh pr create --fill
```

After merge, reinstall locally (or run gt update) so colleagues pick up the change:

```bash
./install.sh
source ~/.zshrc
```
