#!/usr/bin/env bash
# Two agents, one repository, both shipping at the same moment. Runs in a throwaway sandbox.
#   demo/demo.sh                        watch it
#   demo/demo.sh > demo/transcript.txt  record it
set -euo pipefail
unset CDPATH
SHIPYARD_HOME=$(cd "$(dirname "$0")/.." && pwd -P)
SB=$(mktemp -d "${TMPDIR:-/tmp}/shipyard-demo.XXXXXX")
SB=$(cd "$SB" && pwd -P)
trap 'rm -rf "$SB"' EXIT
export SB HOME="$SB" GIT_CONFIG_NOSYSTEM=1
git config --global user.name Demo
git config --global user.email demo@example.invalid
cd "$SB"

shipyard() { "$BASH" "$SHIPYARD_HOME/bin/shipyard" "$@"; }
# show PREFIX: label each line as it arrives (sed would hold lines back and mix up the order of the
# two agents) and hide the sandbox path.
show() { while IFS= read -r line; do printf '%s%s\n' "$1" "${line//$SB//demo}"; done; }
step() { printf '\n# %s\n' "$1"; }
run() {   # run DIR COMMAND...: print the command, then its real output
  local dir=$1; shift
  printf '%s $' "$dir"
  for word in "$@"; do case "$word" in *' '*) printf ' "%s"' "$word" ;; *) printf ' %s' "$word" ;; esac; done
  printf '\n'
  (cd "$SB/$dir" && "$@" 2>&1) | show ""
}

# A bare "GitHub", a clone with a config, and a pretend host that deploys main within a few seconds.
git init -q --bare origin.git
git -C origin.git symbolic-ref HEAD refs/heads/main
git clone -q origin.git app 2>/dev/null
git -C app symbolic-ref HEAD refs/heads/main
printf 'the app\n' >app/README
cat >app/shipyard.conf <<'CONF'
VERIFY_CMDS=('sleep 2; echo tests passed')
DEPLOY_CHECK_CMD='grep -q "$1" "$SB/live-version"'
CONF
git -C app add -A
git -C app commit -qm "first commit"
git -C app push -q -u origin main
: >live-version
( while [ -d "$SB/origin.git" ]; do
    latest=$(git -C origin.git rev-parse main 2>/dev/null) || break
    sleep 2
    echo "$latest" >live-version
  done ) 2>/dev/null &
host=$!
trap 'kill "$host" 2>/dev/null; wait "$host" 2>/dev/null || true; rm -rf "$SB"' EXIT

step "Two agents each start a task from the same main."
run app shipyard new search
run app shipyard new billing

step "Each one commits in its own worktree."
echo "search page" >app-worktrees/search/search.txt
run app-worktrees/search git add search.txt
run app-worktrees/search git commit -qm "Add search"
echo "billing page" >app-worktrees/billing/billing.txt
run app-worktrees/billing git add billing.txt
run app-worktrees/billing git commit -qm "Add billing"
run app shipyard status

step "Both ship at once. Agent 2 waits for the lock, then rebases over agent 1."
(cd app-worktrees/search && shipyard ship 2>&1) | show "agent 1 | " &
first=$!
until [ -e app/.git/shipyard/ship.lock ]; do sleep 0.1; done
(cd app-worktrees/billing && shipyard ship 2>&1) | show "agent 2 | " &
second=$!
wait "$first" "$second"

step "Both are on main, in one straight line, and nothing was lost."
run app git log --oneline --graph
run app shipyard metrics

step "Clean up."
run app shipyard gc
