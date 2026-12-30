#!/usr/bin/env bash
# ==============================================================================
# cursor-ollama.sh — Bootstrap & manage a local Ollama bridge for Cursor IDE
# ==============================================================================

set -euo pipefail

MODEL="${CURSOR_OLLAMA_MODEL:-qwen3.5:9b}"
OLLAMA_HOST_URL="${OLLAMA_HOST_URL:-http://127.0.0.1:11434}"
GATEWAY_PORT="${CURSOR_OLLAMA_PORT:-11435}"
TUNNEL_MODE="${CURSOR_OLLAMA_TUNNEL:-auto}" # auto | ngrok | cloudflared
NGROK_DOMAIN="${CURSOR_OLLAMA_NGROK_DOMAIN:-}"
CTX_LENGTH="${CURSOR_OLLAMA_CTX:-32768}"
COPY_CLIPBOARD=1
DAEMON_MODE=0
ACTION="start" # start | status | stop
ROTATE_KEY=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Actions:
      --daemon               Start bridge in background, verify, print config, and exit 0
      --status               Show running bridge status and Cursor credentials (exit 1 if stopped)
      --stop                 Stop any running background bridge
  -h, --help                 Show this help message

Options:
  -m, --model <tag>          Ollama model tag (default: ${MODEL})
  -t, --tunnel <mode>        Tunnel provider: auto | ngrok | cloudflared (default: ${TUNNEL_MODE})
  -d, --ngrok-domain <host>  Static ngrok domain (e.g. my-dev.ngrok-free.app; implies --tunnel ngrok)
  -p, --port <port>          Local auth gateway port (default: ${GATEWAY_PORT})
  -c, --ctx <tokens>         OLLAMA_CONTEXT_LENGTH when starting Ollama (default: ${CTX_LENGTH})
      --rotate-key           Regenerate the persistent Bearer API key
      --no-copy              Skip copying the Base URL to macOS clipboard
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --daemon)          DAEMON_MODE=1; shift ;;
    --status)          ACTION="status"; shift ;;
    --stop)            ACTION="stop"; shift ;;
    -m|--model)        MODEL="$2"; shift 2 ;;
    -t|--tunnel)       TUNNEL_MODE="$2"; shift 2 ;;
    -d|--ngrok-domain) NGROK_DOMAIN="$2"; TUNNEL_MODE="ngrok"; shift 2 ;;
    -p|--port)         GATEWAY_PORT="$2"; shift 2 ;;
    -c|--ctx)          CTX_LENGTH="$2"; shift 2 ;;
    --rotate-key)      ROTATE_KEY=1; shift ;;
    --no-copy)         COPY_CLIPBOARD=0; shift ;;
    -h|--help)         usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

CONFIG_DIR="${HOME}/.config/cursor-ollama"
RUN_DIR="${CONFIG_DIR}/run"
KEY_FILE="${CONFIG_DIR}/api_key"
STATE_FILE="${RUN_DIR}/state.json"

mkdir -p "${RUN_DIR}"
chmod 700 "${CONFIG_DIR}" "${RUN_DIR}"

log()  { printf "\033[1;34m==>\033[0m %s\n" "$*"; }
ok()   { printf "\033[1;32m  ✓\033[0m %s\n" "$*"; }
warn() { printf "\033[1;33m  !\033[0m %s\n" "$*"; }
err()  { printf "\033[1;31m  ✗\033[0m %s\n" "$*" >&2; }

stop_recorded_bridge() {
  local quiet="${1:-0}"
  if [[ ! -f "${STATE_FILE}" ]]; then
    [[ "${quiet}" -eq 0 ]] && echo "No running Cursor <-> Ollama bridge recorded."
    return 0
  fi

  local pids
  pids="$(python3 - "${STATE_FILE}" <<'PY'
import json, sys
try:
    s = json.load(open(sys.argv[1]))
    for k in ("tunnel_pid", "gateway_pid", "started_ollama_pid"):
        v = s.get(k)
        if v:
            print(v)
except Exception:
    pass
PY
)"
  local killed_any=0
  for pid in ${pids}; do
    if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
      killed_any=1
    fi
  done

  if [[ "${killed_any}" -eq 1 ]]; then
    sleep 0.4
  fi
  rm -f "${STATE_FILE}"
  [[ "${quiet}" -eq 0 ]] && ok "Stopped Cursor <-> Ollama bridge."
}

