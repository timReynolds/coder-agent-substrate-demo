#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-coder-substrate}"
KUBECTL_CONTEXT="kind-${KIND_CLUSTER_NAME}"
ATESPACE="${ATESPACE:-coder-workspaces}"
KUBECTL_ATE="${ROOT_DIR}/.bin/kubectl-ate"

if [[ ! -x "${KUBECTL_ATE}" ]]; then
  KUBECTL_ATE="$(command -v kubectl-ate || true)"
fi

echo "=== Coder Pod ==="
kubectl --context "${KUBECTL_CONTEXT}" -n coder get pods -o wide

echo
echo "=== WorkerPool ==="
kubectl --context "${KUBECTL_CONTEXT}" -n coder-workstations get workerpool,pods -o wide

if [[ -n "${KUBECTL_ATE}" ]]; then
  echo
  echo "=== Substrate Workers ==="
  "${KUBECTL_ATE}" --context "${KUBECTL_CONTEXT}" get workers

  echo
  echo "=== Substrate Actors (atespace: ${ATESPACE}) ==="
  "${KUBECTL_ATE}" --context "${KUBECTL_CONTEXT}" get actors -a "${ATESPACE}"
else
  echo
  echo "(kubectl-ate not found in .bin/ or PATH; run ./scripts/up.sh first)"
fi
