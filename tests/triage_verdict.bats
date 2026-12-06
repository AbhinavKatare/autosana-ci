#!/usr/bin/env bats

setup() {
    load 'test_helper/common-setup'
    _common_setup
    # shellcheck source=../triage/lib/prompt.sh
    source "$PROJECT_ROOT/triage/lib/prompt.sh"

    TRIAGE="$PROJECT_ROOT/triage/triage.sh"
    FIXTURES="$PROJECT_ROOT/tests/fixtures/triage"

    export RESULTS_PATH="$FIXTURES/status_app_bug.json"
    export LLM_API_KEY="sk-ant-test-key-1234567890"
    export LLM_MODEL="test-model"
    export LLM_PROVIDER="anthropic"
    export ANTHROPIC_API_URL="http://llm-mock.local"
    export MODE="summary"
    export FAIL_ON="none"
    export HISTORY_PATH=""
    export MAX_FLOWS="10"
    export REDACT_PATTERNS=""
    export GITHUB_TOKEN=""
    export RUNNER_TEMP="$BATS_TEST_TMPDIR"
    export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/outputs"
    export GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary.md"
}

_mock_llm_category() {
    local cat="$1" conf="$2"
    export MOCK_CURL_BODY_LLM_MESSAGES
    MOCK_CURL_BODY_LLM_MESSAGES=$(jq -n -c --arg c "$cat" --argjson k "$conf" '{
      id: "msg_mock",
      type: "message",
      role: "assistant",
      content: [{
        type: "text",
        text: ({
          category: $c,
          confidence: $k,
          summary: "Mock summary",
          probable_cause: "Mock cause",
          suggested_action: "Mock action",
          repro_steps: ["Step 1"]
        } | tojson)
      }],
      usage: {input_tokens: 40, output_tokens: 20}
    }')
}

@test "table-driven compute_run_verdict covers NEEDS_ATTENTION, LIKELY_NOISE, REVIEW, and NO_FAILURES" {
    # Empty -> NO_FAILURES
    [ "$(printf '[]' | compute_run_verdict)" = "NO_FAILURES" ]

    # APP_BUG or UNKNOWN with confidence >= 0.5 -> NEEDS_ATTENTION
    [ "$(printf '[{"history":null,"triage":{"category":"APP_BUG","confidence":0.5}}]' | compute_run_verdict)" = "NEEDS_ATTENTION" ]
    [ "$(printf '[{"history":null,"triage":{"category":"APP_BUG","confidence":0.95}}]' | compute_run_verdict)" = "NEEDS_ATTENTION" ]
    [ "$(printf '[{"history":null,"triage":{"category":"UNKNOWN","confidence":0.5}}]' | compute_run_verdict)" = "NEEDS_ATTENTION" ]
    [ "$(printf '[{"history":null,"triage":{"category":"UNKNOWN","confidence":0.8}}]' | compute_run_verdict)" = "NEEDS_ATTENTION" ]

    # Low-confidence APP_BUG or UNKNOWN (< 0.5, including fallback 0) -> REVIEW
    [ "$(printf '[{"history":null,"triage":{"category":"APP_BUG","confidence":0.49}}]' | compute_run_verdict)" = "REVIEW" ]
    [ "$(printf '[{"history":null,"triage":{"category":"UNKNOWN","confidence":0}}]' | compute_run_verdict)" = "REVIEW" ]
    [ "$(printf '[{"history":null,"triage":{"category":"UNKNOWN","confidence":0.49}}]' | compute_run_verdict)" = "REVIEW" ]

    # Any CONSISTENTLY_FAILING flow -> NEEDS_ATTENTION (overrides high-confidence INFRA/TEST_DRIFT)
    [ "$(printf '[{"history":{"classification":"CONSISTENTLY_FAILING"},"triage":{"category":"INFRA","confidence":0.95}}]' | compute_run_verdict)" = "NEEDS_ATTENTION" ]
    [ "$(printf '[{"history":{"classification":"CONSISTENTLY_FAILING"},"triage":{"category":"TEST_DRIFT","confidence":0.9}}]' | compute_run_verdict)" = "NEEDS_ATTENTION" ]

    # Every failure FLAKY or INFRA with confidence >= 0.7 -> LIKELY_NOISE
    [ "$(printf '[{"history":{"classification":"FLAKY"},"triage":{"category":"FLAKY","confidence":0.7}}]' | compute_run_verdict)" = "LIKELY_NOISE" ]
    [ "$(printf '[{"history":null,"triage":{"category":"INFRA","confidence":0.85}}]' | compute_run_verdict)" = "LIKELY_NOISE" ]
    [ "$(printf '[{"history":{"classification":"FLAKY"},"triage":{"category":"FLAKY","confidence":0.8}},{"history":null,"triage":{"category":"INFRA","confidence":0.75}}]' | compute_run_verdict)" = "LIKELY_NOISE" ]

    # FLAKY or INFRA with confidence < 0.7 -> REVIEW
    [ "$(printf '[{"history":{"classification":"FLAKY"},"triage":{"category":"FLAKY","confidence":0.69}}]' | compute_run_verdict)" = "REVIEW" ]
    [ "$(printf '[{"history":null,"triage":{"category":"INFRA","confidence":0.6}}]' | compute_run_verdict)" = "REVIEW" ]

    # Mixed INFRA + TEST_DRIFT, or TEST_DRIFT / AGENT_NAV_ERROR alone -> REVIEW
    [ "$(printf '[{"history":null,"triage":{"category":"INFRA","confidence":0.9}},{"history":null,"triage":{"category":"TEST_DRIFT","confidence":0.9}}]' | compute_run_verdict)" = "REVIEW" ]
    [ "$(printf '[{"history":null,"triage":{"category":"TEST_DRIFT","confidence":0.9}}]' | compute_run_verdict)" = "REVIEW" ]
    [ "$(printf '[{"history":null,"triage":{"category":"AGENT_NAV_ERROR","confidence":0.9}}]' | compute_run_verdict)" = "REVIEW" ]
}

