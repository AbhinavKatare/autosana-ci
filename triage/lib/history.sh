#!/bin/bash
# Rolling 20-run flow history and flakiness metrics for Autosana Triage.
# Sourced by triage.sh; uses jq only.
#
# History file format (JSON array capped at the last 20 runs, oldest first):
#   [
#     {
#       "batch_id": "batch-001",
#       "sha": "abc1234",
#       "branch": "main",
#       "flows": { "<flow_key>": "pass" | "fail" }
#     }
#   ]
#
# Classification thresholds for a flow across the recorded runs where it ran:
#   - STABLE:
#       0 recorded runs, or latest outcome is "pass" without ongoing oscillation
#       (fewer than 3 runs, flip_count < 2, or failure_rate < 0.20).
#   - NEWLY_FAILING:
#       Latest outcome is "fail" and either total_runs == 1 (single observation)
#       or flip_count == 1 with consecutive_failures < 3 (was passing, just
#       started failing and has never flipped back to pass).
#   - CONSISTENTLY_FAILING:
#       Latest outcome is "fail" and either fail_count == total_runs (with
#       total_runs >= 2) or consecutive_failures >= 3.
#   - FLAKY:
#       History shows pass/fail oscillation: flip_count >= 2 and total_runs >= 3,
#       with consecutive_failures < 3 when latest is "fail", or failure_rate >= 0.20
#       when latest is "pass".

HISTORY_MAX_RUNS=20

# history_build_run_entry <batch_id> <sha> <branch>
# Reads an Autosana status JSON on stdin and prints one history run object.
# Passed flows map to "pass"; failed/error/terminated map to "fail";
# skipped and snoozed flows are omitted because they did not execute.
history_build_run_entry() {
  local batch_id="${1:-unknown}" sha="${2:-unknown}" branch="${3:-unknown}"
  jq -c \
    --arg batch_id "$batch_id" \
    --arg sha "$sha" \
    --arg branch "$branch" '
    {
      batch_id: $batch_id,
      sha: $sha,
      branch: $branch,
      flows: (
        [ (.run_groups // []) | (if type == "array" then . else [] end)[]
          | select(type == "object") | (.runs // []) | (if type == "array" then . else [] end)[]
          | select(type == "object" and (.id != null))
          | if .status == "passed" then {key: (.id | tostring), value: "pass"}
            elif (.status == "failed" or .status == "error" or .status == "terminated") then {key: (.id | tostring), value: "fail"}
            else empty end
        ] | from_entries
      )
    }
  '
}

# history_append_run <run_entry_json> [max_runs]
# Reads an existing history JSON array on stdin (or empty/null), appends
# <run_entry_json>, and caps the array at the last max_runs entries (default 20).
history_append_run() {
  local entry_json="$1" max_runs="${2:-$HISTORY_MAX_RUNS}"
  jq -c --argjson entry "$entry_json" --argjson max "$max_runs" '
    (if type == "array" then . else [] end)
    | map(select(type == "object" and (.flows | type) == "object"))
    | . + [$entry]
    | .[-$max:]
  '
}

# history_compute_stats [flow_key]
# Reads a history JSON array on stdin.
# If flow_key is given, prints one stats object for that flow:
#   {flow_key, total_runs, fail_count, failure_rate, flip_count,
#    consecutive_failures, classification}
# If flow_key is omitted, prints an object keyed by every flow_key seen in history.
history_compute_stats() {
  local target_key="${1:-}"
  jq -c --arg target "$target_key" '
    def stats_for($k; $runs):
      ([ $runs[] | select(type == "object") | .flows[$k]? | select(. == "pass" or . == "fail") ]) as $seq
      | ($seq | length) as $total
      | ([ $seq[] | select(. == "fail") ] | length) as $fails
      | (if $total == 0 then 0 else (($fails * 10000 / $total | round) / 10000) end) as $rate
      | (if $total < 2 then 0
         else [ range(1; $total) | select($seq[.] != $seq[. - 1]) ] | length
         end) as $flips
      | (reduce ($seq | reverse)[] as $item (
           {n: 0, stop: false};
           if .stop then .
           elif $item == "fail" then .n += 1
           else .stop = true end
         ) | .n) as $consec
      | (if $total == 0 then "STABLE"
         elif $seq[-1] == "pass" then
           if ($total >= 3 and $flips >= 2 and $rate >= 0.2) then "FLAKY"
           else "STABLE" end
         else
           if $total == 1 then "NEWLY_FAILING"
           elif $fails == $total then "CONSISTENTLY_FAILING"
           elif $consec >= 3 then "CONSISTENTLY_FAILING"
           elif $flips >= 2 then "FLAKY"
           else "NEWLY_FAILING" end
         end) as $cls
      | {
          flow_key: $k,
          total_runs: $total,
          fail_count: $fails,
          failure_rate: $rate,
          flip_count: $flips,
          consecutive_failures: $consec,
          classification: $cls
        };

    (if type == "array" then . else [] end) as $runs
    | if ($target | length) > 0 then
        stats_for($target; $runs)
      else
        ([ $runs[] | select(type == "object" and (.flows | type) == "object") | .flows | keys[] ] | unique) as $keys
        | reduce $keys[] as $k ({}; .[$k] = stats_for($k; $runs))
      end
  '
}
