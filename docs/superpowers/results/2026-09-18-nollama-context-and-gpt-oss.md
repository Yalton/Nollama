# Context Ceilings and the gpt-oss Structured-Output Defect

**Date:** 2026-09-18
**Staging image:** `sha256:358af2facdd8ea4166d211dbb03091700e1a303ece56a316b7d020e8ef1c04e5`
**Rollback image:** `localai-compat:rollback-20260918` (`sha256:94fa956d…`, the 159/22 image)
**Config backup on the box:** `/home/yalt/Documents/Docker/LocalAI/model-config-backup-20260918b/`

## gpt-oss structured output (issue #1): root cause and fix

This was recorded as a backend limit specific to the MXFP4 weights. It is
neither. With backend stderr captured from a debug container, the failing
request logs:

```text
W common_chat_peg_parse: unparsed peg-native output: {"city":"Paris"}
```

The grammar worked and the model produced the right JSON. The throw comes
afterwards, from llama.cpp's gpt-oss chat parser, which only accepts harmony
output (`<|channel|>final<|message|>…`). LocalAI sends a raw GBNF whose root
forces `{` as the first token, so the model never opens a channel, the parser
rejects its own model's output, and the C++ exception reaches the client as
gRPC's generic `Unexpected error in RPC handling`. Other models pass because
their parsers accept bare content. llama.cpp's own gpt-oss handler builds a
harmony-aware grammar from `json_schema`, but LocalAI's backend has no request
field that carries a schema; the `json_schema` passthrough in
`grpc-server.cpp` reads a key nothing ever sets.

Fix, in two parts:

- **Configuration:** `function.grammar.prefix: "<|channel|>final<|message|>"`
  on the gpt-oss models. LocalAI already wraps schema grammars as
  `root ::= "<prefix>" realvalue`, so this alone fixes `format: {schema}` and
  `response_format: json_schema`.
- **Patch:** JSON mode (`format: "json"`, `json_object`) used the constant
  `functions.JSONBNF` and ignored the prefix. `jsonModeGrammar` now honors it.

| Request on `gpt-oss:20b` | Before | After |
| --- | --- | --- |
| `/api/chat` `format: "json"` | 500 | `{"city":"Paris"}` |
| `/api/chat` `format: {schema}` | 500 | `{"city":"Paris"}` |
| same, streaming | 500 | `{"city":"Paris"}` |
| `/v1/chat/completions` `json_schema` | 500 | `{"city":"Paris"}` |
| `/api/generate` `format: {schema}` | 500 | `{"city":"Paris"}` |
| tool calling | works | works (`get_weather {"city":"Tokyo"}`) |

Cost: the prefix opens the final channel directly, so a constrained request
skips the analysis channel. Unconstrained requests still think.

### Full ledger, 2026-09-19: 181 PASS / 0 BLOCKED

Run on image `358af2fa…` with the production client stopped by the operator's
leave and the card confirmed empty (769 MiB); production logged no inference
request during it, and the client was restarted afterwards.

| | 2026-08-30 | 2026-09-18 | 2026-09-19 |
| --- | --- | --- | --- |
| PASS | 152 | 159 | **181** |
| BLOCKED | 22 | 22 | **0** |

The 22 rows that were blocked since the first ledger all pass. The run took
seven minutes against fifty: the earlier run spent 2,416 s in `structured_json`
alone, retrying and cooling down on the failing gpt-oss rows, which now take 7 s.
Same 181 rows in both files.

Ledger: `2026-09-19-feature-gates-full-pass.tsv`
(`532e1675a48c1d8f99637118f3b2b9cfe5120834976be06bf4bef9b7f0a56753`), harness
`0753928624b9c0dfe4928d3218ecb088e8ce98b2a5c1a21593acc7af95bd85a3`.

## Context ceilings

Production Ollama logs `vram-based default context … default_num_ctx=32768` on
this card, so the 8192 ceilings here were a fourfold regression for any client
that does not set `num_ctx`, not parity as previously recorded.

Each ceiling below was set from a load on the 24 GB card with everything
resident on the GPU (generation speed confirms no CPU spill).

| Model | Was | Now | Cache | VRAM at load | Notes |
| --- | --- | --- | --- | --- | --- |
| `qwen3.6:27b` | 8192 | **49152** | q8_0 | 22.6 GB | projector resident; f16 tops out at 40960 (23.6 GB), q8_0 at 65536 (23.2 GB) |
| `qwen3.8:27b` | 8192 | **32768** | q8_0 | 23.8 GB | already 23.1 GB at 8192; thin margin, 49152 does not load |
| `muse-glimmer:latest` | 8192 | **98304** | q8_0 | 19.3 GB | |
| `qwen3:14b` | 8192 | **40960** | f16 | about 16 GB | its trained maximum |
| `gpt-oss:20b` | 32768 | **131072** | f16 | 15.5 GB | sliding-window attention keeps the cache small |
| `nemotron-lightning:128k`, the `hf.co/…` name, `nemotron-3.5-lightning` | —, 32768, 32768 | **131072** | f16 | 20.1 GB | 200 tok/s |
| `qwen3:32b`, `qwen3:32b-ctx10k` | 8192, 10240 | unchanged | | | 20.2 GB of weights leave no room |
| `qwen3-coder:30b`, `deepseek-v4-flash` | 32768, 262144 | unchanged | | | |

Long-context proof on `qwen3.6:27b`: a code placed at the start of a
44,290-token prompt was recalled exactly (`ZEBRA-7741-QUARTZ`), prefill at
2,490 tok/s. A 53,740-token prompt was refused with `request (53740 tokens)
exceeds the available context size (49152 tokens)`: overflow is an explicit
error here, not silent truncation.

`flash_attention` and a q8_0 KV cache trade a small amount of attention
precision for roughly half the cache memory. The recall test above ran with
them enabled.

## Removed

`llava:latest` and `qwen3-vl:latest` were removed from staging at the
operator's request (configs moved to the backup directory, symlinks deleted).
Production Ollama still has both. `qwen3-vl` never loaded here (issue #2).
Vision is served by `qwen3.6:27b`, `qwen3.8:27b`, `muse-glimmer` and
`moondream`.

## Still open

Nothing blocks a cutover. One behaviour to know before it: one model is
resident at a time, which the operator has accepted. A client that pins a model
with `keep_alive: -1` (the OpenHands bot does) holds the card until another
request evicts it.
