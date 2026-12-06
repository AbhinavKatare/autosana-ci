#!/bin/bash
# Manual evaluation harness for Autosana Triage.
# Runs triage/triage.sh sequentially across 20 labeled simulated fixture cases, prints per-category precision/recall/accuracy, a 6x6 confusion matrix,
# and token usage/cost, writes a paste-ready Markdown report, and exits non-zero
# below threshold.
#
# Required env vars:
#   LLM_API_KEY   - Provider API key (or GROQ_API_KEY / ANTHROPIC_API_KEY; never logged)
#   LLM_MODEL     - Model identifier to evaluate (no hardcoded default)
#
# Optional env vars:
#   LLM_PROVIDER               - anthropic (default) or groq
#   EVAL_MIN_ACCURACY          - Minimum overall accuracy 0..1 (default: 0.80)
#   EVAL_CASE_DELAY_SECONDS    - Pause between cases to respect RPM/TPM limits (default: 0)
#   EVAL_INPUT_COST_PER_MTOK   - USD per 1M input tokens (default: 0 when unset)
#   EVAL_OUTPUT_COST_PER_MTOK  - USD per 1M output tokens (default: 0 when unset)
#   EVAL_REPORT_PATH           - Output markdown path (default: evals/latest-results.md)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

if [ -z "${BATS_TEST_FILENAME:-}" ] && [ -f "$PROJECT_ROOT/.env" ]; then
  _orig_provider="${LLM_PROVIDER:-}"
  _orig_key="${LLM_API_KEY:-}"
  _orig_groq_key="${GROQ_API_KEY:-}"
  _orig_model="${LLM_MODEL:-}"
  set -a
  # shellcheck disable=SC1091
  source "$PROJECT_ROOT/.env"
  set +a
  [ -n "$_orig_provider" ] && LLM_PROVIDER="$_orig_provider"
  [ -n "$_orig_key" ] && LLM_API_KEY="$_orig_key"
  [ -n "$_orig_groq_key" ] && GROQ_API_KEY="$_orig_groq_key"
  [ -n "$_orig_model" ] && LLM_MODEL="$_orig_model"
fi

