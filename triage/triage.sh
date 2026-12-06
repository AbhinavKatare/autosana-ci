#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/normalize.sh
source "$SCRIPT_DIR/lib/normalize.sh"
# shellcheck source=lib/redact.sh
source "$SCRIPT_DIR/lib/redact.sh"
# shellcheck source=lib/history.sh
source "$SCRIPT_DIR/lib/history.sh"
# shellcheck source=lib/llm.sh
source "$SCRIPT_DIR/lib/llm.sh"
# shellcheck source=lib/prompt.sh
source "$SCRIPT_DIR/lib/prompt.sh"
# shellcheck source=lib/report.sh
source "$SCRIPT_DIR/lib/report.sh"

echo "🔎 ========================================"
echo "🔎 Autosana Triage Starting"
echo "🔎 ========================================"
echo ""

# Mask secrets before anything else can print them.
if [ -n "${LLM_API_KEY:-}" ]; then
  echo "::add-mask::$LLM_API_KEY"
fi
if [ -n "${GITHUB_TOKEN:-}" ]; then
  echo "::add-mask::$GITHUB_TOKEN"
fi

# Lower-case and trim an enum-style input.
_lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]'
}

# Required inputs
if [ -z "${RESULTS_PATH:-}" ]; then
  echo "❌ ERROR: 'results-path' is required."
  exit 1
fi
if [ -z "${LLM_API_KEY:-}" ]; then
  echo "❌ ERROR: 'llm-api-key' is required."
  exit 1
fi
if [ -z "${LLM_MODEL:-}" ]; then
  echo "❌ ERROR: 'llm-model' is required. There is no default model."
  exit 1
fi

export LLM_PROVIDER_LOWER
LLM_PROVIDER_LOWER=$(_lower "${LLM_PROVIDER:-anthropic}")
case "$LLM_PROVIDER_LOWER" in
  anthropic|groq)
    ;;
  *)
    echo "❌ ERROR: unsupported llm-provider '$LLM_PROVIDER'; supported: anthropic, groq"
    exit 1
    ;;
esac

MODE_LOWER=$(_lower "${MODE:-summary}")
case "$MODE_LOWER" in
  summary|pr-comment|both)
    ;;
  *)
    echo "❌ ERROR: Unsupported 'mode' value: '$MODE'"
    echo "   Allowed: summary (default), pr-comment, both"
    exit 1
    ;;
esac

FAIL_ON_LOWER=$(_lower "${FAIL_ON:-none}")
case "$FAIL_ON_LOWER" in
  none|app-bug|any-failure)
    ;;
  *)
    echo "❌ ERROR: Unsupported 'fail-on' value: '$FAIL_ON'"
    echo "   Allowed: none (default), app-bug, any-failure"
    exit 1
    ;;
esac

if [ "$MODE_LOWER" != "summary" ] && [ -z "${GITHUB_TOKEN:-}" ]; then
  echo "❌ ERROR: 'github-token' is required when 'mode' is '$MODE_LOWER'."
  exit 1
fi

MAX_FLOWS_VALUE=$(printf '%s' "${MAX_FLOWS:-10}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
if [[ ! "$MAX_FLOWS_VALUE" =~ ^([1-9][0-9]?|100)$ ]]; then
  echo "❌ ERROR: 'max-flows' must be a whole number from 1 to 100."
  echo "   Provided: '$MAX_FLOWS'"
  exit 1
fi

# Text limits and step count are tuning knobs for tests and local runs; they
# are not action inputs.
for limit_var in TRIAGE_MAX_ERROR_CHARS TRIAGE_MAX_STEP_CHARS TRIAGE_LAST_STEPS; do
  limit_value="${!limit_var:-}"
  if [ -n "$limit_value" ] && [[ ! "$limit_value" =~ ^[1-9][0-9]{0,5}$ ]]; then
    echo "❌ ERROR: $limit_var must be a positive whole number."
    echo "   Provided: '$limit_value'"
    exit 1
  fi
done
MAX_ERROR_CHARS="${TRIAGE_MAX_ERROR_CHARS:-2000}"
MAX_STEP_CHARS="${TRIAGE_MAX_STEP_CHARS:-500}"
LAST_STEPS="${TRIAGE_LAST_STEPS:-5}"

if [ ! -f "$RESULTS_PATH" ]; then
  echo "❌ ERROR: 'results-path' does not point to a file: '$RESULTS_PATH'"
  exit 1
fi
if ! jq empty "$RESULTS_PATH" 2>/dev/null; then
  echo "❌ ERROR: 'results-path' is not valid JSON: '$RESULTS_PATH'"
  exit 1
fi

EXISTING_HISTORY="[]"
if [ -n "${HISTORY_PATH:-}" ]; then
  if [ -f "$HISTORY_PATH" ]; then
    if ! jq -e 'type == "array"' "$HISTORY_PATH" >/dev/null 2>&1; then
      echo "❌ ERROR: 'history-path' is not valid JSON: '$HISTORY_PATH'"
      exit 1
    fi
    EXISTING_HISTORY=$(cat "$HISTORY_PATH")
  else
    echo "::notice::No history file at '$HISTORY_PATH' yet; initializing history."
  fi
fi

if ! BAD_PATTERN=$(redact_validate_patterns "${REDACT_PATTERNS:-}"); then
  echo "❌ ERROR: 'redact-patterns' contains an invalid regular expression."
  echo "   Provided: '$BAD_PATTERN'"
  exit 1
fi
EXTRA_PATTERNS_JSON=$(redact_patterns_to_json "${REDACT_PATTERNS:-}")

# Update rolling 20-run history (including all-pass runs so recoveries are recorded).
UPDATED_HISTORY=""
if [ -n "${HISTORY_PATH:-}" ]; then
  CURRENT_ENTRY=$(history_build_run_entry "${BATCH_ID:-unknown}" "${GITHUB_SHA:-unknown}" "${GITHUB_REF_NAME:-unknown}" < "$RESULTS_PATH")
  UPDATED_HISTORY=$(printf '%s' "$EXISTING_HISTORY" | history_append_run "$CURRENT_ENTRY")
  mkdir -p "$(dirname "$HISTORY_PATH")"
  printf '%s\n' "$UPDATED_HISTORY" > "$HISTORY_PATH"
fi

# Publish outputs: verdict, triage-json-path, app-bug-count
set_outputs() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf 'verdict=%s\ntriage-json-path=%s\napp-bug-count=%s\n' "$1" "$2" "$3" >> "$GITHUB_OUTPUT"
  fi
}

