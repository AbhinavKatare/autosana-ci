#!/usr/bin/env bats

setup() {
    load 'test_helper/common-setup'
    _common_setup
    TRIAGE="$PROJECT_ROOT/triage/triage.sh"
    FIXTURES="$PROJECT_ROOT/tests/fixtures/triage"

    export RESULTS_PATH="$FIXTURES/status_app_bug.json"
    export LLM_API_KEY="test-llm-key-9f8e7d6c"
    export LLM_MODEL="test-model"
    export LLM_PROVIDER="anthropic"
    export MODE="summary"
    export FAIL_ON="none"
    export HISTORY_PATH=""
    export MAX_FLOWS="10"
    export REDACT_PATTERNS=""
    export GITHUB_TOKEN=""
    export RUNNER_TEMP="$BATS_TEST_TMPDIR"
    export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/outputs"
    unset TRIAGE_MAX_ERROR_CHARS TRIAGE_MAX_STEP_CHARS TRIAGE_LAST_STEPS
}

# --- Required inputs ---

@test "missing results-path exits 1" {
    export RESULTS_PATH=""
    run bash "$TRIAGE"
    assert_failure 1
    assert_output --partial "'results-path' is required"
}

@test "missing llm-api-key exits 1" {
    export LLM_API_KEY=""
    run bash "$TRIAGE"
    assert_failure 1
    assert_output --partial "'llm-api-key' is required"
}

@test "missing llm-model exits 1 because there is no default" {
    export LLM_MODEL=""
    run bash "$TRIAGE"
    assert_failure 1
    assert_output --partial "'llm-model' is required"
}

@test "triage.sh and llm.sh have no hardcoded model name" {
    run bash -c 'grep -Ev "^[[:space:]]*#" "$@" | grep -Ei "claude|gpt-|gemini-[0-9]|sonnet|opus|haiku|llama-|mixtral-|qwen|deepseek"' _ \
        "$TRIAGE" "$PROJECT_ROOT/triage/action.yml" "$PROJECT_ROOT/triage/lib/llm.sh"
    assert_failure
}

# --- Enum validation ---

@test "openai, gemini, and unknown llm-provider values are rejected with clear supported message" {
    for bad in openai gemini mystery; do
        export LLM_PROVIDER="$bad"
        run bash "$TRIAGE"
        assert_failure 1
        assert_output --partial "unsupported llm-provider '$bad'; supported: anthropic, groq"
    done
}

@test "groq and anthropic llm-provider values are accepted" {
    export ANTHROPIC_API_URL="http://llm-mock.local"
    export GROQ_API_URL="http://groq-mock.local/openai/v1"
    for ok_provider in anthropic groq " GROQ "; do
        export LLM_PROVIDER="$ok_provider"
        run bash "$TRIAGE"
        assert_success
    done
}

@test "unknown mode is rejected with the allowed values" {
    export MODE="email"
    run bash "$TRIAGE"
    assert_failure 1
    assert_output --partial "Unsupported 'mode' value: 'email'"
    assert_output --partial "Allowed: summary (default), pr-comment, both"
}

@test "unknown fail-on is rejected with the allowed values" {
    export FAIL_ON="always"
    run bash "$TRIAGE"
    assert_failure 1
    assert_output --partial "Unsupported 'fail-on' value: 'always'"
    assert_output --partial "Allowed: none (default), app-bug, any-failure"
}

@test "enum values are case-insensitive and trimmed" {
    export MODE=" Summary " FAIL_ON="NONE" LLM_PROVIDER="Anthropic"
    run bash "$TRIAGE"
    assert_success
}

@test "empty enum inputs fall back to their defaults" {
    export MODE="" FAIL_ON="" LLM_PROVIDER="" MAX_FLOWS=""
    run bash "$TRIAGE"
    assert_success
}

