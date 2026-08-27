# Ollama-to-LocalAI Migration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Stage LocalAI with llama.cpp beside the existing Ollama service, prove the required API behavior, cut over only on passing gates, and remove the approved unused Qwen2.5 Coder tags without deleting shared model blobs manually.

**Architecture:** Ollama remains the untouched rollback service while LocalAI runs on host port `11435`. Selected GGUF artifacts are exposed through a dedicated LocalAI model directory with checksum verification; after compatibility and performance verification, LocalAI may take host port `11434`. Model cleanup is the final contraction step and is limited to the two explicitly approved Qwen2.5 Coder tags.

**Tech Stack:** Docker Compose, LocalAI v4.9 CUDA 12 image, llama.cpp, GGUF, NVIDIA Container Toolkit, Ollama 0.32.12, `curl`, `jq`, shell smoke tests.

**Spec:** `docs/superpowers/specs/2026-08-27-ollama-localai-migration-design.md`

## Global Constraints

- Preserve `/home/yalt/Documents/Docker/Ollama/docker-compose.yml` and `/opt/ollama` until the seven-day rollback soak ends.
- Keep at least 40 GiB free on the root filesystem throughout staging.
- Never manually delete files under `/opt/ollama/models/blobs`.
- Keep LocalAI on host port `11435` until every required compatibility gate passes.
- Set LocalAI to one active backend, one request slot, 32,768 initial context, and a three-minute idle timeout.
- Do not enable authentication or change consumer configuration during this migration.
- Do not remove `llava:latest`, `qwen3-vl:latest`, `qwen3:14b`, either Qwen3
  32B tag, or any model other than the approved Qwen2.5 Coder pair.
- Do not stage or commit unrelated files from the dirty monorepo.

---

### Task 1: Capture rollback state and Ollama baselines

**Files:**
- Create remotely: `/home/yalt/Documents/Docker/LocalAI/baseline/`
- Read only: `/home/yalt/Documents/Docker/Ollama/docker-compose.yml`
- Read only: `/opt/ollama/models/manifests/`

**Interfaces:**
- Consumes: live Ollama API at `http://192.168.50.210:11434` and Docker metadata.
- Produces: timestamped, redacted baseline artifacts and a verified Ollama restore command.

- [ ] **Step 1: Record the exact current service and storage state**

Run:

```bash
ssh 192.168.50.210 'mkdir -p /home/yalt/Documents/Docker/LocalAI/baseline/20260827'
ssh 192.168.50.210 'docker inspect ollama-ollama-1 > /home/yalt/Documents/Docker/LocalAI/baseline/20260827/ollama-container.json'
ssh 192.168.50.210 'docker image inspect ollama/ollama:0.32.12 > /home/yalt/Documents/Docker/LocalAI/baseline/20260827/ollama-image.json'
ssh 192.168.50.210 'ollama list > /home/yalt/Documents/Docker/LocalAI/baseline/20260827/ollama-list.txt'
ssh 192.168.50.210 'df -h / > /home/yalt/Documents/Docker/LocalAI/baseline/20260827/df-before.txt'
ssh 192.168.50.210 'cp -p /home/yalt/Documents/Docker/Ollama/docker-compose.yml /home/yalt/Documents/Docker/LocalAI/baseline/20260827/ollama-compose.yml'
```

Expected: all commands exit zero, the existing compose file is preserved byte-for-byte, and free space is at least 40 GiB.

- [ ] **Step 2: Record model manifests, Modelfiles, and checksums**

Run:

```bash
ssh 192.168.50.210 'find /opt/ollama/models/manifests -type f -print > /home/yalt/Documents/Docker/LocalAI/baseline/20260827/manifest-files.txt'
ssh 192.168.50.210 'sha256sum /opt/ollama/models/blobs/* > /home/yalt/Documents/Docker/LocalAI/baseline/20260827/ollama-blobs.sha256'
ssh 192.168.50.210 'for model in qwen3.8:27b qwen3.6:27b qwen3-coder:30b gpt-oss:20b mxbai-embed-large:latest qwen3:14b qwen3:32b qwen3:32b-ctx10k qwen3-vl:latest llava:latest; do ollama show --modelfile "$model" > "/home/yalt/Documents/Docker/LocalAI/baseline/20260827/modelfile-${model//\//_}.txt"; done'
```

Expected: every retained model produces a Modelfile and the checksum list is non-empty. Do not edit any of these artifacts.

