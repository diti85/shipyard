#!/usr/bin/env bash
# shipyard selftest: prove what the README promises, in a throwaway sandbox. No network.
#
# The sandbox has a bare "origin", a main clone, a second clone that plays "somebody else", and
# task worktrees. Its path contains a space on purpose. One PASS or FAIL line per check, and a
# non-zero exit when anything failed. Set KEEP=1 to keep the sandbox for a look afterwards.
set -uo pipefail
unset CDPATH GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
SHIPYARD_HOME=$(cd "$(dirname "$0")/.." && pwd -P)

SB=$(mktemp -d "${TMPDIR:-/tmp}/shipyard selftest.XXXXXX") || exit 1
SB=$(cd "$SB" && pwd -P)
export SB
finish() {
  if [ "${KEEP:-0}" = 1 ]; then echo "sandbox kept: $SB"; else rm -rf "$SB"; fi
}
trap finish EXIT
trap 'exit 130' INT TERM

# Nothing from the user's own git config may change the result.
export HOME="$SB/home" GIT_CONFIG_NOSYSTEM=1
unset XDG_CONFIG_HOME GIT_CONFIG_GLOBAL
mkdir -p "$HOME"
git config --global user.name "Self Test"
git config --global user.email selftest@example.invalid

ORIGIN="$SB/origin.git"; MAIN="$SB/my repo"; OTHER="$SB/other"; TREES="$SB/my repo-worktrees"
METRICS="$MAIN/.git/shipyard/metrics.jsonl"; LOCK="$MAIN/.git/shipyard/ship.lock"
PASSED=0; FAILED=0

# ---- helpers ------------------------------------------------------------------------------------

section() { printf '\n%s\n' "$1"; }
check() {   # check NAME EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then
    PASSED=$((PASSED + 1)); printf '  PASS  %s\n' "$1"
  else
    FAILED=$((FAILED + 1)); printf '  FAIL  %s: expected [%s], got [%s]\n' "$1" "$2" "$3"
  fi
}
yes_if() { if "$@" >/dev/null 2>&1; then echo yes; else echo no; fi; }
says() { yes_if grep -qF -- "$1" "$SB/out"; }   # did the last command say this?

# Run shipyard with the same bash that runs this file. Output goes to $SB/out, exit code to CODE.
shipyard() { "$BASH" "$SHIPYARD_HOME/bin/shipyard" "$@"; }
run_in() { local dir=$1; shift; (cd "$dir" && shipyard "$@") >"$SB/out" 2>&1; CODE=$?; }

settings() { cat >"$SB/settings"; }   # shipyard.conf reads this file, so each case can set its own
new_task() { (cd "$MAIN" && shipyard new "$1") >/dev/null 2>&1 || echo "  (could not create task $1)"; }
commit_file() {   # commit_file DIR FILE TEXT
  (cd "$1" && printf '%s\n' "$3" >"$2" && git add -- "$2" && git commit -qm "$2: $3")
}
remote_main() { git -C "$ORIGIN" rev-parse main; }
head_of() { git -C "$1" rev-parse HEAD; }
on_remote() { yes_if git -C "$ORIGIN" merge-base --is-ancestor "$1" main; }
last_metric() { tail -n 1 "$METRICS" | jq -r "$1"; }

# ---- sandbox ------------------------------------------------------------------------------------

git init -q --bare "$ORIGIN"
git -C "$ORIGIN" symbolic-ref HEAD refs/heads/main
git -C "$ORIGIN" config core.logAllRefUpdates true   # so the last case can read every move of main
git clone -q "$ORIGIN" "$MAIN" 2>/dev/null
git -C "$MAIN" symbolic-ref HEAD refs/heads/main
echo ". \"\$SB/settings\"" >"$MAIN/shipyard.conf"
settings </dev/null
commit_file "$MAIN" README hello
(cd "$MAIN" && git add -A && git commit -qm "shipyard.conf" && git push -q -u origin main)
git clone -q "$ORIGIN" "$OTHER"

