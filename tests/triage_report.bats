#!/usr/bin/env bats

setup() {
    load 'test_helper/common-setup'
    _common_setup
    # shellcheck source=../triage/lib/report.sh
    source "$PROJECT_ROOT/triage/lib/report.sh"

    export GITHUB_API_URL="http://gh-mock.local"
    export GITHUB_REPOSITORY="myorg/myrepo"
    export GITHUB_TOKEN="ghs_test_token_value_1234567890"
    export GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/step_summary.md"
    export MOCK_CURL_CALL_LOG="$BATS_TEST_TMPDIR/curl_calls.log"
    export MOCK_CURL_URL_LOG="$BATS_TEST_TMPDIR/curl_urls.log"
    export MOCK_CURL_CAPTURE_DIR="$BATS_TEST_TMPDIR/captured"
}

@test "escape_markdown_text neutralizes raw HTML tags, pipes, links, backticks and newlines" {
    raw=$'<script>alert(1)</script> & <img src=x onerror=y> | [evil](https://bad.test) `cmd` *b* _i_\n</details><!-- marker -->'
    escaped=$(escape_markdown_text "$raw")

    # Never leaves raw < or > or unescaped pipe or newline
    [[ "$escaped" != *"<"* ]]
    [[ "$escaped" != *">"* ]]
    [[ "$escaped" != *$'\n'* ]]
    [[ "$escaped" == *"&lt;script&gt;"* ]]
    [[ "$escaped" == *"&amp;"* ]]
    [[ "$escaped" == *'\|'* ]]
    [[ "$escaped" == *'\[evil\]'* ]]
}

@test "render_triage_markdown renders verdict, table, collapsible repro steps, and escapes untrusted HTML" {
    doc='{
      "verdict": "NEEDS_ATTENTION",
      "app_bug_count": 1,
      "results": [{
        "flow_key": "run-2",
        "flow_name": "Pay <script>bad()</script> | Card",
        "status": "failed",
        "history": {"classification": "CONSISTENTLY_FAILING"},
        "triage": {
          "category": "APP_BUG",
          "confidence": 0.92,
          "summary": "Total broke",
          "probable_cause": "Null ref in <OrderView> | crash",
          "suggested_action": "Check [OrderService](http://evil)",
          "repro_steps": ["Tap <button>Pay</button>", "Observe </details><img onerror=1>"]
        }
      }]
    }'

    md=$(printf '%s' "$doc" | render_triage_markdown)
    [[ "$md" == *"<!-- autosana-triage -->"* ]]
    [[ "$md" == *"**Run verdict:** \`NEEDS_ATTENTION\` · **App bugs:** 1"* ]]
    [[ "$md" == *"| Flow | Category | Confidence | One-Line Cause | Suggested Action | History |"* ]]
    [[ "$md" == *"`CONSISTENTLY_FAILING`"* ]]
    [[ "$md" == *"<details>"* ]]
    [[ "$md" == *"<summary>Repro steps (1 failed flow(s))</summary>"* ]]

    # Untrusted HTML inside flow fields is entity-escaped, never rendered raw
    [[ "$md" != *"<script>"* ]]
    [[ "$md" != *"<OrderView>"* ]]
    [[ "$md" != *"<button>"* ]]
    [[ "$md" != *"<img"* ]]
    [[ "$md" == *"&lt;script&gt;bad()&lt;/script&gt;"* ]]
    # Only one closing </details> exists (ours, not the injected one)
    [ "$(grep -c '</details>' <<< "$md")" -eq 1 ]
}

@test "write_step_summary appends Markdown to GITHUB_STEP_SUMMARY and is a no-op when unset" {
    write_step_summary "hello summary"
    [ -f "$GITHUB_STEP_SUMMARY" ]
    grep -Fxq "hello summary" "$GITHUB_STEP_SUMMARY"

    unset GITHUB_STEP_SUMMARY
    run write_step_summary "ignored"
    assert_success
}

@test "detect_pr_number resolves PR_NUMBER, pull_request event JSON, and refs/pull" {
    export PR_NUMBER="77"
    [ "$(detect_pr_number)" = "77" ]
    unset PR_NUMBER

    pr_event="$BATS_TEST_TMPDIR/pr_event.json"
    printf '{"pull_request":{"number":123}}' > "$pr_event"
    export GITHUB_EVENT_PATH="$pr_event"
    [ "$(detect_pr_number)" = "123" ]

    export GITHUB_EVENT_PATH="$PROJECT_ROOT/tests/fixtures/github_event_push.json"
    export GITHUB_REF="refs/pull/456/merge"
    [ "$(detect_pr_number)" = "456" ]

    unset GITHUB_REF
    [ -z "$(detect_pr_number)" ]
}

@test "upsert_pr_comment creates a new comment when no marker comment exists" {
    export PR_NUMBER="19"
    export MOCK_CURL_BODY_GH_COMMENTS_LIST='[{"id":100,"body":"unrelated comment"}]'

    run upsert_pr_comment $'<!-- autosana-triage -->\n## Report'
    assert_success

    grep -Fxq "GH_COMMENTS_LIST" "$MOCK_CURL_CALL_LOG"
    grep -Fxq "GH_COMMENTS_CREATE" "$MOCK_CURL_CALL_LOG"
    ! grep -Fxq "GH_COMMENTS_UPDATE" "$MOCK_CURL_CALL_LOG"
    grep -Fxq "POST http://gh-mock.local/repos/myorg/myrepo/issues/19/comments" "$MOCK_CURL_URL_LOG"
    jq -e '.body | contains("<!-- autosana-triage -->")' "$MOCK_CURL_CAPTURE_DIR/GH_COMMENTS_CREATE.json" > /dev/null
}

