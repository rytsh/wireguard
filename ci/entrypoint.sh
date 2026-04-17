#!/bin/bash
set -e

# Resolve a bind address to an IP
# Accepts: "*" (all interfaces), interface name (eth0, wg0), or IP address
resolve_bind() {
  local addr="$1"

  if [ "$addr" = "*" ]; then
    echo "*"
    return 0
  fi

  if echo "$addr" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
    echo "$addr"
    return 0
  fi

  # Interface name: get its IP with retries
  for i in $(seq 1 5); do
    local ip
    ip=$(ip -4 addr show "$addr" 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1)
    if [ -n "$ip" ]; then
      echo "$ip"
      return 0
    fi
    sleep 1
  done
  return 1
}

# Start WireGuard
wg-quick down wg0 2>/dev/null || true
wg-quick up wg0

# Generate HAProxy config from PROXY_RULES
# Format: PROXY_RULES="bind:port:target:port [...]"
#
#   bind   -- listen address: * (all interfaces), interface name, or IP
#   port   -- listen port
#   target -- forward destination: hostname (DNS-resolved dynamically) or IP
#   port   -- target port
#
# Examples:
#   PROXY_RULES="wg0:8080:http:8080 eth0:8080:10.10.0.1:8080"
#   PROXY_RULES="*:5432:10.10.0.2:5432"

if [ -n "$PROXY_RULES" ]; then
  DNS_SERVER=$(grep -m1 '^nameserver' /etc/resolv.conf | awk '{print $2}')
  DNS_SERVER="${DNS_SERVER:-127.0.0.11}"

  CFG="/etc/haproxy/haproxy.cfg"
  mkdir -p /etc/haproxy

  cat > "$CFG" <<EOF
global
    log stdout format raw local0 info

defaults
    mode tcp
    timeout connect 5s
    timeout client  30m
    timeout server  30m
    log global
    option tcplog

resolvers dns
    nameserver ns ${DNS_SERVER}:53
    resolve_retries 30
    timeout resolve 2s
    timeout retry   2s
    hold valid      10s
    hold other      10s
    hold refused    10s
    hold timeout    10s
    hold nx         10s
    hold obsolete   0s

EOF

  idx=0
  for rule in $PROXY_RULES; do
    IFS=':' read -r bind lport target tport <<< "$rule"
    idx=$((idx + 1))

    bind_ip=$(resolve_bind "$bind") || {
      echo "ERROR: cannot resolve bind '$bind', skipping: $rule"
      continue
    }

    resolvers=""
    if ! echo "$target" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
      resolvers="resolvers dns resolve-prefer ipv4 init-addr libc,none"
    fi

    cat >> "$CFG" <<EOF
frontend ft_${idx}
    bind ${bind_ip}:${lport}
    default_backend bk_${idx}

backend bk_${idx}
    server srv_${idx} ${target}:${tport} ${resolvers}

EOF

    echo "PROXY: ${bind_ip}:${lport} -> ${target}:${tport}"
  done

  echo "--- haproxy.cfg ---"
  cat "$CFG"
  echo "---"

  haproxy -c -f "$CFG" || { echo "ERROR: HAProxy config validation failed"; exit 1; }
  haproxy -f "$CFG" -D
  echo "HAProxy started"
fi

echo "WireGuard is running"
sleep infinity