echo "shipyard selftest, bash $BASH_VERSION, $(git --version), $(uname -s)"

# ---- cases --------------------------------------------------------------------------------------

section "new: a branch and worktree from the latest remote main"
commit_file "$OTHER" other.txt "pushed by somebody else"
git -C "$OTHER" push -q origin main
settings <<'CONF'
SETUP_CMD='pwd > setup-ran; test -d "$SHIPYARD_MAIN/.git"'
CONF
path=$(cd "$MAIN" && shipyard new happy 2>"$SB/out"); CODE=$?
check "exits 0" 0 "$CODE"
check "prints only the path" "$TREES/happy" "$path"
check "the branch is task/happy" task/happy "$(git -C "$TREES/happy" branch --show-current)"
check "it starts at the remote main, not the stale local one" "$(remote_main)" "$(head_of "$TREES/happy")"
check "SETUP_CMD ran inside it" "$TREES/happy" "$(cat "$TREES/happy/setup-ran")"
rm -f "$TREES/happy/setup-ran"
settings </dev/null
run_in "$MAIN" new happy
check "a name that exists is refused" 2 "$CODE"
run_in "$MAIN" new "../escape"
check "a name that is a path is refused" 2 "$CODE"
run_in "$MAIN" new from-ref --from HEAD
check "--from starts at the given commit" "$(head_of "$MAIN")" "$(head_of "$TREES/from-ref")"

section "ship: happy path"
commit_file "$TREES/happy" feature.txt one
settings <<'CONF'
VERIFY_CMDS=('test -f feature.txt' 'echo "$1 $SHIPYARD_SHA" > "$SB/verify-args"')
PRE_PUSH_CMD='git -C "$SB/origin.git" rev-parse main > "$SB/main-at-pre-push"'
CONF
before=$(remote_main)
run_in "$TREES/happy" ship
sha=$(head_of "$TREES/happy")
check "exits 0" 0 "$CODE"
check "the remote main is the commit" "$sha" "$(remote_main)"
check "checks get the commit id" "$sha $sha" "$(cat "$SB/verify-args")"
check "PRE_PUSH_CMD ran before the push" "$before" "$(cat "$SB/main-at-pre-push")"
check "the main checkout was fast-forwarded" "$sha" "$(head_of "$MAIN")"
check "one metrics line was written" "1" "$(wc -l <"$METRICS" | tr -d ' ')"
check "with outcome, attempts, branch and commit" "shipped 1 task/happy $sha" "$(last_metric '"\(.outcome) \(.attempts) \(.branch) \(.sha)"')"
check "with seconds per step" "number number null" "$(last_metric '"\(.seconds.verify|type) \(.seconds.total|type) \(.seconds.deploy)"')"
check "the lock is free again" no "$(yes_if test -e "$LOCK")"

section "ship: a failing check pushes nothing"
new_task red; commit_file "$TREES/red" red.txt one
settings <<'CONF'
VERIFY_CMDS=('echo "the reason"; exit 9' 'touch "$SB/second-check-ran"')
CONF
before=$(remote_main)
run_in "$TREES/red" ship
check "exits 4" 4 "$CODE"
check "nothing was pushed" "$before" "$(remote_main)"
check "shows the output of the check" yes "$(says "the reason")"
check "stops at the first failure" no "$(yes_if test -e "$SB/second-check-ran")"
check "metrics say verify_failed" verify_failed "$(last_metric .outcome)"
run_in "$TREES/red" ship --no-verify --no-wait
check "--no-verify ships it anyway" "0 yes" "$CODE $(on_remote "$(head_of "$TREES/red")")"