- [ ] **Step 3: Capture contract probes and endpoint counts**

Use harmless fixed prompts and no authorization headers. Save only status, headers, response shape, requested model, and embedding dimensions; do not save prompts, embeddings, or response bodies containing user data.

Run:

```bash
ssh 192.168.50.210 'curl -fsS http://127.0.0.1:11434/api/version > /home/yalt/Documents/Docker/LocalAI/baseline/20260827/api-version.json'
ssh 192.168.50.210 'curl -fsS http://127.0.0.1:11434/api/tags > /home/yalt/Documents/Docker/LocalAI/baseline/20260827/api-tags.json'
ssh 192.168.50.210 'curl -fsS http://127.0.0.1:11434/api/ps > /home/yalt/Documents/Docker/LocalAI/baseline/20260827/api-ps.json'
ssh 192.168.50.210 'curl -fsS http://127.0.0.1:11434/v1/models > /home/yalt/Documents/Docker/LocalAI/baseline/20260827/v1-models.json'
ssh 192.168.50.210 'docker logs --since 720h ollama-ollama-1 2>&1 | grep -E "(GET|HEAD|POST).*\"/(api|v1)" | sed -E "s/.*(GET|HEAD|POST)[[:space:]]+\"([^\"]+).*/\2/" | sort | uniq -c > /home/yalt/Documents/Docker/LocalAI/baseline/20260827/endpoint-counts.txt'
```

Expected: `/api/chat`, `/api/embed`, and `/v1/chat/completions` appear in the counts and all discovery probes return valid JSON.

- [ ] **Step 4: Verify the rollback command without changing the running service**

Run `docker compose -f /home/yalt/Documents/Docker/Ollama/docker-compose.yml config` remotely and confirm it still declares `ollama/ollama:0.32.12`, `/opt/ollama:/root/.ollama`, host port `11434`, and the three existing resource environment variables. Do not bring it down or up in this task.

---

### Task 2: Add reusable LocalAI deployment and smoke-test artifacts

**Files:**
- Create: `deploy/localai/docker-compose.yml`
- Create: `deploy/localai/models/qwen3.8-27b.yaml`
- Create: `deploy/localai/models/qwen3-coder-30b.yaml`
- Create: `deploy/localai/models/mxbai-embed-large.yaml`
- Create: `deploy/localai/models/qwen3-14b.yaml`
- Create: `deploy/localai/models/qwen3-vl.yaml`
- Create: `deploy/localai/models/qwen3.6-27b.yaml`
- Create: `deploy/localai/models/gpt-oss-20b.yaml`
- Create: `deploy/localai/models/qwen3-32b.yaml`
- Create: `deploy/localai/models/qwen3-32b-ctx10k.yaml`
- Create: `deploy/localai/models/llava.yaml`
- Create: `deploy/localai/smoke.sh`
- Create: `deploy/localai/README.md`

**Interfaces:**
- Consumes: local model files under `/models` and LocalAI HTTP port `8080` inside the container.
- Produces: a pinned, restartable staging service on host port `11435` and repeatable endpoint probes.

- [ ] **Step 1: Pull and inspect the candidate image before writing its digest**

Run remotely:

```bash
docker manifest inspect --verbose localai/localai:latest-gpu-nvidia-cuda-12
docker pull localai/localai:latest-gpu-nvidia-cuda-12
docker image inspect localai/localai:latest-gpu-nvidia-cuda-12 --format '{{json .RepoDigests}}'
docker image inspect localai/localai:latest-gpu-nvidia-cuda-12 --format '{{json .Config.Entrypoint}} {{json .Config.Cmd}}'
```

Record the returned immutable digest and entrypoint in `deploy/localai/README.md`. Stop if the image pull would reduce free root space below 40 GiB.

- [ ] **Step 2: Write the staging compose with the inspected immutable image**

The compose service must include the following contract:

```yaml
services:
  localai:
    image: localai/localai:latest-gpu-nvidia-cuda-12@sha256:9556115962a2efe16511cac2832a3f9b3a14c5fae276b65d6bdea10957986c11
    container_name: localai
    runtime: nvidia
    ports:
      - "127.0.0.1:11435:8080"
    volumes:
      - /opt/localai/models:/models:ro
      - /opt/localai/backends:/backends
      - /opt/localai/data:/data
      - /opt/localai/configuration:/configuration
    environment:
      LOCALAI_MAX_ACTIVE_BACKENDS: "1"
      LOCALAI_WATCHDOG_IDLE: "true"
      LOCALAI_WATCHDOG_IDLE_TIMEOUT: "3m"
      LOCALAI_THREADS: "12"
      LOCALAI_AUTOLOAD_BACKEND_GALLERIES: "false"
      LOCALAI_AUTOLOAD_GALLERIES: "false"
      LOCALAI_AUTO_UPGRADE_BACKENDS: "false"
    restart: unless-stopped
```

