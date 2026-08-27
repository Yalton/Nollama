#!/usr/bin/env bash
set -euo pipefail

if (( $# != 1 )); then
  printf 'usage: %s BASE_URL\n' "$0" >&2
  exit 64
fi

base_url=$(printf '%s' "$1" | sed 's:/*$::')
chat_model=$(printenv CHAT_MODEL 2>/dev/null || true)
vision_model=$(printenv VISION_MODEL 2>/dev/null || true)
embedding_model=$(printenv EMBEDDING_MODEL 2>/dev/null || true)
context_tokens=$(printenv CONTEXT_TOKENS 2>/dev/null || true)
curl_max_time=$(printenv CURL_MAX_TIME 2>/dev/null || true)
[[ -n $chat_model ]] || chat_model='qwen3.8:27b'
[[ -n $vision_model ]] || vision_model='qwen3-vl:latest'
[[ -n $embedding_model ]] || embedding_model='mxbai-embed-large:latest'
[[ -n $context_tokens ]] || context_tokens=30000
[[ -n $curl_max_time ]] || curl_max_time=300
[[ $context_tokens =~ ^[0-9]+$ ]] || die 'CONTEXT_TOKENS must be an integer'
tmp_root=$(mktemp -d /tmp/localai-feature-gates.XXXXXX)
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
    -H 'Content-Type: application/json' --data-binary "@$payload" \
    -o "$output" -w '%{http_code}' "$base_url$endpoint"); then
    die "POST $endpoint could not be completed"
  fi
  [[ $status =~ ^2[0-9][0-9]$ ]] || die "POST $endpoint returned HTTP $status"
}

request_expect_4xx() {
  local label=$1
  local endpoint=$2
  local payload=$3
  local status
  if ! status=$(curl -sS --connect-timeout 5 --max-time "$curl_max_time" \
    -H 'Content-Type: application/json' --data-binary "@$payload" \
    -o "$tmp_root/error-response.json" -w '%{http_code}' "$base_url$endpoint"); then
    die "$label could not be completed"
  fi
  [[ $status =~ ^4[0-9][0-9]$ ]] || die "$label returned HTTP $status instead of 4xx"
  jq -e 'type == "object" or type == "array"' "$tmp_root/error-response.json" \
    >/dev/null || die "$label returned invalid JSON"
}

assert_done_message() {
  local label=$1
  local input=$2
  jq -e '.done == true and (.message.content | type == "string")' "$input" \
    >/dev/null || die "$label was missing done or message.content"
}

assert_json_object() {
  local label=$1
  local input=$2
  jq -e 'type == "object"' "$input" >/dev/null || die "$label was not JSON"
}

jq --version >/dev/null 2>&1 || die 'jq is required'

jq -n --arg model "$chat_model" '{name:$model}' > "$tmp_root/show-name.json"
request_post /api/show "$tmp_root/show-name.json" "$tmp_root/show-name-response.json"
assert_json_object '/api/show name' "$tmp_root/show-name-response.json"
printf 'PASS /api/show name (%s)\n' "$chat_model"

jq -n --arg model "$chat_model" '{model:$model}' > "$tmp_root/show-model.json"
request_post /api/show "$tmp_root/show-model.json" "$tmp_root/show-model-response.json"
assert_json_object '/api/show model' "$tmp_root/show-model-response.json"
printf 'PASS /api/show model (%s)\n' "$chat_model"

jq -n --arg model 'model-that-does-not-exist' \
  '{model:$model,messages:[{role:"user",content:"compatibility probe"}],stream:false}' \
  > "$tmp_root/unknown-model.json"
request_expect_4xx 'unknown model' /api/chat "$tmp_root/unknown-model.json"
printf 'PASS unknown-model error shape\n'

printf '{' > "$tmp_root/malformed.json"
request_expect_4xx 'malformed request' /api/chat "$tmp_root/malformed.json"
printf 'PASS malformed-request error shape\n'

jq -n --arg model "$embedding_model" '{model:$model,input:[42]}' \
  > "$tmp_root/invalid-embedding.json"
request_expect_4xx 'invalid batch embedding' /api/embed "$tmp_root/invalid-embedding.json"
printf 'PASS invalid-batch-embedding error shape\n'

jq -n --arg model "$chat_model" '{
  model:$model,
  messages:[{role:"user",content:"Call get_weather for Madison, Wisconsin. Do not answer directly."}],
  tools:[{type:"function",function:{name:"get_weather",description:"Get the current weather for a city.",parameters:{type:"object",properties:{city:{type:"string"}},required:["city"],additionalProperties:false}}}],
  stream:false,
  options:{num_predict:128,temperature:0}
}' > "$tmp_root/native-tools.json"
request_post /api/chat "$tmp_root/native-tools.json" "$tmp_root/native-tools-response.json"
assert_json_object 'native tools' "$tmp_root/native-tools-response.json"
jq -e '(.message.tool_calls | type == "array") and ((.message.tool_calls | length) > 0) and (.message.tool_calls[0].function.name == "get_weather")' \
  "$tmp_root/native-tools-response.json" >/dev/null \
  || die 'native tools response did not contain get_weather tool call'