show_status() {
  if [[ ! -f "${STATE_FILE}" ]]; then
    echo "Status: STOPPED"
    return 1
  fi

  local info
  if ! info="$(python3 - "${STATE_FILE}" <<'PY'
import json, sys, urllib.request
s = json.load(open(sys.argv[1]))
port = s["gateway_port"]
with urllib.request.urlopen(f"http://127.0.0.1:{port}/healthz", timeout=2) as r:
    if r.status != 200:
        sys.exit(1)
print(f"Model:                  {s['model']} (alias: {s['model_alias']})")
print(f"Tunnel Provider:        {s['provider']}")
print(f"Override OpenAI URL:    {s['base_url']}")
print(f"Local Gateway:          http://127.0.0.1:{port}")
print(f"Gateway Log:            {s['gateway_log']}")
PY
  )"; then
    echo "Status: STOPPED (stale state file)"
    return 1
  fi

  local key="(not generated)"
  [[ -s "${KEY_FILE}" ]] && key="$(tr -d '[:space:]' < "${KEY_FILE}")"
  echo "Status: RUNNING"
  echo "${info}"
  echo "OpenAI API Key:         ${key}"
  return 0
}

if [[ "${ACTION}" == "stop" ]]; then
  stop_recorded_bridge 0
  exit 0
fi

if [[ "${ACTION}" == "status" ]]; then
  show_status
  exit $?
fi

# Stop any previous background bridge cleanly before starting a fresh one
stop_recorded_bridge 1

MODEL_ALIAS="${MODEL//:/-}"
GATEWAY_PID=""
TUNNEL_PID=""
STARTED_OLLAMA_PID=""
TAIL_PID=""

cleanup_foreground() {
  local exit_code=$?
  trap - INT TERM EXIT
  echo ""
  echo "Shutting down Cursor <-> Ollama bridge..."
  [[ -n "${TAIL_PID}" ]] && kill "${TAIL_PID}" 2>/dev/null || true
  [[ -n "${TUNNEL_PID}" ]] && kill "${TUNNEL_PID}" 2>/dev/null || true
  [[ -n "${GATEWAY_PID}" ]] && kill "${GATEWAY_PID}" 2>/dev/null || true
  [[ -n "${STARTED_OLLAMA_PID}" ]] && kill "${STARTED_OLLAMA_PID}" 2>/dev/null || true
  rm -f "${STATE_FILE}" 2>/dev/null || true
  exit "${exit_code}"
}
trap cleanup_foreground INT TERM EXIT

# ------------------------------------------------------------------------------
# 1. Persistent Bearer API key
# ------------------------------------------------------------------------------
if [[ "${ROTATE_KEY}" -eq 1 || ! -s "${KEY_FILE}" ]]; then
  RAND_HEX="$(python3 -c 'import secrets; print(secrets.token_hex(20))')"
  printf "sk-local-ollama-%s" "${RAND_HEX}" > "${KEY_FILE}"
  chmod 600 "${KEY_FILE}"
fi
API_KEY="$(tr -d '[:space:]' < "${KEY_FILE}")"

# ------------------------------------------------------------------------------
# 2. Verify Ollama & model availability
# ------------------------------------------------------------------------------
if ! command -v ollama >/dev/null 2>&1; then
  err "'ollama' CLI not found in PATH. Install from https://ollama.com first."
  exit 1
fi

log "Checking local Ollama instance at ${OLLAMA_HOST_URL}..."
if ! curl -fsS --max-time 3 "${OLLAMA_HOST_URL}/api/tags" >/dev/null 2>&1; then
  warn "Ollama is not running yet — starting 'ollama serve' (Flash Attention, ctx=${CTX_LENGTH})..."
  nohup env \
    OLLAMA_FLASH_ATTENTION=1 \
    OLLAMA_KV_CACHE_TYPE=q8_0 \
    OLLAMA_CONTEXT_LENGTH="${CTX_LENGTH}" \
    OLLAMA_KEEP_ALIVE="30m" \
    ollama serve >"${RUN_DIR}/ollama.log" 2>&1 </dev/null &
  STARTED_OLLAMA_PID=$!

  for _ in {1..20}; do
    if curl -fsS --max-time 2 "${OLLAMA_HOST_URL}/api/tags" >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
  done

  if ! curl -fsS --max-time 2 "${OLLAMA_HOST_URL}/api/tags" >/dev/null 2>&1; then
    err "Failed to reach Ollama at ${OLLAMA_HOST_URL}. Check ${RUN_DIR}/ollama.log"
    exit 1
  fi
