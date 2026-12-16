# two-region-tango

Multi-region Kubernetes DR and chaos engineering lab — active-passive failover
for a stateful analytics workload (Umami on PostgreSQL), S3-compatible backups
with point-in-time recovery, SLO-driven validation, and measured RTO/RPO. Runs
entirely on a laptop for $0.

**Status:** Module 0/7 complete — local backbone verified (`make up`, `make status`, `make smoke` green).

## Architecture

```
k6 ──> http://umami.tango.local:8080 (HAProxy, primary/backup health checks)
            ├──> region-a (k3d) ─ Traefik ─ Umami + CNPG primary ──┐
            └──> region-b (k3d) ─ Traefik ─ Umami(0 replicas) + CNPG replica ──┴─ WAL + backups → Garage (S3 API)
```

| Component | Tool | Notes |
|---|---|---|
| Local regions | k3d (k3s in Docker) | `region-a`, `region-b`; 1 server + 1 agent each; zone-labeled nodes |
| Shared network | Docker network `tango-net` | clusters, HAProxy, Garage |
| Region ingress | k3d bundled Traefik | host routing for `umami.tango.local` |
| Global edge | HAProxy 3.2 | active-passive; `region-a` primary, `region-b` backup; HTTP health checks |
| Application | Umami 2.x (postgresql image) | stateless analytics app; ingest via `POST /api/collect` |
| Database | CloudNativePG | primary in `region-a`, streaming replica cluster in `region-b` |
| Object store | Garage v2.6.0 | S3-compatible, own failure domain; replaces MinIO (its community Docker images are discontinued) |
| Backups | CNPG `ObjectStore` + `ScheduledBackup` | base backups + continuous WAL → PITR |
| SLOs | Sloth → Prometheus rules | availability 99.9%, latency p95 < 300 ms (ingest) |
| Observability | kube-prometheus-stack (trimmed) per region | Prometheus, Alertmanager, Grafana, dashboards-as-code |
| Chaos | Chaos Mesh | PodChaos, NetworkChaos, StressChaos |
| Load | k6 | continuous ingest + authenticated read scenarios |
| Secrets | bootstrap `.env` (gitignored) | local-only; production equivalent documented in ADRs |

## Modules

- [x] **M0 Backbone** — Makefile lifecycle, k3d region configs (zones + ingress ports), shared network, HAProxy edge, Garage object store, ADR-0001; verified on WSL (2 clusters, 4 zone-labeled nodes, Garage reachable from a region-a pod, both region ingresses up)
- [ ] **M1 GitOps + app + DB** — Argo CD per region, Umami + CNPG primary, Garage bucket + CNPG backups
- [ ] **M2 SLOs + observability + load** — trimmed kube-prometheus-stack, dashboards-as-code, Sloth SLO rules, k6 baseline
- [ ] **M3 In-region resilience drills** — probes/PDB/HPA hardening, Chaos Mesh drills 02–04
- [ ] **M4 PITR restore drill** — destructive delete + CNPG recovery to `targetTime`
- [ ] **M5 Multi-region DB + runbooks** — CNPG replica cluster, written failover/failback runbooks
- [ ] **M6 Region failure drill** — stop region-a, promote region-b, measure RTO/RPO, failback
- [ ] **M7 Resume packaging** — results table, AWS mapping/cost, demo video, portfolio + resume bullets

## Quickstart (Module 0)

Prerequisites on the WSL2 host:

- Docker Engine with Compose v2
- `k3d`, `kubectl`, `openssl`, `make`
- Later modules: `helm`, `k6`, `sloth`, `yq`, `jq`
- ~16 GB RAM available to WSL2; host port `8080` free (override in `.env`)

```bash
make init      # create .env, generate secrets, render bootstrap/global/garage.toml
make up        # create tango-net, k3d clusters region-a/region-b, wait for both ingresses, start HAProxy + Garage
make hosts     # add: 127.0.0.1 umami.tango.local  to /etc/hosts (once)
make status    # clusters, nodes with region/zone labels, containers, network members
make smoke     # from a region-a pod: reach Garage S3 and region-b Traefik
make k9s-a     # optional: k9s TUI against region-a (context k3d-region-a)
make k9s-b     # optional: k9s TUI against region-b (context k3d-region-b)
make down      # remove everything (clusters, containers, volumes, network)
```

