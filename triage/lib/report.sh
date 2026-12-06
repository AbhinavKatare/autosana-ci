#!/bin/bash
# Markdown report rendering, GITHUB_STEP_SUMMARY writer, and PR comment upsert.
# Sourced by triage.sh; uses bash, curl and jq only.
#
# Required workflow permissions when mode is pr-comment or both:
#   permissions:
#     contents: read
#     pull-requests: write
# On pull requests from forks where GITHUB_TOKEN is read-only (HTTP 403),
# upsert_pr_comment degrades gracefully with a ::notice:: and keeps the
# step summary without failing the job.

TRIAGE_COMMENT_MARKER="<!-- autosana-triage -->"

# escape_markdown_text <raw_string>
# Escapes HTML entities (&, <, >) so raw HTML from logs or model output is
# never rendered, collapses CR/LF into spaces, and escapes Markdown table/link
# metacharacters (|, `, [, ], *, _).
escape_markdown_text() {
  jq -rn --arg s "${1:-}" '
    $s
    | gsub("&"; "&amp;")
    | gsub("<"; "&lt;")
    | gsub(">"; "&gt;")
    | gsub("[\r\n]+"; " ")
    | gsub("\\|"; "\\|")
    | gsub("`"; "\\`")
    | gsub("\\["; "\\[")
    | gsub("\\]"; "\\]")
    | gsub("\\*"; "\\*")
    | gsub("_"; "\\_")
  '
}

