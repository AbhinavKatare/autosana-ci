#!/usr/bin/env bats

setup() {
    load 'test_helper/common-setup'
    _common_setup
    # shellcheck source=../triage/lib/llm.sh
    source "$PROJECT_ROOT/triage/lib/llm.sh"

    export LLM_API_KEY="sk-ant-test-secret-key-9999999999"
    export LLM_MODEL="test-model-v1"
    export LLM_PROVIDER_LOWER="anthropic"
    export ANTHROPIC_API_URL="http://llm-mock.local"
    export GROQ_API_URL="http://groq-mock.local/openai/v1"
    export MOCK_CURL_CALL_LOG="$BATS_TEST_TMPDIR/curl_calls.log"
    export MOCK_CURL_URL_LOG="$BATS_TEST_TMPDIR/curl_urls.log"
    export MOCK_CURL_CAPTURE_DIR="$BATS_TEST_TMPDIR/captured"
    export MOCK_SLEEP_LOG="$BATS_TEST_TMPDIR/sleep.log"
}

# --- Anthropic provider ---

@test "call_llm (anthropic) succeeds, extracts text, sets required headers and builds JSON safely" {
    sys='System prompt with "quotes" and
newlines'
    usr='User payload with $vars, `backticks`, and {"nested": true}'

    run call_llm "$sys" "$usr"
    assert_success
    assert_output --partial '"category":"APP_BUG"'

    refute_output --partial "$LLM_API_KEY"
    refute_output --partial "System prompt with"
    refute_output --partial "msg_mock"

    jq -e --arg s "$sys" --arg u "$usr" '
      .model == "test-model-v1"
      and .system == $s
      and .messages == [{role: "user", content: $u}]
      and (.max_tokens | type) == "number"
      and (has("temperature") | not)
    ' "$MOCK_CURL_CAPTURE_DIR/LLM_MESSAGES.json" > /dev/null

    grep -Fxq "x-api-key: $LLM_API_KEY" "$MOCK_CURL_CAPTURE_DIR/LLM_MESSAGES.headers"
    grep -Fxq "anthropic-version: 2026-10-21" "$MOCK_CURL_CAPTURE_DIR/LLM_MESSAGES.headers"
    grep -Fxq "content-type: application/json" "$MOCK_CURL_CAPTURE_DIR/LLM_MESSAGES.headers"
}

@test "call_llm (anthropic) retries on 429 then succeeds" {
    export MOCK_LLM_STATUS_SEQUENCE="429,429,200"

    run call_llm "sys" "user"
    assert_success
    assert_output --partial '"category":"APP_BUG"'
    [ "$(grep -cx LLM_MESSAGES "$MOCK_CURL_CALL_LOG")" -eq 3 ]
}

@test "call_llm (anthropic) exhausts 3 retries on HTTP 500 and fails after 4 attempts" {
    export MOCK_CURL_STATUS_LLM_MESSAGES="500"
    export MOCK_CURL_BODY_LLM_MESSAGES='{"type":"error","error":{"message":"internal server error"}}'

    run call_llm "sys" "user"
    assert_failure 1
    assert_output --partial "HTTP 500 after 4 attempts"
    refute_output --partial "$LLM_API_KEY"
    [ "$(grep -cx LLM_MESSAGES "$MOCK_CURL_CALL_LOG")" -eq 4 ]
}

@test "call_llm (anthropic) does not retry non-429 4xx responses" {
    export MOCK_CURL_STATUS_LLM_MESSAGES="401"
    export MOCK_CURL_BODY_LLM_MESSAGES='{"type":"error","error":{"message":"invalid x-api-key"}}'

    run call_llm "sys" "user"
    assert_failure 1
    assert_output --partial "HTTP 401"
    [ "$(grep -cx LLM_MESSAGES "$MOCK_CURL_CALL_LOG")" -eq 1 ]
}

