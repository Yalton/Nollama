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
