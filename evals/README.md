# Autosana Triage Regression Evals

`evals/` runs `triage/triage.sh` across **20 hand-written, simulated cases** (`evals/cases.json`) created by the project author. This is a regression check on author-written cases, **not** an accuracy claim on real Autosana failures (`anthropic` support is mock-tested only; not live-verified).

Case counts by category (`20` total):
- `APP_BUG`: 5
- `TEST_DRIFT`: 4
- `FLAKY`: 3 (with seeded `prior_history`)
- `INFRA`: 4
- `AGENT_NAV_ERROR`: 2
- `UNKNOWN`: 2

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

The script writes a Markdown report to `evals/latest-results.md` (and `$GITHUB_STEP_SUMMARY` in GitHub Actions) containing overall pass rate, token usage/cost, per-category breakdown, a 6x6 confusion matrix, and per-case results.

## PR Results Template

Paste the generated `evals/latest-results.md` table into your PR description after running `evals/run.sh` with a live key:

| Metric | Value |
| --- | --- |
| Model | `<fill from evals/latest-results.md>` |
| Prompt Version | `1.0.0` |
| Overall Accuracy | `<N>/20 (<pct>%)` (threshold: 80%) |
| Tokens | `<in> in / <out> out` |
| Estimated Cost (USD) | `$<cost>` |
