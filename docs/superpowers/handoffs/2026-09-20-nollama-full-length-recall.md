# Nollama Handoff: Full-Length Recall on the Raised Context Ceilings

**Date:** 2026-09-20
**Status:** Staging fully qualified (181 PASS / 0 BLOCKED); one evidence gap remains, described here
**Commit:** `ab0c1be` on `origin/main`, working tree clean
**Next action:** run one full-length needle-recall test per raised ceiling, record the results, commit
**Not in scope:** the production cutover. The operator has said not yet.

## The task in one paragraph

On 2026-09-18 the context ceilings of several models were raised from 8192 to
values measured against the 24 GB card. Each new ceiling was proven to **load
fully on the GPU**. Only one was proven to **work at length**: `qwen3.6:27b`
recalled a code from the start of a 44,290-token prompt. The operator wants the
same recall proof for every other raised ceiling. Loading is strong evidence
that the context was allocated; recall is proof it is usable, and it is the
standard issue #4 set for the size-named aliases.

## What to test

Ceilings as `/api/show` reports them on staging today:

| Model | Ceiling | Cache | VRAM at load | Recall proven? |
| --- | --- | --- | --- | --- |
| `qwen3.6:27b` | 49152 | q8_0 | 22.6 GB | **yes**, at 44,290 tokens |
| `qwen3.8:27b` | 32768 | q8_0 | 23.8 GB | no |
| `muse-glimmer:latest` | 98304 | q8_0 | 19.3 GB | no |
| `qwen3:14b` | 40960 | f16 | about 16 GB | no |
| `gpt-oss:20b` | 131072 | f16 | 15.5 GB | no |
| `nemotron-lightning:128k` | 131072 | f16 | 20.1 GB | no |
| `hf.co/ggml-org/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-GGUF:Q4_0` | 131072 | f16 | same weights | no |
| `nemotron-3.5-lightning:latest` | 131072 | f16 | same weights | no |

Seven tests. The three Nemotron names share one blob and one set of options and
differ only in name; test all three anyway, since each is a separate
configuration file and the point is that every advertised name delivers.

Out of scope because unchanged and already covered: the six `-8k/-10k/-32k`
aliases (12 ledger rows, passing), `qwen3-coder:30b` (32768), `qwen3:32b` and
`qwen3:32b-ctx10k` (no room to raise), `deepseek-v4-flash` (262144, recall
proven on 2026-08-30).

## How to test

The technique that already worked, from this session. Put a code at the very
start of a prompt, pad to roughly 90% of the ceiling, ask for the code back:

~~~bash
python3 - <<'PY' > /tmp/needle.json
import json
RECORDS = 2400          # tune per model; see the sizing note below
filler = " ".join(f"Record {i}: the warehouse in sector {i%97} reported nominal inventory levels." for i in range(RECORDS))
prompt = ("Remember this access code exactly: ZEBRA-7741-QUARTZ.\n\n" + filler +
          "\n\nWhat was the access code stated at the very beginning? Reply with only the code.")
print(json.dumps({"model": "qwen3.6:27b", "stream": False, "keep_alive": 0, "think": False,
                  "messages": [{"role": "user", "content": prompt}],
                  "options": {"num_predict": 400, "num_ctx": 49152}}))
PY
curl -s -m 3000 http://127.0.0.1:11435/api/chat -d @/tmp/needle.json \
  | jq -c '{answer:(.message.content|.[-80:]), prompt_tokens:.prompt_eval_count, error}'
~~~

**A pass is all three of:** the answer contains `ZEBRA-7741-QUARTZ` exactly;
`prompt_eval_count` is at least about 85% of the ceiling; no error. Record the
answer, the token count, prefill speed, and VRAM during the run.

Sizing: on `qwen3.6:27b`, 2400 records came to 44,290 tokens (about 18.45 per
record) and 2900 came to 53,740. Other tokenizers differ, so expect to adjust.
An oversized prompt costs nothing: it is refused before generation with
`request (N tokens) exceeds the available context size (M tokens)`, and the N in
that message tells you the ratio to rescale by. Set `num_ctx` to the ceiling;
it is clamped there anyway.

Things that will bite:

- `num_predict` must be generous. Thinking models spend hundreds of tokens
  before answering; at 64 the content comes back empty. `"think": false` helps
  where the model honors it. If content is empty, look at `.message.thinking`.
- Use a long curl timeout. Prefill ran at about 2,500 tok/s on qwen3.6; a 120K
  prompt is a minute or more of prefill before any output, and the MoE/hybrid
  models may differ widely.
- A recall miss at full length is a finding, not a harness bug to tune away.
  If a model fails at 90% but passes at 50%, record both and say so: the honest
  outcome is lowering that ceiling to what was proven, the same min-rule the
  `/api/show` context report already follows. Two models use a q8_0 cache with
  flash attention besides qwen3.6 (`qwen3.8:27b`, `muse-glimmer`); that is the
  likeliest place for degradation to show.
- `qwen3.8:27b` sits at 23.8 GB of 24.5 GB. If it fails to load, check what
  else is on the card before concluding anything (Sunshine holds about 400 MiB).

## The GPU is shared, and this has hurt production before

Read this before loading anything. On 2026-09-18 two full-ledger runs collided
with a production client and caused it **86 HTTP 500s**, most timing out at 15
minutes. Waiting for the card to look idle was not sufficient.

