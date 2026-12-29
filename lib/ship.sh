# shellcheck shell=bash
# shipyard ship: take the committed work in this task worktree to main, one ship at a time.

# shellcheck source=lock.sh
. "$SHIPYARD_HOME/lib/lock.sh"

readonly E_REFUSED=2 E_CONFLICT=3 E_VERIFY=4 E_PRE_PUSH=5 E_PUSH=6 E_DEPLOY=7 E_LOCK=8

# What the metrics line reports. "null" means the step never ran.
START=0; ATTEMPT=0; SHA=""; BRANCH=""; DEPLOY=not_reached
SECS_LOCK=null; SECS_REBASE=null; SECS_VERIFY=null; SECS_PRE_PUSH=null; SECS_PUSH=null; SECS_DEPLOY=null

# add_secs VAR SINCE: add the seconds since SINCE to VAR (a step can run once per attempt).
add_secs() {
  local so_far=${!1}
  [ "$so_far" != null ] || so_far=0
  printf -v "$1" '%s' "$(( so_far + $(now) - $2 ))"
}

cmd_ship() {
  local verify=1 wait_deploy=1 lock_timeout=3600 t
  while [ $# -gt 0 ]; do
    case "$1" in
      --no-verify) verify=0 ;;
      --no-wait)   wait_deploy=0 ;;
      --timeout)   shift; lock_timeout=${1:-}
                   is_number "$lock_timeout" || die "--timeout needs a number of seconds" "$E_REFUSED" ;;
      *) die "ship: unknown option $1" "$E_REFUSED" ;;
    esac
    shift
  done
  need jq
  require_repo
  load_config
  cd "$REPO_TOP" || die "cannot enter $REPO_TOP"
  START=$(now)
  LOG_DIR=$REPO_GITDIR/shipyard-logs
  mkdir -p "$STATE_DIR" "$LOG_DIR"
  trap ship_finish EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP

  check_ready
  fetch_main || die "could not fetch $MAIN_BRANCH from $REMOTE (above). Nothing was changed." "$E_REFUSED"
  require_commits

  t=$(now)
  lock_acquire "$lock_timeout" || die "gave up after ${lock_timeout}s: $(lock_field branch) (pid $(lock_field pid)) still holds the ship lock. Run ship again later. If no ship is running, delete $LOCK_FILE (and $LOCK_FILE.break if it is there)." "$E_LOCK"
  add_secs SECS_LOCK "$t"
  check_ready   # the wait may have been long

  while :; do
    ATTEMPT=$((ATTEMPT + 1))
    rebase_onto_main
    if [ "$verify" = 1 ]; then run_verify; else warn "--no-verify: shipping without the checks"; fi
    run_pre_push
    if push_to_main; then break; fi
    [ "$ATTEMPT" -lt "$SHIP_MAX_ATTEMPTS" ] \
      || die "$REMOTE/$MAIN_BRANCH moved during every one of $ATTEMPT attempts. Nothing was pushed. Run ship again." "$E_PUSH"
    log "$REMOTE/$MAIN_BRANCH moved while this ship was running. Rebasing and checking again."
  done
  log "pushed ${SHA:0:7} to $REMOTE/$MAIN_BRANCH"
  update_main_checkout

  if [ "$wait_deploy" = 0 ]; then
    DEPLOY=skipped; log "--no-wait: the deploy was not checked"
  elif [ -z "$DEPLOY_CHECK_CMD$DEPLOY_CHECK_URL" ]; then
    DEPLOY=skipped; log "no DEPLOY_CHECK_CMD or DEPLOY_CHECK_URL is set, so the deploy was not checked"
  else
    confirm_deploy
  fi
  printf 'SHIPPED %s %s\n' "${SHA:0:7}" "$(git log -1 --format=%s "$SHA")"
}

# ship_finish: runs on every way out. Tidies up, frees the lock, writes the metrics line.
ship_finish() {
  local code=$? outcome
  set +e
  trap - EXIT
  if rebase_in_progress; then git rebase --abort >/dev/null 2>&1; fi   # interrupted half way
  lock_release
  case "$code" in
    0) outcome=shipped ;;
    "$E_REFUSED")  outcome=refused ;;
    "$E_CONFLICT") outcome=conflict ;;
    "$E_VERIFY")   outcome=verify_failed ;;
    "$E_PRE_PUSH") outcome=pre_push_failed ;;
    "$E_PUSH")     outcome=push_failed ;;
    "$E_DEPLOY")   outcome=deploy_unconfirmed ;;
    "$E_LOCK")     outcome=lock_timeout ;;
    130|143)       outcome=interrupted ;;
    *)             outcome=error ;;
  esac
  jq -cn --argjson start "$START" --arg branch "$BRANCH" --arg sha "$SHA" --arg outcome "$outcome" \
    --argjson exit "$code" --argjson attempts "$ATTEMPT" --arg deploy "$DEPLOY" \
    --argjson lock "$SECS_LOCK" --argjson rebase "$SECS_REBASE" --argjson verify "$SECS_VERIFY" \
    --argjson pre_push "$SECS_PRE_PUSH" --argjson push "$SECS_PUSH" --argjson deploy_secs "$SECS_DEPLOY" \
    --argjson total "$(( $(now) - START ))" \
    '{started_at: ($start | todate), started_epoch: $start, branch: $branch, sha: $sha,
      outcome: $outcome, exit: $exit, attempts: $attempts, deploy: $deploy,
      seconds: {lock: $lock, rebase: $rebase, verify: $verify, pre_push: $pre_push,
                push: $push, deploy: $deploy_secs, total: $total}}' \
    >>"$STATE_DIR/metrics.jsonl" || warn "could not write $STATE_DIR/metrics.jsonl"
  exit "$code"
}

