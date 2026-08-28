#!/usr/bin/env bash
#
# Applies the unified Ollama compatibility patch to a clean, pinned LocalAI
# checkout and runs the focused Go packages it touches. This is the repeatable
# correctness boundary for patch development: the repository does not vendor
# the upstream tree, so every change must survive a fresh apply.
#
# Set LOCALAI_CHAT_PATCH_WORKDIR to reuse a checkout across runs. The directory
# is restored to the pinned commit before the patch is applied, so reuse only
# saves the clone and never carries state between runs.
set -euo pipefail

readonly SOURCE_REPOSITORY="https://github.com/mudler/LocalAI.git"
readonly SOURCE_REF="v4.9.0"
readonly SOURCE_COMMIT="f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e"
readonly FOCUSED_PACKAGES=(
  ./core/http/endpoints/ollama
  ./core/http/endpoints/openai
  # The patch gives the watchdog per-model idle windows, so its package is
  # part of the focused surface too.
  ./pkg/model
)

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
patch_file="${script_dir}/patches/localai-v4.9.0-ollama-compat.patch"
reusable_dir="${LOCALAI_CHAT_PATCH_WORKDIR:-}"
temporary_dir=""

cleanup() {
  if [[ -n "$temporary_dir" ]]; then
    rm -rf "$temporary_dir"
  fi
}
trap cleanup EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

for tool in git go make curl unzip; do
  command -v "$tool" >/dev/null || fail "required tool not found: ${tool}"
done

[[ -f "$patch_file" ]] || fail "patch not found at ${patch_file}"

if [[ -n "$reusable_dir" ]]; then
  source_dir="$reusable_dir"
  if [[ -d "${source_dir}/.git" ]]; then
    git -C "$source_dir" checkout --quiet --force "$SOURCE_COMMIT"
    git -C "$source_dir" clean --quiet -fdx
  else
    mkdir -p "$source_dir"
    git -c advice.detachedHead=false clone --quiet --branch "$SOURCE_REF" --depth 1 \
      "$SOURCE_REPOSITORY" "$source_dir"
  fi
else
  temporary_dir="$(mktemp -d "${TMPDIR:-/tmp}/localai-chat-patch.XXXXXX")"
  source_dir="$temporary_dir"
  git -c advice.detachedHead=false clone --quiet --branch "$SOURCE_REF" --depth 1 \
    "$SOURCE_REPOSITORY" "$source_dir"
fi

checked_out_commit="$(git -C "$source_dir" rev-parse HEAD)"
if [[ "$checked_out_commit" != "$SOURCE_COMMIT" ]]; then
  fail "source commit ${checked_out_commit} does not match pinned ${SOURCE_COMMIT}"
fi

git -C "$source_dir" apply --check "$patch_file" \
  || fail "patch does not apply cleanly to ${SOURCE_COMMIT}"
git -C "$source_dir" apply "$patch_file"
git -C "$source_dir" diff --check \
  || fail "patch introduces whitespace errors"

printf 'Applied %s to %s\n' "$(basename "$patch_file")" "$SOURCE_COMMIT"

# pkg/grpc/proto is generated from backend/backend.proto and is not committed
# upstream, so a fresh checkout cannot compile the endpoint packages until
# protogen-go has run. It downloads protoc and the two codegen plugins, so its
# progress output is kept quiet unless the step actually fails.
protogen_log="$(mktemp "${TMPDIR:-/tmp}/localai-protogen.XXXXXX.log")"
if ! (cd "$source_dir" && make protogen-go) >"$protogen_log" 2>&1; then
  cat "$protogen_log" >&2
  rm -f "$protogen_log"
  fail "protobuf generation failed"
fi
rm -f "$protogen_log"

(cd "$source_dir" && go test "${FOCUSED_PACKAGES[@]}") \
  || fail "focused Go tests failed"

printf 'PASS: patched %s compiles and focused tests pass\n' "$SOURCE_COMMIT"
