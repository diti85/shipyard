# shellcheck shell=bash
# shipyard metrics: sum up the JSON lines that ship writes, one per run.

cmd_metrics() {
  local since=0 file
  case "${1:-}" in
    '') ;;
    --since) is_number "${2:-}" || die "--since needs a number of days" 2
             since=$(( $(now) - $2 * 86400 )) ;;
    *) die "metrics: unknown option $1" 2 ;;
  esac
  need jq
  require_repo
  load_config
  file=$STATE_DIR/metrics.jsonl
  [ -s "$file" ] || { echo "no ships recorded yet"; return 0; }
  jq -rs --argjson since "$since" '
    def median: sort | if length == 0 then "-"
      elif length % 2 == 1 then .[length / 2 | floor]
      else (.[length / 2 - 1] + .[length / 2]) / 2 end;
    map(select(.started_epoch >= $since)) as $runs
    | if ($runs | length) == 0 then "no ships in that period" else
      "ship runs            \($runs | length)",
      "outcomes             \($runs | group_by(.outcome) | map("\(.[0].outcome) \(length)") | join(", "))",
      "needed a 2nd rebase  \($runs | map(select(.attempts > 1)) | length)",
      "median seconds       \(["lock", "rebase", "verify", "pre_push", "push", "deploy", "total"]
        | map(. as $step | "\($step) \($runs | map(.seconds[$step] | numbers) | median)") | join(", "))"
      end' "$file"
}
