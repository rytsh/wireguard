FROM alpine:3.23.3

RUN apk add --no-cache \
    bash curl \
    wireguard-tools iptables ip6tables iproute2 openresolv haproxy

COPY ci/entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
