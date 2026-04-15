# WireGuard

WireGuard VPN tunnel between a Docker Swarm cluster and a Kubernetes (kind) cluster, both running locally on WSL2. Services on each side are reachable **by name** from the other side.

```
┌─────────────────────────────────┐                        ┌──────────────────────────────────┐
│          DOCKER SWARM           │    WireGuard Tunnel    │           KUBERNETES             │
│                                 │     UDP :51820         │                                  │
│  ┌──────┐ ┌──────┐ ┌──────┐     │                        │  ┌──────┐ ┌──────┐ ┌──────┐      │
│  │ http │ │http2 │ │http3 │     │                        │  │ http │ │http2 │ │http3 │      │
│  │ :8080│ │:8080 │ │:8080 │     │                        │  │ :8080│ │:8080 │ │:8080 │      │
│  └──┬───┘ └──┬───┘ └──┬───┘     │                        │  └──┬───┘ └──┬───┘ └──┬───┘      │
│     │  ┌─────┘        │         │                        │     │  ┌─────┘        │          │
│  ┌──┴──┴──────────────┴──────┐  │  10.10.0.1  10.10.0.2  │  ┌──┴──┴──────────────┴───────┐  │
│  │    WireGuard Container    │◄─┼────────────────────────┼─►│     WireGuard Pod          │  │
│  │    DNAT + MASQUERADE      │  │    Encrypted Tunnel    │  │     DNAT + MASQUERADE      │  │
│  └───────────────────────────┘  │                        │  └────────────────────────────┘  │
│                                 │                        │                                  │
│  Tunnel ports:                  │                        │  Tunnel ports:                   │
│    8080 -> http     (1:1)       │                        │    8080 -> http     (1:1)        │
│    8081 -> http2    (translate) │                        │    8081 -> http2    (translate)  │
│    8082 -> http3    (translate) │                        │    8082 -> http3    (translate)  │
│    5432 -> postgres (1:1)       │                        │    5432 -> postgres (1:1)        │
└─────────────────────────────────┘                        └──────────────────────────────────┘
```

## How it works

Since the WireGuard `wg0` interface lives inside its own container/pod network namespace, other containers cannot route to the `10.10.0.0/24` tunnel network directly. Traffic is forwarded using **DNAT-based port forwarding** through the WireGuard containers on both sides.

**K8s -> Swarm flow** (e.g. `curl http://http-swarm:8080`):
1. K8s Service `http-swarm` (selector: `app: wireguard`) routes to the WG pod
2. WG pod DNAT on `eth0:8080` -> `10.10.0.1:8080` (through tunnel)
3. Swarm WG container receives on `wg0:8080`, DNAT -> `wireguard-test_http:8080` (overlay)

**Swarm -> K8s flow** (e.g. `curl http://http-kubernetes:8080`):
1. Network alias `http-kubernetes` resolves to the Swarm WG container on the overlay
2. WG container DNAT on `eth0:8080` -> `10.10.0.2:8080` (through tunnel)
3. K8s WG pod receives on `wg0:8080`, DNAT -> `http:8080` (ClusterIP service)

Both WG containers have a single unrestricted `MASQUERADE` rule (no `-o` filter) so return packets are routed correctly regardless of output interface.

### Handling same-port services

All three HTTP services (http, http2, http3) listen on port 8080 internally. This example demonstrates **two approaches** for routing same-port services through the tunnel:

**Approach 1: Different tunnel port (http3)**

Assign each service a unique tunnel port. http3 gets tunnel port 8082 and is exposed on a different local port (8081) to callers:

| Side | Access | How |
|------|--------|-----|
| K8s | `curl http://http3-swarm:8081` | K8s Service port 8081 -> WG pod 8082 -> tunnel -> Swarm DNAT 8082 -> http3:8080 |
| Swarm | `curl http://http3-kubernetes:8081` | Alias on `wireguard_net` port 8081 -> WG DNAT -> tunnel 8082 -> K8s DNAT 8082 -> http3:8080 |

Simple, no extra networks needed. The tradeoff is that callers use a non-standard port.

**Approach 2: Second overlay network with dst_match (http2)**

Keep the same port (8080) for callers by placing http2 on a **separate overlay network** (`wireguard_net2`). The WG container gets a different IP on each overlay, and DNAT rules use `dst_match` to distinguish which IP was targeted:

| Side | Access | How |
|------|--------|-----|
| K8s | `curl http://http2-swarm:8080` | K8s Service port 8080 -> WG pod 8081 -> tunnel -> Swarm DNAT 8081 -> http2:8080 |
| Swarm | `curl http://http2-kubernetes:8080` | Alias on `wireguard_net2` (different IP than net1) -> WG dst_match -> tunnel 8081 -> K8s DNAT 8081 -> http2:8080 |