Use the image's inspected default entrypoint to set `/models` as the models path if the image does not default to it. Do not add API keys, public exposure changes, or model auto-download behavior.

- [ ] **Step 3: Define explicit GGUF model configurations**

Each YAML must name the exact Ollama-compatible model identifier, select `llama-cpp`, point to a relative GGUF filename, set `context_size: 32768` for generation models, set `threads: 12`, set GPU offload high enough for the backend to fill the 4090, and enable the model’s native Jinja/template handling. The embedding YAML must use `context_size: 512` and expose embeddings. The vision YAML must reference its projector file using the current LocalAI multimodal configuration key confirmed from the image/docs.

Do not copy Ollama Modelfiles into LocalAI YAML without translating the fields. Keep LocalAI YAML separate from `/opt/ollama/models/manifests`.

- [ ] **Step 4: Write the smoke test before running LocalAI**

`deploy/localai/smoke.sh` must accept one base URL and run read-only checks for `/`, `/api/version`, `/api/tags`, `/api/ps`, `/v1/models`, native `/api/chat` streaming/non-streaming, `/api/generate`, scalar and batch `/api/embed`, `/api/embeddings`, and OpenAI chat/embeddings. It must fail on non-2xx responses, invalid JSON/NDJSON, missing final `done`, missing embedding vectors, wrong embedding dimension, or missing requested model identifiers.

Run the smoke test against `http://192.168.50.210:11434` before starting LocalAI. Expected: the baseline Ollama endpoint passes; any existing Ollama limitation is recorded rather than hidden.

- [ ] **Step 5: Document staging and rollback commands**

`README.md` must contain the exact remote paths, the pinned image digest, the model-to-blob mapping, the staging start/stop commands, the port-swap commands, and the direct Ollama rollback command. It must state that `llava:latest` and all non-approved models are retained.

---

### Task 3: Stage checksum-verified model artifacts and start LocalAI

**Files:**
- Create remotely: `/opt/localai/models/`
- Create remotely: `/opt/localai/data/`
- Create remotely: `/home/yalt/Documents/Docker/LocalAI/docker-compose.yml`
- Create remotely: `/home/yalt/Documents/Docker/LocalAI/models/`

**Interfaces:**
- Consumes: Ollama GGUF blobs and the deployment artifacts from Task 2.
- Produces: a healthy LocalAI container at `192.168.50.210:11435` without changing port `11434` or `/opt/ollama`.

- [ ] **Step 1: Create isolated directories and verify the disk floor**

Run remotely:

```bash
mkdir -p /opt/localai/models /opt/localai/data /home/yalt/Documents/Docker/LocalAI/models
df -Pk / | awk 'NR==2 {print $4}'
```

Expected: the free-space value remains at least `41943040` KiB after directory creation.

- [ ] **Step 2: Create selected model links with explicit source/destination pairs**

Use hard links on the same filesystem only after confirming each source checksum against its manifest. Initial mappings are:

```text
/opt/ollama/models/blobs/sha256-f5f1dd8920d417aac2718b0bda3403da274301efdd6760b4f0f4b864ff2ad57d -> /opt/localai/models/qwen3.8-27b.gguf
/opt/ollama/models/blobs/sha256-1194192cf2a187eb02722edcc3f77b11d21f537048ce04b67ccf8ba78863006a -> /opt/localai/models/qwen3-coder-30b.gguf
/opt/ollama/models/blobs/sha256-819c2adf5ce6df2b6bd2ae4ca90d2a69f060afeb438d0c171db57daa02e39c3d -> /opt/localai/models/mxbai-embed-large.gguf
/opt/ollama/models/blobs/sha256-a8cc1361f3145dc01f6d77c6c82c9116b9ffe3c97b34716fe20418455876c40e -> /opt/localai/models/qwen3-14b.gguf
/opt/ollama/models/blobs/sha256-3291abe70f16ee9682de7bfae08db5373ea9d6497e614aaad63340ad421d6312 -> /opt/localai/models/qwen3-32b.gguf
```

