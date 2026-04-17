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
│  │    HAProxy + MASQUERADE   │  │    Encrypted Tunnel    │  │     HAProxy + MASQUERADE   │  │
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

WireGuard creates a `wg0` network interface inside the WG container/pod. Other containers can't route to the `10.10.0.0/24` tunnel network directly. **HAProxy** inside each WG container forwards traffic between the local network and the tunnel.

**K8s -> Swarm flow** (e.g. `curl http://http-swarm:8080`):
1. K8s Service `http-swarm` routes to the WG pod
2. HAProxy on WG pod: `eth0_ip:8080` -> `10.10.0.1:8080` (through tunnel)
3. HAProxy on Swarm WG: `wg0_ip:8080` -> `wireguard-test_http:8080` (overlay)

**Swarm -> K8s flow** (e.g. `curl http://http-kubernetes:8080`):
1. Network alias `http-kubernetes` resolves to the WG container on the overlay
2. HAProxy on WG container: `eth0_ip:8080` -> `10.10.0.2:8080` (through tunnel)
3. HAProxy on K8s WG pod: `wg0_ip:8080` -> `http:8080` (ClusterIP service)

Each service gets a **unique tunnel port**. Services that share the same app port (e.g. http, http2, http3 all on :8080) are assigned different tunnel ports (8080, 8081, 8082).

### Port mapping

Each service gets a unique **tunnel port**. On the K8s side, Services translate the caller-facing port so all HTTP services are accessed on `:8080`. On the Swarm side, aliases resolve to the same container IP, so callers use the tunnel port directly.

| Service | App port | Tunnel port | K8s access (port translated) | Swarm access (tunnel port) |
|---------|---------|-------------|------------------------------|----------------------------|
| http | 8080 | 8080 | `http-swarm:8080` | `http-kubernetes:8080` |
| http2 | 8080 | 8081 | `http2-swarm:8080` | `http2-kubernetes:8081` |
| http3 | 8080 | 8082 | `http3-swarm:8080` | `http3-kubernetes:8082` |
| postgres | 5432 | 5432 | `postgres-swarm:5432` | `postgres-kubernetes:5432` |

> **Why Swarm callers use different ports**: All Swarm aliases (`http-kubernetes`, `http2-kubernetes`, etc.) resolve to the same WG container IP. HAProxy can't distinguish `:8080` traffic for different services on the same IP, so each service binds to its own tunnel port. On K8s, Services act as a load balancer with port translation (`port: 8080 -> targetPort: 8081`), so callers always use `:8080`.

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
- `wireguard:test` -- Alpine + wireguard-tools + HAProxy + custom entrypoint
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
curl http://http-kubernetes:8080
# -> "hello from kubernetes"

curl http://http2-kubernetes:8081
# -> "hello from kubernetes http2"

curl http://http3-kubernetes:8082
# -> "hello from kubernetes http3"

PGPASSWORD=testpass psql -h postgres-kubernetes -U testuser -d testdb -c "SELECT 1;"
```

### From the K8s terminal, reach Swarm services:

```bash
curl http://http-swarm:8080
# -> "hello from swarm"

curl http://http2-swarm:8080
# -> "hello from swarm http2"

curl http://http3-swarm:8080
# -> "hello from swarm http3"

PGPASSWORD=testpass psql -h postgres-swarm -U testuser -d testdb -c "SELECT 1;"
```

### Verify the tunnel

```bash
# On either WG container/pod
wg show
```

## Cleanup

```bash
make remove
# make remove-test-swarm
# make remove-test-kubernetes
# make remove-swarm
# make remove-kubernetes
make clean  # removes generated configs/keys
```

## Details

### PROXY_RULES environment variable

The entrypoint reads `PROXY_RULES` and generates an HAProxy config at startup.

**Format:**
```
PROXY_RULES="bind:port:target:port [...]"
```

- `bind` -- where HAProxy listens: `*` (all interfaces), interface name (`wg0`, `eth0`), or IP address
- `port` -- listen port
- `target` -- where to forward: hostname (DNS-resolved dynamically by HAProxy) or IP address
- `port` -- target port

HAProxy's `resolvers` feature handles DNS:

- **No blocking at startup**: `init-addr none` means HAProxy starts even if DNS isn't ready
- **Automatic re-resolution**: hostnames are re-resolved every 10 seconds
- **Self-healing**: if a service restarts with a new IP, HAProxy picks it up automatically

**Swarm proxy rules:**
```
# Tunnel-in: forward from tunnel to local Swarm services
wg0:8080:wireguard-test_http:8080
wg0:8081:wireguard-test_http2:8080
wg0:8082:wireguard-test_http3:8080
wg0:5432:wireguard-test_postgres:5432