@test "successful Autosana run never fails regardless of fail-on setting" {
    export RESULTS_PATH="$FIXTURES/status_all_pass.json"
    for mode_fail in none app-bug any-failure; do
        export FAIL_ON="$mode_fail"
        : > "$GITHUB_OUTPUT"
        run bash "$TRIAGE"
        assert_success
        run cat "$GITHUB_OUTPUT"
        assert_line "verdict=NO_FAILURES"
        assert_line "app-bug-count=0"
    done
    [ -f "$GITHUB_STEP_SUMMARY" ]
}

@test "fail-on combinations behave strictly as documented across APP_BUG, INFRA, and TEST_DRIFT" {
    # 1. APP_BUG: none -> 0, app-bug -> 1, any-failure -> 1
    _mock_llm_category "APP_BUG" 0.9
    export FAIL_ON="none"
    run bash "$TRIAGE"
    assert_success

    export FAIL_ON="app-bug"
    run bash "$TRIAGE"
    assert_failure 1

    export FAIL_ON="any-failure"
    run bash "$TRIAGE"
    assert_failure 1

    # 2. INFRA (0.9): none -> 0, app-bug -> 0, any-failure -> 1; verdict=LIKELY_NOISE
    _mock_llm_category "INFRA" 0.9
    export FAIL_ON="none"
    : > "$GITHUB_OUTPUT"
    run bash "$TRIAGE"
    assert_success
    grep -Fxq "verdict=LIKELY_NOISE" "$GITHUB_OUTPUT"
    grep -Fxq "app-bug-count=0" "$GITHUB_OUTPUT"

    export FAIL_ON="app-bug"
    run bash "$TRIAGE"
    assert_success

    export FAIL_ON="any-failure"
    run bash "$TRIAGE"
    assert_failure 1

    # 3. TEST_DRIFT (0.85): none -> 0, app-bug -> 0, any-failure -> 1; verdict=REVIEW
    _mock_llm_category "TEST_DRIFT" 0.85
    export FAIL_ON="app-bug"
    : > "$GITHUB_OUTPUT"
    run bash "$TRIAGE"
    assert_success
    grep -Fxq "verdict=REVIEW" "$GITHUB_OUTPUT"
}

@test "LLM HTTP 500 exhaustion degrades with a warning and never fails the step on none or app-bug" {
    export MOCK_CURL_STATUS_LLM_MESSAGES="500"
    export MOCK_CURL_BODY_LLM_MESSAGES='{"type":"error","error":{"message":"overloaded"}}'

    for fmode in none app-bug; do
        export FAIL_ON="$fmode"
        : > "$GITHUB_OUTPUT"
        run bash "$TRIAGE"
        assert_success
        assert_output --partial "::warning::LLM call failed"
        grep -Fxq "verdict=REVIEW" "$GITHUB_OUTPUT"
        grep -Fxq "app-bug-count=0" "$GITHUB_OUTPUT"
    done
    [ "$(jq -r '.results[0].triage.category' "$BATS_TEST_TMPDIR/autosana-triage.json")" = "UNKNOWN" ]
    [ "$(jq -r '.results[0].triage.confidence' "$BATS_TEST_TMPDIR/autosana-triage.json")" = "0" ]
    grep -q "<!-- autosana-triage -->" "$GITHUB_STEP_SUMMARY"
}

@test "LLM curl timeout (exit 28) degrades in CI for both providers and aborts under TRIAGE_STRICT_LLM=1" {
    export MOCK_CURL_EXIT_LLM_MESSAGES="28"
    export FAIL_ON="app-bug"

    run bash "$TRIAGE"
    assert_success
    assert_output --partial "::warning::LLM call failed"
    grep -Fxq "verdict=REVIEW" "$GITHUB_OUTPUT"

    unset MOCK_CURL_EXIT_LLM_MESSAGES
    export LLM_PROVIDER="groq"
    export GROQ_API_URL="http://groq-mock.local/openai/v1"
    export MOCK_CURL_EXIT_GROQ_CHAT="28"
    : > "$GITHUB_OUTPUT"
    run bash "$TRIAGE"
    assert_success
    assert_output --partial "::warning::LLM call failed"
    grep -Fxq "verdict=REVIEW" "$GITHUB_OUTPUT"

    # When TRIAGE_STRICT_LLM=1 is set (used by evals and live smoke tests), LLM errors fail loudly
    export TRIAGE_STRICT_LLM="1"
    run bash "$TRIAGE"
    assert_failure 1
    assert_output --partial "TRIAGE_STRICT_LLM=1"
    unset TRIAGE_STRICT_LLM MOCK_CURL_EXIT_GROQ_CHAT
}
