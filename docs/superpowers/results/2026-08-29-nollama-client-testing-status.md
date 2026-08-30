# Nollama Client Testing Status

**Date:** 2026-08-29
**Staging image:** `sha256:420f1e1a98c4b2fa1f02879432a7a0a47ee2b0a10dddae0fcc1dc3d2248f4a5d`
**Endpoint:** `0.0.0.0:11435` — `/api/*` (Ollama) and `/v1/*` (OpenAI) on the same port
**Harness baseline:** 175 rows, 139 PASS / 35 BLOCKED

This records what real clients have and have not exercised, as distinct from
the gate matrix. The distinction matters: every defect listed at the bottom was
found by a client and none by the harness.

## Verified working

| Capability | How it was proven | Surface |
| --- | --- | --- |
| Chat, non-streaming | Open WebUI, curl | Ollama + OpenAI |
| Chat, streaming | Open WebUI, after the concurrency fix | Ollama + OpenAI |
| Tool calling | direct probe: object arguments native, JSON-string OpenAI | both |
| Vision | image upload through Open WebUI to moondream | Ollama |
| Reasoning in streamed turns | direct probe, 1194 characters recovered | Ollama |
| Registry pull | `ollama pull` for llama3.2:1b, llama3.2:3b, moondream | — |
| Projector (mmproj) models | moondream pulled, vision then working | — |
| `ollama` CLI | list, ps, show, run, pull, rm, cp | Ollama |
| Model-management refusals | `ollama rm` / `cp` render readable 501s | Ollama |
| Concurrent requests | two parallel requests, both 200 | Ollama |
| opencode connectivity | provider resolved, requests sent, errors surfaced verbatim | OpenAI |
| Embeddings, `/api/show`, `/api/tags`, `/api/ps`, `/api/version` | gate matrix plus CLI | both |
| Structured output, qwen only | gate matrix with an enum/const schema | both |
| `keep_alive: 0`, cancellation, stop sequences | gate matrix | Ollama |

## Not yet tested

| Gap | Why | Blocker |
| --- | --- | --- |
| opencode tool calling end to end | reached model load, then OOM | GPU, needs ~11 GB |
| Open WebUI OpenAI connection | only the Ollama connection was added | none |
| Stop button mid-generation | never pressed from a UI | none |
| Document upload / RAG | embeddings under real load | none |
| Vision on qwen through a client | only moondream was exercised | GPU, 20.7 GB |
| `/api/generate` from a real client | curl and gates only | none |
| Multi-turn and long-context pressure | single-turn tests only | none |
| Several simultaneous users | one client at a time | none |
| Continue.dev, Aider, Home Assistant, Obsidian | never attempted | none |
| Sustained stability | longest run about 25 minutes | time |

## Known limits

| Issue | Nature |
| --- | --- |
| gpt-oss with any grammar fails | backend limit; already on the newest published llama.cpp |
| Pulled models are born with 8192 context | defect in this work: agent clients need more than 8.7k for their prompt alone |
| Three of ten production model names exist in staging | provisioning gap; blocks a cutover |
| `ollama ps` reports `CONTEXT 0`; `show` omits context and embedding length | cosmetic fidelity |
| `push`, `create`, `copy`, `delete`, blobs answer 501 | deliberate |
| `context`, `suffix`, `template` on generate are refused | deliberate, and not faked |
| Context qualification, 12 gate rows | the backend never reports allocated `n_ctx` |

## Defects found by real clients

None of these were visible to a fully green 175-row harness.

| Defect | Consequence |
| --- | --- |
| 81,969 progress lines for one pull | floods any client rendering a progress bar |
| `"models": null` on an empty listing | a client iterating the field breaks against an idle server |
| Streams committed HTTP 200 before failing, both surfaces | a load failure rendered as an empty reply, not an error |
| Reasoning dropped from streamed turns | 2621 characters of thinking present without streaming, none with |
| Concurrency gate rejected paired requests | Open WebUI sends completion and title generation at once; the second got a 500 |
| Capabilities depended on load state; `tools` never advertised | clients declined to offer working tool calling |
| Pulled models get 8192 context | every pulled model is unusable by an agentic client |

## Open decisions

1. Whether synthesized configs for pulled models should pin `context_size` — a
   fixed 32768, or the GGUF's own trained maximum.
2. Whether to pull the seven missing production model names, cut over with a
   subset, or keep running side by side.

---

# Update: agent-client testing session

**GPU cleared** by asking each server to release via `keep_alive: 0` rather
than stopping containers, so production stayed up and serving throughout.

## Newly verified

