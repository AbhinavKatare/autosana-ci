#!/usr/bin/env bats

setup() {
    load 'test_helper/common-setup'
    _common_setup
    # shellcheck source=../triage/lib/report.sh
    source "$PROJECT_ROOT/triage/lib/report.sh"

    export GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/step_summary.md"
}

@test "escape_markdown_text neutralizes raw HTML tags, pipes, links, backticks and newlines" {
    raw=$'<script>alert(1)</script> & <img src=x onerror=y> | [evil](https://bad.test) `cmd` *b* _i_\n</details><!-- marker -->'
    escaped=$(escape_markdown_text "$raw")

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
    [[ "$md" == *"**Run verdict:** \`NEEDS_ATTENTION\` · **App bugs:** 1"* ]]
    [[ "$md" == *"| Flow | Category | Confidence | One-Line Cause | Suggested Action |"* ]]
    [[ "$md" == *"<details>"* ]]
    [[ "$md" == *"<summary>Repro steps (1 failed flow(s))</summary>"* ]]

    [[ "$md" != *"<script>"* ]]
    [[ "$md" != *"<OrderView>"* ]]
    [[ "$md" != *"<button>"* ]]
    [[ "$md" != *"<img"* ]]
    [[ "$md" == *"&lt;script&gt;bad()&lt;/script&gt;"* ]]
    [ "$(grep -c '</details>' <<< "$md")" -eq 1 ]
}

@test "render_triage_markdown handles empty repro_steps and empty results" {
    md=$(printf '{"verdict":"REVIEW","app_bug_count":0,"results":[{"flow_key":"r1","triage":{"category":"UNKNOWN","confidence":0,"probable_cause":"c","suggested_action":"a","repro_steps":[]}}]}' | render_triage_markdown)
    [[ "$md" == *"- _(none provided)_"* ]]

    empty_md=$(printf '{"verdict":"NO_FAILURES","app_bug_count":0,"results":[]}' | render_triage_markdown)
    [[ "$empty_md" == *"_No failed flows found._"* ]]
}

@test "write_step_summary appends Markdown to GITHUB_STEP_SUMMARY and is a no-op when unset" {
    write_step_summary "hello summary"
    [ -f "$GITHUB_STEP_SUMMARY" ]
    grep -Fxq "hello summary" "$GITHUB_STEP_SUMMARY"

    unset GITHUB_STEP_SUMMARY
    run write_step_summary "ignored"
    assert_success
}
