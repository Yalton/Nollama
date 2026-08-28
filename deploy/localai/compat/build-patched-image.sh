#!/usr/bin/env bash
set -euo pipefail

readonly SOURCE_REF="v4.9.0"
readonly SOURCE_COMMIT="f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e"
readonly IMAGE_TAG="localai-compat:v4.9.0-ollama-compat"
readonly NODE_BUILDER_IMAGE="node@sha256:c0753125a3789977aefe869cbebccf70e3cfd7ea84ca48547458f02e4f1d7146"
readonly GO_BUILDER_IMAGE="golang@sha256:2a0ba12e116687098780d3ce700f9ce3cb340783779646aafbabed748fa6677c"
readonly MIN_AVAILABLE_KIB=41943040
readonly DISK_HEADROOM_KIB=10485760
readonly MIN_STAGE_AVAILABLE_KIB=$((MIN_AVAILABLE_KIB + DISK_HEADROOM_KIB))
readonly DEFAULT_ENV_FILE="/tmp/localai-compat-image.env"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
patch_file="${script_dir}/patches/localai-v4.9.0-ollama-compat.patch"
env_file="${IMAGE_ENV_FILE:-$DEFAULT_ENV_FILE}"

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

check_disk_space() {
  local stage="$1"
  local available_kib

  available_kib="$(df -Pk / | awk 'NR == 2 { print $4 }')"
  if [[ ! "$available_kib" =~ ^[0-9]+$ ]]; then
    printf 'Unable to determine available disk space for / before %s.\n' "$stage" >&2
    exit 1
  fi
  if (( available_kib < MIN_STAGE_AVAILABLE_KIB )); then
    printf 'Refusing %s: / has %s KiB available; need at least %s KiB (%s KiB floor + %s KiB headroom).\n' \
      "$stage" "$available_kib" "$MIN_STAGE_AVAILABLE_KIB" \
      "$MIN_AVAILABLE_KIB" "$DISK_HEADROOM_KIB" >&2
    exit 1
  fi
  printf 'Disk check passed before %s: %s KiB available (floor %s KiB, headroom %s KiB).\n' \
    "$stage" "$available_kib" "$MIN_AVAILABLE_KIB" "$DISK_HEADROOM_KIB" >&2
}

check_disk_space "initial preflight"

resolve_pinned_image() {
  local image="$1"
  local repo_digest

  check_disk_space "pulling $image"
  docker pull "$image" >&2
  check_disk_space "after pulling $image"
  repo_digest="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$image" \
    | awk -v expected="$image" '$0 == expected { print; exit }')"
  if [[ "$repo_digest" != "$image" ]]; then
    printf 'Pinned builder image is not available locally as %s.\n' "$image" >&2
    exit 1
  fi
  printf '%s\n' "$repo_digest"
}

ui_image="$(resolve_pinned_image "$NODE_BUILDER_IMAGE")"
go_image="$(resolve_pinned_image "$GO_BUILDER_IMAGE")"

check_disk_space "cloning LocalAI"
source_dir="$(mktemp -d "${TMPDIR:-/tmp}/localai-v4.9.0.XXXXXX")"
cleanup() {
  rm -rf "$source_dir"
}
trap cleanup EXIT

git clone --branch "$SOURCE_REF" --depth 1 https://github.com/mudler/LocalAI.git "$source_dir"
check_disk_space "after cloning LocalAI"
actual_commit="$(git -C "$source_dir" rev-parse HEAD)"
if [[ "$actual_commit" != "$SOURCE_COMMIT" ]]; then
  printf 'Unexpected LocalAI source commit: got %s, expected %s.\n' \
    "$actual_commit" "$SOURCE_COMMIT" >&2
  exit 1
fi

git -C "$source_dir" apply --check "$patch_file"
git -C "$source_dir" apply "$patch_file"
git -C "$source_dir" diff --check

check_disk_space "building compatibility image"
docker buildx build --load --progress=plain --provenance=false \
  --build-arg "UI_IMAGE=$ui_image" \
  --build-arg "GO_IMAGE=$go_image" \
  --build-arg "SOURCE_COMMIT=$SOURCE_COMMIT" \
  --tag "$IMAGE_TAG" \
  --file "${script_dir}/Dockerfile" \
  "$source_dir"
check_disk_space "after building compatibility image"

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
  printf 'LOCALAI_COMPAT_IMAGE=%s\n' "$IMAGE_TAG"
  printf 'LOCALAI_COMPAT_IMAGE_ID=%s\n' "$image_id"
  printf 'LOCALAI_SOURCE_COMMIT=%s\n' "$SOURCE_COMMIT"
} >"$env_tmp"
mv "$env_tmp" "$env_file"

printf 'Wrote compatibility image identity to %s\n' "$env_file"