check_ready() {
  [ "$REPO_IS_WORKTREE" = 1 ] \
    || die "ship runs from a task worktree, and this is the main checkout. Start one with: shipyard new <task>" "$E_REFUSED"
  BRANCH=$(git branch --show-current)
  [ -n "$BRANCH" ] || die "no branch is checked out here (detached HEAD, or a rebase in progress)" "$E_REFUSED"
  [ "$BRANCH" != "$MAIN_BRANCH" ] || die "this worktree is on $MAIN_BRANCH. Put the work on its own branch first." "$E_REFUSED"
  if [ -n "$(git status --porcelain)" ]; then
    git status --short >&2
    die "uncommitted or untracked files (above). Commit what belongs to the change, remove or ignore the rest, then ship again." "$E_REFUSED"
  fi
}

require_commits() {
  [ "$(git rev-list --count "$UPSTREAM..HEAD")" -gt 0 ] \
    || die "nothing to ship: everything on $BRANCH is already on $REMOTE/$MAIN_BRANCH" "$E_REFUSED"
}

rebase_in_progress() { [ -d "$REPO_GITDIR/rebase-merge" ] || [ -d "$REPO_GITDIR/rebase-apply" ]; }

rebase_onto_main() {
  local t files; t=$(now)
  fetch_main || die "could not fetch $MAIN_BRANCH from $REMOTE (above). Nothing was pushed." "$E_PUSH"
  BASE=$(git rev-parse "$UPSTREAM")
  # The user's git config must not make this rebase stash, keep merges or move other branches.
  if ! git -c rebase.autoStash=false -c rebase.rebaseMerges=false -c rebase.updateRefs=false \
       rebase "$UPSTREAM" >"$LOG_DIR/rebase.log" 2>&1; then
    add_secs SECS_REBASE "$t"
    if rebase_in_progress; then
      files=$(git diff --name-only --diff-filter=U)
      git rebase --abort || die "the rebase conflicted and could not be undone. Look at: git status" "$E_CONFLICT"
      printf '%s\n' "$files" | sed 's/^/  conflict: /' >&2
      die "this branch conflicts with $REMOTE/$MAIN_BRANCH. The worktree is back as it was and nothing was pushed. Run 'git rebase $REMOTE/$MAIN_BRANCH' here, fix the files, 'git add' them, 'git rebase --continue', then ship again." "$E_CONFLICT"
    fi
    cat "$LOG_DIR/rebase.log" >&2
    die "git rebase failed (above). Nothing was pushed." "$E_CONFLICT"
  fi
  add_secs SECS_REBASE "$t"
  load_config       # main may have brought new checks with it
  require_commits   # the rebase drops commits that main already has
  SHA=$(git rev-parse HEAD)
  log "attempt $ATTEMPT: $BRANCH is rebased onto $REMOTE/$MAIN_BRANCH (${BASE:0:7}), now at ${SHA:0:7}"
}

# run_config_cmd COMMAND LOG: run one command from shipyard.conf in the worktree. It gets the
# commit being shipped as $1 and as $SHIPYARD_SHA.
run_config_cmd() { SHIPYARD_SHA=$SHA "$BASH" -c "$1" shipyard "$SHA" >"$2" 2>&1 </dev/null; }

