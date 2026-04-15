#!/bin/bash
set -e

# Helper: resolve a hostname or IP to an IP address with retries
# Usage: resolve_host <host> -> sets RESOLVED_IP or empty string
resolve_host() {
  local host="$1"
  if echo "$host" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
    RESOLVED_IP="$host"
    return 0
  fi
  RESOLVED_IP=""
  for i in $(seq 1 10); do
    RESOLVED_IP=$(getent hosts "$host" | awk '{print $1}' | head -1)
    if [ -n "$RESOLVED_IP" ]; then
      return 0
    fi
    echo "Waiting for DNS resolution of $host (attempt $i/10)..."
    sleep 2
  done
  return 1
}

# Helper: find this container's own IP on a given subnet
# Usage: resolve_self_ip <cidr> -> sets RESOLVED_IP
# Example: resolve_self_ip "10.0.2.0/24" -> RESOLVED_IP=10.0.2.3
resolve_self_ip() {
  local cidr="$1"
  local net_addr="${cidr%%/*}"
  local prefix="${cidr##*/}"

  # Convert IP to integer
  ip_to_int() {
    local IFS=.
    local -a octets=($1)
    echo $(( (octets[0] << 24) + (octets[1] << 16) + (octets[2] << 8) + octets[3] ))
  }

  local net_int=$(ip_to_int "$net_addr")
  local mask=$(( 0xFFFFFFFF << (32 - prefix) & 0xFFFFFFFF ))
  local net_masked=$(( net_int & mask ))

  RESOLVED_IP=""
  while IFS= read -r line; do
    local addr=$(echo "$line" | awk '{print $2}')
    local ip_part="${addr%%/*}"
    local ip_int=$(ip_to_int "$ip_part")
    local ip_masked=$(( ip_int & mask ))
    if [ "$ip_masked" -eq "$net_masked" ]; then
      RESOLVED_IP="$ip_part"
      return 0
    fi
  done < <(ip -4 addr show | grep "inet ")
  return 1
}

# Start WireGuard
wg-quick up wg0

# Set up DNAT rules from environment variable
# Format: DNAT_RULES="iface:proto:listen_port:target_host:target_port[:dst_match] ..."
#
# - iface:       input interface for the rule (wg0, eth0, etc.)
#                use "*" to match any interface (no -i flag)
# - proto:       protocol (tcp, udp)
# - listen_port: port to match on the input interface
# - target_host: DNAT destination; hostname (DNS-resolved) or IP address
# - target_port: DNAT destination port
# - dst_match:   (optional) match packet destination IP to disambiguate same-port rules
#                can be: IP address, hostname (DNS-resolved), or CIDR subnet (e.g. 10.0.2.0/24)
#                CIDR: finds this container's own IP on that subnet (for multi-network setups)
#
# Example:
#   DNAT_RULES="wg0:tcp:8080:http-svc:8080 eth0:tcp:8080:10.10.0.2:8080"
#   DNAT_RULES="*:tcp:8080:10.10.0.2:8080:10.0.2.0/24 *:tcp:8080:10.10.0.2:8081:10.0.1.0/24"
if [ -n "$DNAT_RULES" ]; then
  for rule in $DNAT_RULES; do
    IFS=':' read -r iface proto lport thost tport dst_match <<< "$rule"

    # Resolve target host
    if ! resolve_host "$thost"; then
      echo "ERROR: Could not resolve $thost after 10 attempts, skipping DNAT rule"
      continue
    fi
    target_ip="$RESOLVED_IP"

    # Build interface flag ("*" means match any interface)
    iface_flag=""
    if [ "$iface" != "*" ]; then
      iface_flag="-i $iface"
    fi

    # Resolve optional destination match
    dst_flag=""
    if [ -n "$dst_match" ]; then
      if echo "$dst_match" | grep -qE '/[0-9]+$'; then
        # CIDR subnet: find our own IP on this subnet
        if ! resolve_self_ip "$dst_match"; then
          echo "ERROR: No local IP found on subnet $dst_match, skipping DNAT rule"
          continue
        fi
      elif ! resolve_host "$dst_match"; then
        echo "ERROR: Could not resolve dst_match $dst_match after 10 attempts, skipping DNAT rule"
        continue
      fi
      dst_flag="-d ${RESOLVED_IP}"
      echo "DNAT: ${iface} dst=${dst_match}(${RESOLVED_IP}) ${proto}:${lport} -> ${target_ip}:${tport} (${thost})"
    else
      echo "DNAT: ${iface} ${proto}:${lport} -> ${target_ip}:${tport} (${thost})"
    fi

    iptables -t nat -A PREROUTING $iface_flag $dst_flag -p "$proto" --dport "$lport" -j DNAT --to-destination "${target_ip}:${tport}"
  done
fi

echo "WireGuard is running"
sleep infinity