section "ship: a check that changes files pushes nothing"
new_task formatter; commit_file "$TREES/formatter" format.txt one
settings <<'CONF'
VERIFY_CMDS=('echo reformatted > format.txt')
CONF
before=$(remote_main)
run_in "$TREES/formatter" ship
check "exits 4 and nothing was pushed" "4 $before" "$CODE $(remote_main)"

section "ship: PRE_PUSH_CMD failure pushes nothing"
new_task prepush; commit_file "$TREES/prepush" prepush.txt one
settings <<'CONF'
PRE_PUSH_CMD=false
CONF
run_in "$TREES/prepush" ship
check "exits 5 and nothing was pushed" "5 $before" "$CODE $(remote_main)"
settings </dev/null

section "ship: refuses when it should"
echo stray >"$TREES/prepush/stray.txt"
run_in "$TREES/prepush" ship
check "untracked file: exits 2" 2 "$CODE"
rm "$TREES/prepush/stray.txt"; echo changed >"$TREES/prepush/prepush.txt"
run_in "$TREES/prepush" ship
check "uncommitted change: exits 2" 2 "$CODE"
git -C "$TREES/prepush" checkout -q -- .
run_in "$MAIN" ship
check "from the main checkout: exits 2" 2 "$CODE"
new_task empty
run_in "$TREES/empty" ship
check "nothing to ship: exits 2" 2 "$CODE"
check "and says so" yes "$(says "nothing to ship")"
check "none of them pushed anything" "$before" "$(remote_main)"

section "ship: a server that refuses the push"
printf '#!/bin/sh\necho "branch is protected"\nexit 1\n' >"$ORIGIN/hooks/pre-receive"
chmod +x "$ORIGIN/hooks/pre-receive"
run_in "$TREES/prepush" ship
rm "$ORIGIN/hooks/pre-receive"
check "exits 6 without trying again" "6 1" "$CODE $(last_metric .attempts)"
check "shows what the server said" yes "$(says "branch is protected")"

section "ship: remote main moves during the ship"
new_task moved; commit_file "$TREES/moved" moved.txt one
cat >"$SB/push-once.sh" <<'SH'
# Somebody else pushes while the checks run, the first time only.
[ -e "$SB/pushed-once" ] && exit 0
touch "$SB/pushed-once"
cd "$SB/other" && git pull -q --ff-only origin main && echo x > race.txt && git add race.txt &&
  git commit -qm "somebody else was faster" && git push -q origin main
SH
settings <<'CONF'
VERIFY_CMDS=('sh "$SB/push-once.sh"')
CONF
run_in "$TREES/moved" ship
check "exits 0" 0 "$CODE"
check "metrics say 2 attempts" 2 "$(last_metric .attempts)"
check "both commits are on main, ours on top" "$(head_of "$TREES/moved") $(head_of "$OTHER")" "$(git -C "$ORIGIN" log -2 --format=%H main | tr '\n' ' ' | sed 's/ $//')"
settings <<'CONF'
SHIP_MAX_ATTEMPTS=2
VERIFY_CMDS=('rm -f "$SB/pushed-once"; sh "$SB/push-once.sh"; cd "$SB/other" && git commit -q --allow-empty -m again && git push -q origin main')
CONF
new_task restless; commit_file "$TREES/restless" restless.txt one
run_in "$TREES/restless" ship
check "gives up after SHIP_MAX_ATTEMPTS with exit 6" "6 2" "$CODE $(last_metric .attempts)"
check "and has pushed nothing" no "$(on_remote "$(head_of "$TREES/restless")")"
settings </dev/null

section "ship: a rebase conflict changes nothing"
new_task conflict; commit_file "$TREES/conflict" shared.txt "their line"
git -C "$OTHER" pull -q --ff-only origin main
commit_file "$OTHER" shared.txt "another line"
git -C "$OTHER" push -q origin main
before=$(remote_main); mine=$(head_of "$TREES/conflict")
run_in "$TREES/conflict" ship
check "exits 3" 3 "$CODE"
check "names the file" yes "$(says "conflict: shared.txt")"
check "the worktree is as it was" "$mine task/conflict clean" "$(head_of "$TREES/conflict") $(git -C "$TREES/conflict" branch --show-current) $([ -z "$(git -C "$TREES/conflict" status --porcelain)" ] && echo clean)"
check "nothing was pushed" "$before" "$(remote_main)"

