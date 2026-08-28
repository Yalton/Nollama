# LocalAI staging deployment

This directory stages LocalAI beside the existing Ollama service on `mlbox`
(`192.168.50.210`). It preserves Ollama on host port `11434` and exposes the
staging service on loopback host port `11435` until the compatibility and
performance gates pass.

## Compatibility test (staging only)

The test-only Docker Compose project is documented in the [compatibility
feature-gate plan](../../docs/superpowers/plans/2026-08-27-ollama-compatibility-feature-gates.md)
and uses the isolated `localai-compat` container with model files under
`/opt/localai/compat-models`. The latest redacted result is in the
[compatibility feature-gate result](../../docs/superpowers/results/2026-08-27-ollama-compatibility-feature-gates.md).

That run passed model discovery and all embedding contracts, but the feature
harness also recorded one root-response-shape discovery block. Native Ollama
tool and several capability/survival gates remain blocked. No cutover occurred:
Ollama remains the active service on `11434`, and the compatibility container
was stopped after testing.

## Image

- Image: `localai/localai:latest-gpu-nvidia-cuda-12`
- Immutable digest:
  `sha256:9556115962a2efe16511cac2832a3f9b3a14c5fae276b65d6bdea10957986c11`
- Inspected image label: `v4.9.0-gpu-nvidia-cuda-12`
- Inspected entrypoint: `/entrypoint.sh`
- The compose command explicitly runs `local-ai run` with `/models`, `/data`,
  `/backends`, and the Ollama-compatible root health endpoint.
- The model directory is mounted read-only because its GGUFs are hard links to
  Ollama's content-addressed blobs. The backend directory is persistent and
  writable so LocalAI can install the pinned CUDA 12 llama.cpp backend once.

The image was pulled before staging. Root free space was approximately 64 GiB
after the pull, above the 40 GiB migration floor.

## Backend

The base LocalAI image declares `/backends` as a volume and does not ship the
llama.cpp backend payload in that directory. Install the exact backend OCI
manifest before starting the service:

```bash
sudo mkdir -p /opt/localai/backends
docker run --rm \
  -v /opt/localai/backends:/backends \
  localai/localai:latest-gpu-nvidia-cuda-12@sha256:9556115962a2efe16511cac2832a3f9b3a14c5fae276b65d6bdea10957986c11 \
  backends install \
  oci://quay.io/go-skynet/local-ai-backends:latest-gpu-nvidia-cuda-12-llama-cpp@sha256:cc8c4c4945715d6d70f172a217691f973c2eabd81140476d992c047a418cfad8 \
  llama-cpp \
  --backends-path /backends
```

The backend manifest was inspected before installation and resolved to
`sha256:cc8c4c4945715d6d70f172a217691f973c2eabd81140476d992c047a418cfad8`.
The compose service disables backend and model gallery autoload/upgrade, so a
restart does not silently fetch a moving `latest` backend.

## Model mappings

The model files are hard links to the existing content-addressed Ollama blobs;
they do not create another full copy. The source filename is the Ollama blob
digest, and the destination is the LocalAI-facing filename.

