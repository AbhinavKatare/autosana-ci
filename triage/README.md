# Autosana Triage (`autosana/autosana-ci/triage`)

`autosana/autosana-ci/triage` is an **opt-in** composite sub-action that reads the status JSON saved by `autosana/autosana-ci` (`results-path`), scrubs secrets and truncates untrusted log text, classifies up to `max-flows` failed flows with an LLM (`APP_BUG`, `TEST_DRIFT`, `FLAKY`, `INFRA`, `AGENT_NAV_ERROR`, `UNKNOWN`), writes a sanitized Markdown report to `GITHUB_STEP_SUMMARY`, and optionally upserts a single pull-request comment (`<!-- autosana-triage -->`).

The normalizer uses any per-flow detail the status response contains, and the summary otherwise. It never alters the default behavior of `autosana/autosana-ci`, never turns a passing Autosana run into a failure, and degrades with a `::warning::` (instead of failing your job) if the LLM API errors or times out.

## Example Workflow

```yaml
permissions: { contents: read, pull-requests: write }
steps:
  - id: autosana
    uses: autosana/autosana-ci@main
    with: { api-key: "${{ secrets.AUTOSANA_KEY }}", platform: android, bundle-id: com.example.app, build-path: app.apk, labels: smoke, wait: true }
  - if: always() && steps.autosana.outputs.results-path != ''
    uses: autosana/autosana-ci/triage@main
    with:
      results-path: ${{ steps.autosana.outputs.results-path }}
      mode: both
      github-token: ${{ secrets.GITHUB_TOKEN }}
      llm-provider: groq
      llm-api-key: ${{ secrets.GROQ_API_KEY }}
      llm-model: ${{ vars.TRIAGE_LLM_MODEL }}
```

## Required Permissions

`mode: summary` (the default) only needs `contents: read`. To post or update the single `<!-- autosana-triage -->` PR comment (`mode: pr-comment` or `mode: both`), grant:

```yaml
permissions:
  contents: read
  pull-requests: write
```

On pull requests from forks, GitHub provides a read-only `GITHUB_TOKEN` (`HTTP 403`). The action detects this automatically, logs a `::notice::`, and degrades cleanly to `GITHUB_STEP_SUMMARY` without failing the step.

## Inputs

| Input | Required | Default | Description |
| --- | --- | --- | --- |
| `results-path` | yes | — | Path to the final status JSON file (`steps.<id>.outputs.results-path`). |
| `llm-api-key` | yes | — | API key for the chosen `llm-provider` (`secrets.GROQ_API_KEY` for `groq`, or `secrets.ANTHROPIC_API_KEY` for `anthropic` [mock-tested only; not live-verified]; masked with `::add-mask::`). |
| `llm-model` | yes | — | Model identifier supported by your provider (required; no hardcoded default). |
| `llm-provider` | no | `anthropic` | `groq` or `anthropic` (`anthropic` is mock-tested only; not live-verified). Other values fail input validation. |
| `mode` | no | `summary` | `summary` (`GITHUB_STEP_SUMMARY` only), `pr-comment`, or `both` (`GITHUB_STEP_SUMMARY` is always written). |
| `fail-on` | no | `none` | `none` (never fail), `app-bug` (exit 1 if `app-bug-count > 0`), or `any-failure` (exit 1 if any flow failed). |
| `max-flows` | no | `10` | Maximum failed flows to classify per run (`1`–`100`, ordered `failed`, `error`, `terminated`). |
| `redact-patterns` | no | — | Optional newline-separated regular expressions scrubbed in addition to built-in secret patterns. |
| `github-token` | no | — | GitHub token for upserting PR comments (required when `mode` is `pr-comment` or `both`). |

## Outputs

| Output | Description |
| --- | --- |
| `verdict` | `NO_FAILURES` (0 failed flows), `NEEDS_ATTENTION` (any `APP_BUG` or `UNKNOWN` with `confidence >= 0.5`), `LIKELY_NOISE` (every failed flow is `FLAKY` or `INFRA` with `confidence >= 0.7`), or `REVIEW` (all other cases). |
| `triage-json-path` | Path under `RUNNER_TEMP` to the structured triage JSON output (empty when 0 flows failed). |
| `app-bug-count` | Number of failed flows classified as `APP_BUG`. |

## Privacy & Security

- **Opt-in external transmission:** Only workflows that explicitly add `autosana/autosana-ci/triage` send redacted failed flow data to the LLM provider you configure. All-pass runs make **zero** LLM requests.
- **Redaction by default:** Before truncation or network transmission, `triage/lib/redact.sh` scrubs `Bearer` tokens, `sk-*` and `gsk_*` keys, GitHub tokens (`ghp_*`, `github_pat_*`), AWS access key IDs (`AKIA*`, `ASIA*`), Slack `xox*` tokens, JWTs, email addresses, 32+ char hex strings, 40+ char base64 blobs, URL query/fragment strings, and any regexes in `redact-patterns`.
- **Untrusted input isolation & Markdown escaping:** Flow data is wrapped in `<UNTRUSTED_TEST_OUTPUT>` delimiters, model responses are schema-validated via `jq`, `FLAKY` without run history is downgraded in code to `UNKNOWN`, and all rendered fields are HTML-entity and Markdown-escaped (`&`, `<`, `>`, `|`, `` ` ``, `[`, `]`, `*`, `_`) so raw HTML from logs is never rendered.

## Request Volume Per Run

- Passing runs: **0 LLM calls**.
- Failing runs: **1 API call per failed flow** (capped at `max-flows`, default `10`, plus at most 1 retry per flow if an output fails JSON schema validation).

## Known Limitations

- **Provider support:** Supports `groq` (`POST /openai/v1/chat/completions`) and `anthropic` (`POST /v1/messages`, `anthropic-version: 2026-10-21` — mock-tested only; not live-verified). Other provider names fail input validation.
- **Status detail availability:** Triage uses any per-flow detail the status response contains, and the summary otherwise. When a flow summary is a short one-liner without diagnostic context, classification resolves to `UNKNOWN`.
