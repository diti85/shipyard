# shellcheck shell=bash
# Messages, config and small helpers used by every command. Written for bash 3.2 (stock macOS).

# shellcheck source=../hooks/repo.sh
. "$SHIPYARD_HOME/hooks/repo.sh"

# Messages go to stderr, so stdout stays usable: cd "$(shipyard new my-task)"
log()  { printf '[shipyard] %s\n' "$*" >&2; }
warn() { printf '[shipyard] warning: %s\n' "$*" >&2; }
die()  { printf '[shipyard] error: %s\n' "$1" >&2; exit "${2:-1}"; }   # die MESSAGE [EXIT_CODE]

now() { date +%s; }
is_number() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is not on PATH. Install it, then run this again." 2; }

require_repo() { repo_locate "$PWD" || die "not inside a git checkout: $PWD" 2; }

# load_config: defaults, then shipyard.conf from this checkout, or from the main checkout when this
# one has none. Also sets UPSTREAM (such as origin/main) and STATE_DIR.
# shellcheck disable=SC2034 # the settings are used by the files that source this one
load_config() {
  MAIN_BRANCH=main
  REMOTE=origin
  WORKTREE_ROOT=""
  BRANCH_PREFIX=task/
  SETUP_CMD=""
  VERIFY_CMDS=()
  PRE_PUSH_CMD=""
  DEPLOY_CHECK_CMD=""
  DEPLOY_CHECK_URL=""
  DEPLOY_TIMEOUT=900
  SHIP_MAX_ATTEMPTS=3

  CONFIG_FILE=$REPO_TOP/shipyard.conf
  [ -f "$CONFIG_FILE" ] || CONFIG_FILE=$REPO_MAIN/shipyard.conf
  if [ -f "$CONFIG_FILE" ]; then
    "$BASH" -n "$CONFIG_FILE" || die "$CONFIG_FILE has a syntax error (above)" 2
    # shellcheck disable=SC1090 # the user's own file
    . "$CONFIG_FILE" || die "$CONFIG_FILE failed while being read" 2
  else
    CONFIG_FILE=""
  fi

  [ -n "$WORKTREE_ROOT" ] || WORKTREE_ROOT=$REPO_MAIN-worktrees
  case "$WORKTREE_ROOT" in /*) ;; *) WORKTREE_ROOT=$REPO_MAIN/$WORKTREE_ROOT ;; esac
  is_number "$DEPLOY_TIMEOUT" || die "DEPLOY_TIMEOUT must be a number of seconds, not '$DEPLOY_TIMEOUT'" 2
  is_number "$SHIP_MAX_ATTEMPTS" && [ "$SHIP_MAX_ATTEMPTS" -gt 0 ] \
    || die "SHIP_MAX_ATTEMPTS must be 1 or more, not '$SHIP_MAX_ATTEMPTS'" 2
  UPSTREAM=refs/remotes/$REMOTE/$MAIN_BRANCH
  STATE_DIR=$REPO_COMMON/shipyard
}

# fetch_main: update our copy of the remote's main branch. Another worktree fetching at the same
# moment can hold git's ref lock, so try a few times.
fetch_main() {
  local try err=""
  for try in 1 2 3; do
    err=$(git -C "$REPO_TOP" fetch -q "$REMOTE" "+refs/heads/$MAIN_BRANCH:$UPSTREAM" 2>&1) && return 0
    [ "$try" = 3 ] || sleep 1
  done
  printf '%s\n' "$err" >&2
  return 1
}

# is_merged COMMIT: is all of COMMIT's work on the remote main? Compared by patch as well as by id,
# because a rebase or a rebase merge gives the same work new ids. Merge commits have no patch to
# compare, so a branch that contains one only counts when the commit itself is on main.
is_merged() {
  local picks
  git -C "$REPO_MAIN" merge-base --is-ancestor "$1" "$UPSTREAM" 2>/dev/null && return 0
  [ -z "$(git -C "$REPO_MAIN" rev-list --merges "$UPSTREAM..$1")" ] || return 1
  picks=$(git -C "$REPO_MAIN" cherry "$UPSTREAM" "$1") || return 1
  case "$picks" in *+*) return 1 ;; esac
}
