#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN_DIR="${ROOT_DIR}/.bin"
VENDOR_DIR="${ROOT_DIR}/.vendor"
SUBSTRATE_DIR="${VENDOR_DIR}/substrate"

SUBSTRATE_VERSION="${SUBSTRATE_VERSION:-v1.0.1}"
CODER_VERSION="${CODER_VERSION:-v2.38.11}"
KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-coder-substrate}"
KUBECTL_CONTEXT="kind-${KIND_CLUSTER_NAME}"
ATESPACE="${ATESPACE:-coder-workspaces}"

log() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
err() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; }

for cmd in docker kubectl git curl shasum openssl; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    err "Missing required tool: ${cmd}"
    exit 1
  fi
done

if ! command -v go >/dev/null 2>&1; then
  err "'go' is required to run Agent Substrate's cmd/ate-setup installer."
  echo "Install Go on macOS with: brew install go" >&2
  exit 1
fi

if ! docker info >/dev/null 2>&1; then
  err "Docker daemon is not reachable. Start OrbStack or Docker Desktop first."
  exit 1
fi

mkdir -p "${BIN_DIR}" "${VENDOR_DIR}"

# 1. Download kubectl-ate binary matching host OS/arch.
HOST_OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
case "$(uname -m)" in
  x86_64|amd64) HOST_ARCH="amd64" ;;
  aarch64|arm64) HOST_ARCH="arm64" ;;
  *)
    err "Unsupported host architecture: $(uname -m)"
    exit 1
    ;;
esac

KUBECTL_ATE="${BIN_DIR}/kubectl-ate"
if [[ ! -x "${KUBECTL_ATE}" ]]; then
  log "Downloading kubectl-ate ${SUBSTRATE_VERSION} for ${HOST_OS}/${HOST_ARCH}"
  ASSET="kubectl-ate-${HOST_OS}-${HOST_ARCH}"
  BASE_URL="https://github.com/agent-substrate/substrate/releases/download/${SUBSTRATE_VERSION}"
  curl -fsSL -o "${KUBECTL_ATE}" "${BASE_URL}/${ASSET}"
  curl -fsSL -o "${KUBECTL_ATE}.sha256" "${BASE_URL}/${ASSET}.sha256"
  EXPECTED_SHA="$(awk '{print $1}' "${KUBECTL_ATE}.sha256")"
  echo "${EXPECTED_SHA}  ${KUBECTL_ATE}" | shasum -a 256 -c -
  chmod 0755 "${KUBECTL_ATE}"
fi

# 2. Shallow-clone Agent Substrate v1.0.1 for hack/create-kind-cluster.sh and cmd/ate-setup.
if [[ ! -d "${SUBSTRATE_DIR}/.git" ]]; then
  log "Cloning agent-substrate/substrate (${SUBSTRATE_VERSION}) into ${SUBSTRATE_DIR}"
  git clone --depth 1 --branch "${SUBSTRATE_VERSION}" \
    https://github.com/agent-substrate/substrate.git "${SUBSTRATE_DIR}"
fi

# 3. Create kind cluster + local registry on localhost:5001.
if ! kind get clusters 2>/dev/null | grep -qx "${KIND_CLUSTER_NAME}"; then
  log "Creating kind cluster '${KIND_CLUSTER_NAME}' and kind-registry on localhost:5001"
  (cd "${SUBSTRATE_DIR}" && KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME}" ./hack/create-kind-cluster.sh)
else
  log "Reusing existing kind cluster '${KIND_CLUSTER_NAME}'"
fi

kubectl config use-context "${KUBECTL_CONTEXT}" >/dev/null

# 4. Install Agent Substrate control plane (gVisor class, pre-built images).
log "Deploying Agent Substrate ${SUBSTRATE_VERSION} to '${KUBECTL_CONTEXT}'"
(
  cd "${SUBSTRATE_DIR}"
  export ATE_INSTALL_KIND=true
  export KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME}"
  export ATE_API_AUTHZ_BOOTSTRAP_OWNERS="system:serviceaccount:ate-system:ate-client,system:serviceaccount:coder:coder"

  go run ./cmd/ate-setup deploy ate-system \
    --kind \
    --sandbox-classes=gvisor \
    --image-repo ghcr.io/agent-substrate/substrate \
    --image-tag "${SUBSTRATE_VERSION}" \
    --rollout-timeout=180s \
    --credential-provider='{"name":"k8s.io"}' \
    --ingress-allowed-spiffe-ids=spiffe://cluster.local/ns/ate-system/sa/atenet-client
)

# 5. Create the atespace for Coder workstations (idempotent).
log "Ensuring atespace '${ATESPACE}' exists"
if ! "${KUBECTL_ATE}" --context "${KUBECTL_CONTEXT}" get atespace "${ATESPACE}" >/dev/null 2>&1; then
  "${KUBECTL_ATE}" --context "${KUBECTL_CONTEXT}" create atespace "${ATESPACE}"
fi

