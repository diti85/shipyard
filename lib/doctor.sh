# shellcheck shell=bash
# shipyard doctor: is this machine and this repository ready? Exits 1 when something must be fixed.

DOCTOR_FAILED=0
ok()   { printf 'ok    %s\n' "$*"; }
note() { printf 'note  %s\n' "$*"; }
bad()  { printf 'FAIL  %s\n' "$*"; DOCTOR_FAILED=1; }

cmd_doctor() {
  [ $# -eq 0 ] || die "doctor takes no options" 2
  local version major minor
  if [ "${BASH_VERSINFO[0]}" -gt 3 ] || { [ "${BASH_VERSINFO[0]}" = 3 ] && [ "${BASH_VERSINFO[1]}" -ge 2 ]; }; then
    ok "bash $BASH_VERSION"
  else
    bad "bash $BASH_VERSION is too old, 3.2 or later is needed"
  fi
  if command -v git >/dev/null 2>&1; then
    version=$(git --version | sed 's/[^0-9]*\([0-9][0-9.]*\).*/\1/')
    major=${version%%.*}; minor=${version#*.}; minor=${minor%%.*}
    if [ "$major" -gt 2 ] || { [ "$major" = 2 ] && [ "$minor" -ge 25 ]; }; then ok "git $version"
    else bad "git $version is too old, 2.25 or later is needed"; fi
  else
    bad "git is not on PATH"
  fi
  if command -v jq >/dev/null 2>&1; then ok "$(jq --version)"; else bad "jq is not on PATH (ship and the hooks need it)"; fi

  if repo_locate "$PWD"; then
    ok "repository $REPO_MAIN"
    # In a subshell first: a broken config ends the shell that reads it.
    if (load_config); then load_config; doctor_config; else bad "shipyard.conf cannot be used (above)"; fi
    doctor_hooks
  else
    bad "not inside a git checkout"
  fi
  return "$DOCTOR_FAILED"
}

doctor_config() {
  if [ -n "$CONFIG_FILE" ]; then ok "config $CONFIG_FILE"; else note "no shipyard.conf, using the defaults (shipyard init writes one)"; fi
  if ! git remote get-url "$REMOTE" >/dev/null 2>&1; then
    bad "REMOTE: there is no remote called $REMOTE"
  elif fetch_main; then
    ok "$REMOTE/$MAIN_BRANCH can be fetched"
  else
    bad "$MAIN_BRANCH cannot be fetched from $REMOTE (above)"
  fi
  if [ "${#VERIFY_CMDS[@]}" -gt 0 ]; then ok "${#VERIFY_CMDS[@]} verify command(s)"
  else note "VERIFY_CMDS is empty: ship will push without checking anything"; fi
  if [ -n "$DEPLOY_CHECK_CMD" ]; then ok "deploys are confirmed with DEPLOY_CHECK_CMD"
  elif [ -z "$DEPLOY_CHECK_URL" ]; then note "no deploy check: ship stops at the push"
  elif command -v curl >/dev/null 2>&1; then ok "deploys are confirmed with DEPLOY_CHECK_URL"
  else bad "DEPLOY_CHECK_URL needs curl, which is not on PATH"; fi
}

doctor_hooks() {
  local dir=$REPO_TOP/.shipyard/hooks settings=$REPO_TOP/.claude/settings.json file
  if [ ! -d "$dir" ]; then note "the Claude Code hooks are not installed (shipyard init --claude)"; return 0; fi
  for file in "$SHIPYARD_HOME"/hooks/*.sh; do
    file=$(basename "$file")
    if ! cmp -s "$SHIPYARD_HOME/hooks/$file" "$dir/$file"; then
      bad "hook $file is missing or differs from this version (run shipyard init --claude)"
    elif [ ! -x "$dir/$file" ]; then
      bad "hook $file is not executable"
    elif [ "$file" != repo.sh ] && ! grep -qF ".shipyard/hooks/$file" "$settings" 2>/dev/null; then
      bad "hook $file is not in .claude/settings.json (run shipyard init --claude)"
    else
      ok "hook $file"
    fi
  done
}
