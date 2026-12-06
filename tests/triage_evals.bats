#!/usr/bin/env bats

setup() {
    load 'test_helper/common-setup'
    _common_setup
    export ANTHROPIC_API_URL="http://llm-mock.local"
}

@test "evals/cases.json has 20 valid labeled cases across all 6 categories" {
    jq -e '
      type == "array"
      and length == 20
      and all(.[]; (.id | type) == "string" and (.expected | IN("APP_BUG","TEST_DRIFT","FLAKY","INFRA","AGENT_NAV_ERROR","UNKNOWN")))
      and (([.[].expected] | unique | sort) == ["AGENT_NAV_ERROR","APP_BUG","FLAKY","INFRA","TEST_DRIFT","UNKNOWN"])
    ' "$PROJECT_ROOT/evals/cases.json" > /dev/null
}

@test "evals/run.sh requires LLM_API_KEY and LLM_MODEL" {
    unset LLM_API_KEY LLM_MODEL
    run bash "$PROJECT_ROOT/evals/run.sh"
    assert_failure 1
    assert_output --partial "LLM_API_KEY is required"

    export LLM_API_KEY="sk-ant-test-1234567890"
    run bash "$PROJECT_ROOT/evals/run.sh"
    assert_failure 1
    assert_output --partial "LLM_MODEL is required"
}

@test "evals/run.sh generates confusion matrix, category accuracy, token cost and enforces threshold" {
    subset="$BATS_TEST_TMPDIR/subset.json"
    jq '[.[0], .[5]]' "$PROJECT_ROOT/evals/cases.json" > "$subset"

    export LLM_PROVIDER="groq"
    export GROQ_API_URL="http://groq-mock.local/openai/v1"
    export LLM_API_KEY="gsk_testGroqEvalKey1234567890"
    export LLM_MODEL="test-eval-model"
    export EVAL_CASES_FILE="$subset"
    export EVAL_REPORT_PATH="$BATS_TEST_TMPDIR/report.md"

    # Default mock returns APP_BUG -> 1/2 (50%) accuracy
    export EVAL_MIN_ACCURACY="0.50"
    run bash "$PROJECT_ROOT/evals/run.sh"
    assert_success
    assert_output --partial "Confusion Matrix"
    assert_output --partial "Accuracy Per Category"
    assert_output --partial "Estimated Cost (USD)"
    refute_output --partial "$LLM_API_KEY"
    [ -f "$EVAL_REPORT_PATH" ]
    grep -q '| Provider | `groq` |' "$EVAL_REPORT_PATH"
    grep -q '| `APP_BUG` | 1/1 | 100% | 50% |' "$EVAL_REPORT_PATH"
    grep -q '| `TEST_DRIFT` | 0/1 | 0% | 0% |' "$EVAL_REPORT_PATH"

    # Raising threshold above 50% exits 1
    export EVAL_MIN_ACCURACY="0.80"
    run bash "$PROJECT_ROOT/evals/run.sh"
    assert_failure 1
    assert_output --partial "below threshold"
}
