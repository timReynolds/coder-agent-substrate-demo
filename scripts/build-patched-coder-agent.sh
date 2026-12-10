#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR_DIR="${ROOT_DIR}/.vendor"
CODER_DIR="${VENDOR_DIR}/coder"
CODER_VERSION="${CODER_VERSION:-v2.38.11}"
OUT_BIN="${ROOT_DIR}/docker/workstation/coder-agent"

log() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
err() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; }

for cmd in git go docker python3; do
  command -v "${cmd}" >/dev/null 2>&1 || { err "Missing required tool: ${cmd}"; exit 1; }
done

mkdir -p "${VENDOR_DIR}"

if [[ ! -d "${CODER_DIR}/.git" ]]; then
  log "Cloning coder/coder (${CODER_VERSION}) into ${CODER_DIR}"
  git clone --depth 1 --branch "${CODER_VERSION}" \
    https://github.com/coder/coder.git "${CODER_DIR}"
fi

CONN_GO="${CODER_DIR}/tailnet/conn.go"
if ! grep -q 'CODER_TAILNET_FORCE_NETWORK_UP' "${CONN_GO}"; then
  log "Patching ${CONN_GO} to honor CODER_TAILNET_FORCE_NETWORK_UP=true"
  python3 - "${CONN_GO}" <<'PY'
import sys
path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    src = f.read()

target = "if options.ForceNetworkUp {"
replacement = 'if options.ForceNetworkUp || os.Getenv("CODER_TAILNET_FORCE_NETWORK_UP") == "true" {'
assert target in src, f"Target not found in {path}"
src = src.replace(target, replacement, 1)
with open(path, "w", encoding="utf-8") as f:
    f.write(src)
PY
fi

DOCKER_ARCH="$(docker info --format '{{.Architecture}}')"
case "${DOCKER_ARCH}" in
  x86_64|amd64) TARGET_ARCH="amd64" ;;
  aarch64|arm64) TARGET_ARCH="arm64" ;;
  *) err "Unsupported Docker architecture: ${DOCKER_ARCH}"; exit 1 ;;
esac

GO_VER="$(awk '/^go /{print $2; exit}' "${CODER_DIR}/go.mod")"
log "Cross-compiling patched slim coder agent for linux/${TARGET_ARCH} (GOTOOLCHAIN=go${GO_VER})"
(
  cd "${CODER_DIR}"
  GOTOOLCHAIN="go${GO_VER}" CGO_ENABLED=0 GOOS=linux GOARCH="${TARGET_ARCH}" go build -trimpath -o "${OUT_BIN}" ./cmd/coder
)
chmod 0755 "${OUT_BIN}"
ls -lh "${OUT_BIN}"