| API model name | LocalAI file | Ollama source blob | Size |
| --- | --- | --- | ---: |
| `qwen3.8:27b` | `qwen3.8-27b.gguf` | `sha256:f5f1dd8920d417aac2718b0bda3403da274301efdd6760b4f0f4b864ff2ad57d` | 16,810,714,464 |
| `qwen3.8:27b` projector | `qwen3.8-27b-mmproj.gguf` | `sha256:ac3714bfdddeca31351f2752bf1a63f266f4df87c0b68c895e44945ca704448e` | 931,146,016 |
| `qwen3.6:27b` | `qwen3.6-27b.gguf` | `sha256:83c54730a5fea8a0958598c01617c1419c431e93b33bacf980b49a420c798926` | 17,420,420,832 |
| `qwen3-coder:30b` | `qwen3-coder-30b.gguf` | `sha256:1194192cf2a187eb02722edcc3f77b11d21f537048ce04b67ccf8ba78863006a` | 18,556,688,736 |
| `gpt-oss:20b` | `gpt-oss-20b.gguf` | `sha256:e7b273f9636059a689e3ddcab3716e4f65abe0143ac978e46673ad0e52d09efb` | 13,793,422,144 |
| `mxbai-embed-large:latest` | `mxbai-embed-large.gguf` | `sha256:819c2adf5ce6df2b6bd2ae4ca90d2a69f060afeb438d0c171db57daa02e39c3d` | 669,603,712 |
| `qwen3:14b` | `qwen3-14b.gguf` | `sha256:a8cc1361f3145dc01f6d77c6c82c9116b9ffe3c97b34716fe20418455876c40e` | 9,276,184,896 |
| `qwen3:32b` | `qwen3-32b.gguf` | `sha256:3291abe70f16ee9682de7bfae08db5373ea9d6497e614aaad63340ad421d6312` | 20,201,240,160 |
| `qwen3:32b-ctx10k` | `qwen3-32b.gguf` | `sha256:3291abe70f16ee9682de7bfae08db5373ea9d6497e614aaad63340ad421d6312` (shared) | 20,201,240,160 |
| `qwen3-vl:latest` | `qwen3-vl.gguf` | `sha256:ed12a4674d727a74ac4816c906094ea9d3119fbea46ca93288c3ce4ffbe38c55` | 6,140,392,576 |
| `llava:latest` | `llava.gguf` | `sha256:170370233dd5c5415250a2ecd5c71586352850729062ccef1496385647293868` | 4,108,916,992 |
| `llava:latest` projector | `llava-mmproj.gguf` | `sha256:72d6f08a42f656d36b356dbe0920675899a99ce21192fd66266fb7d82ed07539` | 624,434,368 |

Qwen3.8's Ollama manifest has a separate `mmproj` layer, so its YAML points at
the staged projector. Qwen3.6 and Qwen3-VL carry their vision metadata in the
main GGUFs and have no separate projector layer, so those YAMLs intentionally
have no `mmproj` field. LLaVA has a separate projector and is mapped likewise.

The two approved cleanup targets are deliberately not staged:

- `qwen2.5-coder:32b`
- `qwen2.5-coder:32b-ctx12k`

All retained aliases above are staged for discovery and verification. The
original Ollama tags and blob store remain untouched during this phase.

## Stage and verify

From the host:

```bash
sudo mkdir -p /opt/localai/models /opt/localai/backends /opt/localai/data /opt/localai/configuration \
  /home/yalt/Documents/Docker/LocalAI/models
```

From the workstation, copy only the reviewed deployment files to the host:

```bash
scp deploy/localai/docker-compose.yml \
  yalt@192.168.50.210:/home/yalt/Documents/Docker/LocalAI/docker-compose.yml
scp deploy/localai/models/*.yaml \
  yalt@192.168.50.210:/home/yalt/Documents/Docker/LocalAI/models/
ssh yalt@192.168.50.210 \
  'sudo cp -p /home/yalt/Documents/Docker/LocalAI/models/*.yaml /opt/localai/models/'
```

Create the hard links only after checking that the source paths are present:

