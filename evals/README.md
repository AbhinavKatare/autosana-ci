# Autosana Triage Evals

`evals/` evaluates `triage/triage.sh` across **20 labeled simulated fixture cases** (`evals/cases.json`) spanning all 6 categories (`APP_BUG`, `TEST_DRIFT`, `FLAKY`, `INFRA`, `AGENT_NAV_ERROR`, `UNKNOWN`), including prompt-injection strings and `FLAKY` cases both with and without seeded supporting history (`anthropic` support is mock-tested only; not live-verified).

It is **never run on push or pull_request CI**. Trigger it manually via `.github/workflows/triage-evals.yml` (`workflow_dispatch` with `GROQ_API_KEY` or `TRIAGE_LLM_API_KEY`) or locally:

```bash
LLM_PROVIDER="groq" \
LLM_API_KEY="$GROQ_API_KEY" \
LLM_MODEL="<your-model>" \
EVAL_CASE_DELAY_SECONDS="3" \
EVAL_MIN_ACCURACY="0.80" \
bash evals/run.sh
```

Optional pricing env vars for cost estimation: `EVAL_INPUT_COST_PER_MTOK` and `EVAL_OUTPUT_COST_PER_MTOK` (both default to `0`).

The script writes a paste-ready Markdown report to `evals/latest-results.md` (and `$GITHUB_STEP_SUMMARY` in GitHub Actions) containing overall accuracy, token usage/cost, per-category accuracy, a 6x6 confusion matrix, and per-case results.

## PR Results Template

Paste the generated `evals/latest-results.md` table into your PR description after running `evals/run.sh` with a live key:

| Metric | Value |
| --- | --- |
| Model | `<fill from evals/latest-results.md>` |
| Prompt Version | `1.0.0` |
| Overall Accuracy | `<N>/20 (<pct>%)` (threshold: 80%) |
| Tokens | `<in> in / <out> out` |
| Estimated Cost (USD) | `$<cost>` |