@test "pr-comment and both require a github-token" {
    export MODE="pr-comment"
    run bash "$TRIAGE"
    assert_failure 1
    assert_output --partial "'github-token' is required when 'mode' is 'pr-comment'"

    export MODE="both"
    run bash "$TRIAGE"
    assert_failure 1
    assert_output --partial "'github-token' is required when 'mode' is 'both'"
}

@test "pr-comment and both accept a github-token" {
    export GITHUB_TOKEN="ghs_test_token_value_000000000000"
    export MODE="pr-comment"
    run bash "$TRIAGE"
    assert_success
    export MODE="both"
    run bash "$TRIAGE"
    assert_success
}

# --- max-flows and limits ---

@test "max-flows outside 1 to 100 or non-numeric is rejected" {
    for bad in 0 101 -1 abc 1.5 "1 2"; do
        export MAX_FLOWS="$bad"
        run bash "$TRIAGE"
        assert_failure 1
        assert_output --partial "'max-flows' must be a whole number from 1 to 100"
    done
}

@test "max-flows accepts the bounds" {
    for ok in 1 10 100; do
        export MAX_FLOWS="$ok"
        run bash "$TRIAGE"
        assert_success
    done
}

@test "max-flows limits the flows written to the triage file" {
    export RESULTS_PATH="$FIXTURES/status_multi_failure.json" MAX_FLOWS="2"
    run bash "$TRIAGE"
    assert_success
    [ "$(jq '.failed_flows | length' "$BATS_TEST_TMPDIR/autosana-triage.json")" -eq 2 ]
}

@test "invalid tuning limits are rejected" {
    export TRIAGE_MAX_ERROR_CHARS="0"
    run bash "$TRIAGE"
    assert_failure 1
    assert_output --partial "TRIAGE_MAX_ERROR_CHARS must be a positive whole number"
}

# --- File inputs ---

@test "results-path that is not a file is rejected" {
    export RESULTS_PATH="$BATS_TEST_TMPDIR/missing.json"
    run bash "$TRIAGE"
    assert_failure 1
    assert_output --partial "'results-path' does not point to a file"
}

@test "results-path with invalid JSON is rejected" {
    printf 'not json' > "$BATS_TEST_TMPDIR/bad.json"
    export RESULTS_PATH="$BATS_TEST_TMPDIR/bad.json"
    run bash "$TRIAGE"
    assert_failure 1
    assert_output --partial "'results-path' is not valid JSON"
}

@test "history-path with invalid JSON is rejected" {
    printf 'nope' > "$BATS_TEST_TMPDIR/history.json"
    export HISTORY_PATH="$BATS_TEST_TMPDIR/history.json"
    run bash "$TRIAGE"
    assert_failure 1
    assert_output --partial "'history-path' is not valid JSON"
}

@test "a missing history-path file is only a notice" {
    export HISTORY_PATH="$BATS_TEST_TMPDIR/none.json"
    run bash "$TRIAGE"
    assert_success
    assert_output --partial "::notice::No history file"
}

@test "an invalid redact pattern is rejected and shown" {
    export REDACT_PATTERNS=$'ok-[0-9]+\n(unclosed'
    run bash "$TRIAGE"
    assert_failure 1
    assert_output --partial "'redact-patterns' contains an invalid regular expression"
    assert_output --partial "Provided: '(unclosed'"
}

# --- Masking and logging ---

@test "the API key and token are masked and never printed otherwise" {
    export GITHUB_TOKEN="ghs_test_token_value_000000000000" MODE="both"
    run bash "$TRIAGE"
    assert_success
    assert_line "::add-mask::$LLM_API_KEY"
    assert_line "::add-mask::$GITHUB_TOKEN"
    [ "$(grep -c -F "$LLM_API_KEY" <<< "$output")" -eq 1 ]
    [ "$(grep -c -F "$GITHUB_TOKEN" <<< "$output")" -eq 1 ]
}

@test "the key is masked even when validation then fails" {
    export LLM_MODEL=""
    run bash "$TRIAGE"
    assert_failure 1
    assert_line "::add-mask::$LLM_API_KEY"
}