| Test | Result |
| --- | --- |
| opencode tool calling, end to end | `Glob "data.txt"` then `Read data.txt` then `LINES=3` — correct |
| opencode multi-turn (`--continue`) | session resumed, tools reused, `WORDS=5` — correct |
| Two concurrent opencode clients | both returned distinct correct answers, no capacity errors |
| Cancellation mid-generation | client killed at 25s; server healthy, no panics |
| Request after a cancellation | `RECOVERED` — once the active-backend limit was raised |
| `/api/generate` streaming | 26 chunks, `GENERATE OK`, `done_reason: stop` |
| `/api/generate` with a system prompt | `Green` — system prompt honored |

## Two further defects, both found by opencode

**The active-backend limit made agent clients hang forever.** An agent uses two
models per turn: a main model for the work and a small one for session titles.
With `LOCALAI_MAX_ACTIVE_BACKENDS=1` the second load evicts the first, and the
two requests cancel each other in a loop — the backend reports
`code = Canceled desc = context canceled` and the client retries indefinitely.
opencode hung for over ten minutes alternating between `gpt-oss:20b-32k` and
`llama3.2:3b`. Ollama keeps both resident when VRAM allows. The limit is now a
compose knob, still defaulting to 1, set to 2 on this deployment.

**`keep_alive: 0` with an empty prompt does not unload.** `/api/generate`
returns early on an empty prompt as a model preload and never reads
`keep_alive`, so the standard way a client asks to free VRAM silently does
nothing. Production answers such a request with `done_reason: "unload"`;
staging answers `"load"`. Not yet fixed.

## What the opencode session also exposed about the harness

opencode resolves its small model through the global config when the project
config does not pin one. That sent title-generation traffic to production
while the main traffic went to staging, which looked like an external workload
competing for the card. Pinning `small_model` alongside `model` removed it.

## Still untested

| Gap | Blocker |
| --- | --- |
| Open WebUI OpenAI connection | none, needs a UI action |
| Stop button from the UI | none, needs a UI action |
| Document upload / RAG embeddings under load | none, needs a UI action |
| Vision on qwen through a client | GPU, 20.7 GB |
| Continue.dev, Aider, Home Assistant, Obsidian | never attempted |
| Sustained stability beyond about 30 minutes | time |

## Blocker re-verification on the master-built backend (2026-08-30)

The three blockers recorded earlier were all measured against the llama.cpp
pinned by LocalAI v4.9.0 (b6122, 2025-08-09). They were re-run against the
backend built from LocalAI master, which carries a 2026-08 llama.cpp, to
separate "stale runtime" from "genuinely unsupported".

| Blocker | Status on the new backend | Evidence |
| --- | --- | --- |
| DeepSeek-V4-Flash unsupported | resolved | loads and answers on both `/api/chat` and `/api/generate`, streaming and reasoning intact |
| `gpt-oss:20b` cannot use JSON grammars | still failing, and not a staleness problem | see below |
| `qwen3-vl` fails to load | still failing | rejected by a 2026-08 llama.cpp as well; the GGUF appears to target Ollama's own engine |

### gpt-oss grammars

The failure survives the runtime upgrade, so the earlier attribution to an
outdated llama.cpp was wrong. What the request returns is:

```
constrained output failed for model "gpt-oss:20b"; the backend may not support
grammars for this model: rpc error: code = Unknown desc = Unexpected error in
RPC handling
```

`Unexpected error in RPC handling` is gRPC's generic message for a C++
exception escaping the handler, so the underlying `what()` never reaches the
logs. The model itself loads first and is evicted normally afterwards, which
places the throw in the grammar path rather than in load.

Three model-side variables were eliminated by testing one at a time, all with
the same JSON schema:

| Variant | Result |
| --- | --- |
| `reasoning_format:auto`, no `use_jinja` | fails |
| `use_jinja:true`, `reasoning_format:none` | fails |
| `use_jinja:true`, `reasoning_format:auto` | fails |

So neither the Jinja template path nor the harmony reasoning format is what
throws. The same schema on the same backend succeeds on other models:

| Model | Result |
| --- | --- |
| `llama3.2:3b` | `{"city": "Paris"}` |
| `qwen3:14b` | `{"city": "Paris"}` |

Grammar support is therefore intact backend-wide and the defect is specific to
the gpt-oss MXFP4 weights. Everything else on gpt-oss still works, including
tool calling, which is the feature most clients actually reach for:

```json
[{"function": {"name": "get_weather", "arguments": {"city": "Tokyo"}}}]
```

The practical cost is narrow: a client that pins `format`/`response_format` to a
JSON schema *and* selects gpt-oss gets a 500. Any other model serves that
request, and gpt-oss serves every non-grammar request.

### Caveat on these numbers

Staging currently points at `/opt/localai/backends-test`, the master-built
backend. The 140/34 compatibility ledger was measured on the pinned backend and
has not been re-run here, so the two sets of results describe different runtimes.
