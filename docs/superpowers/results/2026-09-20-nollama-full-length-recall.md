# Full-Length Recall on Raised Context Ceilings

**Date:** 2026-09-20
**Endpoint:** staging LocalAI compatibility service, `127.0.0.1:11435`
**Method:** Place `ZEBRA-7741-QUARTZ` at the start of a generated prompt, fill
the prompt to at least 85% of the advertised context window, then request only
the code. Every request used `num_ctx` equal to the advertised ceiling,
`keep_alive: 0`, `think: false`, and `num_predict: 400`.

All seven raised configurations pass. The answer below is the complete content
answer; no response returned an error. Where an initial tokenizer estimate
landed below 85%, it is retained as an informational sizing run and the
qualifying resized run is reported as the result.

| Model | Ceiling | Prompt tokens | Answer | Result | Prefill tok/s | Peak VRAM |
| --- | ---: | ---: | --- | --- | ---: | ---: |
| `qwen3.8:27b` | 32,768 | 28,790 (87.9%) | `ZEBRA-7741-QUARTZ` | PASS | 2,275 | 23,816 MiB |
| `muse-glimmer:latest` | 98,304 | 87,634 (89.1%) | `ZEBRA-7741-QUARTZ` | PASS | 2,679 | 19,353 MiB |
| `qwen3:14b` | 40,960 | 36,253 (88.5%) | `ZEBRA-7741-QUARTZ` | PASS | 3,422 | 16,259 MiB |
| `gpt-oss:20b` | 131,072 | 116,797 (89.1%) | `ZEBRA-7741-QUARTZ` | PASS | 6,552 | 15,521 MiB |
| `nemotron-lightning:128k` | 131,072 | 118,457 (90.4%) | `ZEBRA-7741-QUARTZ` | PASS | 7,168 | 20,099 MiB |
| `hf.co/ggml-org/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-GGUF:Q4_0` | 131,072 | 118,457 (90.4%) | `ZEBRA-7741-QUARTZ` | PASS | 7,121 | 20,991 MiB |
| `nemotron-3.5-lightning:latest` | 131,072 | 118,457 (90.4%) | `ZEBRA-7741-QUARTZ` | PASS | 6,846 | 20,998 MiB |

The following compact, qualifying response summaries preserve the source
measurements behind the table. `max_vram_mib` is the maximum two-second GPU
sample taken while that request ran.

```json
{"model":"qwen3.8:27b","prompt_tokens":28790,"answer":"ZEBRA-7741-QUARTZ","error":null,"prefill_tok_s":2274.815399401958,"max_vram_mib":23816}
{"model":"muse-glimmer:latest","prompt_tokens":87634,"answer":"ZEBRA-7741-QUARTZ","error":null,"prefill_tok_s":2679.234371341749,"max_vram_mib":19353}
{"model":"qwen3:14b","prompt_tokens":36253,"answer":"ZEBRA-7741-QUARTZ","error":null,"prefill_tok_s":3421.5178201497038,"max_vram_mib":16259}
{"model":"gpt-oss:20b","prompt_tokens":116797,"answer":"ZEBRA-7741-QUARTZ","error":null,"prefill_tok_s":6552.440336198192,"max_vram_mib":15521}
{"model":"nemotron-lightning:128k","prompt_tokens":118457,"answer":"ZEBRA-7741-QUARTZ","error":null,"prefill_tok_s":7167.608848487761,"max_vram_mib":20099}
{"model":"hf.co/ggml-org/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-GGUF:Q4_0","prompt_tokens":118457,"answer":"ZEBRA-7741-QUARTZ","error":null,"prefill_tok_s":7120.790994081226,"max_vram_mib":20991}
{"model":"nemotron-3.5-lightning:latest","prompt_tokens":118457,"answer":"ZEBRA-7741-QUARTZ","error":null,"prefill_tok_s":6845.529483273681,"max_vram_mib":20998}
```

The original sizing runs for `muse-glimmer:latest` (74,930 tokens, 76.2%) and
`gpt-oss:20b` (100,301 tokens, 76.5%) both recalled exactly, but were below the
qualification threshold. Their resized second runs in the table are the
qualifying evidence.

`/api/show` after the probes reported the tested ceiling for all seven names.
Production `/api/ps` was empty before the reservation, so the approved
`keep_alive: 0` administrative unload was not needed and no production request
was sent. Staging `/api/ps` was empty at closeout. The OpenHands client
container was stopped for the approved reservation and restarted afterwards;
production Ollama logged **0** `POST` requests to chat, generate, or embed from
`2026-09-20T18:40:27Z` through closeout. No production configuration or model
definitions were changed.

No context ceiling was lowered: every raised configuration both fit and
recalled the start-of-prompt code at the required full-length threshold.
