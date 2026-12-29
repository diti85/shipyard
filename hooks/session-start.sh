#!/usr/bin/env bash
# Claude Code SessionStart hook: tells the agent where it is and how work gets to main.
# It also runs after a resume, /clear or compaction, so the rules survive a lost context.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd -P)
# shellcheck source=repo.sh
. "$HERE/repo.sh"
hook_start

cwd=$(hook_field .cwd)
repo_locate "${cwd:-$PWD}" || exit 0
[ "$REPO_COMMON" -ef "$GUARDED_COMMON" ] || exit 0

if [ "$REPO_IS_WORKTREE" = 1 ]; then
  branch=$(git -C "$REPO_TOP" branch --show-current)
  where="This session is in the task worktree $REPO_TOP (branch ${branch:-none, detached HEAD}). Everything in it is yours: edit, test and commit here. Leave the main checkout ($REPO_MAIN) and other worktrees alone."
else
  where="This session is in the main checkout ($REPO_MAIN), which every session shares. Do not change files here: hooks refuse edits and git commands that would. Before changing anything run 'shipyard new <task>' (a short kebab-case name) and work in the path it prints. Reading and answering questions here is fine."
fi

jq -n --arg c "Shipyard rules for this repository. $where When the change is complete and committed, run 'shipyard ship' from the worktree: it waits its turn, rebases onto main, runs the checks, pushes and confirms the deploy. Never push to main by hand and never force push. 'shipyard status' lists all worktrees." \
  '{hookSpecificOutput:{hookEventName:"SessionStart",additionalContext:$c}}'