run_verify() {
  local t cmd i=0 log_file; t=$(now)
  if [ "${#VERIFY_CMDS[@]}" -eq 0 ]; then
    warn "VERIFY_CMDS is empty, so nothing is checked before the push"
    return 0
  fi
  for cmd in "${VERIFY_CMDS[@]}"; do
    i=$((i + 1)); log_file=$LOG_DIR/verify-$i.log
    log "verify: $cmd"
    if ! run_config_cmd "$cmd" "$log_file"; then
      add_secs SECS_VERIFY "$t"
      tail -n 40 "$log_file" >&2
      die "check failed: $cmd. Nothing was pushed. Fix it, commit, ship again. Full log: $log_file" "$E_VERIFY"
    fi
  done
  add_secs SECS_VERIFY "$t"
  # What was checked has to be what is pushed.
  if [ "$(git rev-parse HEAD)" != "$SHA" ] || [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    git status --short --untracked-files=no >&2
    die "the worktree changed while the checks ran (a formatter, or another session here). Nothing was pushed. Commit or undo the changes, then ship again." "$E_VERIFY"
  fi
}

run_pre_push() {
  local t; t=$(now)
  [ -n "$PRE_PUSH_CMD" ] || return 0
  log "pre-push: $PRE_PUSH_CMD"
  if ! run_config_cmd "$PRE_PUSH_CMD" "$LOG_DIR/pre-push.log"; then
    add_secs SECS_PRE_PUSH "$t"
    tail -n 40 "$LOG_DIR/pre-push.log" >&2
    die "PRE_PUSH_CMD failed. Nothing was pushed. Full log: $LOG_DIR/pre-push.log" "$E_PRE_PUSH"
  fi
  add_secs SECS_PRE_PUSH "$t"
}

# push_to_main: fast-forward push, never forced. Returns 1 when main moved first, so the caller
# starts over. Why a push failed is read from the refs, not from git's wording.
push_to_main() {
  local t pushed=0; t=$(now)
  git push -q "$REMOTE" "$SHA:refs/heads/$MAIN_BRANCH" >"$LOG_DIR/push.log" 2>&1 || pushed=1
  add_secs SECS_PUSH "$t"
  [ "$pushed" != 0 ] || return 0
  fetch_main || die "the push failed and $REMOTE cannot be reached to see why (above). Check whether ${SHA:0:7} is on $MAIN_BRANCH." "$E_PUSH"
  # The connection can drop after the server has accepted the commit.
  if git merge-base --is-ancestor "$SHA" "$UPSTREAM"; then return 0; fi
  [ "$(git rev-parse "$UPSTREAM")" = "$BASE" ] || return 1
  cat "$LOG_DIR/push.log" >&2
  die "$REMOTE refused the push (above), and not because $MAIN_BRANCH moved. Nothing was pushed. Can you push to $MAIN_BRANCH?" "$E_PUSH"
}

# update_main_checkout: keep the shared checkout current when that is free. Fast-forward only.
update_main_checkout() {
  [ "$(git -C "$REPO_MAIN" branch --show-current 2>/dev/null)" = "$MAIN_BRANCH" ] || return 0
  if [ -z "$(git -C "$REPO_MAIN" status --porcelain --untracked-files=no 2>/dev/null)" ] \
    && git -C "$REPO_MAIN" merge -q --ff-only "$SHA" >/dev/null 2>&1; then
    log "main checkout fast-forwarded to ${SHA:0:7}"
  else
    warn "main checkout left alone: it has changes or commits of its own"
  fi
}

# deploy_serves COMMIT: does the configured check say COMMIT is live?
deploy_serves() {
  local body
  if [ -n "$DEPLOY_CHECK_CMD" ]; then
    SHIPYARD_SHA=$1 "$BASH" -c "$DEPLOY_CHECK_CMD" shipyard "$1" >"$LOG_DIR/deploy.log" 2>&1 </dev/null
    return
  fi
  body=$(curl -fsSL -m 10 "$DEPLOY_CHECK_URL" 2>"$LOG_DIR/deploy.log") || return 1
  case "$body" in *"${1:0:7}"*) ;; *) return 1 ;; esac   # the full id starts with the same 7
}

confirm_deploy() {
  local t deadline commit left; t=$(now); deadline=$((t + DEPLOY_TIMEOUT))
  log "waiting up to ${DEPLOY_TIMEOUT}s for the deploy to serve ${SHA:0:7}"
  while :; do
    # A later commit on main contains this one, so a deploy of that counts too.
    for commit in "$SHA" $(git rev-list "$SHA..$UPSTREAM"); do
      if deploy_serves "$commit"; then
        add_secs SECS_DEPLOY "$t"; DEPLOY=confirmed
        log "live: the deploy serves ${commit:0:7}"
        return 0
      fi
    done
    left=$((deadline - $(now)))
    if [ "$left" -le 0 ]; then
      add_secs SECS_DEPLOY "$t"; DEPLOY=unconfirmed
      die "${SHA:0:7} is on $REMOTE/$MAIN_BRANCH but is not confirmed live after ${DEPLOY_TIMEOUT}s. Look at the deploy. If it is broken, fix it in a new commit and ship that. Last check: $LOG_DIR/deploy.log" "$E_DEPLOY"
    fi
    if [ "$left" -gt 3 ]; then left=3; fi
    sleep "$left"
    fetch_main 2>/dev/null || true
  done
}
