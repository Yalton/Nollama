# Nollama Drop-In Readiness Handoff

**Date:** 2026-08-30
**Status:** Context tiers behaviorally qualified and staging soak passed; two narrow model gaps remain; no cutover performed
**Next action:** Review the evidence, optionally close issue #4, then make any cutover a separate user-initiated step

## Continuation update — 2026-08-30

Issue #4's six context aliases were qualified on staging with tokenizer-sized
prompts, three-position needle recall, exact ordered output checks, and
`/api/show` alias configuration verification. The final targeted matrix was
12/12 PASS. A corrected two-hour staging soak completed 23/23 cycles with no
fatal log matches. Production Ollama on port 11434 was version-probed only;
no generation or cutover request was sent.

Detailed captures are in
`docs/superpowers/results/2026-08-30-nollama-context-tiers.md`. The remaining
model limitations are the previously documented GPT-OSS grammar/schema gaps;
they are not silently reclassified by this continuation.

## User goal

Build a drop-in replacement for Ollama -- a compatibility API that any client
expecting a local LLM endpoint can use unchanged. The motivating model is
DeepSeek-V4-Flash, which Ollama offers only through their cloud.

## Safety state at handoff

Production Ollama is healthy and untouched on 192.168.50.210:

- `ollama-ollama-1`, image `ollama/ollama:0.32.12`, up 2 days
- `/api/version` on port 11434 reports `0.32.12`
- Nollama runs only on 11435 (`localai-compat`, healthy, 2 hours)
- No cutover has been performed and none should be without the user asking

Constraints carried forward from the previous handoff, still in force:

- Do not use destructive Git commands. The monorepo contains unrelated user
  changes; preserve them.
- Qualify on 11435 only. Production on 11434 stays healthy.
- Git authorship is `DaltonBailey <daltipolous@gmail.com>`.

## Where things stand

The service is functionally a drop-in for everything the gate covers. What
remains is not "make it work" but "prove a few things and decide two".

### Cleared this session

