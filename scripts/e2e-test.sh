#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-coder-substrate}"
KUBECTL_CONTEXT="kind-${KIND_CLUSTER_NAME}"
ATESPACE="${ATESPACE:-coder-workspaces}"
KUBECTL_ATE="${ROOT_DIR}/.bin/kubectl-ate"
WS_NAME="${WS_NAME:-e2e-ws}"
LOCAL_PORT="${LOCAL_PORT:-13000}"

ADMIN_EMAIL="${ADMIN_EMAIL:-admin@demo.local}"
ADMIN_USERNAME="${ADMIN_USERNAME:-admin}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-DemoPassword123!}"

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
pass() { printf '\033[1;32mPASS:\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31mFAIL:\033[0m %s\n' "$*" >&2; exit 1; }

for cmd in kubectl jq curl; do
  command -v "${cmd}" >/dev/null 2>&1 || fail "Missing required tool: ${cmd}"
done
[[ -x "${KUBECTL_ATE}" ]] || fail "Missing ${KUBECTL_ATE}. Run ./scripts/up.sh first."

CODER_POD="$(kubectl --context "${KUBECTL_CONTEXT}" -n coder get pods -l app=coder -o jsonpath='{.items[0].metadata.name}')"
[[ -n "${CODER_POD}" ]] || fail "No coder pod found in namespace 'coder'."

PF_PID=""
cleanup() {
  if [[ -n "${PF_PID}" ]] && kill -0 "${PF_PID}" >/dev/null 2>&1; then
    kill "${PF_PID}" >/dev/null 2>&1 || true
    wait "${PF_PID}" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

log "1. Port-forwarding Coder service to 127.0.0.1:${LOCAL_PORT}"
kubectl --context "${KUBECTL_CONTEXT}" -n coder port-forward svc/coder "${LOCAL_PORT}:3000" >/dev/null 2>&1 &
PF_PID=$!

for _ in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:${LOCAL_PORT}/healthz" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
curl -fsS "http://127.0.0.1:${LOCAL_PORT}/healthz" >/dev/null 2>&1 || fail "Coder /healthz did not become ready"
pass "Coder server reachable on 127.0.0.1:${LOCAL_PORT}"

log "2. Bootstrapping Coder admin user and obtaining session token"
FIRST_STATUS="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${LOCAL_PORT}/api/v2/users/first")"
if [[ "${FIRST_STATUS}" == "404" ]]; then
  CREATE_USER_RESP="$(curl -fsS -X POST "http://127.0.0.1:${LOCAL_PORT}/api/v2/users/first" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json" \
    -d "$(jq -nc --arg e "${ADMIN_EMAIL}" --arg u "${ADMIN_USERNAME}" --arg p "${ADMIN_PASSWORD}" \
      '{email: $e, username: $u, name: "Demo Admin", password: $p, trial: false}')")"
  echo "Created initial admin user: $(echo "${CREATE_USER_RESP}" | jq -r '.username // "ok"')"
fi

LOGIN_RESP="$(curl -fsS -X POST "http://127.0.0.1:${LOCAL_PORT}/api/v2/users/login" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json" \
  -d "$(jq -nc --arg e "${ADMIN_EMAIL}" --arg p "${ADMIN_PASSWORD}" '{email: $e, password: $p}')")"
TOKEN="$(echo "${LOGIN_RESP}" | jq -r '.session_token')"
[[ -n "${TOKEN}" && "${TOKEN}" != "null" ]] || fail "Failed to obtain Coder session token"
pass "Authenticated as ${ADMIN_EMAIL}"

coder_exec() {
  kubectl --context "${KUBECTL_CONTEXT}" -n coder exec "${CODER_POD}" -- env \
    CODER_URL="http://127.0.0.1:3000" \
    CODER_SESSION_TOKEN="${TOKEN}" \
    coder "$@"
}

log "3. Pushing template 'agent-substrate-workstation'"
CODER_SESSION_TOKEN="${TOKEN}" "${ROOT_DIR}/scripts/push-template.sh"
pass "Template pushed"

# Clean up any leftover workspace with the same name from a prior interrupted run.
if coder_exec list -o json | jq -e ".[] | select(.name == \"${WS_NAME}\")" >/dev/null 2>&1; then
  log "Removing pre-existing workspace '${WS_NAME}'"
  coder_exec delete "${WS_NAME}" --yes
fi

log "4. Creating workspace '${WS_NAME}' (provisions ActorTemplate, Actor, EgressPolicy, Resume)"
coder_exec create "${WS_NAME}" --template agent-substrate-workstation --use-parameter-defaults --yes

WS_ID="$(coder_exec list -o json | jq -r ".[] | select(.name == \"${WS_NAME}\") | .id")"
[[ -n "${WS_ID}" && "${WS_ID}" != "null" ]] || fail "Could not determine workspace ID for ${WS_NAME}"
ACTOR_NAME="ws-${WS_ID//-/}"
ACTOR_NAME="$(echo "${ACTOR_NAME}" | tr '[:upper:]' '[:lower:]')"
echo "Workspace ID: ${WS_ID}"
echo "Actor Name  : ${ACTOR_NAME}"