Stage every retained alias, including `qwen3-vl` and `llava`, only after the
image/projector configuration is confirmed. Verify every destination with
`sha256sum` and `stat`; do not create links for the approved Qwen2.5 Coder
deletion targets.

- [ ] **Step 3: Copy only YAML/configuration files into the LocalAI directory**

Copy the reviewed YAML files from `deploy/localai/models/` to `/opt/localai/models/`. Confirm that LocalAI YAML files are separate from Ollama manifests and that `/opt/ollama` checksums remain unchanged.

- [ ] **Step 4: Deploy and inspect the container**

Run remotely:

```bash
docker compose -f /home/yalt/Documents/Docker/LocalAI/docker-compose.yml config
docker compose -f /home/yalt/Documents/Docker/LocalAI/docker-compose.yml up -d
docker ps --filter name=localai
docker logs --tail 200 localai
curl -fsS http://127.0.0.1:11435/api/version
curl -fsS http://127.0.0.1:11435/v1/models
```

Expected: the container remains running, the 4090 is detected, `/api/version` returns 200, and the staged model names are discoverable. If a model fails to load, stop the staging container, preserve its logs, and fix only the model configuration before retrying.

- [ ] **Step 5: Verify one-backend behavior and isolation**

Load each staged model separately, query `/api/ps`, and inspect `nvidia-smi`. Confirm only one LocalAI backend is resident, idle eviction occurs near three minutes, no model is loaded by both Ollama and LocalAI simultaneously, and `/opt/ollama` has no changed checksum.

---

### Task 4: Run compatibility and performance gates on port 11435

**Files:**
- Modify: `deploy/localai/smoke.sh` if a baseline-proven probe needs correction
- Create remotely: `/home/yalt/Documents/Docker/LocalAI/verification/`

**Interfaces:**
- Consumes: Ollama baselines from Task 1 and LocalAI staging service from Task 3.
- Produces: pass/fail evidence for each API family and retained model.

- [ ] **Step 1: Run the baseline smoke suite and save only redacted results**

Run `deploy/localai/smoke.sh http://192.168.50.210:11434` and store exit status, endpoint, status code, model, latency, response keys, stream framing, and embedding dimensions. Exclude prompts, embeddings, authorization headers, and response bodies.

- [ ] **Step 2: Run the same suite against LocalAI**

Run `deploy/localai/smoke.sh http://192.168.50.210:11435`. Require exact model identifiers for all retained aliases, valid NDJSON/SSE framing, final completion markers, 1024-dimensional embeddings, and no 5xx responses.

- [ ] **Step 3: Exercise feature-specific native requests**

Use fixed non-sensitive probes for:

- native tool request and native tool-call response;
- JSON schema through `format`;
- Qwen `think` behavior and reasoning separation;
- images through Qwen3.8 and Qwen3-VL;
- `keep_alive: 0` unload behavior;
- `num_ctx` and a 30–32K sentinel prompt;
- native `stop` handling;
- `/api/show` using both `name` and `model` request keys;
- cancellation, unknown model, malformed request, and batch embedding errors.

Any missing native tool call, changed reasoning field, synthetic metadata consumed by a client, context loss, or wrong error shape blocks cutover for that route.

- [ ] **Step 4: Run real consumer smoke tests**

Run the existing focused tests and live checks for SlopSuite, Omnoculi, SiliconDragon, Weltbon, AutoResearcher, AI Tinder, Airistotle, and OpenTruth. Keep clients pointed at Ollama during this task; invoke their configurable base URLs against `11435` only where the test harness supports it.

- [ ] **Step 5: Measure GPU and latency behavior**

For each retained generation model, run three warm trials with a fixed prompt. Record generation rate, prompt rate, p95 latency, peak VRAM, CPU spill, and errors. Require 100% GPU offload, no OOM/crash, at least 80% of Ollama warm throughput, and no more than 125% of Ollama warm p95 latency.

- [ ] **Step 6: Decide the cutover gate**

If every required consumer and route passes, continue to Task 5. If a native route fails, leave that route on Ollama and report the exact incompatibility; do not force a partial replacement without an explicit adapter plan.

---

### Task 5: Cut over port 11434 with an immediate rollback path

**Files:**
- Modify remotely: `/home/yalt/Documents/Docker/Ollama/docker-compose.yml`
- Modify remotely: `/home/yalt/Documents/Docker/LocalAI/docker-compose.yml`
- Preserve: `/home/yalt/Documents/Docker/LocalAI/baseline/20260827/`

