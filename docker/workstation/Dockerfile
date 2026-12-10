FROM debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    ca-certificates \
    curl \
    dnsutils \
    git \
    iputils-ping \
    jq \
    openssh-client \
    procps \
    python3 \
    sudo \
    vim \
  && rm -rf /var/lib/apt/lists/* \
  && useradd -m -u 1000 -s /bin/bash coder \
  && echo "coder ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/coder \
  && chmod 0440 /etc/sudoers.d/coder

COPY entrypoint.sh /usr/local/bin/workstation-entrypoint.sh
RUN chmod 0755 /usr/local/bin/workstation-entrypoint.sh

COPY coder-agent /usr/local/bin/coder
RUN chmod 0755 /usr/local/bin/coder

RUN mkdir -p /etc/coder
COPY coder-tls.crt /etc/coder/ca.crt
COPY coder-tls.crt /usr/local/share/ca-certificates/coder-tls.crt
RUN chmod 0644 /etc/coder/ca.crt /usr/local/share/ca-certificates/coder-tls.crt \
  && update-ca-certificates

USER coder
WORKDIR /home/coder
ENTRYPOINT ["/usr/local/bin/workstation-entrypoint.sh"]
