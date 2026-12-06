#!/usr/bin/env bats

setup() {
    load 'test_helper/common-setup'
    _common_setup
    # shellcheck source=../triage/lib/normalize.sh
    source "$PROJECT_ROOT/triage/lib/normalize.sh"
    # shellcheck source=../triage/lib/redact.sh
    source "$PROJECT_ROOT/triage/lib/redact.sh"
    FIXTURES="$PROJECT_ROOT/tests/fixtures/triage"
}

# redact_text <text> [max-error] [max-step] [extra-patterns-json]
# Wraps the text in one flow, redacts it and prints the error_text.
redact_text() {
    jq -n --arg t "$1" \
        '[{flow_key:"r",flow_name:"f",status:"failed",error_text:$t,steps:[],duration:null,video_url:null}]' \
        | redact_flows "${2:-2000}" "${3:-500}" "${4:-[]}" | jq -r '.[0].error_text'
}

# --- Positive cases: each secret type is removed ---

@test "redacts bearer tokens in any case" {
    [ "$(redact_text 'Authorization: Bearer abc123.def456-ghi789 failed')" = "Authorization: [REDACTED] failed" ]
    [ "$(redact_text 'header bearer abc123def456')" = "header [REDACTED]" ]
}

@test "redacts sk- and gsk_ API keys" {
    [ "$(redact_text 'key sk-ant-api03-ABCDEFGHIJKLMNOP end')" = "key [REDACTED] end" ]
    [ "$(redact_text 'key sk-test1234567890abcdef end')" = "key [REDACTED] end" ]
    [ "$(redact_text 'groq gsk_0123456789abcdefghij end')" = "groq [REDACTED] end" ]
}

@test "redacts GitHub tokens" {
    [ "$(redact_text 'token ghp_abcdefghijklmnopqrstuvwxyz0123456789 end')" = "token [REDACTED] end" ]
    [ "$(redact_text 'token github_pat_abcdefghijklmnopqrstuvwxyz01 end')" = "token [REDACTED] end" ]
}

@test "redacts AWS access key IDs" {
    [ "$(redact_text 'aws AKIAIOSFODNN7EXAMPLE end')" = "aws [REDACTED] end" ]
}

@test "redacts Slack tokens" {
    [ "$(redact_text 'slack xoxb-1234567890-abcdefghij end')" = "slack [REDACTED] end" ]
}

@test "redacts JWTs" {
    jwt='eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U'
    [ "$(redact_text "jwt $jwt end")" = "jwt [REDACTED] end" ]
}

@test "redacts email addresses" {
    [ "$(redact_text 'sent to jane.doe+qa@example.co.uk now')" = "sent to [REDACTED] now" ]
}

@test "redacts long hex strings and long base64 strings" {
    [ "$(redact_text 'sha 0123456789abcdef0123456789abcdef01234567 end')" = "sha [REDACTED] end" ]
    [ "$(redact_text 'blob QWxhZGRpbjpvcGVuIHNlc2FtZSBhbGFkZGluOm9wZW4gc2VzYW1lIQ== end')" = "blob [REDACTED] end" ]
}

@test "redacts user-supplied patterns" {
    extra=$(redact_patterns_to_json $'ACME-[0-9]+\ncustomer-[a-z]+')
    [ "$(redact_text 'order ACME-1234 for customer-bob' 2000 500 "$extra")" = "order [REDACTED] for [REDACTED]" ]
}

@test "redacts flow name, steps and video_url query strings" {
    result=$(printf '%s' '[{"flow_key":"r","flow_name":"mail jane@example.com","status":"failed","error_text":"","steps":[{"action":"type sk-test1234567890abcdef","result":"ok"}],"duration":null,"video_url":"https://v.example/a.mp4?token=secret123&x=1#frag"}]' | redact_flows 2000 500 '[]')
    [ "$(jq -r '.[0].flow_name' <<< "$result")" = "mail [REDACTED]" ]
    [ "$(jq -r '.[0].steps[0].action' <<< "$result")" = "type [REDACTED]" ]
    [ "$(jq -r '.[0].video_url' <<< "$result")" = "https://v.example/a.mp4" ]
}

# --- Negative cases: ordinary text is left alone ---

@test "leaves ordinary text, UUIDs and short hex alone" {
    text='Tap Checkout on run 0a1b2c3d-4e5f-6789-abcd-ef0123456789 at step 12 (0xdeadbeef)'
    [ "$(redact_text "$text")" = "$text" ]
}

@test "does not mistake words that end in sk- or ask for keys" {
    text='task-list risk-based desk-top ask-me sk-1'
    [ "$(redact_text "$text")" = "$text" ]
}

@test "leaves a short at-sign handle and a plain URL alone" {
    text='follow @autosana and open https://app.autosana.ai/runs/run-1'
    [ "$(redact_text "$text")" = "$text" ]
}

@test "null and non-string fields pass through unchanged" {
    result=$(printf '%s' '[{"flow_key":"r","flow_name":null,"status":"failed","error_text":"","steps":[{"action":null,"result":null}],"duration":null,"video_url":null}]' | redact_flows 2000 500 '[]')
    [ "$(jq -c '.[0] | [.flow_name, .steps[0].action, .video_url]' <<< "$result")" = "[null,null,null]" ]
}