Callers use the standard port, but requires an extra overlay network and more complex DNAT configuration.

### Port mapping summary

| Service | App port | Tunnel port | K8s access | Swarm access |
|---------|---------|-------------|------------|--------------|
| http | 8080 | 8080 | `http-swarm:8080` | `http-kubernetes:8080` |
| http2 | 8080 | 8081 | `http2-swarm:8080` | `http2-kubernetes:8080` (net2) |
| http3 | 8080 | 8082 | `http3-swarm:8081` | `http3-kubernetes:8081` (net1) |
| postgres | 5432 | 5432 | `postgres-swarm:5432` | `postgres-kubernetes:5432` |

## Prerequisites

- Docker with Swarm mode enabled
- Kubernetes cluster via [rytsh/kup](https://github.com/rytsh/kup) (kind under the hood)
- `wireguard-tools` and `envsubst` (from `gettext`) installed on your machine

## Setup

### 1. Build container images

```bash
make build-container
```

This builds:
- `wireguard:test` -- Alpine + wireguard-tools + custom entrypoint with DNAT support
- `turna:test` -- HTTP test server

### 2. Generate WireGuard keys and configs

```bash
# Default SWARM_HOST_IP=172.17.0.1 (Docker bridge gateway, stable on WSL2)
make generate-keys

# Or override:
# make generate-keys SWARM_HOST_IP=<your-ip>
```

This produces rendered configs in `config/` with keys baked in.

### 3. Deploy to Kubernetes

```bash
make push-image-kind
make deploy-kubernetes
```

### 4. Deploy to Docker Swarm

```bash
docker swarm init  # if not already initialized
make deploy-swarm
```

### 5. Deploy test apps

```bash
make deploy-test-swarm
make deploy-test-kubernetes
```

## Testing

Open terminals on each side:

```bash
# Swarm terminal
make terminal-swarm

# Kubernetes terminal
make terminal-kubernetes
```

### From the Swarm terminal, reach K8s services:

```bash
# http (standard 1:1 mapping)
curl http://http-kubernetes:8080
# -> "hello from kubernetes"

# http2 (same port via second overlay + dst_match)
curl http://http2-kubernetes:8080
# -> "hello from kubernetes http2"

# http3 (different port on same overlay)
curl http://http3-kubernetes:8081
# -> "hello from kubernetes http3"

# PostgreSQL
PGPASSWORD=testpass psql -h postgres-kubernetes -U testuser -d testdb -c "SELECT 1;"
```

### From the K8s terminal, reach Swarm services:

```bash
# http (standard 1:1 mapping)
curl http://http-swarm:8080
# -> "hello from swarm"

# http2 (same port via K8s Service port translation)
curl http://http2-swarm:8080
# -> "hello from swarm http2"

# http3 (different port via K8s Service port translation)
curl http://http3-swarm:8081
# -> "hello from swarm http3"

# PostgreSQL
PGPASSWORD=testpass psql -h postgres-swarm -U testuser -d testdb -c "SELECT 1;"
```

### Verify the tunnel

```bash
# On either WG container/pod
wg show
```

## Cleanup

```bash
make remove-test-swarm
make remove-test-kubernetes
make remove-swarm
make remove-kubernetes
make clean  # removes generated configs/keys
```

## Details

### The core problem: network namespace isolation

WireGuard creates a `wg0` network interface, but that interface only exists inside the network namespace of the container or pod it runs in. Other containers on the same Docker overlay network (Swarm) or other pods in the same Kubernetes cluster **cannot see or route to `10.10.0.0/24`** -- that subnet is invisible to them.

The DNAT approach works universally regardless of CNI: each service port is explicitly forwarded using iptables DNAT rules inside the WG container. Traffic enters the WG pod through standard K8s Service routing or Docker overlay DNS, then gets forwarded through iptables rules inside the pod's own network namespace.

### DNAT_RULES environment variable

The WireGuard container image includes a custom `entrypoint.sh` that reads a `DNAT_RULES` environment variable and sets up iptables DNAT rules at startup.

**Format:**
```
DNAT_RULES="iface:proto:listen_port:target_host:target_port[:dst_match] [...]"
```

- `iface` -- input interface the rule matches on (`wg0` for traffic arriving from the tunnel, `eth0` for traffic arriving from the local network). Use `*` to match any interface.
- `proto` -- protocol (`tcp` or `udp`)
- `listen_port` -- port to match on the input interface
- `target_host` -- destination to forward to; can be a hostname (DNS-resolved with retry at startup) or a raw IP address
- `target_port` -- destination port
- `dst_match` -- (optional) match the packet's destination IP to disambiguate when multiple rules share the same listen_port. Can be an IP address, hostname (DNS-resolved), or CIDR subnet (e.g. `10.0.2.0/24` -- finds this container's own IP on that subnet).