```bash
ssh yalt@192.168.50.210 bash -s <<'REMOTE'
set -e
sudo test -f /opt/ollama/models/blobs/sha256-f5f1dd8920d417aac2718b0bda3403da274301efdd6760b4f0f4b864ff2ad57d
sudo test -f /opt/ollama/models/blobs/sha256-ac3714bfdddeca31351f2752bf1a63f266f4df87c0b68c895e44945ca704448e
sudo test -f /opt/ollama/models/blobs/sha256-83c54730a5fea8a0958598c01617c1419c431e93b33bacf980b49a420c798926
sudo test -f /opt/ollama/models/blobs/sha256-1194192cf2a187eb02722edcc3f77b11d21f537048ce04b67ccf8ba78863006a
sudo test -f /opt/ollama/models/blobs/sha256-e7b273f9636059a689e3ddcab3716e4f65abe0143ac978e46673ad0e52d09efb
sudo test -f /opt/ollama/models/blobs/sha256-819c2adf5ce6df2b6bd2ae4ca90d2a69f060afeb438d0c171db57daa02e39c3d
sudo test -f /opt/ollama/models/blobs/sha256-a8cc1361f3145dc01f6d77c6c82c9116b9ffe3c97b34716fe20418455876c40e
sudo test -f /opt/ollama/models/blobs/sha256-3291abe70f16ee9682de7bfae08db5373ea9d6497e614aaad63340ad421d6312
sudo test -f /opt/ollama/models/blobs/sha256-ed12a4674d727a74ac4816c906094ea9d3119fbea46ca93288c3ce4ffbe38c55
sudo test -f /opt/ollama/models/blobs/sha256-170370233dd5c5415250a2ecd5c71586352850729062ccef1496385647293868
sudo test -f /opt/ollama/models/blobs/sha256-72d6f08a42f656d36b356dbe0920675899a99ce21192fd66266fb7d82ed07539
sudo ln /opt/ollama/models/blobs/sha256-f5f1dd8920d417aac2718b0bda3403da274301efdd6760b4f0f4b864ff2ad57d /opt/localai/models/qwen3.8-27b.gguf
sudo ln /opt/ollama/models/blobs/sha256-ac3714bfdddeca31351f2752bf1a63f266f4df87c0b68c895e44945ca704448e /opt/localai/models/qwen3.8-27b-mmproj.gguf
sudo ln /opt/ollama/models/blobs/sha256-83c54730a5fea8a0958598c01617c1419c431e93b33bacf980b49a420c798926 /opt/localai/models/qwen3.6-27b.gguf
sudo ln /opt/ollama/models/blobs/sha256-1194192cf2a187eb02722edcc3f77b11d21f537048ce04b67ccf8ba78863006a /opt/localai/models/qwen3-coder-30b.gguf
sudo ln /opt/ollama/models/blobs/sha256-e7b273f9636059a689e3ddcab3716e4f65abe0143ac978e46673ad0e52d09efb /opt/localai/models/gpt-oss-20b.gguf
sudo ln /opt/ollama/models/blobs/sha256-819c2adf5ce6df2b6bd2ae4ca90d2a69f060afeb438d0c171db57daa02e39c3d /opt/localai/models/mxbai-embed-large.gguf
sudo ln /opt/ollama/models/blobs/sha256-a8cc1361f3145dc01f6d77c6c82c9116b9ffe3c97b34716fe20418455876c40e /opt/localai/models/qwen3-14b.gguf
sudo ln /opt/ollama/models/blobs/sha256-3291abe70f16ee9682de7bfae08db5373ea9d6497e614aaad63340ad421d6312 /opt/localai/models/qwen3-32b.gguf
sudo ln /opt/ollama/models/blobs/sha256-ed12a4674d727a74ac4816c906094ea9d3119fbea46ca93288c3ce4ffbe38c55 /opt/localai/models/qwen3-vl.gguf
sudo ln /opt/ollama/models/blobs/sha256-170370233dd5c5415250a2ecd5c71586352850729062ccef1496385647293868 /opt/localai/models/llava.gguf
sudo ln /opt/ollama/models/blobs/sha256-72d6f08a42f656d36b356dbe0920675899a99ce21192fd66266fb7d82ed07539 /opt/localai/models/llava-mmproj.gguf
for path in /opt/localai/models/*.gguf; do
  sudo test -f "$path"
done
sudo stat -c '%i %s %n' /opt/ollama/models/blobs/sha256-f5f1dd8920d417aac2718b0bda3403da274301efdd6760b4f0f4b864ff2ad57d /opt/localai/models/qwen3.8-27b.gguf
sudo stat -c '%i %s %n' /opt/ollama/models/blobs/sha256-ac3714bfdddeca31351f2752bf1a63f266f4df87c0b68c895e44945ca704448e /opt/localai/models/qwen3.8-27b-mmproj.gguf
sudo sha256sum /opt/localai/models/*.gguf
REMOTE
```

The `stat` output must show the same inode and size for each source/destination
pair. The SHA-256 values must equal the source digest in the mapping table.
Do not create links for either approved Qwen2.5 Coder cleanup target.

Finally, validate and start the staged service:

```bash
docker compose -f /home/yalt/Documents/Docker/LocalAI/docker-compose.yml config
docker compose -f /home/yalt/Documents/Docker/LocalAI/docker-compose.yml up -d
docker ps --filter name=localai
docker logs --tail 200 localai
```

