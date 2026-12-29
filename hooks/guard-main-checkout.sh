#!/usr/bin/env bash
# Claude Code PreToolUse hook for the file-editing tools.
# Denies an edit inside the main checkout, which every session shares. Task worktrees, other
# repositories and files outside git pass.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd -P)
# shellcheck source=repo.sh
. "$HERE/repo.sh"
hook_start

path=$(hook_field '.tool_input.file_path // .tool_input.notebook_path')
[ -n "$path" ] || exit 0
case "$path" in
  /*) ;;
  *)  cwd=$(hook_field .cwd); path=${cwd:-$PWD}/$path ;;
esac

if in_main_checkout "$path" "$GUARDED_MAIN" "$GUARDED_COMMON"; then
  hook_deny "Refusing to edit $path: it is in the main checkout ($GUARDED_MAIN), which every session shares. Run 'shipyard new <task>' (a short kebab-case name), make the change in the worktree path it prints, commit there, then run 'shipyard ship' from it."
fi