section "ship: two at the same time never overlap"
settings <<'CONF'
VERIFY_CMDS=('echo "start $(git branch --show-current)" >> "$SB/stamps"; sleep 2; echo "end $(git branch --show-current)" >> "$SB/stamps"')
CONF
new_task twin-a; commit_file "$TREES/twin-a" twin-a.txt one
new_task twin-b; commit_file "$TREES/twin-b" twin-b.txt one
(cd "$TREES/twin-a" && shipyard ship) >"$SB/out-a" 2>&1 & pid_a=$!
(cd "$TREES/twin-b" && shipyard ship) >"$SB/out-b" 2>&1 & pid_b=$!
wait "$pid_a"; code_a=$?
wait "$pid_b"; code_b=$?
check "both exit 0" "0 0" "$code_a $code_b"
check "both are on main" "yes yes" "$(on_remote "$(head_of "$TREES/twin-a")") $(on_remote "$(head_of "$TREES/twin-b")")"
# Stamps are appended in real order. Overlapping runs would give start, start, end, end.
check "their checks did not overlap" "start end start end" "$(cut -d' ' -f1 "$SB/stamps" | tr '\n' ' ' | sed 's/ $//')"
check "each end belongs to the start before it" 2 "$(cut -d' ' -f2 "$SB/stamps" | uniq -c | awk '$1 == 2' | wc -l | tr -d ' ')"
check "the one that waited said who was shipping" 1 "$(cat "$SB/out-a" "$SB/out-b" | grep -c 'waiting: task/twin-.* is shipping')"
settings </dev/null

section "ship: the lock"
new_task locks; commit_file "$TREES/locks" locks.txt one
printf 'pid=%s\nbranch=task/someone\nworktree=/nowhere\n' "$$" >"$LOCK"
run_in "$TREES/locks" ship --timeout 2
check "--timeout ends the wait with exit 8" 8 "$CODE"
check "a living owner keeps the lock" yes "$(yes_if test -e "$LOCK")"
true & dead=$!; wait "$dead"
printf 'pid=%s\nbranch=task/someone\nworktree=/nowhere\n' "$dead" >"$LOCK"
run_in "$TREES/locks" ship --timeout 10
check "the lock of a dead process is taken over" "0 yes" "$CODE $(says "taking over the lock")"
rm -f "$LOCK"   # so that a failure here does not hold up the cases below

section "ship: interrupted while the checks run"
new_task stopped; commit_file "$TREES/stopped" stopped.txt one
settings <<'CONF'
VERIFY_CMDS=('touch "$SB/checking"; sleep 2')
CONF
before=$(remote_main)
(cd "$TREES/stopped" && exec "$BASH" "$SHIPYARD_HOME/bin/shipyard" ship) >"$SB/out" 2>&1 & pid=$!
while [ ! -e "$SB/checking" ] && kill -0 "$pid" 2>/dev/null; do sleep 1; done
kill -TERM "$pid"; wait "$pid"; code=$?
check "exits 143 and nothing was pushed" "143 $before" "$code $(remote_main)"
check "the lock is free and metrics say interrupted" "no interrupted" "$(yes_if test -e "$LOCK") $(last_metric .outcome)"