@test "upsert_pr_comment updates existing comment matching <!-- autosana-triage --> marker" {
    export PR_NUMBER="19"
    export MOCK_CURL_BODY_GH_COMMENTS_LIST='[
      {"id":101,"body":"<!-- coverage-comment --> coverage"},
      {"id":4242,"body":"<!-- autosana-triage -->\nOld triage report"}
    ]'

    run upsert_pr_comment $'<!-- autosana-triage -->\nNew triage report'
    assert_success

    grep -Fxq "GH_COMMENTS_LIST" "$MOCK_CURL_CALL_LOG"
    grep -Fxq "GH_COMMENTS_UPDATE" "$MOCK_CURL_CALL_LOG"
    ! grep -Fxq "GH_COMMENTS_CREATE" "$MOCK_CURL_CALL_LOG"
    grep -Fxq "PATCH http://gh-mock.local/repos/myorg/myrepo/issues/comments/4242" "$MOCK_CURL_URL_LOG"
    jq -e '.body | contains("New triage report")' "$MOCK_CURL_CAPTURE_DIR/GH_COMMENTS_UPDATE.json" > /dev/null
}

@test "fork PR with read-only token (HTTP 403 on write) degrades to GITHUB_STEP_SUMMARY with a notice" {
    export RESULTS_PATH="$PROJECT_ROOT/tests/fixtures/triage/status_app_bug.json"
    export LLM_API_KEY="sk-ant-test-key-1234567890"
    export LLM_MODEL="test-model"
    export ANTHROPIC_API_URL="http://llm-mock.local"
    export MODE="both"
    export FAIL_ON="none"
    export PR_NUMBER="88"
    export RUNNER_TEMP="$BATS_TEST_TMPDIR"
    export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/outputs"
    export MOCK_CURL_STATUS_GH_COMMENTS_CREATE="403"

    run bash "$PROJECT_ROOT/triage/triage.sh"
    assert_success
    assert_output --partial "::notice::Token is read-only and cannot write PR comments (HTTP 403"
    assert_line "::add-mask::$GITHUB_TOKEN"
    [ "$(grep -c -F "$GITHUB_TOKEN" <<< "$output")" -eq 1 ]

    # Step summary was still written with the full report
    [ -f "$GITHUB_STEP_SUMMARY" ]
    grep -q "<!-- autosana-triage -->" "$GITHUB_STEP_SUMMARY"
    grep -q "NEEDS_ATTENTION" "$GITHUB_STEP_SUMMARY"
}

@test "fork PR with HTTP 403 on listing comments also degrades cleanly with a notice" {
    export PR_NUMBER="88"
    export MOCK_CURL_STATUS_GH_COMMENTS_LIST="403"

    run upsert_pr_comment $'<!-- autosana-triage -->\nReport'
    assert_success
    assert_output --partial "::notice::Token lacks permission to access PR comments (HTTP 403"
}

@test "mode pr-comment without PR context degrades to summary with a notice" {
    unset PR_NUMBER GITHUB_REF
    export GITHUB_EVENT_PATH="$PROJECT_ROOT/tests/fixtures/github_event_push.json"

    run upsert_pr_comment $'<!-- autosana-triage -->\nReport'
    assert_success
    assert_output --partial "::notice::No pull request context"
}

@test "GitHub API 500 or curl failure degrades with a warning without failing" {
    export PR_NUMBER="99"
    export MOCK_CURL_STATUS_GH_COMMENTS_CREATE="500"
    run upsert_pr_comment $'<!-- autosana-triage -->\nReport'
    assert_success
    assert_output --partial "::warning::GitHub API returned HTTP 500"

    unset MOCK_CURL_STATUS_GH_COMMENTS_CREATE
    export MOCK_CURL_STATUS_GH_COMMENTS_LIST="502"
    run upsert_pr_comment $'<!-- autosana-triage -->\nReport'
    assert_success
    assert_output --partial "::warning::Unexpected response listing PR comments"

    unset MOCK_CURL_STATUS_GH_COMMENTS_LIST
    export MOCK_CURL_EXIT_GH_COMMENTS_LIST="7"
    run upsert_pr_comment $'<!-- autosana-triage -->\nReport'
    assert_success
    assert_output --partial "::warning::Failed to reach GitHub API"

    unset MOCK_CURL_EXIT_GH_COMMENTS_LIST
    export MOCK_CURL_EXIT_GH_COMMENTS_CREATE="28"
    run upsert_pr_comment $'<!-- autosana-triage -->\nReport'
    assert_success
    assert_output --partial "::warning::Failed to write PR comment"
}

@test "detect_pr_number supports issue_comment event on a pull request and render handles empty repro_steps" {
    ic_event="$BATS_TEST_TMPDIR/ic_event.json"
    printf '{"issue":{"number":321,"pull_request":{"url":"https://api.github.com/repos/o/r/pulls/321"}}}' > "$ic_event"
    unset PR_NUMBER GITHUB_REF
    export GITHUB_EVENT_PATH="$ic_event"
    [ "$(detect_pr_number)" = "321" ]

    md=$(printf '{"verdict":"REVIEW","app_bug_count":0,"results":[{"flow_key":"r1","triage":{"category":"UNKNOWN","confidence":0,"probable_cause":"c","suggested_action":"a","repro_steps":[]}}]}' | render_triage_markdown)
    [[ "$md" == *"- _(none provided)_"* ]]
}