@test "call_llm (anthropic) fails cleanly on malformed JSON response" {
    export MOCK_CURL_BODY_LLM_MESSAGES='<html>502 Bad Gateway</html>'

    run call_llm "sys" "user"
    assert_failure 1
    assert_output --partial "malformed JSON"
    refute_output --partial "Bad Gateway"
}

@test "call_llm (anthropic) fails cleanly when response lacks a text content block or stop_reason is refusal" {
    export MOCK_CURL_BODY_LLM_MESSAGES='{"id":"msg_1","content":[]}'

    run call_llm "sys" "user"
    assert_failure 1
    assert_output --partial "did not contain a text block"

    export MOCK_CURL_BODY_LLM_MESSAGES='{"id":"msg_2","stop_reason":"refusal","stop_details":{"type":"refusal"},"content":[]}'
    run call_llm "sys" "user"
    assert_failure 1
    assert_output --partial "stop_reason=refusal"
}

@test "call_llm (anthropic) fails cleanly on curl timeout (exit 28)" {
    export MOCK_CURL_EXIT_LLM_MESSAGES="28"

    run call_llm "sys" "user"
    assert_failure 1
    assert_output --partial "curl exit 28"
    refute_output --partial "$LLM_API_KEY"
}

@test "TRIAGE_DEBUG prints payload and raw response to stderr but never prints the API key" {
    export TRIAGE_DEBUG="1"

    run call_llm "debug-sys-marker" "debug-user-marker"
    assert_success
    assert_output --partial "[TRIAGE_DEBUG]"
    assert_output --partial "debug-sys-marker"
    refute_output --partial "$LLM_API_KEY"
}

@test "TRIAGE_USAGE_FILE records input and output tokens for anthropic" {
    export TRIAGE_USAGE_FILE="$BATS_TEST_TMPDIR/usage.jsonl"

    run call_llm "sys" "user"
    assert_success
    [ "$(jq -r '.input_tokens' "$TRIAGE_USAGE_FILE")" -eq 120 ]
    [ "$(jq -r '.output_tokens' "$TRIAGE_USAGE_FILE")" -eq 45 ]
}

@test "call_llm rejects unsupported providers (openai, gemini) and missing credentials" {
    for bad in openai gemini bedrock; do
        export LLM_PROVIDER_LOWER="$bad"
        run call_llm "sys" "user"
        assert_failure 1
        assert_output --partial "unsupported llm-provider '$bad'; supported: anthropic, groq"
    done

    export LLM_PROVIDER_LOWER="groq"
    unset LLM_API_KEY
    run call_llm "sys" "user"
    assert_failure 1
    assert_output --partial "LLM_API_KEY and LLM_MODEL must be set"
}

# --- Groq provider ---

@test "call_llm (groq) succeeds, sets Bearer header, temperature 0, json_object mode, and records usage" {
    export LLM_PROVIDER_LOWER="groq"
    export LLM_API_KEY="gsk_testSecretGroqKey0123456789abcdef"
    export TRIAGE_USAGE_FILE="$BATS_TEST_TMPDIR/groq_usage.jsonl"

    sys='Groq system prompt with "quotes"'
    usr='Groq user content with $special & <tags>'

    run call_llm "$sys" "$usr"
    assert_success
    assert_output --partial '"category":"APP_BUG"'

    grep -Fxq "POST http://groq-mock.local/openai/v1/chat/completions" "$MOCK_CURL_URL_LOG"
    grep -Fxq "Authorization: Bearer $LLM_API_KEY" "$MOCK_CURL_CAPTURE_DIR/GROQ_CHAT.headers"
    grep -Fxq "Content-Type: application/json" "$MOCK_CURL_CAPTURE_DIR/GROQ_CHAT.headers"

    jq -e --arg s "$sys" --arg u "$usr" '
      .model == "test-model-v1"
      and .messages == [{role: "system", content: $s}, {role: "user", content: $u}]
      and .temperature == 0
      and (.max_completion_tokens | type) == "number"
      and .response_format == {type: "json_object"}
    ' "$MOCK_CURL_CAPTURE_DIR/GROQ_CHAT.json" > /dev/null

    [ "$(jq -r '.input_tokens' "$TRIAGE_USAGE_FILE")" -eq 110 ]
    [ "$(jq -r '.output_tokens' "$TRIAGE_USAGE_FILE")" -eq 40 ]
}

