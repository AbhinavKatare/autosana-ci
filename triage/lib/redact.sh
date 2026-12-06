#!/bin/bash
# Redact and truncate normalized failed flows before anything leaves the runner.
# Sourced by triage.sh; uses jq only (Oniguruma regexes).
#
# Text is redacted first and truncated second, so a cut can never leave the
# start of a secret behind. Redaction replaces matches with [REDACTED].
# It does not neutralize prompt-injection text: callers must still treat all
# flow text as untrusted data.

# redact_patterns_to_json <newline-separated-patterns>
# Prints a JSON array of the non-empty patterns.
redact_patterns_to_json() {
  printf '%s\n' "${1:-}" | tr -d '\r' | jq -R -s -c 'split("\n") | map(select(length > 0))'
}

# redact_validate_patterns <newline-separated-patterns>
# Prints the first pattern that is not a valid regex and returns 1.
redact_validate_patterns() {
  local pattern
  while IFS= read -r pattern; do
    pattern="${pattern%$'\r'}"
    [ -n "$pattern" ] || continue
    if ! jq -n --arg p "$pattern" '"" | test($p)' >/dev/null 2>&1; then
      printf '%s\n' "$pattern"
      return 1
    fi
  done <<< "${1:-}"
  return 0
}

# redact_flows <max-error-chars> <max-step-chars> [extra-patterns-json-array]
# Reads the array from normalize_failed_flows on stdin, prints it redacted.
redact_flows() {
  local max_error="${1:-2000}" max_step="${2:-500}" extra="${3:-[]}"
  jq -c --argjson max_error "$max_error" --argjson max_step "$max_step" --argjson extra "$extra" '
    def builtin:
        gsub("bearer\\s+[A-Za-z0-9._~+/=-]+"; "[REDACTED]"; "i")
      | gsub("\\beyJ[A-Za-z0-9_-]{5,}\\.[A-Za-z0-9_-]{5,}\\.[A-Za-z0-9_-]*"; "[REDACTED]")
      | gsub("(?<![A-Za-z0-9])sk-[A-Za-z0-9_-]{10,}"; "[REDACTED]")
      | gsub("(?<![A-Za-z0-9])gsk_[A-Za-z0-9_-]{10,}"; "[REDACTED]")
      | gsub("(?<![A-Za-z0-9])(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})"; "[REDACTED]")
      | gsub("\\b(AKIA|ASIA)[0-9A-Z]{16}\\b"; "[REDACTED]")
      | gsub("\\bxox[abprs]-[A-Za-z0-9-]{10,}"; "[REDACTED]")
      | gsub("[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}"; "[REDACTED]")
      | gsub("\\b[0-9a-fA-F]{32,}\\b"; "[REDACTED]")
      | gsub("[A-Za-z0-9+/]{40,}={0,2}"; "[REDACTED]");
    def scrub:
      if type != "string" then .
      else builtin | reduce $extra[] as $p (.; gsub($p; "[REDACTED]")) end;
    def cut($n):
      if type == "string" and length > $n then .[:$n] + "...[truncated]" else . end;
    map(
      .flow_name |= (scrub | cut($max_step))
      | .error_text |= (scrub | cut($max_error))
      | .steps |= map(.action |= (scrub | cut($max_step)) | .result |= (scrub | cut($max_step)))
      | .video_url |= (if type == "string" then sub("[?#].*$"; "") | scrub else . end)
    )
  '
}