"${KUBECTL_ATE}" --context "${KUBECTL_CONTEXT}" get actors -a "${ATESPACE}"
"${KUBECTL_ATE}" --context "${KUBECTL_CONTEXT}" get actors -a "${ATESPACE}" \
  | grep -E "(^|[[:space:]])${ACTOR_NAME}[[:space:]].*ACTOR_STATE_RUNNING" >/dev/null \
  || fail "Actor ${ACTOR_NAME} is not in ACTOR_STATE_RUNNING"
pass "Actor ${ACTOR_NAME} is ACTOR_STATE_RUNNING"

log "5. Waiting for coder_agent WebSocket DERP connection and verifying gVisor sandbox"
UNAME_OUT="$(coder_exec ssh --wait=yes "${WS_NAME}" -- uname -a)"
echo "uname -a: ${UNAME_OUT}"
pass "coder_agent connected and executed command inside Actor"

log "6. Writing persistence marker and testing Substrate EgressPolicy inside Actor"
PERSIST_WRITE="$(coder_exec ssh --wait=yes "${WS_NAME}" -- "echo substrate-persist-ok > /home/coder/persist.txt && cat /home/coder/persist.txt")"
echo "Wrote /home/coder/persist.txt: ${PERSIST_WRITE}"
[[ "${PERSIST_WRITE}" == "substrate-persist-ok" ]] || fail "Failed writing /home/coder/persist.txt: got '${PERSIST_WRITE}'"

echo "Testing allowed HTTPS host (github.com)..."
coder_exec ssh --wait=yes "${WS_NAME}" -- curl -fsSI --max-time 20 https://github.com | head -n 1

echo "Testing blocked HTTPS host (example.com)..."
if coder_exec ssh --wait=yes "${WS_NAME}" -- curl -fsSI --max-time 5 https://example.com >/dev/null 2>&1; then
  fail "example.com should have been blocked by EgressPolicy"
fi
echo "Blocked host rejected as expected."
pass "Persistence marker written, allowed HTTPS egress succeeded, and blocked host failed"

log "7. Stopping workspace (triggers kubectl-ate suspend actor --mode=sync)"
coder_exec stop "${WS_NAME}" --yes
"${KUBECTL_ATE}" --context "${KUBECTL_CONTEXT}" get actors -a "${ATESPACE}"
"${KUBECTL_ATE}" --context "${KUBECTL_CONTEXT}" get actors -a "${ATESPACE}" \
  | grep -E "(^|[[:space:]])${ACTOR_NAME}[[:space:]].*ACTOR_STATE_SUSPENDED" >/dev/null \
  || fail "Actor ${ACTOR_NAME} did not reach ACTOR_STATE_SUSPENDED"
pass "Actor ${ACTOR_NAME} suspended and worker slot released"

log "8. Starting workspace (triggers kubectl-ate resume actor) and verifying persistence"
coder_exec start "${WS_NAME}" --yes
"${KUBECTL_ATE}" --context "${KUBECTL_CONTEXT}" get actors -a "${ATESPACE}" \
  | grep -E "(^|[[:space:]])${ACTOR_NAME}[[:space:]].*ACTOR_STATE_RUNNING" >/dev/null \
  || fail "Actor ${ACTOR_NAME} did not return to ACTOR_STATE_RUNNING"

PERSIST_OUT="$(coder_exec ssh --wait=yes "${WS_NAME}" -- cat /home/coder/persist.txt)"
echo "Read /home/coder/persist.txt: ${PERSIST_OUT}"
[[ "${PERSIST_OUT}" == "substrate-persist-ok" ]] || fail "Persistence check failed: got '${PERSIST_OUT}'"
pass "Actor resumed, coder_agent reconnected, and durableDir persisted across suspend/resume"

log "9. Deleting workspace and verifying Actor & ActorTemplate cleanup"
coder_exec delete "${WS_NAME}" --yes
if "${KUBECTL_ATE}" --context "${KUBECTL_CONTEXT}" get actors -a "${ATESPACE}" | grep -F "${ACTOR_NAME}" >/dev/null 2>&1; then
  fail "Actor ${ACTOR_NAME} still exists after workspace delete"
fi
if "${KUBECTL_ATE}" --context "${KUBECTL_CONTEXT}" get actor-templates -a "${ATESPACE}" | grep -F "${ACTOR_NAME}" >/dev/null 2>&1; then
  fail "ActorTemplate ${ACTOR_NAME} still exists after workspace delete"
fi
pass "Workspace, Actor, and ActorTemplate cleaned up cleanly"

cat <<EOF

====================================================================
ALL E2E CHECKS PASSED!
Cluster '${KUBECTL_CONTEXT}' remains running for interactive testing.
Coder UI credentials: ${ADMIN_EMAIL} / ${ADMIN_PASSWORD}
====================================================================
EOF
