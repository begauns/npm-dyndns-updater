FROM debian:bookworm-slim

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      jq \
      dnsutils \
      && rm -rf /var/lib/apt/lists/*

RUN useradd --system --no-create-home --shell /usr/sbin/nologin appuser

WORKDIR /app
COPY update.sh /app/update.sh
RUN chmod 0755 /app/update.sh && chown root:root /app/update.sh

USER appuser

ENTRYPOINT ["/app/update.sh"]
