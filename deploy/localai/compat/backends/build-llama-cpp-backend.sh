#!/usr/bin/env bash
#
# Builds the llama-cpp backend from LocalAI's master branch.
#
# Why this exists: LocalAI v4.9.0 -- the newest release -- pins llama.cpp at
# commit 60addddf, which is build b6122 from 2025-08-09. Upstream is past
# b10689. Twelve months of model architectures are therefore unsupported by
# the released backend, including DeepSeek-V4-Flash and any model whose GGUF
# needs a key added since then.
#
# Master already pins a current llama.cpp. The backend is a separate gRPC
# process from the server, so a master-built backend serves a v4.9.0 server
# without touching the compatibility patch.
#
# Do not try this with the v4.9.0 shim and a new llama.cpp: that combination
# fails to compile in grpc-server.cpp after ~26 minutes. The shim and the
# llama.cpp pin have to come from the same tree.
set -euo pipefail

readonly SRC="${LLAMA_BUILD_SRC:-/tmp/localai-master-build}"
# CUDA 12.8 matches what the released backend bundles (libcublas.so.12.8.5.5)
# and runs on a 550-series driver. The published master backends are CUDA 13,
# which needs a newer driver than many hosts have.
readonly CUDA_MAJOR="${CUDA_MAJOR_VERSION:-12}"
readonly CUDA_MINOR="${CUDA_MINOR_VERSION:-8}"
readonly OUT_DIR="${BACKEND_OUT_DIR:-/opt/localai/backends-new}"
readonly TAR_DIR="${BACKEND_TAR_DIR:-/tmp/localai-backend-images}"

rm -rf "$SRC"
git clone -c advice.detachedHead=false --depth 1 \
  https://github.com/mudler/LocalAI.git "$SRC"
cd "$SRC"

printf 'llama.cpp pin: %s\n' \
  "$(grep -m1 '^LLAMA_VERSION' backend/cpp/llama-cpp/Makefile)"

make docker-build-llama-cpp \
  BUILD_TYPE=cublas \
  CUDA_MAJOR_VERSION="$CUDA_MAJOR" \
  CUDA_MINOR_VERSION="$CUDA_MINOR"

mkdir -p "$TAR_DIR"
docker save local-ai-backend:llama-cpp -o "$TAR_DIR/llama-cpp-new.tar"

# Installed through LocalAI's own installer so the layout matches what the
# server expects. The digest warning it prints for an ocifile:// source is
# expected and harmless.
docker run --rm \
  -v "$OUT_DIR":/backends \
  -v "$TAR_DIR":/images:ro \
  localai/localai:latest-gpu-nvidia-cuda-12 \
  backends install "ocifile:///images/llama-cpp-new.tar" llama-cpp \
  --backends-path /backends

printf 'installed to %s; point LOCALAI_BACKENDS_PATH at it to use it\n' "$OUT_DIR"
