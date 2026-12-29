# Shipyard

[![CI](https://github.com/diti85/shipyard/actions/workflows/ci.yml/badge.svg)](https://github.com/diti85/shipyard/actions/workflows/ci.yml)

Shipyard is a small set of Bash scripts that lets several AI coding agents, or people, work on one git repository at the same time. Each task gets its own folder, and one command takes finished work to `main` safely.

<p>
<picture>
  <source media="(max-width: 600px)" srcset="docs/img/banner-m.svg">
  <img src="docs/img/banner.svg" width="100%" alt="Shipyard. Several coding agents, one repository. Each task gets its own worktree, and one command takes finished work to main. 130 selftest cases, one ship at a time, no force pushes.">
</picture>
</p>

## The problem

Run two or three coding agents on the same repository and they get in each other's way. They edit the same checkout, so one agent overwrites or commits the half-done work of another. They test their change against an old `main`, then push it onto a newer one that nobody tested. Or one of them force pushes, and somebody's commits are gone.

Git already has the parts to prevent this. Shipyard puts them together and makes the safe way the easy way.

## Quick start

You need Bash 3.2 or later, git 2.25 or later, and jq.

Install:

```sh
git clone https://github.com/diti85/shipyard.git ~/shipyard
export PATH="$HOME/shipyard/bin:$PATH"   # add this line to your shell profile too
```

Set up your repository, once:

```sh
cd my-project
shipyard init --claude        # leave out --claude if you do not use Claude Code
# open shipyard.conf and set VERIFY_CMDS, for example VERIFY_CMDS=('npm test')
shipyard doctor
git add shipyard.conf .shipyard .claude/settings.json
git commit -m "Add shipyard"
git push
```

Then, for every task:

```sh
cd "$(shipyard new fix-login)"   # new branch and folder, from the latest main
# work, then commit
shipyard ship                    # check it, push it, see it live
```

Other commands:

| Command | What it does |
| --- | --- |
| `shipyard status` | One line per worktree: commits ahead and behind, clean or dirty, merged or not, age. It goes by the last fetch. |
| `shipyard gc [--dry-run]` | Removes task worktrees that are merged and clean, with their branches. Says why it kept the others. Files that git ignores go with the folder. |
| `shipyard metrics [--since DAYS]` | How many ships, how they ended, and how long each step takes. |
| `shipyard doctor` | Checks the tools, the config and the hooks. |

To see two agents ship at the same moment, run `demo/demo.sh` or read [a recorded run](demo/transcript.txt). This is the middle of that run:

<p>
<picture>
  <source media="(max-width: 600px)" srcset="docs/img/two-agents-m.svg">
  <img src="docs/img/two-agents.svg" width="100%" alt="A recorded run. Agent 1 rebases, runs the checks, pushes and sees its commit live. Agent 2 waits for the lock, rebases over agent 1, then ships too. The log on main is one straight line.">
</picture>
</p>

## What `ship` does

1. Refuses to start from the main checkout, from the main branch, with uncommitted or untracked files, or with nothing to ship.
2. Takes the ship lock. One ship runs at a time for this repository on this machine. While it waits it says who is shipping. `--timeout SECONDS` limits the wait (default: one hour). If the process that held the lock is dead, the lock is taken over.
3. Fetches and rebases onto the remote main. On a conflict it undoes the rebase, names the files and stops.
4. Runs each command in `VERIFY_CMDS`, in order. The first failure stops the ship. It also stops if the checks changed tracked files, because then the commit is not what was checked. `--no-verify` skips this step.
5. Runs `PRE_PUSH_CMD`, if there is one.
6. Pushes that exact commit to main. Never with force. If main moved in the meantime, it goes back to step 3, up to `SHIP_MAX_ATTEMPTS` times.
7. Fast-forwards `main` in your main checkout, if that checkout is on main and has no changes to tracked files.
8. Waits until the deploy serves the commit, or a later one that contains it. `--no-wait` skips this step. The lock is held until the wait is over, so the next ship cannot replace a deploy nobody has confirmed.
9. Writes one line of JSON to `.git/shipyard/metrics.jsonl`, whether the ship worked or not.

The exit code says how it ended:

| Code | Meaning | Pushed? |
| --- | --- | --- |
| 0 | Shipped. Also live, if a deploy check is set and was not skipped. | yes |
| 1 | Unexpected error | see the message |
| 2 | Refused, or bad options | no |
| 3 | Rebase conflict | no |
| 4 | A check failed, or the checks changed files | no |
| 5 | `PRE_PUSH_CMD` failed | no |
| 6 | The push failed, or main kept moving | no, unless the connection broke. The message says so. |
| 7 | Not confirmed live in time | yes |
| 8 | Gave up waiting for another ship | no |
| 130, 143 | Interrupted | see the output |

## The Claude Code hooks

`shipyard init --claude` copies the hooks to `.shipyard/hooks/` and adds them to `.claude/settings.json`. It keeps the settings you already have, and running it again is safe. Commit both, so every worktree has them.

- `guard-main-checkout.sh` stops the file-editing tools from changing anything in the main checkout. It tells the agent to run `shipyard new <task>` and work there. Task worktrees and files outside the repository are not affected.
- `guard-main-bash.sh` stops git commands that would change the main checkout, such as `commit`, `reset`, `checkout`, `stash` and `pull`. It also stops force pushes from any folder. Read-only git commands pass.
- `session-start.sh` tells each new session the rules, and whether it is in the main checkout or in a task worktree.

The hooks stop honest mistakes. They are not a sandbox. The Bash hook reads the text of a command, so it does not see a git command inside a script, an alias, a variable or `bash -c`. It also does not stop other programs from writing files, such as `sed -i`.

## Configuration

Settings live in `shipyard.conf` at the top of the repository. It is a Bash file, and shipyard runs it, so treat it like any other script in the repository.

| Name | Default | What it is |
| --- | --- | --- |
| `MAIN_BRANCH` | `main` | The branch everyone ships to. |
| `REMOTE` | `origin` | The remote it lives on. |
| `WORKTREE_ROOT` | `<repo>-worktrees`, next to the repository | Where task worktrees go. A relative path starts at the main checkout. |
| `BRANCH_PREFIX` | `task/` | Put before the task name to make the branch name. |
| `SETUP_CMD` | none | Runs in each new worktree. `$SHIPYARD_MAIN` is the path of the main checkout. |
| `VERIFY_CMDS` | none | A list of commands that must pass before a push. |
| `PRE_PUSH_CMD` | none | Runs after the checks and before the push, for example to migrate a database. It can run more than once per ship. |
| `DEPLOY_CHECK_CMD` | none | Exits 0 when the commit is live. |
| `DEPLOY_CHECK_URL` | none | A page that contains the commit id, or its first 7 characters. Needs curl. Ignored when `DEPLOY_CHECK_CMD` is set. |
| `DEPLOY_TIMEOUT` | `900` | Seconds to wait for the deploy. |
| `SHIP_MAX_ATTEMPTS` | `3` | How often to start again when main keeps moving. |

`VERIFY_CMDS`, `PRE_PUSH_CMD` and `DEPLOY_CHECK_CMD` get the full commit id as `$1` and as `$SHIPYARD_SHA`. To hand it to a script, write `./is-live.sh "$1"`.

## Guarantees

Each of these is proven by `shipyard selftest`, under the heading in the second column.

| Guarantee | Selftest case |
| --- | --- |
| A new task starts from the latest remote main. | `new: a branch and worktree from the latest remote main` |
| A failing check pushes nothing. | `ship: a failing check pushes nothing` |
| Two ships started at once on one machine take turns, and both land. | `ship: two at the same time never overlap` |
| If main moves during a ship, the work is rebased and checked again before it is pushed. | `ship: remote main moves during the ship` |
| A rebase conflict leaves your worktree as it was. | `ship: a rebase conflict changes nothing` |
| A ship that died does not block the next one, and an interrupted ship frees its lock. | `ship: the lock`, `ship: interrupted while the checks run` |
| When a deploy cannot be confirmed, you are told that the commit is on main all the same. | `ship: confirming the deploy` |
| `gc` keeps worktrees that are dirty, unmerged, not started or shipping. | `status, metrics and gc` |
| Main stays one straight line, and ship never force pushes. | `after all of the above` |

## Limits

- The lock covers one machine. Two machines can ship at the same time. The push is still fast-forward only, so the slower one rebases and checks again, but this is not a merge queue.
- It is for teams that push straight to main. If your main branch only takes pull requests, `ship` cannot push.
- Waiting ships are not served in order. Whoever sees the free lock first goes next.
- The lock remembers a process number. If a ship is killed outright and the system gives that number to another program, the next ship waits until its timeout, then names the file to delete.
- `ship` puts no time limit on your own commands. A check that hangs holds the lock.
- Rebasing flattens merge commits on a task branch.
- Every push runs the selftest on macOS with Bash 3.2 and on Ubuntu with Bash 5.3. Other systems have not been tried.

## Where this comes from

I wrote the first version for a product of mine with a private codebase. I run several coding agents on it at once, and every change, theirs or mine, goes to production through one script.

Between 11 October and 29 December 2026 that script recorded 474 runs. 325 shipped. 68 were stopped by a failing check before anything was pushed, 71 were refused at the start (uncommitted work, or the wrong folder), 7 stopped on a rebase conflict, and 3 failed at the push or the deploy check.

Shipyard is that workflow with everything specific to the product taken out, and with a real lock where the original only looked for another ship in the process list. There is a short write-up of the original in [How I ship](https://github.com/diti85/diti85/blob/main/work/how-i-ship.md).

The pictures on this page are made with [Plates](https://github.com/diti85/plates).

## Development

```sh
bin/shipyard selftest             # about a minute, no network
/bin/bash bin/shipyard selftest   # the same, with the stock macOS Bash
KEEP=1 bin/shipyard selftest      # keep the sandbox to look at it
shellcheck -x -P SCRIPTDIR bin/shipyard lib/*.sh hooks/*.sh test/*.sh demo/*.sh shipyard.conf.example
demo/demo.sh                      # two agents shipping at once
```

`bin/shipyard` picks the command, and each file in `lib/` holds one part. `hooks/repo.sh` works out which checkout a path belongs to. Commands and hooks share it.

MIT license. See [LICENSE](LICENSE).