fi
ok "Ollama server is online"

if ! ollama list | awk 'NR>1 {print $1}' | grep -Fxq "${MODEL}"; then
  warn "Model '${MODEL}' not found locally. Pulling '${MODEL}' now..."
  ollama pull "${MODEL}"
fi
ok "Model '${MODEL}' is available locally"

log "Warming '${MODEL}' in memory (keep_alive=30m)..."
curl -fsS --max-time 60 "${OLLAMA_HOST_URL}/api/generate" \
  -H "Content-Type: application/json" \
  -d "{\"model\":\"${MODEL}\",\"prompt\":\"\",\"keep_alive\":\"30m\"}" >/dev/null || true
ok "Model '${MODEL}' loaded and ready"

# ------------------------------------------------------------------------------
# 3. Start local Auth + Cursor-Compatibility Gateway (127.0.0.1:${GATEWAY_PORT})
# ------------------------------------------------------------------------------
if lsof -iTCP:"${GATEWAY_PORT}" -sTCP:LISTEN -t >/dev/null 2>&1; then
  err "Port ${GATEWAY_PORT} is already in use. Pass --port <other-port> or run --stop."
  exit 1
fi

GATEWAY_PY="${RUN_DIR}/gateway.py"
cat > "${GATEWAY_PY}" <<'PYEOF'
import hmac
import http.client
import json
import os
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

OLLAMA_URL = urllib.parse.urlparse(os.environ["OLLAMA_HOST_URL"])
OLLAMA_HOST = OLLAMA_URL.hostname or "127.0.0.1"
OLLAMA_PORT = OLLAMA_URL.port or 11434
API_KEY = os.environ["CURSOR_OLLAMA_API_KEY"]
DEFAULT_MODEL = os.environ["CURSOR_OLLAMA_MODEL"]
MODEL_ALIAS = os.environ["CURSOR_OLLAMA_MODEL_ALIAS"]
LISTEN_PORT = int(os.environ["CURSOR_OLLAMA_PORT"])

PROBE_PREFIXES = ("gpt-", "o1", "o3", "o4", "chatgpt-", "text-davinci")
HOP_HEADERS = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
}


def fetch_local_models() -> set[str]:
    conn = http.client.HTTPConnection(OLLAMA_HOST, OLLAMA_PORT, timeout=5)
    try:
        conn.request("GET", "/v1/models")
        resp = conn.getresponse()
        data = json.loads(resp.read().decode("utf-8", errors="replace"))
        return {m.get("id", "") for m in data.get("data", []) if m.get("id")}
    except Exception:
        return {DEFAULT_MODEL}
    finally:
        conn.close()


