#!/usr/bin/env bash
set -euo pipefail

# 1. Start a minimal HTTP server on port 80 for Agent Substrate's wakeupProbe
#    (/readyz) and `kubectl ate proxy actor` verification (/).
#    gVisor and Substrate microVMs allow unprivileged processes to bind port 80.
python3 - <<'PY' &
import http.server
import socketserver

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path in ("/readyz", "/"):
            body = b"ok\n"
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, format, *args):
        return

class ReusableTCPServer(socketserver.TCPServer):
    allow_reuse_address = True

with ReusableTCPServer(("0.0.0.0", 80), Handler) as httpd:
    httpd.serve_forever()
PY

if [[ -z "${CODER_AGENT_URL:-}" || -z "${CODER_AGENT_TOKEN:-}" ]]; then
  echo "CODER_AGENT_URL or CODER_AGENT_TOKEN not set; idling with /readyz up." >&2
  wait
  exit 0
fi

# Combine Agent Substrate's projected egress trust bundle with the cluster-local
# Coder TLS certificate so both Go (coder agent) and curl trust all valid targets.
refresh_ca_bundle() {
  : > /tmp/combined-ca-bundle.pem
  if [[ -f /run/ate/egress-trust-bundle/trust-bundle.pem ]]; then
    cat /run/ate/egress-trust-bundle/trust-bundle.pem >> /tmp/combined-ca-bundle.pem
  elif [[ -f /etc/ssl/certs/ca-certificates.crt ]]; then
    cat /etc/ssl/certs/ca-certificates.crt >> /tmp/combined-ca-bundle.pem
  fi
  if [[ -f /etc/coder/ca.crt ]]; then
    printf '\n' >> /tmp/combined-ca-bundle.pem
    cat /etc/coder/ca.crt >> /tmp/combined-ca-bundle.pem
  fi
}

refresh_ca_bundle
export SSL_CERT_FILE=/tmp/combined-ca-bundle.pem
export CURL_CA_BUNDLE=/tmp/combined-ca-bundle.pem

# 2. Wait for Substrate's EgressPolicy DNS/Envoy propagation (~5-10s).
echo "Waiting for Coder control plane at ${CODER_AGENT_URL}/healthz ..."
for attempt in $(seq 1 60); do
  if curl -fsS --max-time 3 "${CODER_AGENT_URL}/healthz" >/dev/null 2>&1; then
    echo "Coder control plane reachable (attempt ${attempt})."
    break
  fi
  sleep 2
done

# 3. Prefer the patched /usr/local/bin/coder binary (honors CODER_TAILNET_FORCE_NETWORK_UP);
#    fall back to downloading from coderd if absent.
CODER_BIN="/usr/local/bin/coder"
if [[ ! -x "${CODER_BIN}" ]]; then
  ARCH_RAW="$(uname -m)"
  case "${ARCH_RAW}" in
    x86_64|amd64) ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    *)
      echo "Unsupported architecture: ${ARCH_RAW}" >&2
      exit 1
      ;;
  esac
  CODER_BIN="/tmp/coder"
  if [[ ! -x "${CODER_BIN}" ]]; then
    echo "Downloading coder agent binary for linux/${ARCH}..."
    curl -fsSL -o "${CODER_BIN}" "${CODER_AGENT_URL}/bin/coder-linux-${ARCH}"
    chmod 0755 "${CODER_BIN}"
  fi
fi

# 4. Run coder agent in a reconnect loop so it recovers cleanly after
#    Agent Substrate suspend/resume cycles drop active TCP/WebSocket connections.
export HOME=/home/coder
export CODER_AGENT_AUTH="${CODER_AGENT_AUTH:-token}"
export CODER_DERP_FORCE_WEBSOCKETS="${CODER_DERP_FORCE_WEBSOCKETS:-true}"
export CODER_TAILNET_FORCE_NETWORK_UP="${CODER_TAILNET_FORCE_NETWORK_UP:-true}"

while true; do
  refresh_ca_bundle
  echo "Starting coder agent for workspace '${CODER_WORKSPACE_NAME:-unknown}'..."
  "${CODER_BIN}" agent || true
  echo "coder agent exited; reconnecting in 3s..."
  sleep 3
done
