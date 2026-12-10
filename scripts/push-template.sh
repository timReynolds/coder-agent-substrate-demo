#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-coder-substrate}"
KUBECTL_CONTEXT="kind-${KIND_CLUSTER_NAME}"
TEMPLATE_DIR="${ROOT_DIR}/templates/agent-substrate-workstation"
IMAGE_FILE="${ROOT_DIR}/.bin/workstation-image.txt"

WORKSTATION_IMAGE="${WORKSTATION_IMAGE:-}"
if [[ -z "${WORKSTATION_IMAGE}" && -f "${IMAGE_FILE}" ]]; then
  WORKSTATION_IMAGE="$(tr -d '[:space:]' < "${IMAGE_FILE}")"
fi

if [[ -z "${WORKSTATION_IMAGE}" ]]; then
  echo "ERROR: workstation image digest not found. Run ./scripts/up.sh first or set WORKSTATION_IMAGE." >&2
  exit 1
fi

if [[ -z "${CODER_SESSION_TOKEN:-}" ]]; then
  cat >&2 <<'EOF'
ERROR: CODER_SESSION_TOKEN is not set.
1. Ensure port-forward is running:
     kubectl --context kind-coder-substrate -n coder port-forward svc/coder 3000:3000
2. Open http://localhost:3000, create your admin user, then open http://localhost:3000/cli-auth
3. Export the token and re-run:
     export CODER_SESSION_TOKEN='<paste-token>'
     ./scripts/push-template.sh
EOF
  exit 1
fi

if [[ "${USE_LOCAL_CODER:-0}" == "1" ]] && command -v coder >/dev/null 2>&1; then
  echo "Pushing template via local 'coder' CLI..."
  CODER_URL="${CODER_URL:-http://localhost:3000}" \
    coder templates push agent-substrate-workstation \
      --directory "${TEMPLATE_DIR}" \
      --variable "workstation_image=${WORKSTATION_IMAGE}" \
      --yes
  exit 0
fi

CODER_POD="$(kubectl --context "${KUBECTL_CONTEXT}" -n coder get pods -l app=coder -o jsonpath='{.items[0].metadata.name}')"
if [[ -z "${CODER_POD}" ]]; then
  echo "ERROR: No running coder pod found in namespace 'coder'." >&2
  exit 1
fi

echo "Copying template into pod ${CODER_POD} and pushing to http://127.0.0.1:3000 ..."
kubectl --context "${KUBECTL_CONTEXT}" -n coder exec "${CODER_POD}" -- rm -rf /tmp/agent-substrate-workstation
kubectl --context "${KUBECTL_CONTEXT}" -n coder cp "${TEMPLATE_DIR}" "${CODER_POD}:/tmp/agent-substrate-workstation"
kubectl --context "${KUBECTL_CONTEXT}" -n coder exec \
  -i "${CODER_POD}" -- env \
  CODER_URL="http://127.0.0.1:3000" \
  CODER_SESSION_TOKEN="${CODER_SESSION_TOKEN}" \
  coder templates push agent-substrate-workstation \
    --directory /tmp/agent-substrate-workstation \
    --variable "workstation_image=${WORKSTATION_IMAGE}" \
    --yes
