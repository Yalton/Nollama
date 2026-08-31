# Nollama Final Handoff

**Date:** 2026-08-30  
**Status:** Good stopping point; pushed to `origin/main`  
**Commit:** `c4436b3` — `test(nollama): qualify context tiers and soak`

## Verdict

Nollama is a staging-qualified Ollama-compatible replacement for the tested
core workflows. It is not a universal replacement for every Ollama model or
feature because GPT-OSS structured-output grammar paths remain blocked and the
qwen3-vl model decision is still open.

## Verified

- Six qwen3.6 and gpt-oss context aliases: **12/12 PASS** with tokenizer-sized
  prompts, exact ordered needle recall, and `/api/show` configuration checks.
- Full compatibility ledger: **152 PASS / 22 BLOCKED**. All 22 blocks are the
  documented GPT-OSS grammar/schema limitation.
- Staging soak on `127.0.0.1:11435`: **23 cycles / 7200 seconds / zero fatal
  log matches**.
- Production Ollama on `127.0.0.1:11434`: version probe only; no generation,
  mutation, or cutover request.

## Open remote issues

- [#1 — gpt-oss:20b structured output](https://repo.billbert.co/yalt/Nollama/issues/1)
  remains open. The final update records 22 failing grammar-path probes across
  native chat, OpenAI chat, and native generate. Normal chat, tools, streaming,
  embeddings, and context qualification pass.
- [#2 — qwen3-vl GGUF rejection](https://repo.billbert.co/yalt/Nollama/issues/2)
  remains an optional model decision.
- [#4 — context tiers](https://repo.billbert.co/yalt/Nollama/issues/4) has a
  complete behavioral evidence package; close it as tracker housekeeping when
  desired.

## Evidence

- [Context qualification report](../results/2026-08-30-nollama-context-tiers.md)
- [Ledger manifest](../results/2026-08-30-nollama-ledger-summary.json)
- [Staging soak summary](../results/2026-08-30-nollama-staging-soak.txt)
- [Production safety capture](../results/2026-08-30-nollama-production-safety.txt)
- [Final remote state](../results/2026-08-30-nollama-final-state.txt)

Final hashes:

```text
feature-gates.sh  e3069e77642bdba551da85a94331afe71bb570f400cda31bed83ee3f9a2b88ec
full ledger       8cb77aa4bf09640c8c6a2a3522cd18f3cf42205fea065f3528de83f46516adc3
staging soak      c617aa90d768362681d7040479cef7eaebffd4fc3ce3a9f9f8ec0f1060863014
```

## Resume boundary

Do not cut over production without an explicit user decision. If broader
compatibility is needed later, start with issue #1 and obtain the underlying
GPT-OSS grammar exception from a debug backend or upstream reproduction.