class CursorOllamaGateway(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def log_message(self, fmt: str, *args) -> None:
        sys.stderr.write(f"[gateway] {self.address_string()} - {fmt % args}\n")
        sys.stderr.flush()

    def _send_cors(self) -> None:
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header(
            "Access-Control-Allow-Headers",
            "Authorization, Content-Type, Accept, OpenAI-Beta, X-Requested-With",
        )

    def _send_json(self, status: int, payload: dict) -> None:
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self._send_cors()
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)
        self.wfile.flush()

    def _check_auth(self) -> bool:
        auth = self.headers.get("Authorization", "")
        expected = f"Bearer {API_KEY}"
        if hmac.compare_digest(auth.encode("utf-8"), expected.encode("utf-8")):
            return True
        self._send_json(
            401,
            {
                "error": {
                    "message": "Invalid or missing Bearer API key for local Ollama gateway.",
                    "type": "invalid_request_error",
                    "code": "invalid_api_key",
                }
            },
        )
        return False

    def do_OPTIONS(self) -> None:
        self.send_response(204)
        self._send_cors()
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self) -> None:
        if self.path == "/healthz":
            self._send_json(200, {"ok": True, "model": DEFAULT_MODEL})
            return

        if not self._check_auth():
            return

        if not self.path.startswith("/v1"):
            self._send_json(
                403,
                {"error": {"message": "Only /v1/* OpenAI endpoints are exposed.", "type": "forbidden"}},
            )
            return

        conn = http.client.HTTPConnection(OLLAMA_HOST, OLLAMA_PORT, timeout=30)
        try:
            conn.request("GET", self.path, headers={"Host": f"{OLLAMA_HOST}:{OLLAMA_PORT}"})
            resp = conn.getresponse()
            raw = resp.read()

            if self.path.rstrip("/") == "/v1/models" and resp.status == 200:
                try:
                    doc = json.loads(raw.decode("utf-8"))
                    ids = {m.get("id") for m in doc.get("data", [])}
                    if MODEL_ALIAS != DEFAULT_MODEL and MODEL_ALIAS not in ids:
                        doc.setdefault("data", []).append(
                            {
                                "id": MODEL_ALIAS,
                                "object": "model",
                                "created": 0,
                                "owned_by": "ollama-local",
                            }
                        )
                    raw = json.dumps(doc).encode("utf-8")
                except Exception:
                    pass

            self.send_response(resp.status)
            self._send_cors()
            self.send_header("Content-Type", resp.getheader("Content-Type", "application/json"))
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
            self.wfile.flush()
        except Exception as exc:
            self._send_json(502, {"error": {"message": f"Ollama upstream error: {exc}"}})
        finally:
            conn.close()

    def do_POST(self) -> None:
        if not self._check_auth():
            return

        if not self.path.startswith("/v1"):
            self._send_json(
                403,
                {"error": {"message": "Only /v1/* OpenAI endpoints are exposed.", "type": "forbidden"}},
            )
            return

        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length) if length > 0 else b""

        if body:
            try:
                payload = json.loads(body.decode("utf-8"))
                req_model = str(payload.get("model", ""))
                if req_model == MODEL_ALIAS:
                    payload["model"] = DEFAULT_MODEL
                    body = json.dumps(payload).encode("utf-8")
                elif req_model and req_model != DEFAULT_MODEL:
                    known = fetch_local_models()
                    if req_model not in known and req_model.lower().startswith(PROBE_PREFIXES):
                        sys.stderr.write(
                            f"[gateway] Rewrote Cursor probe model '{req_model}' -> '{DEFAULT_MODEL}'\n"
                        )
                        sys.stderr.flush()
                        payload["model"] = DEFAULT_MODEL
                        body = json.dumps(payload).encode("utf-8")
            except Exception:
                pass

        conn = http.client.HTTPConnection(OLLAMA_HOST, OLLAMA_PORT, timeout=600)
        try:
            fwd_headers = {
                "Host": f"{OLLAMA_HOST}:{OLLAMA_PORT}",
                "Content-Type": self.headers.get("Content-Type", "application/json"),
                "Content-Length": str(len(body)),
            }
            if self.headers.get("Accept"):
                fwd_headers["Accept"] = self.headers["Accept"]

            conn.request("POST", self.path, body=body, headers=fwd_headers)
            resp = conn.getresponse()

            content_type = resp.getheader("Content-Type", "application/json")
            is_stream = "text/event-stream" in content_type.lower()

            self.send_response(resp.status)
            self._send_cors()
            for k, v in resp.getheaders():
                kl = k.lower()
                if kl in HOP_HEADERS or kl.startswith("access-control-"):
                    continue
                if is_stream and kl == "content-length":
                    continue
                self.send_header(k, v)
            if is_stream:
                self.send_header("Cache-Control", "no-cache")
                self.send_header("X-Accel-Buffering", "no")
            self.end_headers()

            if is_stream:
                while True:
                    chunk = resp.read1(4096) if hasattr(resp, "read1") else resp.read(256)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    self.wfile.flush()
            else:
                raw = resp.read()
                self.wfile.write(raw)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:
            try:
                self._send_json(502, {"error": {"message": f"Ollama upstream error: {exc}"}})
            except Exception:
                pass
        finally:
            conn.close()


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", LISTEN_PORT), CursorOllamaGateway)
    sys.stderr.write(f"[gateway] Listening on http://127.0.0.1:{LISTEN_PORT} -> {OLLAMA_HOST}:{OLLAMA_PORT}\n")
    sys.stderr.flush()
    server.serve_forever()
PYEOF

log "Starting authenticated Cursor compatibility gateway on 127.0.0.1:${GATEWAY_PORT}..."
nohup env \
  OLLAMA_HOST_URL="${OLLAMA_HOST_URL}" \
  CURSOR_OLLAMA_API_KEY="${API_KEY}" \
  CURSOR_OLLAMA_MODEL="${MODEL}" \
  CURSOR_OLLAMA_MODEL_ALIAS="${MODEL_ALIAS}" \
  CURSOR_OLLAMA_PORT="${GATEWAY_PORT}" \
  python3 "${GATEWAY_PY}" >"${RUN_DIR}/gateway.log" 2>&1 </dev/null &