CASES_FILE="${EVAL_CASES_FILE:-$SCRIPT_DIR/cases.json}"
REPORT_PATH="${EVAL_REPORT_PATH:-$SCRIPT_DIR/latest-results.md}"
MIN_ACCURACY="${EVAL_MIN_ACCURACY:-0.80}"
CASE_DELAY="${EVAL_CASE_DELAY_SECONDS:-0}"
INPUT_COST_PER_MTOK="${EVAL_INPUT_COST_PER_MTOK:-0}"
OUTPUT_COST_PER_MTOK="${EVAL_OUTPUT_COST_PER_MTOK:-0}"
PROVIDER=$(printf '%s' "${LLM_PROVIDER:-anthropic}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')

API_KEY="${LLM_API_KEY:-}"
if [ -z "$API_KEY" ] && [ "$PROVIDER" = "groq" ] && [ -n "${GROQ_API_KEY:-}" ]; then
  API_KEY="$GROQ_API_KEY"
fi
if [ -z "$API_KEY" ] && [ "$PROVIDER" = "anthropic" ] && [ -n "${ANTHROPIC_API_KEY:-}" ]; then
  API_KEY="$ANTHROPIC_API_KEY"
fi

if [ -z "$API_KEY" ]; then
  echo "❌ ERROR: LLM_API_KEY is required to run evals." >&2
  exit 1
fi
if [ -z "${LLM_MODEL:-}" ]; then
  echo "❌ ERROR: LLM_MODEL is required to run evals (no default model)." >&2
  exit 1
fi

if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
  echo "::add-mask::$API_KEY"
fi

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

USAGE_FILE="$WORK_DIR/usage.jsonl"
RESULTS_JSONL="$WORK_DIR/eval_results.jsonl"
: > "$USAGE_FILE"
: > "$RESULTS_JSONL"

# shellcheck source=../triage/lib/prompt.sh
source "$PROJECT_ROOT/triage/lib/prompt.sh"

RUN_DATE=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
CASE_COUNT=$(jq 'length' "$CASES_FILE")
echo "🧪 Running $CASE_COUNT triage eval cases sequentially (provider='$PROVIDER', model='$LLM_MODEL', prompt v$PROMPT_VERSION, delay=${CASE_DELAY}s)..."

for idx in $(seq 0 $((CASE_COUNT - 1))); do
  if [ "$idx" -gt 0 ] && [ "$CASE_DELAY" != "0" ]; then
    sleep "$CASE_DELAY"
  fi

  case_obj=$(jq -c ".[$idx]" "$CASES_FILE")
  case_id=$(jq -r '.id' <<< "$case_obj")
  expected=$(jq -r '.expected' <<< "$case_obj")
  fixture_rel=$(jq -r '.fixture // empty' <<< "$case_obj")

  case_dir="$WORK_DIR/case_$idx"
  mkdir -p "$case_dir"

  if [ -n "$fixture_rel" ]; then
    status_path="$PROJECT_ROOT/$fixture_rel"
  else
    status_path="$case_dir/status.json"
    jq '.status_json' <<< "$case_obj" > "$status_path"
  fi

  history_path=""
  if jq -e 'has("prior_history")' <<< "$case_obj" > /dev/null; then
    history_path="$case_dir/history.json"
    jq '.prior_history' <<< "$case_obj" > "$history_path"
  fi

  RESULTS_PATH="$status_path" \
  HISTORY_PATH="$history_path" \
  LLM_API_KEY="$API_KEY" \
  LLM_MODEL="$LLM_MODEL" \
  LLM_PROVIDER="$PROVIDER" \
  MODE="summary" \
  FAIL_ON="none" \
  MAX_FLOWS="1" \
  RUNNER_TEMP="$case_dir" \
  GITHUB_OUTPUT="$case_dir/gh_out" \
  TRIAGE_USAGE_FILE="$USAGE_FILE" \
  TRIAGE_STRICT_LLM="1" \
  bash "$PROJECT_ROOT/triage/triage.sh" > "$case_dir/run.log" 2>&1

  predicted=$(jq -r '.results[0].triage.category // "UNKNOWN"' "$case_dir/autosana-triage.json")
  confidence=$(jq -r '.results[0].triage.confidence // 0' "$case_dir/autosana-triage.json")

  jq -n -c \
    --arg id "$case_id" \
    --arg expected "$expected" \
    --arg predicted "$predicted" \
    --argjson confidence "$confidence" \
    '{id: $id, expected: $expected, predicted: $predicted, confidence: $confidence, correct: ($expected == $predicted)}' \
    >> "$RESULTS_JSONL"

  mark="✓"
  [ "$expected" = "$predicted" ] || mark="✗"
  printf '  %s %-44s expected=%-16s predicted=%-16s (conf=%s)\n' "$mark" "$case_id" "$expected" "$predicted" "$confidence"
done

REPORT_JSON=$(jq -n \
  --slurpfile rows "$RESULTS_JSONL" \
  --slurpfile usage "$USAGE_FILE" \
  --arg provider "$PROVIDER" \
  --arg model "$LLM_MODEL" \
  --arg run_date "$RUN_DATE" \
  --arg pv "$PROMPT_VERSION" \
  --argjson min_acc "$MIN_ACCURACY" \
  --argjson in_rate "$INPUT_COST_PER_MTOK" \
  --argjson out_rate "$OUTPUT_COST_PER_MTOK" '
  (["APP_BUG", "TEST_DRIFT", "FLAKY", "INFRA", "AGENT_NAV_ERROR", "UNKNOWN"]) as $cats
  | ($rows | length) as $total
  | ([ $rows[] | select(.correct) ] | length) as $correct
  | (if $total == 0 then 0 else (($correct * 10000 / $total | round) / 10000) end) as $acc
  | ([ $usage[].input_tokens ] | add // 0) as $in_tok
  | ([ $usage[].output_tokens ] | add // 0) as $out_tok
  | ((($in_tok * $in_rate / 1000000) + ($out_tok * $out_rate / 1000000)) * 10000 | round / 10000) as $cost_usd
  | {
      provider: $provider,
      model: $model,
      run_date: $run_date,
      prompt_version: $pv,
      total: $total,
      correct: $correct,
      accuracy: $acc,
      accuracy_pct: (($acc * 10000 | round) / 100),
      min_accuracy: $min_acc,
      passed_gate: ($acc >= $min_acc),
      input_tokens: $in_tok,
      output_tokens: $out_tok,
      cost_usd: $cost_usd,
      per_category: [
        $cats[] as $c
        | ([ $rows[] | select(.expected == $c) ]) as $exp_sub
        | ([ $rows[] | select(.predicted == $c) ]) as $pred_sub
        | ($exp_sub | length) as $support
        | ($pred_sub | length) as $pred_n
        | ([ $exp_sub[] | select(.correct) ] | length) as $tp
        | {
            category: $c,
            total: $support,
            predicted_count: $pred_n,
            correct: $tp,
            recall_pct: (if $support == 0 then 0 else (($tp * 10000 / $support | round) / 100) end),
            precision_pct: (if $pred_n == 0 then 0 else (($tp * 10000 / $pred_n | round) / 100) end),
            accuracy_pct: (if $support == 0 then 0 else (($tp * 10000 / $support | round) / 100) end)
          }
      ],
      matrix: [
        $cats[] as $exp
        | {
            expected: $exp,
            counts: [ $cats[] as $pred | ([ $rows[] | select(.expected == $exp and .predicted == $pred) ] | length) ]
          }
      ],
      rows: $rows
    }
')

mkdir -p "$(dirname "$REPORT_PATH")"
{
  echo "## Autosana Triage Eval Results"
  echo ""
  echo "> Note: Cases are simulated and written by the project author (APP_BUG: 5, TEST_DRIFT: 4, FLAKY: 3, INFRA: 4, AGENT_NAV_ERROR: 2, UNKNOWN: 2). This is a regression check on author-written cases, not an accuracy claim on real Autosana failures."
  echo ""
  jq -r '"| Metric | Value |\n| --- | --- |\n| Provider | `" + .provider + "` |\n| Model | `" + .model + "` |\n| Date (UTC) | `" + .run_date + "` |\n| Prompt Version | `" + .prompt_version + "` |\n| Simulated Regression Pass Rate | **" + (.correct|tostring) + "/" + (.total|tostring) + " (" + (.accuracy_pct|tostring) + "%)** (threshold: " + ((.min_accuracy * 100)|tostring) + "%) |\n| Tokens | " + (.input_tokens|tostring) + " in / " + (.output_tokens|tostring) + " out |\n| Estimated Cost (USD) | $" + (.cost_usd|tostring) + " |"' <<< "$REPORT_JSON"
  echo ""
  echo "### Accuracy Per Category (Recall & Precision)"
  echo ""
  echo "| Category | Correct / Total | Recall (Accuracy) | Precision |"
  echo "| --- | --- | --- | --- |"
  jq -r '.per_category[] | "| `" + .category + "` | " + (.correct|tostring) + "/" + (.total|tostring) + " | " + (.recall_pct|tostring) + "% | " + (.precision_pct|tostring) + "% |"' <<< "$REPORT_JSON"
  echo ""
  echo "### Confusion Matrix (Rows = Expected, Columns = Predicted)"
  echo ""
  echo "| Expected \\ Predicted | APP_BUG | TEST_DRIFT | FLAKY | INFRA | AGENT_NAV_ERROR | UNKNOWN |"
  echo "| --- | --- | --- | --- | --- | --- | --- |"
  jq -r '.matrix[] | "| `" + .expected + "` | " + (.counts | map(tostring) | join(" | ")) + " |"' <<< "$REPORT_JSON"
  echo ""
  echo "### Case Breakdown"
  echo ""
  echo "| Case | Expected | Predicted | Confidence | Match |"
  echo "| --- | --- | --- | --- | --- |"
  jq -r '.rows[] | "| `" + .id + "` | `" + .expected + "` | `" + .predicted + "` | " + (.confidence|tostring) + " | " + (if .correct then "PASS" else "FAIL" end) + " |"' <<< "$REPORT_JSON"
} > "$REPORT_PATH"

echo ""
cat "$REPORT_PATH"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  cat "$REPORT_PATH" >> "$GITHUB_STEP_SUMMARY"
fi

if [ "$(jq -r '.passed_gate' <<< "$REPORT_JSON")" != "true" ]; then
  echo ""
  echo "❌ Eval accuracy $(jq -r '.accuracy_pct' <<< "$REPORT_JSON")% is below threshold $(jq -r '.min_accuracy * 100' <<< "$REPORT_JSON")%." >&2
  exit 1
fi

echo ""
echo "✅ Eval suite passed accuracy threshold."
