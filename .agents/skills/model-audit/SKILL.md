---
name: model-audit
description: Read-only audit of which models an agent harness should use. Checks current agent and model config, live-probes candidate models, summarizes actual spend and prompt-size cliffs from usage data, and proposes a config diff without applying it. Use when the user asks to audit, review, or re-tier models, check model spend, or evaluate a new model.
---

# Model audit

Read-only. Never edit config, and never print credentials.

1. **Read current config.** Read the harness's global and project config plus every agent definition, and list each agent's model, variant, and permissions. Include hidden or built-in agents (title, summary, compaction, explore, general) because they often run on defaults. An unset compaction agent model is usually deliberate (sessions compact on their own model, so context is not sent to another provider). Report it; do not propose changing it unless asked.
2. **Live-probe candidates.** For each model in use and each candidate, make one tiny request through the active harness CLI (for example `opencode run --model <id> "reply ok"`). Trust the probe, not a raw catalog or cloud model-list API: a listed model may be unavailable, gated, or mis-sized for the account. Record success, failure reason, and any context limit the harness reports.
3. **Measure actual use.** Run `scripts/usage_audit.py --db <harness db> --days 7` and again with `--days 30` (the option is repeatable for several databases). Pass `--catalog <models.dev api.json>` when available to print `Actual/Base` cost per bucket (`~1.00x` means flat pricing; `~2.0x` means a tier was hit). It reports spend and token counts per model and per prompt-size bucket (`<=100K`, `100K-200K`, `200K-272K`, `>272K`), skipping messages copied into forked sessions. Check each model's actual pricing tiers from a live source (`models.dev/api.json` or the harness's live `models` tool—not a stale disk cache) before proposing a context-limit cap; never infer a pricing cliff from bucket boundaries alone. Only recommend lowering a model's context limit to avoid a verified pricing cliff (for example a 2x tier at 200K or 272K), when the probe shows a smaller real limit, or when the user asks to curb long-context spend/rot.
4. **Check benchmarks sparingly.** Only for new contenders, consult independent benchmarks. Then present a concise proposed config diff with one-line rationale per change, plus what was probed and measured. Do not apply it; wait for the user's approval.
