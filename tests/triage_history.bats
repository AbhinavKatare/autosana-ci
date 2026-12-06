#!/usr/bin/env bats

setup() {
    load 'test_helper/common-setup'
    _common_setup
    # shellcheck source=../triage/lib/history.sh
    source "$PROJECT_ROOT/triage/lib/history.sh"
}

# Build a synthetic history JSON array from a comma-separated sequence of pass/fail
# outcomes for flow "f1" (empty string -> []).
_make_history() {
    local seq="$1"
    if [ -z "$seq" ]; then
        printf '[]'
        return 0
    fi
    printf '%s' "$seq" | jq -R -c '
      split(",")
      | to_entries
      | map({
          batch_id: ("batch-" + ((.key + 1) | tostring)),
          sha: ("sha-" + ((.key + 1) | tostring)),
          branch: "main",
          flows: {f1: .value}
        })
    '
}

@test "table-driven history metrics and classifications across empty, short and oscillating histories" {
    # Columns: sequence | total | rate | flips | consec | classification
    local cases=(
        "|0|0|0|0|STABLE"
        "pass|1|0|0|0|STABLE"
        "pass,pass|2|0|0|0|STABLE"
        "pass,pass,pass|3|0|0|0|STABLE"
        "fail|1|1|0|1|NEWLY_FAILING"
        "pass,fail|2|0.5|1|1|NEWLY_FAILING"
        "pass,pass,pass,fail|4|0.25|1|1|NEWLY_FAILING"
        "pass,pass,fail,fail|4|0.5|1|2|NEWLY_FAILING"
        "fail,fail|2|1|0|2|CONSISTENTLY_FAILING"
        "fail,fail,fail|3|1|0|3|CONSISTENTLY_FAILING"
        "pass,pass,fail,fail,fail|5|0.6|1|3|CONSISTENTLY_FAILING"
        "fail,pass,fail,fail,fail|5|0.8|2|3|CONSISTENTLY_FAILING"
        "fail,pass|2|0.5|1|0|STABLE"
        "pass,fail,pass,pass,pass,pass|6|0.1667|2|0|STABLE"
        "fail,pass,fail|3|0.6667|2|1|FLAKY"
        "pass,fail,pass,fail|4|0.5|3|1|FLAKY"
        "pass,fail,pass,fail,fail|5|0.6|3|2|FLAKY"
        "pass,fail,pass,fail,pass|5|0.4|4|0|FLAKY"
    )

    local row seq exp_total exp_rate exp_flips exp_consec exp_cls hist stats
    for row in "${cases[@]}"; do
        IFS='|' read -r seq exp_total exp_rate exp_flips exp_consec exp_cls <<< "$row"
        hist=$(_make_history "$seq")
        stats=$(printf '%s' "$hist" | history_compute_stats "f1")

        [ "$(jq -r '.total_runs' <<< "$stats")" = "$exp_total" ] || {
            echo "FAIL total_runs on '$seq': got $(jq -r '.total_runs' <<< "$stats"), expected $exp_total" >&2
            return 1
        }
        [ "$(jq -r '.failure_rate' <<< "$stats")" = "$exp_rate" ] || {
            echo "FAIL failure_rate on '$seq': got $(jq -r '.failure_rate' <<< "$stats"), expected $exp_rate" >&2
            return 1
        }
        [ "$(jq -r '.flip_count' <<< "$stats")" = "$exp_flips" ] || {
            echo "FAIL flip_count on '$seq': got $(jq -r '.flip_count' <<< "$stats"), expected $exp_flips" >&2
            return 1
        }
        [ "$(jq -r '.consecutive_failures' <<< "$stats")" = "$exp_consec" ] || {
            echo "FAIL consecutive_failures on '$seq': got $(jq -r '.consecutive_failures' <<< "$stats"), expected $exp_consec" >&2
            return 1
        }
        [ "$(jq -r '.classification' <<< "$stats")" = "$exp_cls" ] || {
            echo "FAIL classification on '$seq': got $(jq -r '.classification' <<< "$stats"), expected $exp_cls" >&2
            return 1
        }
    done
}

@test "history_append_run caps the history array at the last 20 runs" {
    seq=$(printf 'pass,%.0s' {1..20})
    seq="${seq%,}"
    hist=$(_make_history "$seq")
    [ "$(jq 'length' <<< "$hist")" -eq 20 ]

    entry21='{"batch_id":"batch-21","sha":"sha-21","branch":"main","flows":{"f1":"fail"}}'
    updated=$(printf '%s' "$hist" | history_append_run "$entry21")
    [ "$(jq 'length' <<< "$updated")" -eq 20 ]
    [ "$(jq -r '.[0].batch_id' <<< "$updated")" = "batch-2" ]
    [ "$(jq -r '.[-1].batch_id' <<< "$updated")" = "batch-21" ]
}

@test "history_build_run_entry maps passed and failed statuses and omits skipped flows" {
    entry=$(history_build_run_entry "b-99" "deadbeef" "feat/x" < "$PROJECT_ROOT/tests/fixtures/triage/status_multi_failure.json")
    [ "$(jq -r '.batch_id' <<< "$entry")" = "b-99" ]
    [ "$(jq -r '.flows["run-1"]' <<< "$entry")" = "pass" ]
    [ "$(jq -r '.flows["run-2"]' <<< "$entry")" = "fail" ]
    [ "$(jq -r '.flows["run-3"]' <<< "$entry")" = "fail" ]
    [ "$(jq -r '.flows["run-4"]' <<< "$entry")" = "fail" ]
    [ "$(jq 'has("run-5")' <<< "$(jq '.flows' <<< "$entry")")" = "false" ]
}

@test "history_compute_stats without flow_key returns stats map for all seen flows" {
    entry=$(history_build_run_entry "b-1" "sha1" "main" < "$PROJECT_ROOT/tests/fixtures/triage/status_app_bug.json")
    hist=$(printf '[]' | history_append_run "$entry")
    all_stats=$(printf '%s' "$hist" | history_compute_stats)
    [ "$(jq -r '.["run-1"].classification' <<< "$all_stats")" = "STABLE" ]
    [ "$(jq -r '.["run-2"].classification' <<< "$all_stats")" = "NEWLY_FAILING" ]
}
