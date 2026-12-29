# shellcheck shell=bash
# The ship lock: one ship at a time for this repository on this machine.
#
# The lock is a file in the shared git dir. It is written in full under another name and then
# hard-linked into place: the link either succeeds or finds a lock already there, so nobody ever
# sees a half-written lock.

LOCK_FILE=""; LOCK_HELD=0

lock_field() { sed -n "s/^$1=//p" "$LOCK_FILE" 2>/dev/null || true; }

# kill -0 also fails for another user's process, so ask ps before calling it dead.
process_alive() { kill -0 "$1" 2>/dev/null || ps -p "$1" >/dev/null 2>&1; }

lock_is_stale() {
  local pid; pid=$(lock_field pid)
  is_number "$pid" && ! process_alive "$pid"
}

# Two waiting ships may both see the same dead owner. Without the mkdir, the slower one could
# delete the lock the faster one has just taken. So: one at a time, and look again before deleting.
lock_break_stale() {
  mkdir "$LOCK_FILE.break" 2>/dev/null || return 0
  if lock_is_stale; then
    warn "taking over the lock of a ship that died (pid $(lock_field pid), branch $(lock_field branch))"
    rm -f "$LOCK_FILE"
  fi
  rmdir "$LOCK_FILE.break"
}

# lock_acquire TIMEOUT: wait up to TIMEOUT seconds. Returns 1 when the time is up.
lock_acquire() {
  local deadline=$(( $(now) + $1 )) mine holder said="" missing=0
  LOCK_FILE=$STATE_DIR/ship.lock
  mine=$LOCK_FILE.$$
  printf 'pid=%s\nbranch=%s\nworktree=%s\n' "$$" "$BRANCH" "$REPO_TOP" >"$mine"
  until ln "$mine" "$LOCK_FILE" 2>/dev/null; do
    if [ -e "$LOCK_FILE" ]; then missing=0; else missing=$((missing + 1)); fi
    if [ "$missing" -ge 5 ]; then rm -f "$mine"; die "cannot create $LOCK_FILE. Is that folder writable?"; fi
    if lock_is_stale; then lock_break_stale; fi
    holder="$(lock_field branch) (pid $(lock_field pid))"
    if [ "$missing" = 0 ] && [ "$holder" != "$said" ]; then
      log "waiting: $holder is shipping"
      said=$holder
    fi
    if [ "$(now)" -ge "$deadline" ]; then rm -f "$mine"; return 1; fi
    sleep 1
  done
  LOCK_HELD=1
  rm -f "$mine"
}

lock_release() {
  [ "$LOCK_HELD" = 1 ] || return 0
  rm -f "$LOCK_FILE"
  LOCK_HELD=0
}