**The cutover gate (issue #3, closed).** Staging runs a llama-cpp backend built
from LocalAI master, roughly twelve months newer than the llama.cpp v4.9.0 pins,
because the pinned one cannot load DeepSeek-V4-Flash. The 140/34 ledger had been
measured on the *pinned* backend, so no evidence described the runtime that would
actually ship.

Re-running the same harness against the new backend returns **140 PASS / 34
BLOCKED** -- identical totals, and the same rows, not a coincidence of counts.
No regression. Write-up:
`docs/superpowers/results/2026-08-30-nollama-ledger-master-backend.md`.

**DeepSeek-V4-Flash is working properly.** It was first configured with
`gpu_layers: 0`, which runs a sparse mixture-of-experts model entirely on CPU at
0.78 tok/s. The user caught this. Corrected to `n_cpu_moe:36` -- attention and
dense weights on the 4090, only expert tensors in RAM -- and to 262144 context
after measuring that its latent attention costs about 28.5 KB/token rather than
the ~86 KB a naive reading of the GGUF predicts.

Current: **262,144 context, 1.53 tok/s generate, 113 tok/s prefill cold.**
Prompt-cache reuse makes repeat turns nearly free (2.1s vs 216.8s for the same
24,482 tokens). Config and the full tuning sweep:
`deploy/localai/compat/models/deepseek-v4-flash.yaml`.

**The 1-bit quant was checked rather than assumed.** Published guidance puts
`UD-IQ3_XXS` (103 GB) at the minimum for decent results, and the box has the RAM
for it. Eight tasks with objectively checkable answers found no degradation,
including the two failure modes 1-bit is most prone to: long-horizon reasoning
and confabulating under contradictory input. Decision: **stay on IQ1_S.** The
upgrade would cost roughly 20% of throughput and most of the free disk to fix a
problem that has not appeared. See
`docs/superpowers/results/2026-08-30-deepseek-iq1s-quality.md`.

### Open issues on the remote

| # | Issue | Effort | Blocks cutover? |
| --- | --- | --- | --- |
| [#4](https://repo.billbert.co/yalt/Nollama/issues/4) | Context tiers are unverified: 12 ledger rows are a stub | low | not strictly, but it is the weakest evidence in the ledger |
| [#2](https://repo.billbert.co/yalt/Nollama/issues/2) | qwen3-vl GGUF rejected by every llama.cpp tried | low -- it is a decision | no |
| [#1](https://repo.billbert.co/yalt/Nollama/issues/1) | gpt-oss cannot serve JSON-schema constrained output | high | no |

## Recommended order for the next chat

**1. Issue #4 first.** This is the highest value per hour of work remaining.

`gate_contexts()` in `deploy/localai/compat/feature-gates.sh:1065` makes no HTTP
request at all -- it emits twelve BLOCKED rows unconditionally, and the harness
self-test at line ~1335 asserts that it does. The backend never reports allocated
`n_ctx`, so the harness cannot correlate a request with the session that served
it and refuses to claim a pass it cannot evidence. Honest, and disclosed, but it
means the 8k/10k/32k tiers for `qwen3.6:27b` and `gpt-oss:20b` are **unverified,
not known-good**. A tier that silently fell back to a smaller context would look
exactly like this in the ledger.

Close it behaviourally rather than waiting for telemetry: place a needle inside a
prompt that overflows the small tier but fits the large one, and check recall. A
silently truncated tier drops the needle; a correctly allocated one recalls it.
The technique is already proven -- it is how the DeepSeek 256K context was
confirmed genuine. The self-test assertion must be updated in the same change,
since it currently enforces the stub.

**2. The soak test.** Not filed as an issue yet and arguably the biggest
practical risk to daily use. Nothing has run longer than about 30 minutes. The
failure modes that break a drop-in replacement -- reclaimer thrash, backend
eviction loops, memory creep -- only appear over hours. Needs wall-clock time, so
it can run alongside other work.

**3. Issue #2.** A decision, not an investigation: confirm the GGUF's
architecture key, then either source a llama.cpp-compatible qwen3-vl conversion
or drop the model and document `llava` as the vision model.

**4. Issue #1 last.** Most work, narrowest payoff. The real exception is
swallowed by gRPC's catch-all (`Unexpected error in RPC handling`), so it needs a
debug build with the catch removed, or an upstream `llama-server` reproduction.
Ships fine as a documented limitation: only a client that pins a JSON schema
*and* selects gpt-oss is affected, and tool calling on gpt-oss is unaffected.

## Environment

~~~text
GPU box            192.168.50.210 (4090, 24564 MiB; 125 GB RAM)
Staging            http://127.0.0.1:11435  (also 172.17.0.1:11435)
Production Ollama  http://127.0.0.1:11434  -- leave alone
Repo               /data/fast/Projects/Tech/AI/Nollama
Remote             git@repo.billbert.co:yalt/Nollama.git (main)
Env file           /home/yalt/Documents/Docker/LocalAI/compat-image-20260830T031741Z.env
Compose dir        /home/yalt/Documents/Docker/LocalAI/compat-build-20260830T031741Z/deploy/localai/compat
Model configs      /opt/localai/compat-models/            (on the GPU box)
Backend under test /opt/localai/backends-test             (master-built llama-cpp)
Gate harness copy  ~/nollama-gate/ on the GPU box
~~~

Note that `LOCALAI_BACKENDS_PATH=/opt/localai/backends-test` is what makes
DeepSeek work. Reverting to the pinned backend would lose it.

## Read these first in the next chat

1. `docs/superpowers/results/2026-08-30-nollama-ledger-master-backend.md` -- what
   is and is not proven about the shipping backend
2. `docs/superpowers/results/2026-08-29-nollama-client-testing-status.md` -- the
   client matrix, including what still needs a human at a UI
3. `deploy/localai/compat/models/deepseek-v4-flash.yaml` -- the MoE offload
   reasoning, in comments
4. `docs/CUTOVER.md` -- the cutover and rollback procedure, unchanged

## Suggested first commands

~~~bash
cd /data/fast/Projects/Tech/AI/Nollama && git log --oneline -6
tea issues ls --repo yalt/Nollama

# Confirm production is still healthy and staging is up
ssh yalt@192.168.50.210 'curl -s http://127.0.0.1:11434/api/version; echo;
                         curl -s http://127.0.0.1:11435/api/version'
~~~

## Loose end needing the user's decision

Monorepo commit `424a097` ("chore: move Nollama out of the monorepo") is still
local and unpushed at `/data/fast/Projects/Tech`. That repository contains
unrelated user changes, so pushing it is the user's call, not an assumption to
make. Ask before pushing.

## Resume criteria

The work is genuinely finished when the context tiers are verified rather than
stubbed, a multi-hour soak has run clean, and the two model gaps are either
fixed or explicitly accepted as documented limitations. Cutover itself remains a
separate, user-initiated step; `docs/CUTOVER.md` holds the procedure and the
single-command rollback.