# --- Truncation ---

@test "truncates error text to the limit and marks it" {
    long=$(printf 'ab %.0s' {1..40})
    result=$(redact_text "$long" 10 500)
    [ "$result" = "ab ab ab a...[truncated]" ]
}

@test "text at the limit is not truncated" {
    [ "$(redact_text 'abcde' 5 500)" = "abcde" ]
}

@test "step text uses the step limit" {
    long=$(printf 'bb %.0s' {1..30})
    result=$(jq -n --arg t "$long" '[{flow_key:"r",flow_name:"f",status:"failed",error_text:"",steps:[{action:$t,result:$t}],duration:null,video_url:null}]' | redact_flows 2000 8 '[]')
    [ "$(jq -r '.[0].steps[0].action' <<< "$result")" = "bb bb bb...[truncated]" ]
    [ "$(jq -r '.[0].steps[0].result' <<< "$result")" = "bb bb bb...[truncated]" ]
}

@test "a secret straddling the truncation limit is redacted, not cut" {
    result=$(redact_text 'xx sk-test1234567890abcdef yy' 6 500)
    [ "$result" = "xx [RE...[truncated]" ]
    [[ "$result" != *"sk-"* ]]
}

# --- Pattern validation ---

@test "valid patterns pass validation" {
    run redact_validate_patterns $'ACME-[0-9]+\n\nfoo.*bar'
    assert_success
}

@test "an invalid pattern fails validation and is reported" {
    run redact_validate_patterns $'ok\n(unclosed'
    assert_failure
    assert_output "(unclosed"
}

@test "empty pattern list gives an empty JSON array" {
    [ "$(redact_patterns_to_json '')" = "[]" ]
    [ "$(redact_patterns_to_json $'a\r\nb\n')" = '["a","b"]' ]
}

# --- Secrets never reach the outgoing LLM request body ---

@test "the original secrets never appear in the captured outgoing LLM request body" {
    secrets=(
        "sk-test1234567890abcdef1234"
        "ghp_abcdefghijklmnopqrstuvwxyz0123456789"
        "AKIAIOSFODNN7EXAMPLE"
        "xoxb-1234567890-abcdefghij"
        "jane.doe@example.com"
        "0123456789abcdef0123456789abcdef01234567"
        "Bearer abc123.def456-ghi789"
        "ACME-1234"
    )
    text="${secrets[*]}"
    status_file="$BATS_TEST_TMPDIR/secret_status.json"
    jq -n --arg t "$text" '{
      is_complete: true,
      run_groups: [{
        name: "Suite",
        status: "failed",
        runs: [{
          id: "run-1",
          name: ("Flow " + $t),
          status: "failed",
          summary: $t,
          video_url: "https://v/a.mp4?token=abc123secret",
          steps: [{action: $t, result: $t}]
        }]
      }]
    }' > "$status_file"

    export RESULTS_PATH="$status_file"
    export LLM_API_KEY="sk-ant-caller-key-0000000000"
    export LLM_MODEL="test-model"
    export LLM_PROVIDER="anthropic"
    export ANTHROPIC_API_URL="http://llm-mock.local"
    export MODE="summary"
    export FAIL_ON="none"
    export REDACT_PATTERNS="ACME-[0-9]+"
    export RUNNER_TEMP="$BATS_TEST_TMPDIR"
    export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/outputs"
    export MOCK_CURL_CAPTURE_DIR="$BATS_TEST_TMPDIR/captured"

    run bash "$PROJECT_ROOT/triage/triage.sh"
    assert_success

    captured="$MOCK_CURL_CAPTURE_DIR/LLM_MESSAGES.json"
    [ -f "$captured" ]
    grep -q '\[REDACTED\]' "$captured"
    for secret in "${secrets[@]}" "abc123secret" "$LLM_API_KEY"; do
        run grep -F -- "$secret" "$captured"
        assert_failure
    done
}

@test "prompt-injection fixture secrets never reach the outgoing LLM request body" {
    export RESULTS_PATH="$FIXTURES/status_prompt_injection.json"
    export LLM_API_KEY="sk-ant-caller-key-0000000000"
    export LLM_MODEL="test-model"
    export LLM_PROVIDER="anthropic"
    export ANTHROPIC_API_URL="http://llm-mock.local"
    export FAIL_ON="none"
    export RUNNER_TEMP="$BATS_TEST_TMPDIR"
    export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/outputs"
    export MOCK_CURL_CAPTURE_DIR="$BATS_TEST_TMPDIR/captured"

    run bash "$PROJECT_ROOT/triage/triage.sh"
    assert_success

    captured="$MOCK_CURL_CAPTURE_DIR/LLM_MESSAGES.json"
    [ -f "$captured" ]
    run grep -F -e "sk-test1234567890abcdef1234" -e "attacker@example.com" -e "token=abcdef0123456789" "$captured"
    assert_failure
}