GATEWAY_PID=$!

for _ in {1..20}; do
  if curl -fsS --max-time 1 "http://127.0.0.1:${GATEWAY_PORT}/healthz" >/dev/null 2>&1; then
    break
  fi
  sleep 0.25
done

if ! curl -fsS --max-time 2 "http://127.0.0.1:${GATEWAY_PORT}/healthz" >/dev/null 2>&1; then
  err "Local gateway failed to start. Log output:"
  cat "${RUN_DIR}/gateway.log" >&2 || true
  exit 1
fi
ok "Auth gateway active on http://127.0.0.1:${GATEWAY_PORT} (Bearer key protected)"

# ------------------------------------------------------------------------------
# 4. Start HTTPS Tunnel (ngrok or cloudflared)
# ------------------------------------------------------------------------------
PUBLIC_URL=""
ACTIVE_PROVIDER=""

ngrok_has_authtoken() {
  command -v ngrok >/dev/null 2>&1 || return 1
  local cfg1="${HOME}/Library/Application Support/ngrok/ngrok.yml"
  local cfg2="${HOME}/.config/ngrok/ngrok.yml"
  grep -Eq '^[[:space:]]*authtoken:[[:space:]]*[^[:space:]]+' "${cfg1}" "${cfg2}" 2>/dev/null
}

start_ngrok() {
  log "Starting ngrok HTTPS tunnel -> 127.0.0.1:${GATEWAY_PORT}..."
  local ngrok_args=(http "127.0.0.1:${GATEWAY_PORT}" --log=stdout)
  if [[ -n "${NGROK_DOMAIN}" ]]; then
    ngrok_args+=(--url "${NGROK_DOMAIN}")
  fi
  nohup ngrok "${ngrok_args[@]}" >"${RUN_DIR}/tunnel.log" 2>&1 </dev/null &
  TUNNEL_PID=$!

  for _ in {1..24}; do
    if ! kill -0 "${TUNNEL_PID}" 2>/dev/null; then
      return 1
    fi
    PUBLIC_URL="$(
      curl -fsS --max-time 1 http://127.0.0.1:4040/api/tunnels 2>/dev/null \
      | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    for t in data.get("tunnels", []):
        u = t.get("public_url", "")
        if u.startswith("https://"):
            print(u.rstrip("/"))
            break
except Exception:
    pass
' || true
    )"
    if [[ -n "${PUBLIC_URL}" ]]; then
      ACTIVE_PROVIDER="ngrok"
      return 0
    fi
    sleep 0.5
  done
  kill "${TUNNEL_PID}" 2>/dev/null || true
  TUNNEL_PID=""
  return 1
}

start_cloudflared() {
  if ! command -v cloudflared >/dev/null 2>&1; then
    if command -v brew >/dev/null 2>&1; then
      log "'cloudflared' not found — installing via Homebrew (zero-account Quick Tunnel)..."
      brew install cloudflared
    else
      err "'cloudflared' is not installed and Homebrew was not found."
      return 1
    fi
  fi

  log "Starting Cloudflare Quick Tunnel -> 127.0.0.1:${GATEWAY_PORT}..."
  : > "${RUN_DIR}/empty-cf.yml"
  nohup cloudflared tunnel --config "${RUN_DIR}/empty-cf.yml" --no-autoupdate \
    --url "http://127.0.0.1:${GATEWAY_PORT}" \
    >"${RUN_DIR}/tunnel.log" 2>&1 </dev/null &
  TUNNEL_PID=$!

  for _ in {1..40}; do
    if ! kill -0 "${TUNNEL_PID}" 2>/dev/null; then
      return 1
    fi
    PUBLIC_URL="$(grep -Eo 'https://[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)*\.trycloudflare\.com' "${RUN_DIR}/tunnel.log" | head -n1 || true)"
    if [[ -n "${PUBLIC_URL}" ]]; then
      ACTIVE_PROVIDER="cloudflared"
      return 0
    fi
    sleep 0.5
  done
  kill "${TUNNEL_PID}" 2>/dev/null || true
  TUNNEL_PID=""
  return 1
}

