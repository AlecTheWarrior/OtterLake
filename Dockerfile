FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
      ca-certificates \
      conntrack \
      coreutils \
      curl \
      docker.io \
      iproute2 \
      iptables \
      iputils-ping \
      jq \
      netcat-openbsd \
      openssl \
      python3 \
      wireguard-tools \
      xxd \
    && rm -rf /var/lib/apt/lists/*

COPY src/start.sh /usr/local/bin/otterlake-start.sh
RUN chmod +x /usr/local/bin/otterlake-start.sh

ENTRYPOINT ["/usr/local/bin/otterlake-start.sh"]