The entrypoint detects whether `target_host` is an IP (regex match) and skips DNS resolution for raw IPs. For hostnames, it retries DNS resolution up to 10 times with 2-second delays, which handles startup ordering where the target service may not be registered yet.

**Swarm WG DNAT rules:**
```
# Tunnel-in: forward from tunnel to local Swarm services
wg0:tcp:8080:wireguard-test_http:8080       # 1:1 mapping
wg0:tcp:8081:wireguard-test_http2:8080      # tunnel 8081 -> app 8080 (port translate)
wg0:tcp:8082:wireguard-test_http3:8080      # tunnel 8082 -> app 8080 (port translate)
wg0:tcp:5432:wireguard-test_postgres:5432   # 1:1 mapping

# Local-in: forward from overlay to tunnel (toward K8s)
*:tcp:8080:10.10.0.2:8080:10.0.2.0/24         # dst_match: CIDR resolves to container's IP on wireguard_net
*:tcp:8080:10.10.0.2:8081:10.0.1.0/24         # dst_match: CIDR resolves to container's IP on wireguard_net2
*:tcp:8081:10.10.0.2:8082                      # different port, no dst_match needed
*:tcp:5432:10.10.0.2:5432                      # 1:1
```

**K8s WG DNAT rules:**
```
# Outbound: forward from K8s services to tunnel (toward Swarm)
eth0:tcp:8080:10.10.0.1:8080    # http-swarm
eth0:tcp:8081:10.10.0.1:8081    # http2-swarm
eth0:tcp:8082:10.10.0.1:8082    # http3-swarm
eth0:tcp:5432:10.10.0.1:5432    # postgres-swarm

# Tunnel-in: forward from tunnel to local K8s services
wg0:tcp:8080:http:8080          # 1:1
wg0:tcp:8081:http2:8080         # tunnel 8081 -> app 8080
wg0:tcp:8082:http3:8080         # tunnel 8082 -> app 8080
wg0:tcp:5432:postgres:5432      # 1:1
```

### MASQUERADE rules

Each WG container has a single unrestricted MASQUERADE rule:

```
iptables -t nat -A POSTROUTING -j MASQUERADE
```

This covers all output interfaces (`eth0`, `wg0`, and any others). A single rule without `-o` is used instead of per-interface rules because the Swarm WG container can have **multiple network interfaces** (e.g., `eth0` for `wireguard_net`, `eth2` for `wireguard_net2`, plus the Docker gwbridge). Per-interface rules like `-o eth0` would miss traffic going out `eth2`, breaking connectivity for services on the second overlay network.

**Why MASQUERADE is needed at all**: When traffic is DNAT'd from one interface to another, the source IP belongs to the originating network. The destination service has no route back to that source IP, so it can't send the response. MASQUERADE rewrites the source to the WG container's own IP on the outgoing interface, ensuring the response returns through the WG container where conntrack reverses the translation.

### Service name resolution

**Kubernetes side** -- K8s Services with `selector: app: wireguard` provide DNS names that route to the WG pod:

```yaml
# http-swarm: standard 1:1
apiVersion: v1
kind: Service
metadata:
  name: http-swarm
spec:
  selector:
    app: wireguard
  ports:
    - port: 8080        # caller uses :8080
      targetPort: 8080   # WG pod DNAT forwards to tunnel

# http3-swarm: port translation
apiVersion: v1
kind: Service
metadata:
  name: http3-swarm
spec:
  selector:
    app: wireguard
  ports:
    - port: 8081        # caller uses :8081
      targetPort: 8082   # WG pod DNAT tunnel port 8082 -> Swarm http3:8080
```

**Swarm side** -- Docker Swarm network aliases on the WG container provide DNS names:

```yaml
services:
  wireguard:
    networks:
      wireguard_net:
        aliases:
          - http-kubernetes      # standard, uses DNAT on :8080
          - http3-kubernetes     # different port, uses DNAT on :8081
          - postgres-kubernetes
      wireguard_net2:
        aliases:
          - http2-kubernetes     # same port :8080, disambiguated by dst_match
```

### Packet flow walkthrough

**K8s terminal -> Swarm HTTP (standard 1:1):**
```
1. terminal pod:       curl http://http-swarm:8080
2. kube-dns:           http-swarm -> 10.96.x.x (ClusterIP)
3. kube-proxy/Cilium:  10.96.x.x -> 10.244.0.y:8080 (WG pod IP)
4. WG pod eth0:        DNAT 8080 -> 10.10.0.1:8080
5. WG pod:             MASQUERADE (src becomes 10.10.0.2)
6. wg0 tunnel:         encrypted UDP to Swarm host:51820
7. Swarm WG wg0:       DNAT 8080 -> wireguard-test_http (10.0.1.x:8080)
8. Swarm WG:           MASQUERADE (src becomes WG container overlay IP)
9. http service:       responds "hello from swarm"
10. return path:       response follows the same chain in reverse via MASQUERADE
```