printf 'PASS native tool call (%s)\n' "$chat_model"

jq -n --arg model "$chat_model" '{
  model:$model,
  messages:[{role:"user",content:"Call get_weather for Madison, Wisconsin. Do not answer directly."}],
  tools:[{type:"function",function:{name:"get_weather",description:"Get the current weather for a city.",parameters:{type:"object",properties:{city:{type:"string"}},required:["city"],additionalProperties:false}}}],
  stream:false,
  max_tokens:128,
  temperature:0
}' > "$tmp_root/openai-tools.json"
request_post /v1/chat/completions "$tmp_root/openai-tools.json" "$tmp_root/openai-tools-response.json"
assert_json_object 'OpenAI tools' "$tmp_root/openai-tools-response.json"
jq -e '(.choices[0].message.tool_calls | type == "array") and ((.choices[0].message.tool_calls | length) > 0) and (.choices[0].message.tool_calls[0].function.name == "get_weather")' \
  "$tmp_root/openai-tools-response.json" >/dev/null \
  || die 'OpenAI tools response did not contain get_weather tool call'
printf 'PASS OpenAI tool call (%s)\n' "$chat_model"

jq -n --arg model "$chat_model" '{
  model:$model,
  messages:[{role:"user",content:"Return an object whose answer is exactly OK."}],
  format:{type:"object",properties:{answer:{type:"string"}},required:["answer"],additionalProperties:false},
  stream:false,
  options:{num_predict:64,temperature:0}
}' > "$tmp_root/native-format.json"
request_post /api/chat "$tmp_root/native-format.json" "$tmp_root/native-format-response.json"
assert_done_message 'native format' "$tmp_root/native-format-response.json"
jq -r '.message.content' "$tmp_root/native-format-response.json" > "$tmp_root/native-format-content.json"
jq -e '.answer == "OK"' "$tmp_root/native-format-content.json" >/dev/null \
  || die 'native format response was not the requested JSON object'
printf 'PASS native JSON schema format (%s)\n' "$chat_model"

jq -n --arg model "$chat_model" '{
  model:$model,
  messages:[{role:"user",content:"Solve 17 + 25. Think briefly, then answer with the number."}],
  think:true,
  stream:false,
  options:{num_predict:128,temperature:0}
}' > "$tmp_root/native-thinking.json"
request_post /api/chat "$tmp_root/native-thinking.json" "$tmp_root/native-thinking-response.json"
assert_done_message 'native thinking' "$tmp_root/native-thinking-response.json"
jq -e '(.message.thinking | type == "string") and ((.message.thinking | length) > 0)' \
  "$tmp_root/native-thinking-response.json" >/dev/null \
  || die 'native thinking response did not contain a thinking field'
printf 'PASS native thinking separation (%s)\n' "$chat_model"

image_data='iVBORw0KGgoAAAANSUhEUgAAACAAAAAgAQMAAABJtOi3AAAAIGNIUk0AAHomAACAhAAA+gAAAIDoAAB1MAAA6mAAADqYAAAXcJy6UTwAAAAGUExURf8AAP///0EdNBEAAAABYktHRAH/Ai3eAAAAB3RJTUUH6ggbES8BtJzIpwAAACV0lEQVR4nGNgGNwAAAigAAFlJX1HAAAAAElFTkSuQmCC'
jq -n --arg model "$chat_model" --arg image "$image_data" '{
  model:$model,
  messages:[{role:"user",content:"Is this a solid red square? Answer exactly RED or NOT_RED.",images:[$image]}],
  stream:false,
  options:{num_predict:32,temperature:0}
}' > "$tmp_root/native-qwen38-vision.json"
request_post /api/chat "$tmp_root/native-qwen38-vision.json" "$tmp_root/native-qwen38-vision-response.json"
assert_done_message 'Qwen3.8 native vision' "$tmp_root/native-qwen38-vision-response.json"
jq -e '(.message.content // "" | ascii_upcase | gsub("[^A-Z]"; "") == "RED")' \
  "$tmp_root/native-qwen38-vision-response.json" >/dev/null \
  || die 'Qwen3.8 native vision did not identify the red square'
printf 'PASS Qwen3.8 native vision (%s)\n' "$chat_model"

