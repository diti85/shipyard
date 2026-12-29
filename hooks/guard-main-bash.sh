#!/usr/bin/env bash
# Claude Code PreToolUse hook for Bash.
# Denies git commands that would change the main checkout, and force pushes from anywhere.
#
# It reads the command text and follows cd, git -C, quotes, subshells and heredocs. It cannot see
# through variables, aliases, scripts or `bash -c`, and it only knows about git. It stops honest
# mistakes; it is not a sandbox.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd -P)
# shellcheck source=repo.sh
. "$HERE/repo.sh"
hook_start

command_text=$(hook_field .tool_input.command)
case "$command_text" in *git*) ;; *) exit 0 ;; esac
SEP=$(printf '\037')

# split_commands: shell text on stdin, one simple command per line on stdout, words separated by
# SEP. A line holding only ( or ) marks the start or end of a subshell or $(...), where cd is local.
split_commands() {
  LC_ALL=C awk -v SEP="$SEP" '
    function end_word() { if (word != "" || quoted) { gsub(/\n/, " ", word); line = line word SEP }; word = ""; quoted = 0 }
    function end_command() { end_word(); if (line != "") print line; line = "" }
    function open_sub(kind) {
      depth++; s_line[depth] = line; s_word[depth] = word; s_quoted[depth] = quoted; s_q[depth] = q; s_kind[depth] = kind
      line = ""; word = ""; quoted = 0; q = ""; print "("
    }
    function close_sub() {
      end_command(); if (depth == 0) return
      print ")"
      line = s_line[depth]; word = s_word[depth]; quoted = s_quoted[depth]; q = s_q[depth]; depth--
    }
    # At the newline before a heredoc body: return the position of the newline that ends it.
    function skip_heredoc(at, delim,   from, len, row) {
      from = at + 1
      while (from <= n) {
        len = index(substr(text, from), "\n"); if (len == 0) len = n - from + 2
        row = substr(text, from, len - 1); sub(/^\t+/, "", row)
        if (row == delim) return from + len - 1
        from += len
      }
      return at   # no such line, so it was not a heredoc
    }
    { text = text $0 "\n" }
    END {
      n = length(text)
      for (i = 1; i <= n; i++) {
        c = substr(text, i, 1); two = substr(text, i, 2)
        if (q == "\047") { if (c == "\047") q = ""; else word = word c; continue }
        if (c == "\\") { i++; c = substr(text, i, 1); if (c != "\n") word = word c; continue }
        if (two == "$(") { i++; open_sub("("); continue }
        if (c == "`") { if (depth && s_kind[depth] == "`") close_sub(); else open_sub("`"); continue }
        if (q == "\"") { if (c == "\"") q = ""; else word = word c; continue }
        if (c == "\"" || c == "\047") { q = c; quoted = 1; continue }
        if (c == "#" && word == "" && !quoted) { while (i < n && substr(text, i + 1, 1) != "\n") i++; continue }
        if (substr(text, i, 3) == "<<<") { end_word(); i += 2; continue }
        if (two == "<<") {
          end_word(); rest = substr(text, i + 2); sub(/^-?[ \t]*/, "", rest)
          i = n - length(rest)
          match(rest, /^[^ \t\n;&|()<>]+/); delim = substr(rest, 1, RLENGTH)
          if (RLENGTH > 0) i += RLENGTH
          gsub(/["\047\\]/, "", delim); if (delim != "") heredoc[++pending] = delim
          continue
        }
        if (c == "\n") {
          end_command()
          for (h = 1; h <= pending; h++) i = skip_heredoc(i, heredoc[h])
          pending = 0; continue
        }
        if (c == " " || c == "\t") { end_word(); continue }
        if (c == "&" && (substr(text, i + 1, 1) == ">" || (i > 1 && substr(text, i - 1, 1) ~ /[<>]/))) { word = word c; continue }
        if (c == ";" || c == "|" || c == "&") { end_command(); continue }
        if (c == "(") { open_sub("("); continue }
        if (c == ")") { close_sub(); continue }
        word = word c
      }
      while (depth) close_sub()
      end_command()
    }'
}

# move_to TARGET: apply a cd to DIR. DIR is empty when the target cannot be read from the text.
move_to() {
  case "$1" in
    *\$*|-)  DIR="" ;;
    \~)      DIR=$HOME ;;
    \~/*)    DIR=$HOME/${1#??} ;;
    /*)      DIR=$1 ;;
    *)       [ -z "$DIR" ] || DIR=$DIR/$1 ;;
  esac
}

is_force_push() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --for*|--mirror) return 0 ;;   # git accepts --forc for --force
      --*) ;;
      -*f*|+*) return 0 ;;           # -f, -uf, and +branch
    esac
  done
  return 1
}

# changes_checkout SUBCOMMAND ARGS...: does this git command change files, the index or HEAD?
changes_checkout() {
  case "$1" in
    add|am|apply|checkout|checkout-index|cherry-pick|clean|commit|merge|mv|pull|read-tree|rebase|reset) ;;
    restore|revert|rm|sparse-checkout|switch|symbolic-ref|update-index) ;;
    stash)  case "${2:-}" in list|show) return 1 ;; esac ;;
    bisect) case "${2:-}" in log|view|visualize) return 1 ;; esac ;;
    *) return 1 ;;
  esac
}

# check_command WORDS...: one simple command, run in DIR.
check_command() {
  while [ $# -gt 0 ]; do
    case "$1" in
      [A-Za-z_]*=*|sudo|command|builtin|exec|env|time|nohup|if|then|elif|else|while|until|do|'!'|'{') shift ;;
      *) break ;;
    esac
  done
  [ $# -gt 0 ] || return 0
  case "$1" in
    cd|pushd)
      shift
      while [ $# -gt 0 ]; do case "$1" in --|-[LPe]*) shift ;; *) break ;; esac; done
      move_to "${1:-~}"; return 0 ;;
    git|*/git) shift ;;
    *) return 0 ;;
  esac

  local shell_dir=$DIR git_dir
  while [ $# -gt 0 ]; do
    case "$1" in
      -C|--git-dir|--work-tree) [ $# -gt 1 ] || return 0; move_to "$2"; shift 2 ;;
      --git-dir=*|--work-tree=*) move_to "${1#*=}"; shift ;;
      -c|--namespace|--config-env) [ $# -gt 1 ] || return 0; shift 2 ;;
      -*) shift ;;
      *) break ;;
    esac
  done
  git_dir=$DIR; DIR=$shell_dir
  [ $# -gt 0 ] || return 0

  if [ "$1" = push ]; then
    shift
    is_force_push "$@" || return 0
    hook_deny "Refusing a force push: it can erase commits other agents already pushed. Commit your work in a task worktree and run 'shipyard ship', which rebases and only ever pushes fast-forward."
  fi
  if [ -n "$git_dir" ] && changes_checkout "$@" && in_main_checkout "$git_dir" "$GUARDED_MAIN" "$GUARDED_COMMON"; then
    hook_deny "Refusing 'git $1' in the main checkout ($GUARDED_MAIN), which every session shares. Run 'shipyard new <task>' (a short kebab-case name) and work in the worktree path it prints. Read-only git commands are fine here."
  fi
}

DIR=$(hook_field .cwd); DIR=${DIR:-$PWD}
depth=0; saved_dirs=()
while IFS= read -r line; do
  case "$line" in
    '(') saved_dirs[depth]=$DIR; depth=$((depth + 1)) ;;
    ')') depth=$((depth - 1)); DIR=${saved_dirs[depth]} ;;
    *)   IFS=$SEP read -r -a words <<<"$line"
         [ "${#words[@]}" -eq 0 ] || check_command "${words[@]}" ;;
  esac
done < <(printf '%s' "$command_text" | split_commands)
exit 0