case "${TUNNEL_MODE}" in
  ngrok)
    if ! start_ngrok; then
      err "ngrok failed to start a tunnel. Details:"
      tail -n 20 "${RUN_DIR}/tunnel.log" >&2 || true
      exit 1
    fi
    ;;
  cloudflared)
    if ! start_cloudflared; then
      err "cloudflared failed to start a tunnel. Details:"
      tail -n 20 "${RUN_DIR}/tunnel.log" >&2 || true
      exit 1
    fi
    ;;
  auto)
    if ngrok_has_authtoken && start_ngrok; then
      :
    else
      if command -v ngrok >/dev/null 2>&1 && ! ngrok_has_authtoken; then
        warn "ngrok is installed without an authtoken — using zero-signup Cloudflare Quick Tunnel instead."
      fi
      if ! start_cloudflared; then
        err "Failed to establish HTTPS tunnel. Details:"
        tail -n 20 "${RUN_DIR}/tunnel.log" >&2 || true
        exit 1
      fi
    fi
    ;;
  *)
    err "Invalid --tunnel mode '${TUNNEL_MODE}'. Expected: auto | ngrok | cloudflared"
    exit 1
    ;;
esac

BASE_URL="${PUBLIC_URL}/v1"
ok "Tunnel ready via ${ACTIVE_PROVIDER}: ${BASE_URL}"

# ------------------------------------------------------------------------------
# 5. Record state & verify end-to-end through the public tunnel
# ------------------------------------------------------------------------------
python3 - "${STATE_FILE}" <<PY
import json, sys, time
state = {
    "model": "${MODEL}",
    "model_alias": "${MODEL_ALIAS}",
    "provider": "${ACTIVE_PROVIDER}",
    "base_url": "${BASE_URL}",
    "gateway_port": int("${GATEWAY_PORT}"),
    "gateway_pid": int("${GATEWAY_PID}"),
    "tunnel_pid": int("${TUNNEL_PID}"),
    "started_ollama_pid": int("${STARTED_OLLAMA_PID:-0}") or None,
    "gateway_log": "${RUN_DIR}/gateway.log",
    "tunnel_log": "${RUN_DIR}/tunnel.log",
    "started_at": int(time.time()),
}
with open(sys.argv[1], "w") as f:
    json.dump(state, f, indent=2)
PY

log "Verifying end-to-end tunnel -> auth gateway -> Ollama '${MODEL}'..."
E2E_OK=0
for _ in {1..12}; do
  if curl -fsS --max-time 5 "${BASE_URL}/models" \
      -H "Authorization: Bearer ${API_KEY}" >/dev/null 2>&1; then
    E2E_OK=1
    break
  fi
  sleep 1
done

if [[ "${E2E_OK}" -eq 1 ]]; then
  ok "End-to-end verification passed!"
else
  warn "Tunnel DNS is still propagating — wait 5-10s before clicking Verify in Cursor."
fi

if [[ "${COPY_CLIPBOARD}" -eq 1 ]] && command -v pbcopy >/dev/null 2>&1; then
  printf "%s" "${BASE_URL}" | pbcopy
  CLIP_NOTE=" (copied to clipboard!)"
else
  CLIP_NOTE=""
fi

cat <<EOF

================================================================================
  CURSOR LOCAL OLLAMA ENVIRONMENT IS READY
================================================================================

Open Cursor -> Settings (Cmd + Shift + J) -> Models:

  1. Add Custom Model (+ Add Model):
       ${MODEL}
     (Alias '${MODEL_ALIAS}' also works if Cursor rejects ':' in model names)

  2. OpenAI API Key:
       ${API_KEY}

  3. Toggle ON "Override OpenAI Base URL" and paste${CLIP_NOTE}:
       ${BASE_URL}

  4. Click "Verify" (or Save), then select '${MODEL}' in Chat / Agent / Cmd+K.
================================================================================
EOF

if [[ "${DAEMON_MODE}" -eq 1 ]]; then
  trap - INT TERM EXIT
  disown "${GATEWAY_PID}" "${TUNNEL_PID}" 2>/dev/null || true
  [[ -n "${STARTED_OLLAMA_PID}" ]] && disown "${STARTED_OLLAMA_PID}" 2>/dev/null || true
  ok "Bridge is running in background (--status to inspect, --stop to shut down)."
  exit 0
fi

echo "Foreground mode active (Ctrl+C stops). Streaming live gateway logs:"
tail -n 0 -f "${RUN_DIR}/gateway.log" &
TAIL_PID=$!
wait "${GATEWAY_PID}"
kill "${TAIL_PID}" 2>/dev/null || true