# render_triage_markdown
# Reads a triage JSON document ({verdict, app_bug_count, results: [...]}) on
# stdin and prints the sanitized Markdown report on stdout.
render_triage_markdown() {
  jq -r --arg marker "$TRIAGE_COMMENT_MARKER" '
    def esc:
      tostring
      | gsub("&"; "&amp;")
      | gsub("<"; "&lt;")
      | gsub(">"; "&gt;")
      | gsub("[\r\n]+"; " ")
      | gsub("\\|"; "\\|")
      | gsub("`"; "\\`")
      | gsub("\\["; "\\[")
      | gsub("\\]"; "\\]")
      | gsub("\\*"; "\\*")
      | gsub("_"; "\\_");

    ($marker + "\n"
    + "## Autosana Triage Report\n\n"
    + "**Run verdict:** `" + ((.verdict // "REVIEW") | tostring) + "` · "
    + "**App bugs:** " + ((.app_bug_count // 0) | tostring) + "\n\n"
    + (if ((.results // []) | length) == 0 then
        "_No failed flows found._\n"
      else
        "| Flow | Category | Confidence | One-Line Cause | Suggested Action | History |\n"
        + "| --- | --- | --- | --- | --- | --- |\n"
        + (
          [ (.results // [])[] |
            "| " + ((.flow_name // .flow_key // "unknown") | esc)
            + " | `" + ((.triage.category // "UNKNOWN") | esc) + "`"
            + " | " + ((.triage.confidence // 0) | tostring)
            + " | " + ((.triage.probable_cause // "") | esc)
            + " | " + ((.triage.suggested_action // "") | esc)
            + " | `" + ((.history.classification // "NONE") | esc) + "` |"
          ] | join("\n")
        ) + "\n\n"
        + "<details>\n<summary>Repro steps (" + ((.results | length) | tostring) + " failed flow(s))</summary>\n\n"
        + (
          [ (.results // [])[] |
            "**" + ((.flow_name // .flow_key // "unknown") | esc) + "**\n"
            + (
              if ((.triage.repro_steps // []) | length) == 0 then
                "- _(none provided)_"
              else
                ([ .triage.repro_steps[] | "- " + (. | esc) ] | join("\n"))
              end
            )
          ] | join("\n\n")
        ) + "\n\n</details>\n"
      end))
  '
}

# write_step_summary <markdown>
# Appends the Markdown report to GITHUB_STEP_SUMMARY when configured.
write_step_summary() {
  local markdown="$1"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    mkdir -p "$(dirname "$GITHUB_STEP_SUMMARY")"
    printf '%s\n' "$markdown" >> "$GITHUB_STEP_SUMMARY"
  fi
}

# detect_pr_number
# Resolves the pull request number from PR_NUMBER, GITHUB_EVENT_PATH, or GITHUB_REF.
detect_pr_number() {
  if [[ "${PR_NUMBER:-}" =~ ^[1-9][0-9]*$ ]]; then
    printf '%s\n' "$PR_NUMBER"
    return 0
  fi
  if [ -n "${GITHUB_EVENT_PATH:-}" ] && [ -f "$GITHUB_EVENT_PATH" ]; then
    local num
    num=$(jq -r '
      .pull_request.number
      // (if .issue.pull_request != null then .issue.number else empty end)
      // empty
    ' "$GITHUB_EVENT_PATH" 2>/dev/null || true)
    if [[ "$num" =~ ^[1-9][0-9]*$ ]]; then
      printf '%s\n' "$num"
      return 0
    fi
  fi
  if [[ "${GITHUB_REF:-}" =~ ^refs/pull/([1-9][0-9]*)/ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
    return 0
  fi
  return 0
}

# upsert_pr_comment <markdown>
# Creates or updates a single PR comment marked with <!-- autosana-triage -->.
# Degrades cleanly to the step summary with ::notice:: on missing PR context or
# read-only fork tokens (HTTP 401/403).
upsert_pr_comment() {
  local markdown="$1"
  local pr_number repo token api_url
  pr_number=$(detect_pr_number)
  repo="${GITHUB_REPOSITORY:-}"
  token="${GITHUB_TOKEN:-}"
  api_url="${GITHUB_API_URL:-https://api.github.com}"

  if [ -z "$pr_number" ] || [ -z "$repo" ] || [ -z "$token" ]; then
    echo "::notice::No pull request context or token available; skipping PR comment and keeping GITHUB_STEP_SUMMARY."
    return 0
  fi

  local list_file list_meta list_rc list_status comments_body
  list_file=$(mktemp)
  set +e
  list_meta=$(curl -s -X GET "$api_url/repos/$repo/issues/$pr_number/comments?per_page=100" \
    --connect-timeout 30 \
    --max-time 60 \
    -H "Authorization: Bearer $token" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -o "$list_file" \
    -w "\nHTTP Status: %{http_code}\n")
  list_rc=$?
  set -e

  comments_body=""
  if [ -f "$list_file" ]; then
    comments_body=$(cat "$list_file")
    rm -f "$list_file"
  fi

  list_status=$(printf '%s\n' "$list_meta" | grep "HTTP Status:" | cut -d' ' -f3)

  if [ "$list_rc" -ne 0 ]; then
    echo "::warning::Failed to reach GitHub API to list PR comments (curl exit $list_rc); keeping GITHUB_STEP_SUMMARY."
    return 0
  fi
  if [ "$list_status" = "401" ] || [ "$list_status" = "403" ]; then
    echo "::notice::Token lacks permission to access PR comments (HTTP $list_status; expected when GITHUB_TOKEN is read-only on fork PRs). Degrading to GITHUB_STEP_SUMMARY."
    return 0
  fi
  if [[ ! "$list_status" =~ ^2[0-9][0-9]$ ]] || ! printf '%s' "$comments_body" | jq -e 'type == "array"' >/dev/null 2>&1; then
    echo "::warning::Unexpected response listing PR comments (HTTP ${list_status:-unknown}); keeping GITHUB_STEP_SUMMARY."
    return 0
  fi

  local existing_id payload method target_url write_file write_meta write_rc write_status
  existing_id=$(jq -r --arg m "$TRIAGE_COMMENT_MARKER" '
    [ .[] | select(type == "object" and ((.body // "") | contains($m))) ][0].id // empty
  ' <<< "$comments_body")

  payload=$(jq -n -c -a --arg body "$markdown" '{body: $body}')

  if [ -n "$existing_id" ]; then
    method="PATCH"
    target_url="$api_url/repos/$repo/issues/comments/$existing_id"
  else
    method="POST"
    target_url="$api_url/repos/$repo/issues/$pr_number/comments"
  fi

  write_file=$(mktemp)
  set +e
  write_meta=$(curl -s -X "$method" "$target_url" \
    --connect-timeout 30 \
    --max-time 60 \
    -H "Authorization: Bearer $token" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -H "Content-Type: application/json" \
    -d "$payload" \
    -o "$write_file" \
    -w "\nHTTP Status: %{http_code}\n")
  write_rc=$?
  set -e
  rm -f "$write_file"

  write_status=$(printf '%s\n' "$write_meta" | grep "HTTP Status:" | cut -d' ' -f3)

  if [ "$write_rc" -ne 0 ]; then
    echo "::warning::Failed to write PR comment (curl exit $write_rc); keeping GITHUB_STEP_SUMMARY."
    return 0
  fi
  if [ "$write_status" = "401" ] || [ "$write_status" = "403" ]; then
    echo "::notice::Token is read-only and cannot write PR comments (HTTP $write_status; expected on fork PRs). Degrading to GITHUB_STEP_SUMMARY."
    return 0
  fi
  if [[ ! "$write_status" =~ ^2[0-9][0-9]$ ]]; then
    echo "::warning::GitHub API returned HTTP ${write_status:-unknown} when writing PR comment; keeping GITHUB_STEP_SUMMARY."
    return 0
  fi

  return 0
}