jq -n --arg model "$vision_model" --arg image "$image_data" '{
  model:$model,
  messages:[{role:"user",content:[{type:"text",text:"Is this a solid red square? Answer exactly RED or NOT_RED."},{type:"image_url",image_url:{url:("data:image/png;base64," + $image)}}]}],
  stream:false,
  max_tokens:32,
  temperature:0
}' > "$tmp_root/openai-qwen3vl-vision.json"
request_post /v1/chat/completions "$tmp_root/openai-qwen3vl-vision.json" "$tmp_root/openai-qwen3vl-vision-response.json"
assert_json_object 'Qwen3-VL OpenAI vision' "$tmp_root/openai-qwen3vl-vision-response.json"
jq -e '(.choices[0].message.content // "" | ascii_upcase | gsub("[^A-Z]"; "") == "RED")' \
  "$tmp_root/openai-qwen3vl-vision-response.json" >/dev/null \
  || die 'Qwen3-VL OpenAI vision did not identify the red square'
printf 'PASS Qwen3-VL OpenAI vision (%s)\n' "$vision_model"

start_sentinel='LOCALAI_CONTEXT_START_20260827'
end_sentinel='LOCALAI_CONTEXT_END_20260827'
{
  printf '%s\n' "$start_sentinel"
  awk -v count="$context_tokens" 'BEGIN { for (i = 0; i < count; i++) printf "context " }'
  printf '\n%s\nRepeat exactly %s and no other text.\n' "$end_sentinel" "$start_sentinel"
} > "$tmp_root/context-prompt.txt"
jq -n --arg model "$chat_model" --argjson context_tokens "$context_tokens" \
  --rawfile prompt "$tmp_root/context-prompt.txt" '{
  model:$model,
  messages:[{role:"user",content:$prompt}],
  stream:false,
  think:false,
  options:{num_ctx:$context_tokens,num_predict:16,temperature:0}
}' > "$tmp_root/context.json"
request_post /api/chat "$tmp_root/context.json" "$tmp_root/context-response.json"
assert_done_message 'large-context request' "$tmp_root/context-response.json"
jq -e --arg sentinel "$start_sentinel" '(.message.content | type == "string") and (.message.content | contains($sentinel))' \
  "$tmp_root/context-response.json" >/dev/null \
  || die 'large-context request did not retrieve the start sentinel'
printf 'PASS large-context request (~%s repeated context units, %s)\n' "$context_tokens" "$chat_model"

jq -n --arg model "$chat_model" '{
  model:$model,
  prompt:"Output exactly KEEP_SENTINEL STOP_SENTINEL TRAILING_SENTINEL, without commentary.",
  stream:false,
  options:{num_predict:32,temperature:0,stop:["STOP_SENTINEL"]}
}' > "$tmp_root/stop.json"
request_post /api/generate "$tmp_root/stop.json" "$tmp_root/stop-response.json"
jq -e '(.done == true) and ((.response // "") | type == "string") and
  ((.response | contains("KEEP_SENTINEL")) and (.response | contains("STOP_SENTINEL") | not))' \
  "$tmp_root/stop-response.json" >/dev/null \
  || die 'stop sequence was not honored by /api/generate'
printf 'PASS native stop sequence (%s)\n' "$chat_model"

jq -n --arg model "$chat_model" '{model:$model,messages:[{role:"user",content:"Reply with exactly OK."}],stream:false,keep_alive:0,options:{num_predict:8,temperature:0}}' \
  > "$tmp_root/keep-alive-zero.json"
request_post /api/chat "$tmp_root/keep-alive-zero.json" "$tmp_root/keep-alive-zero-response.json"
assert_done_message 'keep_alive zero' "$tmp_root/keep-alive-zero-response.json"

unloaded=0
for _ in $(seq 1 15); do
  request_get /api/ps "$tmp_root/keep-alive-ps.json"
  if ! jq -e --arg model "$chat_model" \
    'any(.models[]?; ((.name? // "") == $model) or ((.model? // "") == $model))' \
    "$tmp_root/keep-alive-ps.json" >/dev/null; then
    unloaded=1
    break
  fi
  sleep 1
done
(( unloaded == 1 )) || die "keep_alive:0 left $chat_model resident"
printf 'PASS keep_alive:0 unload (%s)\n' "$chat_model"

jq -n --arg model "$chat_model" '{model:$model,messages:[{role:"user",content:"Write a very long essay about a fictional city."}],stream:true,options:{num_predict:512,temperature:0}}' \
  > "$tmp_root/cancel.json"
curl -sS --connect-timeout 5 --max-time "$curl_max_time" -N \
  -H 'Content-Type: application/json' --data-binary "@$tmp_root/cancel.json" \
  -o /dev/null "$base_url/api/chat" >/dev/null 2>&1 &
cancel_pid=$!
sleep 1
kill -TERM "$cancel_pid" 2>/dev/null || true
wait "$cancel_pid" 2>/dev/null || true
request_get / "$tmp_root/post-cancel-root.txt"
printf 'PASS request cancellation survival\n'

printf 'PASS feature gates %s\n' "$base_url"