k9s picks up both k3d contexts automatically (`:ctx` inside k9s to switch; or open
two terminals with the targets above).

Expected in M0:

- `make status` shows two clusters, four nodes (zones `region-a-a`, `region-a-b`, `region-b-a`, `region-b-b`).
- `make smoke` prints `NETCHECK_OK`.
- HAProxy stats at <http://127.0.0.1:8404> show both backends `DOWN` — expected until Umami is deployed in M1.

## Tested with

Run `make versions` and paste the output here after the first successful bootstrap.

| Tool | Version |
|---|---|
| docker / compose | 29.9.2 / v5.6.1 |
| k3d / k3s | v5.9.0 / v1.35.5+k3s1 |
| kubectl | v1.33.3 |
| helm | v3.18.4 |
| openssl | 3.6.1 |
| k6 | TBD (M2) |
| sloth | TBD (M2) |

## Conventions

| Thing | Value |
|---|---|
| k3d clusters / contexts | `region-a`, `region-b` / `k3d-region-a`, `k3d-region-b` |
| Shared Docker network | `tango-net` |
| Global containers | `tango-haproxy`, `tango-garage` |
| App hostname | `umami.tango.local` (host port `${TANGO_HTTP_PORT:-8080}`) |
| HAProxy stats | `http://127.0.0.1:${TANGO_HAPROXY_STATS_PORT:-8404}` |
| Garage S3 endpoint (in-network) | `http://tango-garage:3900`, region `garage` |
| Bucket (M1) | `cnpg-backups` |
| Namespaces (M1+) | `argocd`, `umami`, `database`, `observability`, `chaos-mesh` |
| Node labels | `topology.kubernetes.io/region=region-{a,b}`, `topology.kubernetes.io/zone=region-{a,b}-{a,b}` |
| Region ingress debug ports | `127.0.0.1:18080` → region-a Traefik, `127.0.0.1:18081` → region-b Traefik (Host-header routing; also makes `k3d-region-*-serverlb:80` reachable on `tango-net` for HAProxy) |

## Repository layout

```
two-region-tango/
├── Makefile                      # thin host lifecycle: init, up, down, status, smoke, hosts, versions
├── .env.example                  # copied to .env by make init (secrets generated locally)
├── bootstrap/
│   ├── k3d/                      # region-a.yaml, region-b.yaml
│   ├── global/                   # docker-compose.yml (HAProxy + Garage), garage.toml.tmpl
│   ├── haproxy/                  # haproxy.cfg (active-passive edge)
│   └── argocd/                   # (M1) Argo CD bootstrap values + root apps
├── clusters/                     # (M1) region-a/, region-b/ Argo CD Applications
├── platform/                     # (M1+) cnpg/, chaos-mesh/, observability/, slo/
├── apps/                         # (M1) base/umami + overlays/region-a, region-b
├── chaos/                        # (M3) Chaos Mesh experiment manifests
├── load/k6/                      # (M2) ingest + read scenarios
├── docs/
│   ├── adr/                      # architecture decision records
│   ├── drills/                   # (M2+) per-drill write-ups
│   ├── runbooks/                 # (M5+) failover / failback / PITR procedures
│   ├── results.md                # (M7) results matrix
│   └── aws-mapping.md            # (M7) AWS equivalent + cost comparison
└── .github/workflows/            # (M7) manifest validation
```

## Targets

| SLO / metric | Target | Measured |
|---|---|---|
| Ingest availability | 99.9% | TBD |
| Ingest latency p95 | < 300 ms | TBD |
| Pod-kill user errors | 0 | TBD |
| Region failover RTO | < 10 min (stretch < 5) | TBD |
| Region failover RPO | < 30 s | TBD |

## Docs

- [ADR-0001: Local two-region simulation over real cloud infrastructure](docs/adr/0001-local-simulation-over-cloud.md)
