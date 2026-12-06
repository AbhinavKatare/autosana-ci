#!/bin/bash
# Markdown report rendering and GITHUB_STEP_SUMMARY writer for Autosana Triage.
# Sourced by triage.sh; uses bash and jq only.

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
  jq -r '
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

    ("## Autosana Triage Report\n\n"
    + "**Run verdict:** `" + ((.verdict // "REVIEW") | tostring) + "` · "
    + "**App bugs:** " + ((.app_bug_count // 0) | tostring) + "\n\n"
    + (if ((.results // []) | length) == 0 then
        "_No failed flows found._\n"
      else
        "| Flow | Category | Confidence | One-Line Cause | Suggested Action |\n"
        + "| --- | --- | --- | --- | --- |\n"
        + (
          [ (.results // [])[] |
            "| " + ((.flow_name // .flow_key // "unknown") | esc)
            + " | `" + ((.triage.category // "UNKNOWN") | esc) + "`"
            + " | " + ((.triage.confidence // 0) | tostring)
            + " | " + ((.triage.probable_cause // "") | esc)
            + " | " + ((.triage.suggested_action // "") | esc) + " |"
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