# 6. Apply WorkerPool and wait for gVisor worker pods.
log "Applying gVisor WorkerPool (k8s/workerpool.yaml)"
kubectl --context "${KUBECTL_CONTEXT}" apply -f "${ROOT_DIR}/k8s/workerpool.yaml"
echo "Waiting for worker pods in namespace 'coder-workstations'..."
for _ in $(seq 1 60); do
  if kubectl --context "${KUBECTL_CONTEXT}" -n coder-workstations get pods --no-headers 2>/dev/null | grep -q .; then
    break
  fi
  sleep 2
done
kubectl --context "${KUBECTL_CONTEXT}" -n coder-workstations wait \
  --for=condition=Ready pod --all --timeout=240s

# 7. Build and push Coder server (with kubectl-ate) and Workstation images.
SERVER_IMAGE="localhost:5001/coder-substrate-server:${CODER_VERSION}"
WORKSTATION_TAG="localhost:5001/coder-substrate-workstation:latest"

log "Building and pushing ${SERVER_IMAGE}"
docker build \
  --build-arg "SUBSTRATE_VERSION=${SUBSTRATE_VERSION}" \
  --build-arg "CODER_VERSION=${CODER_VERSION}" \
  -t "${SERVER_IMAGE}" \
  "${ROOT_DIR}/docker/coder-server"
docker push "${SERVER_IMAGE}"

log "Generating self-signed TLS certificate for coder.coder.svc.cluster.local"
if [[ ! -f "${BIN_DIR}/coder-tls.crt" || ! -f "${BIN_DIR}/coder-tls.key" ]]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
    -keyout "${BIN_DIR}/coder-tls.key" \
    -out "${BIN_DIR}/coder-tls.crt" \
    -subj "/CN=coder.coder.svc.cluster.local" \
    -addext "subjectAltName=DNS:coder.coder.svc.cluster.local" \
    -addext "basicConstraints=critical,CA:TRUE"
fi
cp "${BIN_DIR}/coder-tls.crt" "${ROOT_DIR}/docker/workstation/coder-tls.crt"

"${ROOT_DIR}/scripts/build-patched-coder-agent.sh"

log "Building and pushing ${WORKSTATION_TAG}"
docker build -t "${WORKSTATION_TAG}" "${ROOT_DIR}/docker/workstation"
docker push "${WORKSTATION_TAG}"

WORKSTATION_DIGEST="$(docker inspect --format='{{index .RepoDigests 0}}' "${WORKSTATION_TAG}" 2>/dev/null || true)"
if [[ "${WORKSTATION_DIGEST}" != *"@sha256:"* ]]; then
  SHA_HEADER="$(curl -fsSI \
    -H "Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
    "http://localhost:5001/v2/coder-substrate-workstation/manifests/latest" \
    | awk -F': ' 'tolower($1)=="docker-content-digest"{gsub(/\r/,"",$2); print $2}')"
  if [[ -z "${SHA_HEADER}" ]]; then
    err "Failed to determine @sha256 digest for ${WORKSTATION_TAG}"
    exit 1
  fi
  WORKSTATION_DIGEST="localhost:5001/coder-substrate-workstation@${SHA_HEADER}"
fi

echo "${WORKSTATION_DIGEST}" > "${BIN_DIR}/workstation-image.txt"
log "Saved digest-pinned workstation image: ${WORKSTATION_DIGEST}"

# 8. Deploy Coder server and TLS sidecar into the cluster.
log "Deploying Coder server and TLS secret (k8s/coder.yaml)"
kubectl --context "${KUBECTL_CONTEXT}" create namespace coder --dry-run=client -o yaml | kubectl --context "${KUBECTL_CONTEXT}" apply -f -
kubectl --context "${KUBECTL_CONTEXT}" label namespace coder ate.dev/api-access=true --overwrite
kubectl --context "${KUBECTL_CONTEXT}" -n coder create secret tls coder-tls \
  --cert="${BIN_DIR}/coder-tls.crt" \
  --key="${BIN_DIR}/coder-tls.key" \
  --dry-run=client -o yaml | kubectl --context "${KUBECTL_CONTEXT}" apply -f -
kubectl --context "${KUBECTL_CONTEXT}" apply -f "${ROOT_DIR}/k8s/coder.yaml"
kubectl --context "${KUBECTL_CONTEXT}" -n coder rollout status deployment/coder --timeout=180s

cat <<EOF

====================================================================
Demo cluster '${KUBECTL_CONTEXT}' is ready!

Next steps:
  1. Port-forward Coder in a separate terminal:
       kubectl --context ${KUBECTL_CONTEXT} -n coder port-forward svc/coder 3000:3000

  2. Open http://localhost:3000 and create your initial admin user.

  3. Get a CLI session token from http://localhost:3000/cli-auth and push the template:
       export CODER_SESSION_TOKEN='<paste-token>'
       ./scripts/push-template.sh

  4. Create a workspace from the 'agent-substrate-workstation' template in the Coder UI!
====================================================================
EOF
