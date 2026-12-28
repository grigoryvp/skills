#!/bin/sh
# Runs the codex and claude reviewers in parallel on one prompt and collects
# their results and usage into a directory, so skills keep only the judgement.
set -u

usage() {
  cat >&2 <<'EOF'
Usage:
  run-reviewers.sh [--codex-network] [--var NAME=VALUE]... [--append FILE]...
                   TEMPLATE SCHEMA OUT
  run-reviewers.sh --stats OUT...

The first form renders the jinja2 TEMPLATE with the --var values, appends the
--append files and runs both reviewers with the JSON SCHEMA. OUT gets:
  prompt.md                  the rendered prompt
  codex.json, claude.json    findings of a reviewer that succeeded
  codex.log, claude.log      logs; claude.jsonl is its stream
  stats.json                 status, model, effort, seconds, tokens of each
It prints the status of each reviewer, a log tail of a failed one and the
stats lines. It exits 1 only when both reviewers failed.

The second form prints the stats lines summed over the OUT directories.
EOF
  exit 2
}

nl='
'

# Prints "🤖 model, effort, time, tokens" for each reviewer; "?" is unknown.
print_stats() {
  for r in claude codex; do
    for d in "$@"; do
      yq -p json -o tsv \
        "[.$r.model // \"?\", .$r.effort // \"?\", .$r.seconds // \"?\", .$r.tokens // \"?\"]" \
        "$d/stats.json" 2>/dev/null || printf '?\t?\t?\t?\n'
    done | awk -F '\t' '
      function add(list, v) {
        if (v == "?" || index("/" list "/", "/" v "/")) return list
        return list == "" ? v : list "/" v
      }
      {
        models = add(models, $1); efforts = add(efforts, $2)
        if ($3 != "?") { secs += $3; knownSecs = 1 }
        if ($4 != "?") { tokens += $4; knownTokens = 1 }
      }
      END {
        time = "?"
        if (knownSecs) {
          time = (secs >= 60 ? int(secs / 60) "м " : "") int(secs % 60) "с"
        }
        tok = "?"
        if (knownTokens) {
          if (tokens >= 1000000) tok = sprintf("%.1fM", tokens / 1000000)
          else if (tokens >= 1000) tok = sprintf("%.0fK", tokens / 1000)
          else tok = tokens
        }
        if (models == "") models = "?"
        if (efforts == "") efforts = "?"
        printf "🤖 %s, %s, %s, %s\n", models, efforts, time, tok
      }'
  done
}

if [ "${1:-}" = "--stats" ]; then
  shift
  [ $# -gt 0 ] || usage
  print_stats "$@"
  exit 0
fi

codex_network=false
vars=
appends=
while [ $# -gt 0 ]; do
  case "$1" in
    --codex-network) codex_network=true; shift ;;
    --var) [ $# -ge 2 ] || usage; vars="$vars$2$nl"; shift 2 ;;
    --append) [ $# -ge 2 ] || usage; appends="$appends$2$nl"; shift 2 ;;
    --) shift; break ;;
    -*) usage ;;
    *) break ;;
  esac
