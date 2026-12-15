#!/usr/bin/env bash
# TokenRouter.com's free DeepSeek route (deepseek/deepseek-v4.1-flash-1017-free)
# only speaks OpenAI Chat Completions / Responses, while Claude Code speaks
# Anthropic Messages. This starts a LiteLLM proxy on 127.0.0.1:4000 in the
# runner that translates Anthropic Messages -> OpenAI Chat Completions and
# forwards to https://api.tokenrouter.com/v1 with the LLM_API_KEY secret
# (passed in as TOKENROUTER_API_KEY, never printed).
#
# Usage:
#   bash scripts/litellm_tokenrouter.sh           # start the proxy, wait until healthy
#   bash scripts/litellm_tokenrouter.sh --smoke   # start, then one text+image request
#
# The workflow points Claude Code at http://127.0.0.1:4000 with the local dummy
# key below; the real TokenRouter key only lives in this proxy's environment.
set -euo pipefail

MODEL="deepseek/deepseek-v4.1-flash-1017-free"
LOCAL_KEY="sk-local-litellm"
PORT=4000
TMP="${RUNNER_TEMP:-/tmp}"
CONFIG="$TMP/litellm-tokenrouter.yaml"
LOG="$TMP/litellm-tokenrouter.log"

export NO_PROXY="127.0.0.1,localhost${NO_PROXY:+,$NO_PROXY}"
export no_proxy="$NO_PROXY"
[ -n "${GITHUB_ENV:-}" ] && { echo "NO_PROXY=$NO_PROXY" >> "$GITHUB_ENV"; echo "no_proxy=$NO_PROXY" >> "$GITHUB_ENV"; }

if [ -z "${TOKENROUTER_API_KEY:-}" ]; then
  echo "::error::llm_base_url=tokenrouter-free is set, but the LLM_API_KEY secret is empty (put your TokenRouter.com key there)"
  exit 1
fi

# Already running (e.g. a re-run of this step in the same job): reuse it.
if curl -fsS --noproxy '*' -m 3 "http://127.0.0.1:$PORT/health/liveliness" >/dev/null 2>&1; then
  echo "LiteLLM proxy already up on 127.0.0.1:$PORT"
else
  if ! command -v litellm >/dev/null 2>&1; then
    PIP_ARGS=(-q "litellm[proxy]>=1.83.4")
    # macOS runners ship an externally-managed Python, like the Pillow step.
    [ "$(uname -s)" = "Darwin" ] && PIP_ARGS+=(--break-system-packages)
    python3 -m pip install "${PIP_ARGS[@]}"
  fi

  cat > "$CONFIG" <<EOF
model_list:
  - model_name: $MODEL
    litellm_params:
      model: openai/$MODEL
      api_base: https://api.tokenrouter.com/v1
      api_key: os.environ/TOKENROUTER_API_KEY
      use_chat_completions_api: true
litellm_settings:
  drop_params: true
general_settings:
  master_key: $LOCAL_KEY
EOF

  # Anthropic Messages requests must land on Chat Completions, not the
  # Responses API, for openai/ upstreams that only serve chat completions.
  export LITELLM_USE_CHAT_COMPLETIONS_URL_FOR_ANTHROPIC_MESSAGES=true
  nohup litellm --config "$CONFIG" --host 127.0.0.1 --port "$PORT" >"$LOG" 2>&1 &
  echo "LiteLLM proxy starting (pid $!), log: $LOG"

  for _ in $(seq 1 60); do
    curl -fsS --noproxy '*' -m 3 "http://127.0.0.1:$PORT/health/liveliness" >/dev/null 2>&1 && break
    sleep 2
  done
  if ! curl -fsS --noproxy '*' -m 3 "http://127.0.0.1:$PORT/health/liveliness" >/dev/null 2>&1; then
    echo "::error::LiteLLM proxy did not become healthy; last log lines:"
    tail -n 50 "$LOG" || true
    exit 1
  fi
  echo "LiteLLM proxy up: Anthropic Messages on http://127.0.0.1:$PORT -> TokenRouter $MODEL"
fi

if [ "${1:-}" = "--smoke" ]; then
  # One small Anthropic-format request carrying an image, through the whole
  # chain (Claude Code format -> LiteLLM -> TokenRouter -> DeepSeek). This
  # fails the run early, before any build, if the key is wrong, the free
  # route is gone, or images do not reach the model (a blind agent is useless).
  MODEL="$MODEL" LOCAL_KEY="$LOCAL_KEY" PORT="$PORT" python3 - <<'PY'
import base64, json, os, sys, urllib.request

# 16x16 solid red PNG, generated offline so the smoke needs no Pillow.
RED_PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAAF0lEQVR4nGP8z0AaYCJR/aiGUQ1DSAMAQC4BH2bjRnMAAAAASUVORK5CYII="
)
body = {
    "model": os.environ["MODEL"],
    "max_tokens": 2048,
    "messages": [{
        "role": "user",
        "content": [
            {"type": "image", "source": {"type": "base64", "media_type": "image/png",
                                          "data": base64.b64encode(RED_PNG).decode()}},
            {"type": "text", "text": "What is the dominant color of this image? Answer with one word."},
        ],
    }],
}
req = urllib.request.Request(
    f"http://127.0.0.1:{os.environ['PORT']}/v1/messages",
    data=json.dumps(body).encode(),
    headers={"Content-Type": "application/json", "x-api-key": os.environ["LOCAL_KEY"],
             "anthropic-version": "2023-06-01"},
)
try:
    with urllib.request.urlopen(req, timeout=180) as resp:
        data = json.load(resp)
except Exception as e:  # HTTPError carries the gateway's message in its body
    detail = e.read().decode(errors="replace")[:500] if hasattr(e, "read") else str(e)
    print(f"::error::TokenRouter DeepSeek smoke request failed: {detail}")
    sys.exit(1)
text = " ".join(b.get("text", "") for b in data.get("content", []) if isinstance(b, dict))
blocks = [b.get("type") for b in data.get("content", []) if isinstance(b, dict)]
print(f"Smoke reply: {text.strip()!r} (blocks={blocks}, stop_reason={data.get('stop_reason')}, usage={data.get('usage')})")
if not any(w in text.lower() for w in ("red", "crimson", "scarlet")):
    print("::error::The model did not see the test image (no 'red' in its reply): "
          "images are not reaching it through TokenRouter, so screenshot agents would be blind")
    sys.exit(1)
print("Smoke OK: key, free route and image input all work through the proxy")
PY
fi
