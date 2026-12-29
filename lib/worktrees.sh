# shellcheck shell=bash
# shipyard new, status and gc: the life of a task worktree.

cmd_new() {
  local task="" from="" base branch path
  while [ $# -gt 0 ]; do
    case "$1" in
      --from) shift; from=${1:-}; [ -n "$from" ] || die "--from needs a branch, tag or commit" 2 ;;
      -*) die "new: unknown option $1" 2 ;;
      *) [ -z "$task" ] || die "new takes one task name" 2; task=$1 ;;
    esac
    shift
  done
  case "$task" in
    '') die "usage: shipyard new <task> [--from <ref>]" 2 ;;
    [!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) die "'$task' is not a usable task name. Use letters, digits, dots, dashes and underscores, such as fix-login." 2 ;;
  esac
  require_repo
  load_config
  branch=$BRANCH_PREFIX$task
  path=$WORKTREE_ROOT/$task
  git check-ref-format "refs/heads/$branch" || die "git does not accept the branch name $branch" 2
  if git -C "$REPO_MAIN" show-ref --verify --quiet "refs/heads/$branch"; then
    die "branch $branch already exists. Pick another name, or continue that task (shipyard status shows where)." 2
  fi
  [ ! -e "$path" ] || die "$path already exists. Pick another name." 2

  fetch_main || die "could not fetch $MAIN_BRANCH from $REMOTE (above)"
  base=$(git -C "$REPO_TOP" rev-parse --verify -q "${from:-$UPSTREAM}^{commit}") || die "no such commit: ${from:-$UPSTREAM}" 2
  mkdir -p "$WORKTREE_ROOT"
  # No upstream: a plain `git push` in the worktree must not mean main.
  git -C "$REPO_MAIN" worktree add -q --no-track -b "$branch" "$path" "$base" >&2 || die "git worktree add failed (above)"
  log "created $branch at ${base:0:7}"

  if [ -n "$SETUP_CMD" ]; then
    log "setup: $SETUP_CMD"
    (cd "$path" && SHIPYARD_MAIN=$REPO_MAIN "$BASH" -c "$SETUP_CMD" shipyard >&2 </dev/null) \
      || die "SETUP_CMD failed (above). The worktree is there, but not set up: $path"
  fi
  printf '%s\n' "$path"
}

# each_worktree CALLBACK: call CALLBACK PATH COMMIT BRANCH LOCKED for every worktree, main first.
# BRANCH is empty when HEAD is detached.
each_worktree() {
  local line path="" commit="" branch="" locked=0
  while IFS= read -r line; do
    case "$line" in
      "worktree "*) path=${line#worktree } ;;
      "HEAD "*)     commit=${line#HEAD } ;;
      "branch "*)   branch=${line#branch refs/heads/} ;;
      locked*)      locked=1 ;;
      '')           [ -z "$path" ] || "$1" "$path" "$commit" "$branch" "$locked"
                    path=""; commit=""; branch=""; locked=0 ;;
    esac
  done < <(git -C "$REPO_MAIN" worktree list --porcelain; echo)
}

age() {   # age SECONDS
  if   [ "$1" -lt 3600 ];   then echo "$(( $1 / 60 ))m"
  elif [ "$1" -lt 172800 ]; then echo "$(( $1 / 3600 ))h"
  else echo "$(( $1 / 86400 ))d"; fi
}

# made_commits BRANCH: was anything ever committed on it? A task that has only just started also
# has nothing that main lacks, and must not look finished.
made_commits() {
  git -C "$REPO_MAIN" reflog show --format=%gs "refs/heads/$1" 2>/dev/null \
    | grep -E '^(commit|cherry-pick|revert|merge|am)' >/dev/null
}

