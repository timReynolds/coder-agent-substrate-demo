#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUBSTRATE_DIR="${ROOT_DIR}/.vendor/substrate"
KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-coder-substrate}"

if [[ -x "${SUBSTRATE_DIR}/hack/delete-kind-cluster.sh" ]]; then
  (cd "${SUBSTRATE_DIR}" && KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME}" ./hack/delete-kind-cluster.sh)
else
  if command -v kind >/dev/null 2>&1; then
    kind delete cluster --name "${KIND_CLUSTER_NAME}" || true
  fi
  if command -v docker >/dev/null 2>&1; then
    docker rm -f kind-registry >/dev/null 2>&1 || true
  fi
fi

echo "Cleaned up cluster '${KIND_CLUSTER_NAME}' and kind-registry."