section "ship: confirming the deploy"
settings <<'CONF'
DEPLOY_CHECK_CMD='grep -q "$1" "$SB/live"'
DEPLOY_TIMEOUT=60
CONF
: >"$SB/live"
new_task deploy; commit_file "$TREES/deploy" deploy.txt one
before=$(remote_main)
# A pretend deploy: it starts serving the new commit 3 seconds after main moves.
( while [ "$(remote_main)" = "$before" ]; do sleep 1; done; sleep 3; remote_main >"$SB/live" ) &
run_in "$TREES/deploy" ship
wait
check "waits for a slow deploy, then exits 0" "0 confirmed" "$CODE $(last_metric .deploy)"
check "it did wait" yes "$(yes_if test "$(last_metric .seconds.deploy)" -ge 2)"

new_task undeployed; commit_file "$TREES/undeployed" undeployed.txt one
settings <<'CONF'
DEPLOY_CHECK_CMD=false
DEPLOY_TIMEOUT=2
CONF
run_in "$TREES/undeployed" ship
check "a deploy that never comes: exits 7" "7 deploy_unconfirmed" "$CODE $(last_metric .outcome)"
check "the commit is on main all the same" yes "$(on_remote "$(head_of "$TREES/undeployed")")"
check "and it says exactly that" yes "$(says "is on origin/main but is not confirmed live")"

new_task by-url; commit_file "$TREES/by-url" by-url.txt one
settings <<'CONF'
DEPLOY_CHECK_URL="file://${SB// /%20}/version"
PRE_PUSH_CMD='echo "build $(git rev-parse --short=7 HEAD)" > "$SB/version"'
DEPLOY_TIMEOUT=2
CONF
run_in "$TREES/by-url" ship
check "DEPLOY_CHECK_URL finds the short commit id in the page" "0 confirmed" "$CODE $(last_metric .deploy)"

new_task superseded; commit_file "$TREES/superseded" superseded.txt one
cat >"$SB/later.sh" <<'SH'
# Another commit lands on top of ours, and only that one is ever served.
cd "$SB/other" && git pull -q --ff-only origin main &&
  { [ -e later.txt ] || { echo x > later.txt; git add later.txt; git commit -qm later; git push -q origin main; }; } &&
  [ "$1" = "$(git rev-parse HEAD)" ]
SH
settings <<'CONF'
DEPLOY_CHECK_CMD='sh "$SB/later.sh" "$1"'
DEPLOY_TIMEOUT=30
CONF
run_in "$TREES/superseded" ship
check "a deploy of a later commit on main counts" "0 confirmed" "$CODE $(last_metric .deploy)"
settings </dev/null

