#!/usr/bin/env bash
set -euo pipefail

if (( $# != 1 )); then
  printf 'usage: %s BASE_URL\n' "$0" >&2
  exit 64
fi

base_url=${1%/}
chat_model=${CHAT_MODEL:-qwen3.8:27b}
embedding_model=${EMBEDDING_MODEL:-mxbai-embed-large:latest}
required_models=${REQUIRED_MODELS:-qwen3.8:27b,qwen3.6:27b,qwen3-coder:30b,gpt-oss:20b,mxbai-embed-large:latest,qwen3:14b,qwen3:32b,qwen3:32b-ctx10k,qwen3-vl:latest,llava:latest}
curl_max_time=${CURL_MAX_TIME:-180}
tmp_root=$(mktemp -d /tmp/localai-smoke.XXXXXX)
trap 'rm -rf "$tmp_root"' EXIT

die() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

request_get() {
  local endpoint=$1
  local output=$2
  local status

  if ! status=$(curl -sS --connect-timeout 5 --max-time "$curl_max_time" \
    -o "$output" -w '%{http_code}' "$base_url$endpoint"); then
    die "GET $endpoint could not be completed"
  fi
  [[ $status =~ ^2[0-9][0-9]$ ]] || die "GET $endpoint returned HTTP $status"
}

request_post() {
  local endpoint=$1
  local payload=$2
  local output=$3
  local status

  if ! status=$(curl -sS --connect-timeout 5 --max-time "$curl_max_time" \
    -H 'Content-Type: application/json' \
    --data-binary "@$payload" -o "$output" -w '%{http_code}' \
    "$base_url$endpoint"); then
    die "POST $endpoint could not be completed"
  fi
  [[ $status =~ ^2[0-9][0-9]$ ]] || die "POST $endpoint returned HTTP $status"
}

assert_json_object() {
  local label=$1
  local input=$2
  jq -e 'type == "object"' "$input" >/dev/null || die "$label was not a JSON object"
}

assert_model_in_tags() {
  local model=$1
  jq -e --arg model "$model" \
    'any(.models[]?; ((.name? // "") == $model) or ((.model? // "") == $model))' \
    "$tmp_root/tags.json" >/dev/null || die "model $model missing from /api/tags"
}

assert_model_in_v1() {
  local model=$1
  jq -e --arg model "$model" \
    'any(.data[]?; ((.id? // "") == $model))' \
    "$tmp_root/v1-models.json" >/dev/null || die "model $model missing from /v1/models"
}

assert_embedding_array() {
  local label=$1
  local input=$2
  local expected_count=$3
  jq -e --argjson expected_count "$expected_count" \
    '((.embeddings? | type) == "array") and
     ((.embeddings | length) == $expected_count) and
     (all(.embeddings[]; ((type == "array") and (length == 1024))))' \
    "$input" >/dev/null || die "$label did not return $expected_count 1024-dimensional vectors"
}

assert_single_embedding() {
  local label=$1
  local input=$2
  jq -e '((.embedding? | type) == "array") and ((.embedding | length) == 1024)' \
    "$input" >/dev/null || die "$label did not return a 1024-dimensional vector"
}

assert_native_stream() {
  local input=$1
  local line_count=0
  local final_done=0
  local line

  while IFS= read -r line || [[ -n $line ]]; do
    if [[ -z $line ]]; then
      continue
    fi
    ((line_count += 1))
    printf '%s\n' "$line" | jq -e 'type == "object"' >/dev/null \
      || die "native chat stream contained invalid JSON"
    if printf '%s\n' "$line" | jq -e '.done == true' >/dev/null; then
      final_done=1
    fi
  done < "$input"

  (( line_count > 0 )) || die 'native chat stream was empty'
  (( final_done == 1 )) || die 'native chat stream had no final done marker'
}

assert_sse_stream() {
  local input=$1
  local event_count=0
  local done_marker=0
  local line
  local data

  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == data:\ * ]] || continue
    data=${line#data: }
    if [[ $data == '[DONE]' ]]; then
      done_marker=1
      continue
    fi
    ((event_count += 1))
    printf '%s\n' "$data" | jq -e 'type == "object" and (.choices | type == "array")' \
      >/dev/null || die 'OpenAI chat stream contained invalid SSE JSON'
  done < "$input"

  (( event_count > 0 )) || die 'OpenAI chat stream had no JSON events'
  (( done_marker == 1 )) || die 'OpenAI chat stream had no [DONE] marker'
}

jq --version >/dev/null 2>&1 || die 'jq is required'

request_get / "$tmp_root/root.txt"
printf 'PASS /\n'

request_get /api/version "$tmp_root/version.json"
assert_json_object '/api/version' "$tmp_root/version.json"
printf 'PASS /api/version\n'

request_get /api/tags "$tmp_root/tags.json"
assert_json_object '/api/tags' "$tmp_root/tags.json"
IFS=',' read -r -a required_model_list <<< "$required_models"
for model in "${required_model_list[@]}"; do
  assert_model_in_tags "$model"
done
printf 'PASS /api/tags (%d models)\n' "${#required_model_list[@]}"

request_get /api/ps "$tmp_root/ps.json"
assert_json_object '/api/ps' "$tmp_root/ps.json"
printf 'PASS /api/ps\n'

request_get /v1/models "$tmp_root/v1-models.json"
assert_json_object '/v1/models' "$tmp_root/v1-models.json"
for model in "${required_model_list[@]}"; do
  assert_model_in_v1 "$model"
done
printf 'PASS /v1/models (%d models)\n' "${#required_model_list[@]}"

jq -n --arg model "$chat_model" '{model:$model,messages:[{role:"user",content:"Reply with exactly OK"}],stream:false,options:{num_predict:8,temperature:0}}' \
  > "$tmp_root/native-chat.json"
request_post /api/chat "$tmp_root/native-chat.json" "$tmp_root/native-chat-response.json"
assert_json_object 'native non-streaming chat' "$tmp_root/native-chat-response.json"
jq -e '.done == true and (.message.content | type == "string")' \
  "$tmp_root/native-chat-response.json" >/dev/null \
  || die 'native non-streaming chat was missing done or message.content'
printf 'PASS /api/chat non-streaming (%s)\n' "$chat_model"

jq -n --arg model "$chat_model" '{model:$model,messages:[{role:"user",content:"Reply with exactly OK"}],stream:true,options:{num_predict:8,temperature:0}}' \
  > "$tmp_root/native-chat-stream.json"
if ! curl -sS --connect-timeout 5 --max-time "$curl_max_time" -N \
  -H 'Content-Type: application/json' --data-binary "@$tmp_root/native-chat-stream.json" \
  -o "$tmp_root/native-chat-stream.ndjson" -w '%{http_code}' "$base_url/api/chat" \
  > "$tmp_root/native-chat-stream.status"; then
  die 'POST /api/chat streaming could not be completed'
fi
[[ $(<"$tmp_root/native-chat-stream.status") =~ ^2[0-9][0-9]$ ]] \
  || die "POST /api/chat streaming returned HTTP $(<"$tmp_root/native-chat-stream.status")"
assert_native_stream "$tmp_root/native-chat-stream.ndjson"
printf 'PASS /api/chat streaming (%s)\n' "$chat_model"

jq -n --arg model "$chat_model" '{model:$model,prompt:"Reply with exactly OK",stream:false,options:{num_predict:8,temperature:0}}' \
  > "$tmp_root/native-generate.json"
request_post /api/generate "$tmp_root/native-generate.json" "$tmp_root/native-generate-response.json"
assert_json_object 'native generate' "$tmp_root/native-generate-response.json"
jq -e '.done == true and (.response | type == "string")' \
  "$tmp_root/native-generate-response.json" >/dev/null \
  || die 'native generate was missing done or response'
printf 'PASS /api/generate (%s)\n' "$chat_model"

jq -n --arg model "$embedding_model" '{model:$model,input:"compatibility probe"}' \
  > "$tmp_root/native-embed.json"
request_post /api/embed "$tmp_root/native-embed.json" "$tmp_root/native-embed-response.json"
assert_json_object 'native scalar embed' "$tmp_root/native-embed-response.json"
assert_embedding_array 'native scalar embed' "$tmp_root/native-embed-response.json" 1
printf 'PASS /api/embed scalar (%s, 1024 dimensions)\n' "$embedding_model"

jq -n --arg model "$embedding_model" '{model:$model,input:["compatibility probe one","compatibility probe two"]}' \
  > "$tmp_root/native-embed-batch.json"
request_post /api/embed "$tmp_root/native-embed-batch.json" "$tmp_root/native-embed-batch-response.json"
assert_json_object 'native batch embed' "$tmp_root/native-embed-batch-response.json"
assert_embedding_array 'native batch embed' "$tmp_root/native-embed-batch-response.json" 2
printf 'PASS /api/embed batch (%s, 2x1024 dimensions)\n' "$embedding_model"

jq -n --arg model "$embedding_model" '{model:$model,prompt:"compatibility probe"}' \
  > "$tmp_root/native-embeddings.json"
request_post /api/embeddings "$tmp_root/native-embeddings.json" "$tmp_root/native-embeddings-response.json"
assert_json_object 'legacy native embed' "$tmp_root/native-embeddings-response.json"
assert_single_embedding 'legacy native embed' "$tmp_root/native-embeddings-response.json"
printf 'PASS /api/embeddings (%s, 1024 dimensions)\n' "$embedding_model"

jq -n --arg model "$chat_model" '{model:$model,messages:[{role:"user",content:"Reply with exactly OK"}],stream:false,max_tokens:8,temperature:0}' \
  > "$tmp_root/openai-chat.json"
request_post /v1/chat/completions "$tmp_root/openai-chat.json" "$tmp_root/openai-chat-response.json"
assert_json_object 'OpenAI non-streaming chat' "$tmp_root/openai-chat-response.json"
jq -e '(.choices | type == "array") and ((.choices | length) > 0) and (.choices[0].message.content | type == "string")' \
  "$tmp_root/openai-chat-response.json" >/dev/null \
  || die 'OpenAI non-streaming chat was missing choices[0].message.content'
printf 'PASS /v1/chat/completions non-streaming (%s)\n' "$chat_model"

jq -n --arg model "$chat_model" '{model:$model,messages:[{role:"user",content:"Reply with exactly OK"}],stream:true,max_tokens:8,temperature:0}' \
  > "$tmp_root/openai-chat-stream.json"
if ! curl -sS --connect-timeout 5 --max-time "$curl_max_time" -N \
  -H 'Content-Type: application/json' --data-binary "@$tmp_root/openai-chat-stream.json" \
  -o "$tmp_root/openai-chat-stream.sse" -w '%{http_code}' "$base_url/v1/chat/completions" \
  > "$tmp_root/openai-chat-stream.status"; then
  die 'POST /v1/chat/completions streaming could not be completed'
fi
[[ $(<"$tmp_root/openai-chat-stream.status") =~ ^2[0-9][0-9]$ ]] \
  || die "POST /v1/chat/completions streaming returned HTTP $(<"$tmp_root/openai-chat-stream.status")"
assert_sse_stream "$tmp_root/openai-chat-stream.sse"
printf 'PASS /v1/chat/completions streaming (%s)\n' "$chat_model"

jq -n --arg model "$embedding_model" '{model:$model,input:["compatibility probe"]}' \
  > "$tmp_root/openai-embeddings.json"
request_post /v1/embeddings "$tmp_root/openai-embeddings.json" "$tmp_root/openai-embeddings-response.json"
assert_json_object 'OpenAI embeddings' "$tmp_root/openai-embeddings-response.json"
jq -e '(.data | type == "array") and ((.data | length) == 1) and (.data[0].embedding | type == "array") and ((.data[0].embedding | length) == 1024)' \
  "$tmp_root/openai-embeddings-response.json" >/dev/null \
  || die 'OpenAI embeddings did not return one 1024-dimensional vector'
printf 'PASS /v1/embeddings (%s, 1024 dimensions)\n' "$embedding_model"

printf 'PASS smoke suite %s\n' "$base_url"