**Interfaces:**
- Consumes: passing verification evidence from Task 4.
- Produces: LocalAI serving the stable host endpoint while Ollama remains restorable.

- [ ] **Step 1: Capture a final pre-cutover snapshot**

Record `docker ps`, `docker inspect`, `ss -ltnp`, `nvidia-smi`, `df -h /`, and the current Ollama API discovery responses. Require no active batch GPU workload and at least 40 GiB free.

- [ ] **Step 2: Prepare the port swap**

Create a timestamped copy of both compose files. Change Ollama’s host binding to a private rollback port only if Docker networking and the rollback command have been validated. Change LocalAI’s host binding from `127.0.0.1:11435:8080` to `192.168.50.210:11434:8080`. Do not alter container-internal ports, model directories, authentication, or Open WebUI data.

- [ ] **Step 3: Perform the swap and verify immediately**

Stop Ollama, start LocalAI, then verify:

```bash
curl -fsS http://192.168.50.210:11434/
curl -fsS http://192.168.50.210:11434/api/version
curl -fsS http://192.168.50.210:11434/api/tags
curl -fsS http://192.168.50.210:11434/v1/models
```

Run one native chat, one OpenAI chat, and one embedding request. Confirm Open WebUI still reaches its configured host endpoint and that no consumer configuration changed.

- [ ] **Step 4: Roll back immediately on any cutover failure**

If any discovery, stream, tool, embedding, consumer, GPU, timeout, or Open WebUI check fails, stop LocalAI, restore the saved Ollama compose binding to `11434`, start Ollama, wait for `/api/version` and `/api/tags`, and rerun the baseline smoke test. Preserve LocalAI logs for diagnosis.

- [ ] **Step 5: Start the seven-day rollback soak**

Monitor container health, endpoint status, model loads, GPU memory, and batch-service behavior. Do not delete any model during the soak.

---

### Task 6: Remove only the approved Qwen2.5 Coder tags after the rollback soak

**Files:**
- Read remotely: `/home/yalt/Documents/Docker/LocalAI/baseline/20260827/`
- Read remotely: `/opt/ollama/models/manifests/`
- Preserve: all retained model files and LocalAI links

**Interfaces:**
- Consumes: explicit approved targets, seven-day rollback soak, and fresh no-use evidence.
- Produces: removal of `qwen2.5-coder:32b` and `qwen2.5-coder:32b-ctx12k`, with measured disk recovery.

- [ ] **Step 1: Reconfirm deletion targets and shared-blob ownership**

Before deletion, verify both exact tags still exist, neither has been loaded since the prior audit, neither is referenced by current deployment/client configuration, and both point to the same approximately 19.85 GB model blob. If any condition fails, stop and retain both tags.

- [ ] **Step 2: Record the deletion baseline**

Save `ollama list`, `ollama ps`, `df -h /`, the two manifests, and the relevant blob checksums. Confirm no LocalAI hard link points to either Qwen2.5 blob.

- [ ] **Step 3: Remove the tags through Ollama**

Run only:

```bash
ollama rm qwen2.5-coder:32b
ollama rm qwen2.5-coder:32b-ctx12k
```

Do not run `docker system prune`, do not remove manifests manually, and do not delete any blob path by hand.

- [ ] **Step 4: Verify removal and disk recovery**

Run `ollama list`, `ollama show` for every retained model, `df -h /`, and `find`/`sha256sum` for the retained LocalAI model files. Confirm the two tags are absent, retained model IDs still resolve, the shared Qwen2.5 blob is gone only if unreferenced, and recovered space is recorded.

- [ ] **Step 5: Update the deployment README and migration record**

Record the exact removal time, pre/post disk space, tags removed, recovered bytes, retained model list, and rollback implications. Keep `llava:latest` and all other non-approved models untouched.

---

## Self-review checklist

- The spec’s expand, verify, cutover, rollback, and cleanup requirements are covered by Tasks 1–6.
- The plan uses the pull-verified image digest `sha256:9556115962a2efe16511cac2832a3f9b3a14c5fae276b65d6bdea10957986c11` for LocalAI `v4.9.0-gpu-nvidia-cuda-12`.
- No task deletes a model before a separate reconfirmation and the rollback soak.
- Model aliases that share blobs are handled as tag groups rather than assumed independent files.
- LocalAI is not allowed to bind the stable port until the direct Ollama baseline and real consumer checks pass.