done
[ $# -eq 3 ] || usage
template=$1
schema=$2
out=$3

# codex -o fails with ENOTDIR if the path contains a symlink.
mkdir -p "$out" && out=$(cd "$out" && pwd -P) || exit 1

printf '%s' "$vars" \
  | uvx --from jinja2-cli jinja2 --format=env --strict "$template" \
  > "$out/prompt.md" || exit 1
old_ifs=$IFS
IFS=$nl
for f in $appends; do
  { printf '\n'; cat "$f"; } >> "$out/prompt.md" || exit 1
done
IFS=$old_ifs

if [ "$codex_network" = true ]; then
  # The read-only sandbox has no network, so gh and glab can't work there.
  set -- -s workspace-write -c sandbox_workspace_write.network_access=true
else
  set -- -s read-only
fi

start=$(date +%s)
rm -f "$out/codex.json" "$out/claude.json"
codex exec "$@" --ephemeral --output-schema "$schema" \
  -o "$out/codex.json" - < "$out/prompt.md" > "$out/codex.log" 2>&1 &
codex_pid=$!
claude -p --output-format stream-json --verbose \
  --json-schema "$(cat "$schema")" \
  < "$out/prompt.md" > "$out/claude.jsonl" 2> "$out/claude.log" &
claude_pid=$!

wait "$codex_pid"
codex_exit=$?
codex_seconds=$(( $(date +%s) - start ))
wait "$claude_pid"
claude_exit=$?

codex_ok=false
if [ "$codex_exit" -eq 0 ] && [ -s "$out/codex.json" ] \
  && yq -p json -o yaml -e 'type == "!!map"' "$out/codex.json" > /dev/null 2>&1; then
  codex_ok=true
fi
codex_model=$(sed -n 's/^model: *//p' "$out/codex.log" | head -n 1)
codex_effort=$(sed -n 's/^reasoning effort: *//p' "$out/codex.log" | head -n 1)
codex_tokens=$(awk '/^tokens used/ { getline; gsub(/[^0-9]/, ""); t = $0 } END { print t }' "$out/codex.log")

claude_ok=false
claude_model=
claude_seconds=
claude_tokens=
tail -n 1 "$out/claude.jsonl" > "$out/claude-result.json" 2> /dev/null
if yq -p json -o yaml -e '.type == "result"' "$out/claude-result.json" > /dev/null 2>&1; then
  if [ "$claude_exit" -eq 0 ] \
    && yq -p json -o yaml -e '.is_error == false and .structured_output != null' \
      "$out/claude-result.json" > /dev/null 2>&1; then
    yq -p json -o json '.structured_output' "$out/claude-result.json" > "$out/claude.json" \
      && claude_ok=true
  fi
  claude_model=$(yq -p json -o yaml \
    '.modelUsage // {} | to_entries | sort_by(.value.costUSD) | reverse | .[0].key // ""' \
    "$out/claude-result.json")
  claude_ms=$(yq -p json -o yaml '.duration_ms // ""' "$out/claude-result.json")
  [ -n "$claude_ms" ] && claude_seconds=$((claude_ms / 1000))
  if yq -p json -o yaml -e '.modelUsage | length > 0' "$out/claude-result.json" > /dev/null 2>&1; then
    claude_tokens=$(yq -p json -o yaml '[.modelUsage[] |
      .inputTokens + .outputTokens + .cacheReadInputTokens + .cacheCreationInputTokens]
      | .[] as $t ireduce (0; . + $t)' "$out/claude-result.json")
  fi
fi
# The child claude runs at the effort of this session.
claude_effort=${CLAUDE_CODE_EFFORT_LEVEL:-default}

# yq reads "null", numbers and booleans from env() as such.
orNull() { if [ -n "$1" ]; then printf '%s' "$1"; else printf null; fi; }
CODEX_OK=$codex_ok CODEX_EXIT=$codex_exit CODEX_MODEL=$(orNull "$codex_model") \
CODEX_EFFORT=$(orNull "$codex_effort") CODEX_SECONDS=$codex_seconds \
CODEX_TOKENS=$(orNull "$codex_tokens") \
CLAUDE_OK=$claude_ok CLAUDE_EXIT=$claude_exit CLAUDE_MODEL=$(orNull "$claude_model") \
CLAUDE_EFFORT=$claude_effort CLAUDE_SECONDS=$(orNull "$claude_seconds") \
CLAUDE_TOKENS=$(orNull "$claude_tokens") \
  yq -n -o json '
    .codex = {"ok": env(CODEX_OK), "exit": env(CODEX_EXIT), "model": env(CODEX_MODEL),
      "effort": env(CODEX_EFFORT), "seconds": env(CODEX_SECONDS), "tokens": env(CODEX_TOKENS)} |
    .claude = {"ok": env(CLAUDE_OK), "exit": env(CLAUDE_EXIT), "model": env(CLAUDE_MODEL),
      "effort": env(CLAUDE_EFFORT), "seconds": env(CLAUDE_SECONDS), "tokens": env(CLAUDE_TOKENS)}
  ' > "$out/stats.json" || exit 1

echo "codex: $( [ "$codex_ok" = true ] && echo ok || echo "failed, exit $codex_exit")"
[ "$codex_ok" = true ] || tail -n 20 "$out/codex.log"
echo "claude: $( [ "$claude_ok" = true ] && echo ok || echo "failed, exit $claude_exit")"
[ "$claude_ok" = true ] || { tail -n 20 "$out/claude.log"; tail -c 2000 "$out/claude-result.json"; echo; }
print_stats "$out"

[ "$codex_ok" = true ] || [ "$claude_ok" = true ]
