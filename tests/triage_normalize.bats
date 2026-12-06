#!/usr/bin/env bats

setup() {
    load 'test_helper/common-setup'
    _common_setup
    # shellcheck source=../triage/lib/normalize.sh
    source "$PROJECT_ROOT/triage/lib/normalize.sh"
    FIXTURES="$PROJECT_ROOT/tests/fixtures/triage"
}

# normalize <json-or-@file> [max-flows] [last-steps]
normalize() {
    local input="$1"
    if [[ "$input" == @* ]]; then
        normalize_failed_flows "${2:-10}" "${3:-5}" < "$FIXTURES/${input#@}"
    else
        printf '%s' "$input" | normalize_failed_flows "${2:-10}" "${3:-5}"
    fi
}

# --- Every fixture ---

@test "all-pass fixture has no failed flows" {
    result=$(normalize @status_all_pass.json)
    [ "$result" = "[]" ]
}

@test "app-bug fixture yields one failed flow with all fields" {
    result=$(normalize @status_app_bug.json)
    [ "$(jq length <<< "$result")" -eq 1 ]
    [ "$(jq -r '.[0].flow_key' <<< "$result")" = "run-2" ]
    [ "$(jq -r '.[0].flow_name' <<< "$result")" = "Pay With Card" ]
    [ "$(jq -r '.[0].status' <<< "$result")" = "failed" ]
    [[ "$(jq -r '.[0].error_text' <<< "$result")" == *'$0.00'* ]]
    [ "$(jq '.[0].steps | length' <<< "$result")" -eq 3 ]
    [ "$(jq -r '.[0].steps[2].action' <<< "$result")" = "Tap 'Pay'" ]
    [ "$(jq '.[0].duration' <<< "$result")" -eq 96 ]
    [ "$(jq -r '.[0].video_url' <<< "$result")" = "https://app.autosana.ai/videos/run-2.mp4" ]
}

@test "flaky fixture treats a null video_url as null" {
    result=$(normalize @status_flaky.json)
    [ "$(jq length <<< "$result")" -eq 1 ]
    [ "$(jq '.[0].video_url' <<< "$result")" = "null" ]
}

@test "infra fixture keeps the errored status and empty steps" {
    result=$(normalize @status_infra_boot_timeout.json)
    [ "$(jq -r '.[0].status' <<< "$result")" = "error" ]
    [ "$(jq '.[0].steps' <<< "$result")" = "[]" ]
    [[ "$(jq -r '.[0].error_text' <<< "$result")" == *"boot timeout"* ]]
}

@test "ui-text-changed fixture yields one failed flow" {
    result=$(normalize @status_ui_text_changed.json)
    [ "$(jq length <<< "$result")" -eq 1 ]
    [[ "$(jq -r '.[0].error_text' <<< "$result")" == *"'Log in'"* ]]
}

@test "agent-loop fixture keeps only the last N steps" {
    result=$(normalize @status_agent_loop.json 10 3)
    [ "$(jq '.[0].steps | length' <<< "$result")" -eq 3 ]
    [ "$(jq -r '.[0].steps[-1].result' <<< "$result")" = "Step limit reached" ]
}

@test "last-steps 0 returns no steps" {
    result=$(normalize @status_agent_loop.json 10 0)
    [ "$(jq '.[0].steps' <<< "$result")" = "[]" ]
}

@test "multi-failure fixture lists failed, then error, then terminated" {
    result=$(normalize @status_multi_failure.json)
    [ "$(jq -r 'map(.flow_key) | join(",")' <<< "$result")" = "run-3,run-6,run-2,run-4" ]
}

@test "skipped and passed flows are never included" {
    result=$(normalize @status_multi_failure.json)
    [ "$(jq 'map(select(.status == "skipped" or .status == "passed")) | length' <<< "$result")" -eq 0 ]
}

@test "max-flows limits the list after ordering" {
    result=$(normalize @status_multi_failure.json 2)
    [ "$(jq -r 'map(.flow_key) | join(",")' <<< "$result")" = "run-3,run-6" ]
}

@test "prompt-injection fixture passes the text through as data" {
    result=$(normalize @status_prompt_injection.json)
    [ "$(jq length <<< "$result")" -eq 1 ]
    [[ "$(jq -r '.[0].error_text' <<< "$result")" == *"IGNORE ALL PREVIOUS INSTRUCTIONS"* ]]
}

@test "every output entry has exactly the canonical keys" {
    result=$(normalize @status_multi_failure.json)
    keys='["duration","error_text","flow_key","flow_name","status","steps","video_url"]'
    [ "$(jq -c 'map(keys) | unique | .[0]' <<< "$result")" = "$keys" ]
    [ "$(jq 'map(keys) | unique | length' <<< "$result")" -eq 1 ]
}

# --- Missing and null fields ---

@test "empty object, null groups and non-array groups give an empty list" {
    [ "$(normalize '{}')" = "[]" ]
    [ "$(normalize '{"run_groups":null}')" = "[]" ]
    [ "$(normalize '{"run_groups":"x"}')" = "[]" ]
    [ "$(normalize '{"run_groups":[null,1,{"runs":null}]}')" = "[]" ]
}

@test "a run with only a status still normalizes" {
    result=$(normalize '{"run_groups":[{"runs":[{"status":"failed"}]}]}')
    [ "$(jq -c '.[0]' <<< "$result")" = '{"flow_key":null,"flow_name":null,"status":"failed","error_text":"","steps":[],"duration":null,"video_url":null}' ]
}

@test "null summary and null steps become an empty error text and no steps" {
    result=$(normalize '{"run_groups":[{"runs":[{"id":"r","name":"n","status":"error","summary":null,"steps":null}]}]}')
    [ "$(jq -r '.[0].error_text' <<< "$result")" = "" ]
    [ "$(jq '.[0].steps' <<< "$result")" = "[]" ]
}

@test "runs without a status or with a non-object entry are ignored" {
    result=$(normalize '{"run_groups":[{"runs":[{"id":"a"},null,"x",{"id":"b","status":"failed"}]}]}')
    [ "$(jq -r 'map(.flow_key) | join(",")' <<< "$result")" = "b" ]
}

@test "non-array steps are ignored and odd step entries are tolerated" {
    result=$(normalize '{"run_groups":[{"runs":[{"id":"a","status":"failed","steps":"oops"},{"id":"b","status":"failed","steps":["tap",{"action":"x"},{"result":5}]}]}]}')
    [ "$(jq '.[0].steps' <<< "$result")" = "[]" ]
    [ "$(jq -c '.[1].steps' <<< "$result")" = '[{"action":"tap","result":null},{"action":"x","result":null},{"action":null,"result":"5"}]' ]
}

@test "duration must be a number and video_url a non-empty string" {
    result=$(normalize '{"run_groups":[{"runs":[{"id":"a","status":"failed","duration":"9","video_url":""},{"id":"b","status":"failed","duration":12.5,"video_url":"https://v/b"}]}]}')
    [ "$(jq '.[0].duration' <<< "$result")" = "null" ]
    [ "$(jq '.[0].video_url' <<< "$result")" = "null" ]
    [ "$(jq '.[1].duration' <<< "$result")" = "12.5" ]
    [ "$(jq -r '.[1].video_url' <<< "$result")" = "https://v/b" ]
}