# Local-in: forward from overlay to tunnel (toward K8s)
eth0:8080:10.10.0.2:8080
eth0:8081:10.10.0.2:8081
eth0:8082:10.10.0.2:8082
eth0:5432:10.10.0.2:5432
```

**K8s proxy rules:**
```
# Outbound: forward from K8s services to tunnel (toward Swarm)
eth0:8080:10.10.0.1:8080
eth0:8081:10.10.0.1:8081
eth0:8082:10.10.0.1:8082
eth0:5432:10.10.0.1:5432

# Tunnel-in: forward from tunnel to local K8s services
wg0:8080:http:8080
wg0:8081:http2:8080
wg0:8082:http3:8080
wg0:5432:postgres:5432
```

### MASQUERADE

Each WG container has an unrestricted MASQUERADE rule (set by WireGuard's `PostUp`):

```
iptables -t nat -A POSTROUTING -j MASQUERADE
```

This ensures return traffic is routed correctly when HAProxy connects to targets on different networks (e.g., through the tunnel or across overlay networks).

### Service name resolution

**Kubernetes side** -- K8s Services translate caller ports to tunnel ports:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: http2-swarm     # curl http://http2-swarm:8080
spec:
  selector:
    app: wireguard
  ports:
    - port: 8080         # caller uses :8080
      targetPort: 8081   # HAProxy tunnel port for http2
```

**Swarm side** -- Network aliases on the WG container:

```yaml
services:
  wireguard:
    networks:
      wireguard_net:
        aliases:
          - http-kubernetes
          - http2-kubernetes
          - http3-kubernetes
          - postgres-kubernetes
```

### Packet flow walkthrough

**K8s -> Swarm HTTP:**
```
1. terminal pod:       curl http://http-swarm:8080
2. kube-dns:           http-swarm -> ClusterIP
3. kube-proxy:         ClusterIP -> WG pod IP:8080
4. WG HAProxy:         eth0_ip:8080 -> 10.10.0.1:8080
5. MASQUERADE:         src becomes 10.10.0.2
6. wg0 tunnel:         encrypted UDP to Swarm host:51820
7. Swarm WG HAProxy:   wg0_ip:8080 -> wireguard-test_http:8080
8. MASQUERADE:         src becomes WG container overlay IP
9. http service:       responds "hello from swarm"
```

**Swarm -> K8s HTTP2 (tunnel port):**
```
1. terminal container: curl http://http2-kubernetes:8081
2. Docker DNS:         http2-kubernetes -> WG container IP
3. WG HAProxy:         eth0_ip:8081 -> 10.10.0.2:8081
4. MASQUERADE:         src becomes 10.10.0.1
5. wg0 tunnel:         encrypted UDP to K8s NodePort:31820
6. K8s WG HAProxy:     wg0_ip:8081 -> http2 ClusterIP:8080
7. MASQUERADE:         src becomes WG pod IP
8. http2 pod:          responds "hello from kubernetes http2"
```

### WireGuard tunnel

Point-to-point `/24` subnet:
- **Swarm**: `10.10.0.1` (ListenPort `51820`, published as host-mode port)
- **K8s**: `10.10.0.2` (connects outbound to Swarm, `PersistentKeepalive = 25`)

### Config templates

WireGuard configs and K8s manifests use `${VAR}` placeholders rendered by `make generate-keys`:

```
swarm/wg0.conf           -> config/swarm-wg0.conf
kubernetes/wg0.conf      -> config/k8s-wg0.conf
kubernetes/kubernetes.yaml -> config/kubernetes.yaml
```

### Container image

Alpine 3.23 with: `wireguard-tools`, `iptables`, `haproxy`, `iproute2`, `openresolv`, `bash`, `curl`.

The entrypoint runs `wg-quick up wg0`, generates HAProxy config from `PROXY_RULES`, validates and starts HAProxy, then sleeps.

## File structure

```
├── ci/
│   ├── alpine.Dockerfile      # WireGuard container image
│   ├── entrypoint.sh          # Entrypoint: WG setup + HAProxy config generation
│   └── turna.Dockerfile       # HTTP test server image
├── swarm/
│   ├── wg0.conf               # envsubst template (Swarm WG config)
│   └── compose.yaml           # Swarm stack with PROXY_RULES + network aliases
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