From the workstation, after the container is healthy:

```bash
./deploy/localai/smoke.sh http://192.168.50.210:11434
ssh -N -L 11435:127.0.0.1:11435 yalt@192.168.50.210
./deploy/localai/smoke.sh http://127.0.0.1:11435
./deploy/localai/feature-gates.sh http://127.0.0.1:11435
```

The SSH tunnel is required because the staging listener is deliberately bound
to host loopback. Keep the terminal running the tunnel open while the probes
run. The feature-gate script covers `/api/show`, native/OpenAI tool calls,
structured JSON, Qwen thinking separation, both vision models, a large-context
request with `num_ctx`, native stop handling, `keep_alive: 0`, cancellation
survival, and malformed-request errors.

The default smoke suite requires all ten retained model names. Override the
model list only for a focused check, for example:

```bash
REQUIRED_MODELS=qwen3.8:27b,mxbai-embed-large:latest \
  ./deploy/localai/smoke.sh http://192.168.50.210:11435
```

## Observed staging result (2026-08-27)

The staged container started healthy and advertised all ten retained aliases.
The baseline smoke suite passed against Ollama, while the LocalAI smoke suite
passed discovery, chat, generation, and `/api/embed` before stopping at the
legacy embedding shape: LocalAI v4.9 returns `embeddings: [[...]]` from
`/api/embeddings`, while the Ollama contract used here returns `embedding: [...]`.

The remaining gates also found these cutover blockers:

- `/api/show` returns 404 for the tagged YAML names because the v4.9 handler
  strips the tag before looking up the exact configured name.
- Native Qwen3.8 tool calls, structured JSON, thinking separation, image input,
  30K-context sentinel retrieval, stop behavior, and `keep_alive: 0` did not
  meet the Ollama contract. OpenAI tool calls did pass.
- Qwen3.6 fails the bundled llama.cpp metadata check; GPT-OSS is an unsupported
  `gptoss` architecture; Qwen3 32B at 32K context exhausts the 4090 KV cache;
  and Qwen3-VL fails on a missing `qwen3vl.rope.dimension_sections` key.

The LocalAI container is intentionally stopped after these probes so it cannot
hold GPU memory while Ollama and the batch services remain in use. No port
cutover or model deletion was performed. The v4.9 Ollama response structures
are defined in the [LocalAI schema](https://github.com/mudler/LocalAI/blob/v4.9.0/core/schema/ollama.go),
and the embedding implementation documents the plural response field in
[embed.go](https://github.com/mudler/LocalAI/blob/v4.9.0/core/http/endpoints/ollama/embed.go).

## Cutover and rollback

Do not run the cutover commands until the native Ollama, OpenAI, vision,
consumer, and performance gates in the migration plan pass.

The intended cutover is:

```bash
cp -p /home/yalt/Documents/Docker/LocalAI/docker-compose.yml \
  /home/yalt/Documents/Docker/LocalAI/docker-compose.staging.yml
docker compose -f /home/yalt/Documents/Docker/Ollama/docker-compose.yml down
# Change only the LocalAI published port from 127.0.0.1:11435:8080 to
# 192.168.50.210:11434:8080, preserving the verified LAN-only exposure.
docker compose -f /home/yalt/Documents/Docker/LocalAI/docker-compose.yml up -d --force-recreate
./deploy/localai/smoke.sh http://192.168.50.210:11434
```

The direct rollback is:

```bash
docker compose -f /home/yalt/Documents/Docker/LocalAI/docker-compose.yml down
cp -p /home/yalt/Documents/Docker/LocalAI/docker-compose.staging.yml \
  /home/yalt/Documents/Docker/LocalAI/docker-compose.yml
docker compose -f /home/yalt/Documents/Docker/Ollama/docker-compose.yml up -d
curl -fsS http://192.168.50.210:11434/api/version
curl -fsS http://192.168.50.210:11434/api/tags
```

The original Ollama compose file and `/opt/ollama` model store remain untouched
through the seven-day rollback soak. Never delete files directly from
`/opt/ollama/models/blobs`; remove approved tags only with Ollama's supported
model-removal command after the soak and verify disk recovery.