section "status, metrics and gc"
new_task dirty; commit_file "$TREES/dirty" dirty.txt one
run_in "$TREES/dirty" ship
echo more >"$TREES/dirty/notes.txt"
run_in "$MAIN" status
check "status: merged and dirty" "+0/-0 dirty yes" "$(awk '$1 == "dirty" {print $3, $4, $5}' "$SB/out")"
check "status: unmerged and clean" "+1 clean no" "$(awk '$1 == "conflict" {sub("/.*", "", $3); print $3, $4, $5}' "$SB/out")"
run_in "$MAIN" metrics --since 1
check "metrics: counts the ships that needed a second rebase" "needed a 2nd rebase  2" "$(grep '2nd rebase' "$SB/out")"
check "metrics: every run is counted" "$(wc -l <"$METRICS" | tr -d ' ')" "$(awk '/^ship runs/ {print $3}' "$SB/out")"
run_in "$MAIN" gc --dry-run
check "gc --dry-run lists a merged worktree and leaves it" "yes yes" "$(says "would remove  $TREES/happy") $(yes_if test -d "$TREES/happy")"
printf 'pid=%s\nbranch=task/by-url\nworktree=%s\n' "$$" "$TREES/by-url" >"$LOCK"
run_in "$MAIN" gc
rm "$LOCK"
check "gc keeps one that is shipping right now" yes "$(yes_if test -d "$TREES/by-url")"
check "gc removes a merged, clean worktree" no "$(yes_if test -d "$TREES/happy")"
check "and its branch" no "$(yes_if git -C "$MAIN" show-ref --verify refs/heads/task/happy)"
check "gc keeps a dirty one, and says why" "yes yes" "$(yes_if test -f "$TREES/dirty/notes.txt") $(says "$TREES/dirty (uncommitted")"
check "gc keeps an unmerged one, and says why" "yes yes" "$(yes_if test -d "$TREES/conflict") $(says "$TREES/conflict (1 commit(s) not on")"
check "gc keeps one where work has not started" yes "$(yes_if test -d "$TREES/empty")"

section "init --claude"
mkdir -p "$MAIN/.claude"
echo '{"model":"keep-me","hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"mine.sh"}]}]}}' >"$MAIN/.claude/settings.json"
conf=$(cat "$MAIN/shipyard.conf")
run_in "$MAIN" init --claude
once=$(cat "$MAIN/.claude/settings.json")
run_in "$MAIN" init --claude
check "keeps the settings that were there" "keep-me mine.sh" "$(jq -r '"\(.model) \(.hooks.PreToolUse[0].hooks[0].command)"' "$MAIN/.claude/settings.json")"
check "adds the three hooks" 3 "$(jq '[.hooks[][].hooks[].command | select(contains(".shipyard/hooks/"))] | length' "$MAIN/.claude/settings.json")"
check "a second run changes nothing" "$once" "$(cat "$MAIN/.claude/settings.json")"
check "never overwrites shipyard.conf" "$conf" "$(cat "$MAIN/shipyard.conf")"
run_in "$MAIN" doctor
check "doctor is happy" 0 "$CODE"
rm "$MAIN/.shipyard/hooks/session-start.sh"
run_in "$MAIN" doctor
check "doctor notices a missing hook" 1 "$CODE"
run_in "$MAIN" init --claude
(cd "$MAIN" && git add -A && git commit -qm "install the hooks" && git push -q origin main)

HOOKS="$MAIN/.shipyard/hooks"; WT="$TREES/hooked"
new_task hooked
decision() { if [ -s "$SB/hook" ]; then jq -r .hookSpecificOutput.permissionDecision "$SB/hook"; else echo allow; fi; }
edit() {   # edit FILE CWD
  jq -n --arg f "$1" --arg d "$2" '{tool_name:"Edit",tool_input:{file_path:$f},cwd:$d}' | "$BASH" "$HOOKS/guard-main-checkout.sh" >"$SB/hook"
  decision
}
bash_in() {   # bash_in CWD COMMAND
  jq -n --arg c "$2" --arg d "$1" '{tool_name:"Bash",tool_input:{command:$c},cwd:$d}' | "$BASH" "$HOOKS/guard-main-bash.sh" >"$SB/hook"
  decision
}

section "hook: guard-main-checkout"
check "denies a file in the main checkout" deny "$(edit "$MAIN/README" "$WT")"
check "the reason says what to run" yes "$(yes_if grep -q 'shipyard new' "$SB/hook")"
check "denies a relative path there" deny "$(edit README "$MAIN")"
check "denies a file in a new folder there" deny "$(edit "$MAIN/a/b/c.txt" "$WT")"
check "denies a file inside .git" deny "$(edit "$MAIN/.git/config" "$WT")"
ln -s "$MAIN/README" "$SB/link"
check "denies a symlink that leads there" deny "$(edit "$SB/link" "$WT")"
check "allows a file in a task worktree" allow "$(edit "$WT/new/file.txt" "$MAIN")"
check "allows a file outside the repository" allow "$(edit "$SB/notes.txt" "$MAIN")"
check "allows another repository" allow "$(edit "$OTHER/README" "$MAIN")"
git -C "$MAIN" worktree add -q "$MAIN/inner" -b inner
check "allows a worktree that lives inside the main checkout" allow "$(edit "$MAIN/inner/README" "$MAIN")"
git -C "$MAIN" worktree remove "$MAIN/inner"
check "ignores a tool call without a path" allow "$(edit "" "$MAIN")"

section "hook: guard-main-bash"
for command in "git commit -m x" "git reset --hard HEAD~1" "git checkout -b y" "git switch y" "git stash" "git add -A" \
  "git status && git commit -m x" "git -c a.b=c commit -m x" "FOO=1 git merge y" "echo \$(git stash pop)" \
  "cd '$WT' && ls; cd '$MAIN' && git pull" "(cd '$WT' && git add .); git commit -m x"; do
  check "denies in main: ${command//$SB/}" deny "$(bash_in "$MAIN" "$command")"
done
check "denies from a worktree: cd to main, then commit" deny "$(bash_in "$WT" "cd '$MAIN' && git commit -m x")"
check "denies from a worktree: git -C main" deny "$(bash_in "$WT" "git -C \"$MAIN\" reset --hard")"
for command in "git status" "git log --oneline | head" "git diff HEAD~1 2>&1" "git stash list" "git fetch origin" \
  "git worktree list" "shipyard new x" "echo 'git commit'" "ls # git commit" \
  "cd '$WT' && git commit -m x" "git -C '$WT' commit -m x"; do
  check "allows in main: ${command//$SB/}" allow "$(bash_in "$MAIN" "$command")"
done
for command in "git push --force" "git push -f origin main" "git push -uf origin x" "git push --force-with-lease" \
  "git push origin +main" "git push origin \"\$(git branch --show-current)\" --force" "cd /tmp && git push --mirror x"; do
  check "denies anywhere: $command" deny "$(bash_in "$WT" "$command")"
done
# shellcheck disable=SC2016 # the text of a command, not something to expand here
heredoc=$(printf 'git commit -m "$(cat <<'\''EOF'\''\nDon'\''t allow\ngit push --force\nEOF\n)" && git push origin x')
check "allows in a worktree: a commit message that mentions a force push" allow "$(bash_in "$WT" "$heredoc")"
check "allows in a worktree: the same without an apostrophe" allow "$(bash_in "$WT" "${heredoc/Don\'t/Do not}")"
check "denies a force push after such a message" deny "$(bash_in "$WT" "$heredoc --force")"
check "allows in a worktree: git reset --hard" allow "$(bash_in "$WT" "git reset --hard")"
check "allows a normal push of a task branch" allow "$(bash_in "$WT" "git push -u origin task/hooked")"

section "hook: session-start"
context() { jq -n --arg d "$1" '{cwd:$d}' | "$BASH" "$HOOKS/session-start.sh" | jq -r '"\(.hookSpecificOutput.hookEventName) \(.hookSpecificOutput.additionalContext)"' >"$SB/out"; }
context "$MAIN"
check "in the main checkout: says so, and how to start" "yes yes" "$(says "SessionStart Shipyard rules") $(says "is in the main checkout ($MAIN)")"
context "$WT"
check "in a worktree: names it and the branch" yes "$(says "is in the task worktree $WT (branch task/hooked)")"
context "$OTHER"
check "in another repository: silent" "" "$(cat "$SB/out")"

section "after all of the above"
check "history on the remote main is linear" 0 "$(git -C "$ORIGIN" rev-list --min-parents=2 --count main)"
moves=0; forced=0
while read -r old new _; do
  moves=$((moves + 1))
  case "$old" in *[!0]*) git -C "$ORIGIN" merge-base --is-ancestor "$old" "$new" || forced=$((forced + 1)) ;; esac
done <"$ORIGIN/logs/refs/heads/main"
check "no push to the remote main was ever forced ($moves pushes)" "0 yes" "$forced $(yes_if test "$moves" -gt 10)"
check "no lock was left behind" 0 "$(find "$MAIN/.git/shipyard" -name 'ship.lock*' | wc -l | tr -d ' ')"

printf '\n%s passed, %s failed\n' "$PASSED" "$FAILED"
[ "$FAILED" = 0 ]
