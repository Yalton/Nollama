#!/usr/bin/env bash
set -euo pipefail

readonly SOURCE_REF="v4.9.0"
readonly SOURCE_COMMIT="f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e"
readonly IMAGE_TAG="localai-compat:v4.9.0-ollama-compat"
readonly MIN_AVAILABLE_KIB=41943040
readonly DEFAULT_ENV_FILE="/tmp/localai-compat-image.env"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
patch_file="${script_dir}/patches/localai-v4.9.0-ollama-compat.patch"
env_file="${DEFAULT_ENV_FILE}"

usage() {
  printf 'Usage: %s [--env-file PATH]\n' "${0##*/}" >&2
}

if [[ $# -gt 0 ]]; then
  if [[ $# -ne 2 || $1 != "--env-file" ]]; then
    usage
    exit 2
  fi
  env_file="$2"
fi

if [[ ! -f "$patch_file" ]]; then
  printf 'Missing compatibility patch: %s\n' "$patch_file" >&2
  exit 1
fi

available_kib="$(df -Pk / | awk 'NR == 2 { print $4 }')"
if [[ ! "$available_kib" =~ ^[0-9]+$ ]]; then
  printf 'Unable to determine available disk space for /.\n' >&2
  exit 1
fi
if (( available_kib < MIN_AVAILABLE_KIB )); then
  printf 'Refusing build: / has %s KiB available; need at least %s KiB.\n' \
    "$available_kib" "$MIN_AVAILABLE_KIB" >&2
  exit 1
fi

resolve_repo_digest() {
  local image="$1"
  local repository="${image%%:*}"
  local repo_digest

  docker pull "$image" >&2
  repo_digest="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$image" \
    | awk -v repository="$repository" '$0 ~ "^" repository "@sha256:" { print; exit }')"
  if [[ -z "$repo_digest" ]]; then
    printf 'Unable to resolve local RepoDigest for %s.\n' "$image" >&2
    exit 1
  fi
  printf '%s\n' "$repo_digest"
}

ui_image="$(resolve_repo_digest node:26-slim)"
go_image="$(resolve_repo_digest golang:1.26.0-bookworm)"

source_dir="$(mktemp -d "${TMPDIR:-/tmp}/localai-v4.9.0.XXXXXX")"
cleanup() {
  rm -rf "$source_dir"
}
trap cleanup EXIT

git clone --branch "$SOURCE_REF" --depth 1 https://github.com/mudler/LocalAI.git "$source_dir"
actual_commit="$(git -C "$source_dir" rev-parse HEAD)"
if [[ "$actual_commit" != "$SOURCE_COMMIT" ]]; then
  printf 'Unexpected LocalAI source commit: got %s, expected %s.\n' \
    "$actual_commit" "$SOURCE_COMMIT" >&2
  exit 1
fi

git -C "$source_dir" apply --check "$patch_file"
git -C "$source_dir" apply "$patch_file"
git -C "$source_dir" diff --check

docker buildx build --load --progress=plain --provenance=false \
  --build-arg "UI_IMAGE=$ui_image" \
  --build-arg "GO_IMAGE=$go_image" \
  --build-arg "SOURCE_COMMIT=$SOURCE_COMMIT" \
  --tag "$IMAGE_TAG" \
  --file "${script_dir}/Dockerfile" \
  "$source_dir"

image_id="$(docker image inspect --format '{{.Id}}' "$IMAGE_TAG")"
if [[ ! "$image_id" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  printf 'Unexpected image ID for %s: %s\n' "$IMAGE_TAG" "$image_id" >&2
  exit 1
fi

version_output="$(docker run --rm --entrypoint /local-ai "$IMAGE_TAG" --version)"
printf '%s\n' "$version_output"
if ! grep -Fq 'v4.9.0-compat' <<<"$version_output"; then
  printf 'Built binary version output did not include v4.9.0-compat.\n' >&2
  exit 1
fi

build_info="$(docker run --rm --entrypoint /local-ai "$IMAGE_TAG" --help)"
if ! grep -Fq "$SOURCE_COMMIT" <<<"$build_info"; then
  printf 'Built binary banner did not include source commit %s.\n' "$SOURCE_COMMIT" >&2
  exit 1
fi

env_dir="$(dirname "$env_file")"
mkdir -p "$env_dir"
umask 077
env_tmp="$(mktemp "${env_file}.XXXXXX")"
trap 'rm -f "$env_tmp"; cleanup' EXIT
{
  printf 'LOCALAI_COMPAT_IMAGE=localai-compat@%s\n' "$image_id"
  printf 'LOCALAI_COMPAT_IMAGE_ID=%s\n' "$image_id"
  printf 'LOCALAI_SOURCE_COMMIT=%s\n' "$SOURCE_COMMIT"
} >"$env_tmp"
mv "$env_tmp" "$env_file"

printf 'Wrote compatibility image identity to %s\n' "$env_file"