**K8s terminal -> Swarm HTTP3 (port translation):**
```
1. terminal pod:       curl http://http3-swarm:8081
2. kube-dns:           http3-swarm -> 10.96.x.x (ClusterIP, port 8081)
3. kube-proxy/Cilium:  10.96.x.x:8081 -> 10.244.0.y:8082 (WG pod, targetPort 8082)
4. WG pod eth0:        DNAT 8082 -> 10.10.0.1:8082
5. WG pod:             MASQUERADE (src becomes 10.10.0.2)
6. wg0 tunnel:         encrypted UDP to Swarm host:51820
7. Swarm WG wg0:       DNAT 8082 -> wireguard-test_http3 (app port 8080)
8. Swarm WG:           MASQUERADE
9. http3 service:      responds "hello from swarm http3"
```

**Swarm terminal -> K8s HTTP2 (dst_match, second overlay):**
```
1. terminal container: curl http://http2-kubernetes:8080
2. Docker DNS:         http2-kubernetes -> WG container IP on wireguard_net2
3. WG container:       dst_match (CIDR 10.0.1.0/24 resolved to container's net2 IP) -> DNAT 8080 -> 10.10.0.2:8081
4. WG container:       MASQUERADE (src becomes 10.10.0.1)
5. wg0 tunnel:         encrypted UDP to K8s NodePort:31820
6. K8s WG pod wg0:     DNAT 8081 -> http2 ClusterIP (app port 8080)
7. K8s WG pod:         MASQUERADE (src becomes WG pod IP)
8. http2 pod:          responds "hello from kubernetes http2"
```

### WireGuard tunnel configuration

The tunnel uses a `/24` point-to-point subnet:
- **Swarm side**: `10.10.0.1` (ListenPort `51820`, published as host-mode port in Swarm)
- **K8s side**: `10.10.0.2` (no fixed ListenPort; connects outbound to Swarm)

The K8s peer has `PersistentKeepalive = 25` since it's behind a NodePort (NAT) and needs to keep the UDP mapping alive.

**AllowedIPs** define what subnets are routed through the tunnel:
- Swarm peer allows: `10.10.0.2/32`, `10.244.0.0/16` (pod CIDR), `10.96.0.0/12` (service CIDR)
- K8s peer allows: `10.10.0.1/32`, `10.0.1.0/24` (Swarm overlay)

In practice, with the DNAT approach, only `10.10.0.x/32` routes matter since all traffic is MASQUERADE'd to tunnel IPs. The broader CIDRs are included for flexibility if direct routing is ever enabled.

### Config templates and envsubst

All WireGuard configs and Kubernetes manifests are **envsubst templates** with `${VAR}` placeholders:

```
swarm/wg0.conf           -> config/swarm-wg0.conf
kubernetes/wg0.conf      -> config/k8s-wg0.conf
kubernetes/kubernetes.yaml -> config/kubernetes.yaml
```

`make generate-keys` generates fresh WireGuard key pairs, then renders the templates substituting:
- `${SWARM_PRIVATE_KEY}`, `${SWARM_PUBLIC_KEY}`
- `${K8S_PRIVATE_KEY}`, `${K8S_PUBLIC_KEY}`
- `${SWARM_HOST_IP}` (defaults to `172.17.0.1`, the Docker bridge gateway on WSL2)

The generated files in `config/` contain real keys and are gitignored.

### Container image

The WireGuard container (`ci/alpine.Dockerfile`) is based on Alpine 3.23 with:
- `wireguard-tools` -- `wg` and `wg-quick`
- `iptables` -- NAT/DNAT/MASQUERADE rules
- `iproute2` -- `ip` command for interface management
- `openresolv` -- required by `wg-quick` for DNS handling
- `bash`, `curl` -- debugging utilities

The entrypoint runs `wg-quick up wg0`, processes `DNAT_RULES`, then sleeps forever.

## File structure

```
├── ci/
│   ├── alpine.Dockerfile      # WireGuard container image
│   ├── entrypoint.sh          # Entrypoint: WG setup + DNAT_RULES processing
│   └── turna.Dockerfile       # HTTP test server image
├── swarm/
│   ├── wg0.conf               # envsubst template (Swarm WG config)
│   └── compose.yaml           # Swarm stack with DNAT_RULES + network aliases
├── kubernetes/
│   ├── wg0.conf               # envsubst template (K8s WG config)
│   └── kubernetes.yaml        # envsubst template (K8s manifests + ConfigMap)
├── test/
│   ├── swarm/                 # Swarm test apps (postgres, http, http2, http3, terminal)
│   └── kubernetes/            # K8s test apps + cross-tunnel Service mappings
├── config/                    # Generated output (gitignored)
├── Makefile
└── README.md
```
