#!/bin/bash
# Normalize an Autosana status response into a canonical array of failed flows.
# Sourced by triage.sh; uses jq only.
#
# Shape consumed (see entrypoint.sh and tests/fixtures/poll_*.json):
#   { run_groups: [ { name, runs: [ { id, name, status, url, summary } ] } ] }
#
# Uses any optional per-flow detail present in the status JSON and falls back
# to `summary` (as error_text) and empty/null defaults when absent. `flow_key`
# carries the run `id`.

# normalize_failed_flows <max-flows> <last-steps>
# Reads the status JSON on stdin and prints a JSON array on stdout.
# A failed flow has status failed, error or terminated. Skipped and snoozed
# flows are not failures. Order: failed, error, terminated, then API order.
normalize_failed_flows() {
  local max_flows="${1:-10}" last_steps="${2:-5}"
  jq -c --argjson max "$max_flows" --argjson n "$last_steps" '
    def text: if . == null then null elif type == "string" then . else tojson end;
    def rank: if .status == "failed" then 0 elif .status == "error" then 1 else 2 end;
    def step: if type == "object" then {action: (.action | text), result: (.result | text)}
              else {action: text, result: null} end;
    [ (.run_groups // []) | (if type == "array" then . else [] end)[]
      | select(type == "object") | (.runs // []) | (if type == "array" then . else [] end)[]
      | select(type == "object")
      | select(.status == "failed" or .status == "error" or .status == "terminated")
      | {
          flow_key: (.id | text),
          flow_name: (.name | text),
          status: .status,
          error_text: ((.summary | text) // ""),
          steps: ((.steps // []) | (if type == "array" then . else [] end) | (if $n > 0 then .[-$n:] else [] end) | map(step)),
          duration: (.duration | if type == "number" then . else null end),
          video_url: (.video_url | if type == "string" and . != "" then . else null end)
        }
    ] | sort_by(rank) | .[:$max]
  '
}
