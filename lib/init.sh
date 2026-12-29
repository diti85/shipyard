# shellcheck shell=bash
# shipyard init: write the config file and, with --claude, install the Claude Code hooks.

cmd_init() {
  local claude=0
  case "${1:-}" in
    '') ;;
    --claude) claude=1 ;;
    *) die "init: unknown option $1" 2 ;;
  esac
  require_repo
  if [ -e "$REPO_TOP/shipyard.conf" ]; then
    log "shipyard.conf is already there, left as it is"
  else
    cp "$SHIPYARD_HOME/shipyard.conf.example" "$REPO_TOP/shipyard.conf"
    log "wrote $REPO_TOP/shipyard.conf. Set VERIFY_CMDS in it."
  fi
  [ "$claude" = 0 ] || install_claude_hooks
  log "commit these files and push them to main, so every new worktree has them"
}

install_claude_hooks() {
  local settings=$REPO_TOP/.claude/settings.json file merged
  need jq
  # Read the settings before writing anything, so a broken file stops us with nothing changed.
  merged=$(merge_hook_settings "$settings") || die "$settings is not valid JSON (above). Fix it, then run init --claude again."
  mkdir -p "$REPO_TOP/.shipyard/hooks" "$REPO_TOP/.claude"
  for file in "$SHIPYARD_HOME"/hooks/*.sh; do cp "$file" "$REPO_TOP/.shipyard/hooks/"; done
  chmod +x "$REPO_TOP"/.shipyard/hooks/*.sh
  printf '%s\n' "$merged" >"$settings"
  log "installed the hooks in .shipyard/hooks and .claude/settings.json"
}

# merge_hook_settings FILE: print FILE with our hooks added. A hook whose command is already there
# is not added again, and nothing else is touched.
merge_hook_settings() {
  local current='{}'
  if [ -s "$1" ]; then current=$(cat "$1"); fi
  printf '%s' "$current" | jq '
    def hook($event; $matcher; $script):
      "\"$CLAUDE_PROJECT_DIR\"/.shipyard/hooks/\($script)" as $command
      | if any(.hooks[$event][]?.hooks[]?; .command == $command) then .
        else .hooks[$event] += [
          (if $matcher == null then {} else {matcher: $matcher} end)
          + {hooks: [{type: "command", command: $command, timeout: 15}]}]
        end;
    hook("SessionStart"; null; "session-start.sh")
    | hook("PreToolUse"; "Edit|Write|MultiEdit|NotebookEdit"; "guard-main-checkout.sh")
    | hook("PreToolUse"; "Bash"; "guard-main-bash.sh")'
}
