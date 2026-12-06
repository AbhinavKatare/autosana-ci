#!/bin/bash
# One-request live LLM smoke test before running evals or recording a demo.
# Supports LLM_PROVIDER=groq or LLM_PROVIDER=anthropic (anthropic is mock-tested
# only unless live-verified with an Anthropic key).
# Uses TRIAGE_STRICT_LLM=1 so HTTP/auth/version/schema errors fail loudly (exit 1)
# instead of degrading to UNKNOWN, and feeds a simulated summary-only fixture.
#
# Usage:
#   LLM_PROVIDER="groq" LLM_API_KEY="$GROQ_API_KEY" LLM_MODEL="<model>" bash scripts/smoke-test-live-llm.sh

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

PROVIDER="${LLM_PROVIDER:-anthropic}"
API_KEY="${LLM_API_KEY:-}"
if [ -z "$API_KEY" ] && [ "$PROVIDER" = "groq" ] && [ -n "${GROQ_API_KEY:-}" ]; then
  API_KEY="$GROQ_API_KEY"
fi
if [ -z "$API_KEY" ] && [ "$PROVIDER" = "anthropic" ] && [ -n "${ANTHROPIC_API_KEY:-}" ]; then
  API_KEY="$ANTHROPIC_API_KEY"
fi

if [ -z "$API_KEY" ] || [ -z "${LLM_MODEL:-}" ]; then
  echo "❌ ERROR: Set LLM_API_KEY (or GROQ_API_KEY / ANTHROPIC_API_KEY) and LLM_MODEL to run the live smoke test." >&2
  exit 1
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

echo "🔌 Running 1-call live smoke test (provider=$PROVIDER, model=$LLM_MODEL)..."
echo "   Fixture: inline simulated summary-only status response"

cat > "$TMP_DIR/smoke_status.json" <<'JSON'
{"is_complete":true,"run_groups":[{"name":"Checkout","status":"failed","runs":[{"id":"run-1","name":"Login Flow","status":"passed","url":"https://app.autosana.ai/runs/run-1","summary":""},{"id":"run-2","name":"Pay With Card","status":"failed","url":"https://app.autosana.ai/runs/run-2","summary":"Expected the order total to read $42.00 after tapping Pay, but the screen showed $0.00 and no confirmation."}]}],"summary":{"total_groups":1,"passed_groups":0,"total_flows":2,"passed_flows":1,"failed_flows":1,"error_flows":0,"terminated_flows":0,"skipped_flows":0,"failed_groups":1}}
JSON

RESULTS_PATH="$TMP_DIR/smoke_status.json" \
LLM_API_KEY="$API_KEY" \
LLM_MODEL="$LLM_MODEL" \
LLM_PROVIDER="$PROVIDER" \
MODE="summary" \
FAIL_ON="none" \
RUNNER_TEMP="$TMP_DIR" \
GITHUB_OUTPUT="$TMP_DIR/gh_out" \
GITHUB_STEP_SUMMARY="$TMP_DIR/summary.md" \
TRIAGE_USAGE_FILE="$TMP_DIR/usage.jsonl" \
TRIAGE_STRICT_LLM="1" \
bash "$PROJECT_ROOT/triage/triage.sh"

CATEGORY=$(jq -r '.results[0].triage.category' "$TMP_DIR/autosana-triage.json")
CONFIDENCE=$(jq -r '.results[0].triage.confidence' "$TMP_DIR/autosana-triage.json")
CAUSE=$(jq -r '.results[0].triage.probable_cause' "$TMP_DIR/autosana-triage.json")
IN_TOK=$(jq -r '.input_tokens // 0' "$TMP_DIR/usage.jsonl")
OUT_TOK=$(jq -r '.output_tokens // 0' "$TMP_DIR/usage.jsonl")

if [ "$CATEGORY" = "UNKNOWN" ] && [ "$CONFIDENCE" = "0" ]; then
  echo "❌ ERROR: Triage fell back to UNKNOWN (confidence 0); response failed schema validation." >&2
  exit 1
fi

echo ""
echo "✅ Live smoke test succeeded:"
echo "   Provider:   $PROVIDER"
echo "   Model:      $LLM_MODEL"
echo "   Category:   $CATEGORY"
echo "   Confidence: $CONFIDENCE"
echo "   Cause:      $CAUSE"
echo "   Tokens:     ${IN_TOK} in / ${OUT_TOK} out"