@test "groq JSON with extra prose triggers 1x retry via triage_one_flow and recovers or falls back" {
    # shellcheck source=../triage/lib/prompt.sh
    source "$PROJECT_ROOT/triage/lib/prompt.sh"
    export LLM_PROVIDER_LOWER="groq"
    export LLM_API_KEY="gsk_testSecretGroqKey0123456789abcdef"

    seq_dir="$BATS_TEST_TMPDIR/groq_seq"
    mkdir -p "$seq_dir"
    jq -n -c --arg t $'Here is the JSON:\n{"category":"INFRA","confidence":0.85,"summary":"Boot timeout","probable_cause":"Emulator hung","suggested_action":"Re-run","repro_steps":[]}' \
      '{id:"c1",choices:[{index:0,message:{role:"assistant",content:$t},finish_reason:"stop"}]}' > "$seq_dir/1.json"
    jq -n -c --arg t '{"category":"INFRA","confidence":0.85,"summary":"Boot timeout","probable_cause":"Emulator hung","suggested_action":"Re-run","repro_steps":[]}' \
      '{id:"c2",choices:[{index:0,message:{role:"assistant",content:$t},finish_reason:"stop"}]}' > "$seq_dir/2.json"

    export MOCK_GROQ_RESPONSE_SEQUENCE_DIR="$seq_dir"
    export MOCK_GROQ_RESPONSE_COUNTER_FILE="$BATS_TEST_TMPDIR/groq_counter"

    result=$(triage_one_flow '{"flow_key":"r1","status":"error","error_text":"timeout"}' "")
    [ "$(jq -r '.category' <<< "$result")" = "INFRA" ]
    [ "$(grep -cx GROQ_CHAT "$MOCK_CURL_CALL_LOG")" -eq 2 ]
}

@test "call_llm (groq) retries on 429 with exponential backoff then succeeds" {
    export LLM_PROVIDER_LOWER="groq"
    export LLM_API_KEY="gsk_testSecretGroqKey0123456789abcdef"
    export MOCK_GROQ_STATUS_SEQUENCE="429,429,200"

    run call_llm "sys" "user"
    assert_success
    assert_output --partial '"category":"APP_BUG"'
    [ "$(grep -cx GROQ_CHAT "$MOCK_CURL_CALL_LOG")" -eq 3 ]
    [ "$(sed -n '1p' "$MOCK_SLEEP_LOG")" = "2" ]
    [ "$(sed -n '2p' "$MOCK_SLEEP_LOG")" = "4" ]
}

@test "call_llm (groq) honors Retry-After header on HTTP 429" {
    export LLM_PROVIDER_LOWER="groq"
    export LLM_API_KEY="gsk_testSecretGroqKey0123456789abcdef"
    export MOCK_GROQ_STATUS_SEQUENCE="429,200"
    export MOCK_GROQ_RETRY_AFTER="7"

    run call_llm "sys" "user"
    assert_success
    [ "$(grep -cx GROQ_CHAT "$MOCK_CURL_CALL_LOG")" -eq 2 ]
    [ "$(head -n 1 "$MOCK_SLEEP_LOG")" = "7" ]
}

