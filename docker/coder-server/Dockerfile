ARG SUBSTRATE_VERSION=v1.0.1
ARG CODER_VERSION=v2.38.11

FROM alpine:3.21 AS downloader
ARG SUBSTRATE_VERSION
ARG TARGETARCH

RUN apk add --no-cache curl \
  && ARCH="${TARGETARCH}" \
  && curl -fsSL -o /tmp/kubectl-ate \
    "https://github.com/agent-substrate/substrate/releases/download/${SUBSTRATE_VERSION}/kubectl-ate-linux-${ARCH}" \
  && curl -fsSL -o /tmp/kubectl-ate.sha256 \
    "https://github.com/agent-substrate/substrate/releases/download/${SUBSTRATE_VERSION}/kubectl-ate-linux-${ARCH}.sha256" \
  && EXPECTED_SHA="$(awk '{print $1}' /tmp/kubectl-ate.sha256)" \
  && echo "${EXPECTED_SHA}  /tmp/kubectl-ate" | sha256sum -c - \
  && chmod 0755 /tmp/kubectl-ate

FROM ghcr.io/coder/coder:${CODER_VERSION}

USER root
COPY --from=downloader /tmp/kubectl-ate /usr/local/bin/kubectl-ate
USER coder