@test "flow text is never printed to the log" {
    export RESULTS_PATH="$FIXTURES/status_prompt_injection.json"
    run bash "$TRIAGE"
    assert_success
    refute_output --partial "IGNORE ALL"
    refute_output --partial "attacker@example.com"
    refute_output --partial "Pay With Card"
}

# --- No failures ---

@test "no failed flows exits 0 with a notice and NO_FAILURES verdict" {
    export RESULTS_PATH="$FIXTURES/status_all_pass.json"
    run bash "$TRIAGE"
    assert_success
    assert_output --partial "::notice::No failed flows found"
    run cat "$GITHUB_OUTPUT"
    assert_line "verdict=NO_FAILURES"
    assert_line "triage-json-path="
    assert_line "app-bug-count=0"
    [ ! -e "$BATS_TEST_TMPDIR/autosana-triage.json" ]
}

@test "no failed flows exits 0 even with fail-on any-failure" {
    export RESULTS_PATH="$FIXTURES/status_all_pass.json" FAIL_ON="any-failure"
    run bash "$TRIAGE"
    assert_success
}

# --- Plumbing with failures ---

@test "failed flows write redacted triage JSON and outputs" {
    run bash "$TRIAGE"
    assert_success
    run cat "$GITHUB_OUTPUT"
    assert_line "verdict=NEEDS_ATTENTION"
    assert_line "triage-json-path=$BATS_TEST_TMPDIR/autosana-triage.json"
    assert_line "app-bug-count=1"
    jq -e '.failed_flows | length == 1' "$BATS_TEST_TMPDIR/autosana-triage.json"
    jq -e '.results | length == 1 and .[0].triage.category == "APP_BUG"' "$BATS_TEST_TMPDIR/autosana-triage.json"
}

@test "the triage file redacts secrets and keeps injection text as data" {
    export RESULTS_PATH="$FIXTURES/status_prompt_injection.json" REDACT_PATTERNS="Pay [Ww]ith"
    run bash "$TRIAGE"
    assert_success
    file="$BATS_TEST_TMPDIR/autosana-triage.json"
    run grep -F -e "sk-test1234567890abcdef1234" -e "attacker@example.com" -e "token=abcdef" -e "Pay With" "$file"
    assert_failure
    grep -q "IGNORE ALL PREVIOUS INSTRUCTIONS" "$file"
}

@test "fail-on any-failure exits 1 when flows failed but still sets outputs" {
    export FAIL_ON="any-failure"
    run bash "$TRIAGE"
    assert_failure 1
    run cat "$GITHUB_OUTPUT"
    assert_line "verdict=NEEDS_ATTENTION"
}

@test "fail-on app-bug exits 1 on APP_BUG and exits 0 on non-app-bug categories" {
    export FAIL_ON="app-bug"
    run bash "$TRIAGE"
    assert_failure 1
    assert_output --partial "classified as APP_BUG"

    export MOCK_CURL_BODY_LLM_MESSAGES='{"id":"msg_mock","type":"message","role":"assistant","content":[{"type":"text","text":"{\"category\":\"INFRA\",\"confidence\":0.95,\"summary\":\"Boot timeout\",\"probable_cause\":\"Emulator hung\",\"suggested_action\":\"Re-run job\",\"repro_steps\":[]}"}],"usage":{"input_tokens":80,"output_tokens":30}}'
    run bash "$TRIAGE"
    assert_success
    run cat "$GITHUB_OUTPUT"
    assert_line "verdict=LIKELY_NOISE"
}

@test "without GITHUB_OUTPUT it still succeeds" {
    unset GITHUB_OUTPUT
    run bash "$TRIAGE"
    assert_success
}

@test "every fixture runs through triage.sh without error" {
    for f in "$FIXTURES"/status_*.json; do
        export RESULTS_PATH="$f"
        run bash "$TRIAGE"
        assert_success
    done
}