@test "call_llm (groq) exhausts 3 retries on HTTP 500 and fails after 4 attempts" {
    export LLM_PROVIDER_LOWER="groq"
    export LLM_API_KEY="gsk_testSecretGroqKey0123456789abcdef"
    export MOCK_CURL_STATUS_GROQ_CHAT="500"
    export MOCK_CURL_BODY_GROQ_CHAT='{"error":{"type":"server_error","message":"internal error"}}'

    run call_llm "sys" "user"
    assert_failure 1
    assert_output --partial "HTTP 500 after 4 attempts"
    refute_output --partial "$LLM_API_KEY"
    [ "$(grep -cx GROQ_CHAT "$MOCK_CURL_CALL_LOG")" -eq 4 ]
}

@test "call_llm (groq) fails cleanly on malformed JSON" {
    export LLM_PROVIDER_LOWER="groq"
    export LLM_API_KEY="gsk_testSecretGroqKey0123456789abcdef"
    export MOCK_CURL_BODY_GROQ_CHAT='not-json-at-all'

    run call_llm "sys" "user"
    assert_failure 1
    assert_output --partial "malformed JSON"
}

@test "call_llm (groq) fails cleanly on empty choices" {
    export LLM_PROVIDER_LOWER="groq"
    export LLM_API_KEY="gsk_testSecretGroqKey0123456789abcdef"
    export MOCK_CURL_BODY_GROQ_CHAT='{"id":"c1","choices":[]}'

    run call_llm "sys" "user"
    assert_failure 1
    assert_output --partial "empty choices"
}

@test "call_llm (groq) treats finish_reason length as an invalid truncated response" {
    export LLM_PROVIDER_LOWER="groq"
    export LLM_API_KEY="gsk_testSecretGroqKey0123456789abcdef"
    export MOCK_CURL_BODY_GROQ_CHAT='{"id":"c1","choices":[{"index":0,"message":{"role":"assistant","content":"{\"category\":"},"finish_reason":"length"}]}'

    run call_llm "sys" "user"
    assert_failure 1
    assert_output --partial "finish_reason=length"
}

@test "call_llm (groq) fails cleanly on curl timeout (exit 28)" {
    export LLM_PROVIDER_LOWER="groq"
    export LLM_API_KEY="gsk_testSecretGroqKey0123456789abcdef"
    export MOCK_CURL_EXIT_GROQ_CHAT="28"

    run call_llm "sys" "user"
    assert_failure 1
    assert_output --partial "curl exit 28"
    refute_output --partial "$LLM_API_KEY"
}

@test "groq API key never appears in logs (including TRIAGE_DEBUG=1) or outgoing payload body" {
    export RESULTS_PATH="$BATS_TEST_TMPDIR/groq_secret_status.json"
    leaked_groq="gsk_leakedFlowSecretKey9876543210abcdef"
    jq -n --arg s "$leaked_groq" '{
      is_complete: true,
      run_groups: [{name: "S", status: "failed", runs: [{id: "r1", name: "F", status: "failed", summary: ("Error with key " + $s)}]}]
    }' > "$RESULTS_PATH"

    export LLM_PROVIDER="groq"
    export LLM_API_KEY="gsk_callerAuthSecretKey0123456789abcdef"
    export LLM_MODEL="user-supplied-groq-model"
    export MODE="summary"
    export FAIL_ON="none"
    export RUNNER_TEMP="$BATS_TEST_TMPDIR"
    export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/outputs"
    export TRIAGE_DEBUG="1"

    run bash "$PROJECT_ROOT/triage/triage.sh"
    assert_success

    # Caller key is masked once via ::add-mask:: and never printed in TRIAGE_DEBUG output or request body
    assert_line "::add-mask::$LLM_API_KEY"
    [ "$(grep -c -F "$LLM_API_KEY" <<< "$output")" -eq 1 ]
    refute_output --partial "$leaked_groq"

    captured="$MOCK_CURL_CAPTURE_DIR/GROQ_CHAT.json"
    [ -f "$captured" ]
    run grep -F -e "$LLM_API_KEY" -e "$leaked_groq" "$captured"
    assert_failure
    grep -q '\[REDACTED\]' "$captured"
}