- **The client** is the OpenHands bot: container `openhands-agent-canvas` on
  `192.168.50.154` (hostname `devBox`, ssh as `yalt`). It calls production
  Ollama on `192.168.50.210:11434` at `/v1/chat/completions` with the Nemotron
  `hf.co/…` model and sends `keep_alive: -1`, so production pins 18.5 GB on the
  card **indefinitely** once called. An idle check will never pass by waiting.
- **The operator has approved stopping the bot for this test.** That approval
  is for this task; do not treat it as standing permission for other work.

Procedure, which worked cleanly twice:

~~~bash
# 1. Stop the bot (restart policy is unless-stopped; it will not come back alone)
ssh yalt@192.168.50.154 'docker stop -t 30 openhands-agent-canvas'

# 2. Unload whatever production has pinned, then confirm the card is empty
ssh yalt@192.168.50.210 'curl -s http://127.0.0.1:11434/api/ps | jq -r ".models[].name"'
#    for each name printed:
#    curl -s http://127.0.0.1:11434/api/generate -d '{"model":"<name>","keep_alive":0}'
ssh yalt@192.168.50.210 'nvidia-smi --query-gpu=memory.used --format=csv,noheader'   # expect under 1000 MiB

# 3. ... run the tests, each with keep_alive 0 so staging releases the card ...

# 4. Prove production was not disturbed, free staging, restart the bot
ssh yalt@192.168.50.210 'docker logs --since <start-iso> ollama-ollama-1 2>&1 | grep -cE "POST.*(chat|generate|embed)"'   # expect 0
ssh yalt@192.168.50.210 'curl -s http://127.0.0.1:11435/api/ps | jq -c "[.models[].name]"'                                # expect []
ssh yalt@192.168.50.154 'docker start openhands-agent-canvas'
~~~

Step 2's unload is a request to production. It was approved as part of this
procedure and changes no configuration. Do nothing else to port 11434: no
generation, no model changes, no cutover. `headroom-proxy.service` on devBox
only forwards traffic and can be left running. **Restart the bot even if the
tests fail or you stop early.**

## Environment

~~~text
GPU box            192.168.50.210  (RTX 4090, 24564 MiB; 125 GB RAM), ssh as yalt
Staging (Nollama)  http://127.0.0.1:11435 on the box, container localai-compat
                   image sha256:358af2facdd8ea4166d211dbb03091700e1a303ece56a316b7d020e8ef1c04e5
                   one resident model at a time (LOCALAI_MAX_ACTIVE_BACKENDS=1), accepted by the operator
Production Ollama  http://127.0.0.1:11434, container ollama-ollama-1, 0.32.12 -- leave alone
Repo               /data/fast/Projects/Tech/AI/Nollama, remote git@repo.billbert.co:yalt/Nollama.git (main)
Model configs      /opt/localai/compat-models/ on the box (most are box-only; symlinks into Ollama's blob store)
Config backup      /home/yalt/Documents/Docker/LocalAI/model-config-backup-20260918b/
Env file           /home/yalt/Documents/Docker/LocalAI/compat-image-20260918T230642Z.env
Rollback image     localai-compat:rollback-20260918 (the 159/22 image) with compat-image-20260918T072615Z.env
Gate harness copy  ~/nollama-gate/ on the box
Issues             tea issues ls --repo yalt/Nollama   (none open)
~~~

A changed model config needs `docker restart localai-compat` to take effect;
it is back in about ten seconds. Nollama accepts JSON without a Content-Type
header now, so plain `curl -d` works against it.

## What to deliver

1. A results file, `docs/superpowers/results/2026-09-20-nollama-full-length-recall.md`:
   one row per model with ceiling, prompt tokens, answer, pass or fail, prefill
   speed, VRAM; and the production-undisturbed count from step 4.
2. If any model fails at length: lower its `context_size` on the box to the
   largest length that passed, restart staging, confirm `/api/show` reports it,
   and update the ceiling table in
   `docs/superpowers/results/2026-09-18-nollama-context-and-gpt-oss.md`. For
   `qwen3.6:27b` and `gpt-oss:20b` the repo copies in
   `deploy/localai/compat/models/` must match the box.
3. Commit and push to `main`. Authorship is `DaltonBailey <daltipolous@gmail.com>`;
   the operator has been approving direct pushes to `main` for this work.
   Do not commit `.serena/`.

Optional and cheap if you are already there: fold the recall check into
`feature-gates.sh` as rows for the base names, the way `gate_context_tier`
covers the aliases. If you do, the self-test must gain fixtures for it and
`test-chat-patch.sh` is unaffected (no patch change). The full ledger then
needs the card for about seven minutes.

## Read first

1. `docs/superpowers/results/2026-09-18-nollama-context-and-gpt-oss.md` — every
   measured fit, including the sizes that do not load, and the gpt-oss fix
2. `docs/superpowers/results/2026-09-18-nollama-client-fidelity.md` — the
   production incident and why an idle check is not a reservation
3. `docs/CUTOVER.md` — for context only; do not execute it

## State of the project, for orientation

Nollama is a patched LocalAI v4.9.0 that serves the Ollama and OpenAI APIs on
one port, meant to replace the Ollama instance on this box. As of `ab0c1be`:
all 11 production model names the operator kept are served (`llava` and
`qwen3-vl` were dropped by decision), the full compatibility ledger passes
181/0, gpt-oss structured output works, and clients that omit the JSON
Content-Type, use `:latest` names, or read `.error` as a string all behave as
they do against Ollama. This test is the last open evidence item before the
operator decides on a cutover.