cmd_status() {
  [ $# -eq 0 ] || die "status takes no options" 2
  require_repo
  load_config
  git rev-parse -q --verify "$UPSTREAM" >/dev/null || die "$REMOTE/$MAIN_BRANCH is not known here yet. Run: git fetch $REMOTE" 2
  printf '%-24s %-30s %-10s %-6s %-9s %s\n' TASK BRANCH "+/- MAIN" TREE MERGED "LAST COMMIT"
  each_worktree status_line
}

status_line() {
  local path=$1 commit=$2 branch=$3 task tree=clean merged=no counts ahead behind
  task=$(basename "$path")
  [ "$path" != "$REPO_MAIN" ] || task="(main checkout)"
  if [ ! -d "$path" ]; then
    printf '%-24s %-30s %s\n' "$task" "${branch:-(detached)}" "folder is gone; shipyard gc clears the record"
    return 0
  fi
  counts=$(git -C "$REPO_MAIN" rev-list --left-right --count "$commit...$UPSTREAM" 2>/dev/null) || counts="? ?"
  read -r ahead behind <<<"$counts"
  [ -z "$(git -C "$path" status --porcelain 2>/dev/null)" ] || tree=dirty
  if [ "$path" = "$REPO_MAIN" ]; then merged=-
  elif [ -n "$branch" ] && ! made_commits "$branch"; then merged="no work"
  elif is_merged "$commit"; then merged=yes; fi
  printf '%-24s %-30s %-10s %-6s %-9s %s ago\n' "$task" "${branch:-(detached)}" "+$ahead/-$behind" "$tree" "$merged" \
    "$(age $(( $(now) - $(git -C "$REPO_MAIN" log -1 --format=%ct "$commit") )))"
}

GC_DRY_RUN=0; GC_REMOVED=0; GC_HERE=""

cmd_gc() {
  case "${1:-}" in
    '') ;;
    --dry-run) GC_DRY_RUN=1 ;;
    *) die "gc: unknown option $1" 2 ;;
  esac
  require_repo
  load_config
  # shellcheck source=lock.sh
  . "$SHIPYARD_HOME/lib/lock.sh"
  LOCK_FILE=$STATE_DIR/ship.lock
  GC_HERE=$REPO_TOP
  fetch_main || warn "could not fetch, so this goes by the last known $REMOTE/$MAIN_BRANCH"
  git rev-parse -q --verify "$UPSTREAM" >/dev/null || die "$REMOTE/$MAIN_BRANCH is not known here yet" 2
  each_worktree gc_one
  [ "$GC_DRY_RUN" = 1 ] || git -C "$REPO_MAIN" worktree prune
  if [ "$GC_DRY_RUN" = 1 ]; then echo "dry run: nothing was removed"; else echo "removed $GC_REMOVED worktree(s)"; fi
}

gc_one() {
  local path=$1 commit=$2 branch=$3 locked=$4 keep=""
  ! [ "$path" -ef "$REPO_MAIN" ] || return 0
  if [ ! -d "$path" ]; then echo "gone  $path (folder deleted by hand; its branch is kept)"; return 0; fi

  case "$branch" in
    '')                keep="no branch is checked out" ;;
    "$MAIN_BRANCH")    keep="it is on $MAIN_BRANCH" ;;
    "$BRANCH_PREFIX"*) ;;
    *)                 keep="$branch is not a $BRANCH_PREFIX branch" ;;
  esac
  if [ -n "$keep" ]; then :
  elif [ "$path" -ef "$GC_HERE" ]; then keep="you are in it"
  elif [ "$locked" = 1 ]; then keep="git has it locked"
  elif [ "$(lock_field worktree)" -ef "$path" ] && ! lock_is_stale; then keep="it is shipping right now"
  elif [ -n "$(git -C "$path" status --porcelain 2>&1)" ]; then keep="uncommitted or untracked files"
  elif ! made_commits "$branch"; then keep="nothing has been committed there yet"
  elif ! is_merged "$commit"; then keep="$(git -C "$REPO_MAIN" rev-list --count "$UPSTREAM..$commit") commit(s) not on $REMOTE/$MAIN_BRANCH"
  fi

  if [ -n "$keep" ]; then echo "kept  $path ($keep)"; return 0; fi
  if [ "$GC_DRY_RUN" = 1 ]; then echo "would remove  $path ($branch is merged)"; return 0; fi
  # Without --force git makes its own check for changes and refuses if one has just appeared.
  if ! git -C "$REPO_MAIN" worktree remove "$path"; then echo "kept  $path (git would not remove it, see above)"; return 0; fi
  # -D because git's own -d compares with the local main, which may be behind. is_merged has checked.
  git -C "$REPO_MAIN" branch -q -D "$branch"
  GC_REMOVED=$((GC_REMOVED + 1))
  echo "removed  $path ($branch is merged)"
}
