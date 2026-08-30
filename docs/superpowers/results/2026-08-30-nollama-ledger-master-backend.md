# Compatibility ledger on the master-built backend

The 140/34 ledger was measured against the llama.cpp that LocalAI v4.9.0 pins
(b6122, 2025-08-09). Staging now runs a llama-cpp backend built from LocalAI
master, carrying a llama.cpp roughly twelve months and ~4,500 builds newer,
because the pinned one cannot load DeepSeek-V4-Flash.

That left no ledger describing what staging actually serves, which blocked
cutover: a twelve-month jump in the inference runtime is not something to
assume is behaviour-neutral.

## Run

Same harness that produced the original ledger (`feature-gates.sh`), so the two
are directly comparable. Run against `http://127.0.0.1:11435` with
`LOCALAI_BACKENDS_PATH=/opt/localai/backends-test`.

Result: `2026-08-30T18:59:50Z`, **140 PASS / 34 BLOCKED**.

## Comparison

| | pinned backend | master-built backend |
| --- | --- | --- |
| PASS | 140 | 140 |
| BLOCKED | 34 | 34 |
| gpt-oss grammar rows | 22 | 22 |
| context qualification rows | 12 | 12 |
| unexplained | 0 | 0 |

Identical totals, and the blocked rows are the same rows rather than a
coincidence of counts. Every blocked row falls into one of the two causes that
were already documented:

- **22 rows, gpt-oss grammars.** `structured_json` and `structured_schema` on
  both protocols (10 each), plus the two `/api/generate` JSON and schema
  attempts. All `server_error`, all `gpt-oss:20b`. Tracked as issue #1, and
  confirmed here as not a runtime-staleness problem, since it survives the
  upgrade unchanged.
- **12 rows, context qualification.** Blocked by design, not by failure:
  `gate_contexts` records `request_association_unavailable` because the backend
  never reports the allocated `n_ctx` and the harness will not claim a pass it
  cannot evidence.

**No regression.** Nothing that passed on the pinned backend fails on the newer
one, which was the actual risk this run existed to rule out. The newer llama.cpp
is qualified for cutover on the same evidence base as the old one, and it adds
DeepSeek-V4-Flash.

## What this run does not cover

The 12 context rows remain unmeasured rather than failed. The harness cannot
correlate a request with the backend session that served it, so it cannot prove
a tier took effect.

That gap is closable without the missing telemetry, by behaviour instead of
introspection: send a prompt that overflows the 8k tier and confirm it is
handled differently from the same prompt against the 32k tier. The technique
already worked on DeepSeek, where a 24,482-token prompt was accepted and a
needle at its midpoint recalled exactly -- which is positive evidence that a
large context was genuinely allocated, not silently truncated. Applying the same
approach to the tiered models would convert 12 "unavailable" rows into real
results.
