---
name: model-audit
description: Read-only audit of which models an agent harness should use. Checks current agent and model config, live-probes candidate models, summarizes actual spend and prompt-size cliffs from usage data, and proposes a config diff without applying it. Use when the user asks to audit, review, or re-tier models, check model spend, or evaluate a new model.
---

# Model audit

Read-only. Never edit config, and never print credentials.

1. **Read current config.** Read the harness's global and project config plus every agent definition, and list each agent's model, variant, and permissions. Include hidden or built-in agents (title, summary, compaction, explore, general) because they often run on defaults.
2. **Live-probe candidates.** For each model in use and each candidate, make one tiny request through the active harness CLI (for example `opencode run --model <id> "reply ok"`). Trust the probe, not a raw catalog or cloud model-list API: a listed model may be unavailable, gated, or mis-sized for the account. Record success, failure reason, and any context limit the harness reports.
3. **Measure actual use.** Run `scripts/usage_audit.py --db <harness db> --days 7` and again with `--days 30` (the option is repeatable for several databases). It reports spend and token counts per model and per prompt-size bucket (`<=100K`, `100K-272K`, `>272K`), skipping messages copied into forked sessions. Flag models whose spend sits mostly in a higher bucket, since pricing or quality often changes at those cliffs.
4. **Check benchmarks sparingly.** Only for new contenders, consult independent benchmarks. Then present a concise proposed config diff with one-line rationale per change, plus what was probed and measured. Do not apply it; wait for the user's approval.
