# shellcheck shell=bash
# Where am I? Shared by the shipyard commands and by the hooks. Source it; don't run it.

# repo_locate [PATH]: find the checkout that contains PATH (default: the current directory). Sets
#   REPO_TOP          top folder of that checkout
#   REPO_MAIN         top folder of the main checkout
#   REPO_GITDIR       this checkout's own git dir
#   REPO_COMMON       the git dir all worktrees share
#   REPO_IS_WORKTREE  1 in a linked worktree, 0 in the main checkout
# Returns 1 when PATH is not in a checkout. PATH may not exist yet: its nearest existing parent counts.
# shellcheck disable=SC2034 # REPO_* are for the callers
repo_locate() {
  local from=${1:-$PWD} top gitdir common main
  while [ ! -d "$from" ] && [ "$from" != / ]; do from=$(dirname "$from"); done
  top=$(git -C "$from" rev-parse --show-toplevel 2>/dev/null) || return 1
  [ -n "$top" ] || return 1
  # Relative answers are relative to $top. (--path-format=absolute needs git 2.31.)
  gitdir=$(cd "$top" && cd "$(git rev-parse --git-dir)" && pwd -P) || return 1
  common=$(cd "$top" && cd "$(git rev-parse --git-common-dir)" && pwd -P) || return 1
  main=$top
  if [ "$gitdir" != "$common" ]; then
    # The main checkout is always the first one git lists.
    main=$(git -C "$top" worktree list --porcelain | sed -n '1s/^worktree //p')
  fi
  REPO_TOP=$(cd "$top" && pwd -P) || return 1
  REPO_MAIN=$(cd "$main" && pwd -P) || return 1
  REPO_GITDIR=$gitdir
  REPO_COMMON=$common
  if [ "$gitdir" = "$common" ]; then REPO_IS_WORKTREE=0; else REPO_IS_WORKTREE=1; fi
}

# in_main_checkout PATH MAIN COMMON: is PATH inside the main checkout MAIN, and not in one of its
# task worktrees? (Worktrees may live in a folder inside the main checkout.) Changes REPO_*.
in_main_checkout() {
  local path=$1 main=$2 common=$3 link hops=0 dir
  # An edit goes to where a symlink points.
  while [ -L "$path" ] && [ "$hops" -lt 20 ]; do
    link=$(readlink "$path")
    case "$link" in
      /*) path=$link ;;
      *)  path=$(dirname "$path")/$link ;;
    esac
    hops=$((hops + 1))
  done
  dir=$path
  while [ ! -d "$dir" ] && [ "$dir" != / ]; do dir=$(dirname "$dir"); done
  dir=$(cd -P "$dir" && pwd -P) || return 1
  if repo_locate "$dir" && [ "$REPO_IS_WORKTREE" = 1 ] && [ "$REPO_COMMON" -ef "$common" ]; then
    return 1
  fi
  # -ef compares the folders themselves, so other spellings of a path (case, symlinks) still match.
  while ! [ "$dir" -ef "$main" ]; do
    [ "$dir" != / ] || return 1
    dir=$(dirname "$dir")
  done
}

# hook_start: read the hook's JSON from stdin into HOOK_INPUT, and set GUARDED_MAIN and
# GUARDED_COMMON to the repository this hook is installed in. Exits quietly when there is none.
hook_start() {
  unset CDPATH GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
  # Exit 1 lets the tool call through and shows this line; exit 2 would block all work.
  command -v jq >/dev/null 2>&1 || { echo "shipyard hook: jq is not on PATH, so nothing is guarded" >&2; exit 1; }
  HOOK_INPUT=$(cat)
  repo_locate "$HERE" || exit 0
  # shellcheck disable=SC2034 # both are read by the hooks that source this file
  GUARDED_MAIN=$REPO_MAIN GUARDED_COMMON=$REPO_COMMON
}

# hook_field FILTER: one value out of the hook input, or nothing.
hook_field() { printf '%s' "$HOOK_INPUT" | jq -r "$1 // empty" 2>/dev/null; }

# hook_deny REASON: refuse the tool call. The agent reads REASON.
hook_deny() {
  jq -n --arg r "$1" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  exit 0
}
