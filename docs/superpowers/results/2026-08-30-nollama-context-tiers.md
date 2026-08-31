# Nollama Context-Tier Qualification

**Date:** 2026-08-30  
**Scope:** Behavioural qualification of the `qwen3.6:27b` and `gpt-oss:20b`
8K, 10K and 32K aliases. Production Ollama on port 11434 was not used for
qualification or changed.

## Method

`deploy/localai/compat/feature-gates.sh` now derives a six-entry tier matrix,
tokenizes each prompt through `/v1/tokenize`, and adjusts filler until the
measured prompt is between 95% and 100% of the requested tier. Three unique
sentinels are placed at 3--7%, 48--52% and 93--97% of the measured prompt.

Each prompt is sent to `/api/chat` with the corresponding `options.num_ctx`.
Before tokenization, `/api/show` independently verifies that the tier alias
reports the same `model_info.general.context_length`; a mismatch blocks the
tier before any chat request.
The response must finish normally, contain exactly the three sentinels in the
requested order (whitespace is normalized), and report a
`prompt_eval_count` at least as large as the tokenizer count and below the
requested tier. GPT-OSS needs `num_predict:512` because it emits hidden
reasoning even when `think:false`; the earlier 128-token budget could truncate
the visible answer at the context boundary.

The ledger keeps two rows per tier, both tied to the same `/api/chat` request:
`execution` and `effective_context`. The latter is honestly recorded as a
request-correlated lower bound (`>=prompt_eval_count`), not as an invented
backend allocation value.

## Results

Full staging run: `20260830T220816Z`  
Endpoint: `http://127.0.0.1:11435`  
Backend path: `/opt/localai/backends-test`  
LocalAI version: `0.32.12`

Redacted evidence captures: [full ledger](2026-08-30-nollama-full-ledger-redacted.tsv),
[context ledger excerpt](2026-08-30-nollama-context-tiers.tsv),
[alias configuration capture](2026-08-30-nollama-context-config.tsv),
[targeted context output](2026-08-30-nollama-context-targeted.txt),
[self-test output](2026-08-30-nollama-context-self-test.txt), [soak cycle log](2026-08-30-nollama-staging-soak.tsv),
[soak summary](2026-08-30-nollama-staging-soak.txt), [production safety capture](2026-08-30-nollama-production-safety.txt),
[ledger manifest](2026-08-30-nollama-ledger-summary.json), and [final remote state](2026-08-30-nollama-final-state.txt).

The retained raw ledger is the complete `r3` staging run. The final gate was
then tightened with exact ordered recall, a ceiling-based 95% prompt threshold,
request-attribution safeguards, and alias configuration preflight; the final
code was rerun in the targeted 12-row capture and self-test below.

| Model alias | Tier | Tokenized prompt | `prompt_eval_count` | Ledger rows |
| --- | ---: | ---: | ---: | ---: |
| `qwen3.6:27b-8k` | 8,192 | 7,838 | >= 7,851 | 2 PASS |
| `qwen3.6:27b-10k` | 10,240 | 9,801 | >= 9,814 | 2 PASS |
| `qwen3.6:27b-32k` | 32,768 | 31,428 | >= 31,441 | 2 PASS |
| `gpt-oss:20b-8k` | 8,192 | 7,842 | >= 7,909 | 2 PASS |
| `gpt-oss:20b-10k` | 10,240 | 9,808 | >= 9,875 | 2 PASS |
| `gpt-oss:20b-32k` | 32,768 | 31,434 | >= 31,501 | 2 PASS |

The full ledger finished at **152 PASS / 22 BLOCKED**. The twelve former stub
rows are now PASS; all 22 remaining blocks are the previously documented
`gpt-oss:20b` grammar failures. There were no context `BLOCKED` or
`OUTSIDE-ENVELOPE` rows.

After Terra review tightened recall from presence-only to exact ordered output,
the final targeted run of `gate_contexts()` against the same staging service
also returned **12/12 PASS**. The self-test covers wrong order, extra prose,
missing markers, low evaluation counts, the six-entry matrix, and the exact
twelve-row ledger shape.

## Conclusion

Issue #4's evidence gap is closed: all six configured context tiers now have a
real request, measured prompt size, behavioural needle recall, and an honest
request-correlated effective-context lower bound. This does not claim missing
backend `n_ctx` telemetry; it proves the tiers behaviourally at the tested
boundary.

The known model limitations remain open. No cutover was performed.

## Staging soak

The follow-on staging soak ran for two hours with 5-minute cycles. Each cycle
checked the container health, staging discovery, production `/api/version`,
alternating native and OpenAI chat, an embedding request, chat-model unload,
and post-cycle `/api/ps`.

Result: **23 cycles PASS**, `7200` seconds, `fatal_log_lines=0`. Twelve cycles
used Qwen and eleven used GPT-OSS; all 23 native chats, 23 OpenAI chats, 23
embedding requests and 23 unload requests passed. The container ended
`running|healthy`, staging and production both reported LocalAI `0.32.12`,
and staging `/api/ps` was empty. No cutover or production generation was
performed.

The soak capture uses scheduled offsets from `0` through `6600` seconds for
the five-minute cadence; it does not fabricate wall-clock timestamps. The
soak’s transient monitor corrections were local to the monitor: the
container is Docker-managed rather than a systemd unit, and its jq assertion
helper needed to forward `--arg` parameters. The corrected run is the result
reported above.