FAILED_FLOWS=$(normalize_failed_flows "$MAX_FLOWS_VALUE" "$LAST_STEPS" < "$RESULTS_PATH")
FAILED_COUNT=$(printf '%s' "$FAILED_FLOWS" | jq 'length')

if [ "$FAILED_COUNT" -eq 0 ]; then
  echo "::notice::No failed flows found; nothing to triage."
  EMPTY_MD=$(jq -n '{verdict: "NO_FAILURES", app_bug_count: 0, results: []}' | render_triage_markdown)
  write_step_summary "$EMPTY_MD"
  set_outputs "NO_FAILURES" "" "0"
  exit 0
fi

# Redact before anything is written for, or sent to, an LLM.
REDACTED_FLOWS=$(printf '%s' "$FAILED_FLOWS" | redact_flows "$MAX_ERROR_CHARS" "$MAX_STEP_CHARS" "$EXTRA_PATTERNS_JSON")

echo "📋 Triaging $FAILED_COUNT failed flow(s)..."

RESULTS_ARRAY="[]"
while IFS= read -r flow_json; do
  [ -n "$flow_json" ] || continue
  flow_key=$(jq -r '.flow_key // ""' <<< "$flow_json")
  flow_history=""
  if [ -n "$UPDATED_HISTORY" ] && [ -n "$flow_key" ]; then
    flow_history=$(printf '%s' "$UPDATED_HISTORY" | history_compute_stats "$flow_key")
  fi

  triage_item=$(triage_one_flow "$flow_json" "$flow_history")

  RESULTS_ARRAY=$(jq -c \
    --argjson arr "$RESULTS_ARRAY" \
    --argjson flow "$flow_json" \
    --argjson triage "$triage_item" \
    --argjson hist "${flow_history:-null}" \
    '$arr + [{
      flow_key: $flow.flow_key,
      flow_name: $flow.flow_name,
      status: $flow.status,
      history: $hist,
      triage: $triage
    }]' <<< "null")
done < <(printf '%s' "$REDACTED_FLOWS" | jq -c '.[]')

APP_BUG_COUNT=$(jq '[.[] | select(.triage.category == "APP_BUG")] | length' <<< "$RESULTS_ARRAY")
VERDICT=$(printf '%s' "$RESULTS_ARRAY" | compute_run_verdict)

TRIAGE_JSON_PATH="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/autosana-triage.json"
jq -n \
  --arg pv "$PROMPT_VERSION" \
  --arg verdict "$VERDICT" \
  --argjson app_bugs "$APP_BUG_COUNT" \
  --argjson flows "$REDACTED_FLOWS" \
  --argjson results "$RESULTS_ARRAY" \
  '{
    prompt_version: $pv,
    verdict: $verdict,
    app_bug_count: $app_bugs,
    failed_flows: $flows,
    results: $results
  }' > "$TRIAGE_JSON_PATH"

REPORT_MARKDOWN=$(render_triage_markdown < "$TRIAGE_JSON_PATH")
write_step_summary "$REPORT_MARKDOWN"
if [ "$MODE_LOWER" = "pr-comment" ] || [ "$MODE_LOWER" = "both" ]; then
  upsert_pr_comment "$REPORT_MARKDOWN"
fi

echo "✅ Triage complete: verdict=$VERDICT (app-bug-count=$APP_BUG_COUNT)"
set_outputs "$VERDICT" "$TRIAGE_JSON_PATH" "$APP_BUG_COUNT"

if [ "$FAIL_ON_LOWER" = "any-failure" ]; then
  echo "❌ $FAILED_COUNT flow(s) did not pass and 'fail-on' is any-failure."
  exit 1
fi
if [ "$FAIL_ON_LOWER" = "app-bug" ] && [ "$APP_BUG_COUNT" -gt 0 ]; then
  echo "❌ $APP_BUG_COUNT flow(s) classified as APP_BUG and 'fail-on' is app-bug."
  exit 1
fi
exit 0
