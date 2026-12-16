# two-region-tango

Multi-region Kubernetes DR and chaos engineering lab — active-passive failover
for a stateful analytics workload (Umami on PostgreSQL), S3-compatible backups
with point-in-time recovery, SLO-driven validation, and measured RTO/RPO. Runs
entirely on a laptop for $0.

**Status:** Module 0/7 complete — local backbone verified (`make up`, `make status`, `make smoke` green). Module 1 scaffolded (Vault + ESO + Argo CD + Umami + CloudNativePG primary + Garage backups), awaiting on-host verification — see [docs/modules/M1.md](docs/modules/M1.md).

## Architecture

```
k6 ──> http://localhost:8080 (HAProxy, primary/backup health checks)
            ├──> region-a (k3d) ─ Traefik ─ Umami + CNPG primary ──┐
            └──> region-b (k3d) ─ Traefik ─ Umami(0 replicas) + CNPG replica ──┴─ WAL + backups → Garage (S3 API)
```

| Component | Tool | Notes |
|---|---|---|
| Local regions | k3d (k3s in Docker) | `region-a`, `region-b`; 1 server + 1 agent each; zone-labeled nodes |
| Shared network | Docker network `tango-net` | clusters, HAProxy, Garage, Vault |
| Region ingress | k3d bundled Traefik | catch-all Ingress for Umami (no `/etc/hosts` needed; `http://localhost:8080`) |
| Global edge | HAProxy 3.2 | active-passive; `region-a` primary, `region-b` backup; HTTP health checks |
| Application | Umami 3.5.1 (`umamisoftware/umami:3.5.1`) | stateless analytics app on Postgres; auto-runs DB migrations at startup; ingest via `POST /api/collect` |
| Database | CloudNativePG 1.31 (chart 0.30.0) | primary `pg-primary` in `region-a`, streaming replica cluster in `region-b` (M5) |
| Secrets/certs for plugin | cert-manager v1.21.3 | issues mTLS certs for the Barman Cloud Plugin |
| Object store | Garage v2.6.0 | S3-compatible, own failure domain; auto-bootstraps single-node layout + key + bucket `cnpg-backups`; replaces MinIO (its community Docker images are discontinued) |
| Backups | Barman Cloud Plugin v0.16.0 + `ObjectStore` + `ScheduledBackup` | base backups every 5 min (lab) + continuous WAL → PITR (native `barmanObjectStore` is removed in CNPG 1.32) |
| SLOs | Sloth → Prometheus rules | availability 99.9%, latency p95 < 300 ms (ingest) |
| Observability | kube-prometheus-stack (trimmed) per region | Prometheus, Alertmanager, Grafana, dashboards-as-code |
| Chaos | Chaos Mesh | PodChaos, NetworkChaos, StressChaos |
| Load | k6 | continuous ingest + authenticated read scenarios |
| Secrets | HashiCorp Vault 2.2.2 + External Secrets Operator 2.15.0 | Vault container (`tango-vault`, file storage, KV v2, AppRole) outside both clusters; ESO `ClusterSecretStore` + `ExternalSecret` sync `garage-creds` and `umami-app` into k8s Secrets; secret zero (unseal key/root token) in gitignored `.env` — see ADR-0003 |

## Modules

- [x] **M0 Backbone** — Makefile lifecycle, k3d region configs (zones + ingress ports), shared network, HAProxy edge, Garage object store, ADR-0001; verified on WSL (2 clusters, 4 zone-labeled nodes, Garage reachable from a region-a pod, both region ingresses up)
- [ ] **M1 GitOps + app + DB + secrets** — Vault (KV v2, AppRole, policy) + ESO (`ClusterSecretStore`, `ExternalSecret`s), Argo CD per region (Helm bootstrap + app-of-apps with sync waves), cert-manager, CNPG operator, Barman Cloud Plugin, `pg-primary` + `ObjectStore` + `ScheduledBackup`, Umami base/overlays (2 replicas region-a, 0 region-b) — scaffolded, awaiting verification ([brief](docs/modules/M1.md))
- [ ] **M2 SLOs + observability + load** — trimmed kube-prometheus-stack, dashboards-as-code, Sloth SLO rules, k6 baseline
- [ ] **M3 In-region resilience drills** — probes/PDB/HPA hardening, Chaos Mesh drills 02–04
- [ ] **M4 PITR restore drill** — destructive delete + CNPG recovery to `targetTime`
- [ ] **M5 Multi-region DB + runbooks** — CNPG replica cluster, written failover/failback runbooks
- [ ] **M6 Region failure drill** — stop region-a, promote region-b, measure RTO/RPO, failback
- [ ] **M7 Resume packaging** — results table, AWS mapping/cost, demo video, portfolio + resume bullets

## Quickstart (Module 0)

Prerequisites on the WSL2 host:

- Docker Engine with Compose v2
- `k3d`, `kubectl`, `helm`, `openssl`, `curl`, `jq`, `make`
- Later modules: `k6`, `sloth`, `yq`, `kubectl cnpg` plugin (M4/M5)
- ~16 GB RAM available to WSL2; host ports `8080` and `8200` free (override in `.env`)

```bash
make init      # create .env, generate secrets, render bootstrap/global/garage.toml
make up        # create tango-net, k3d clusters region-a/region-b, wait for both ingresses, start HAProxy + Garage
make status    # clusters, nodes with region/zone labels, containers, network members
make smoke     # from a region-a pod: reach Garage S3 and region-b Traefik
make kubeconfig # write ~/.kube/tango.kubeconfig with only the k3d contexts (main kubeconfig untouched)
make k9s-a     # optional: k9s TUI against region-a using the k3d-only kubeconfig
make k9s-b     # optional: k9s TUI against region-b using the k3d-only kubeconfig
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
| Global containers | `tango-haproxy`, `tango-garage`, `tango-vault` |
| App URL | `http://localhost:${TANGO_HTTP_PORT:-8080}` (catch-all ingress; no hosts file edit) |
| HAProxy stats | `http://127.0.0.1:${TANGO_HAPROXY_STATS_PORT:-8404}` |
| Garage S3 endpoint (in-network) | `http://tango-garage:3900`, region `garage`; UI `http://127.0.0.1:3903` |
| Vault endpoint (in-network / host) | `http://tango-vault:8200` / `http://127.0.0.1:8200` (UI + API, root token in `.env`) |
| Bucket (M1) | `cnpg-backups` |
| Vault paths (M1) | `secret/data/tango/garage` (S3 creds), `secret/data/tango/umami` (APP_SECRET, 2FA key); AppRole `tango-eso` |
| Namespaces (M1+) | `argocd`, `external-secrets`, `umami`, `database`, `observability`, `chaos-mesh` |
| Node labels | `topology.kubernetes.io/region=region-{a,b}`, `topology.kubernetes.io/zone=region-{a,b}-{a,b}` |
| Region ingress debug ports | `127.0.0.1:18080` → region-a Traefik, `127.0.0.1:18081` → region-b Traefik (direct to Traefik; also makes `k3d-region-*-serverlb:80` reachable on `tango-net` for HAProxy) |

## Repository layout

Modules (`platform/`, `apps/`) define what a component is; `clusters/<region>/`
is thin composition (Argo CD Applications only). See ADR-0004.

```
two-region-tango/
├── Makefile                      # thin host lifecycle: init, up, down, status, smoke, vault, argocd, kubeconfig, k9s
├── .env.example                  # copied to .env by make init (local secret zero + bootstrap inputs)
├── bootstrap/
│   ├── k3d/                      # region-a.yaml, region-b.yaml
│   ├── global/                   # docker-compose.yml (HAProxy + Garage + Vault), garage.toml.tmpl
│   ├── haproxy/                  # haproxy.cfg (active-passive edge)
│   ├── vault/                    # vault.hcl, policies, bootstrap.sh (init/unseal/AppRole/ESO/Argo admin creds)
│   └── argocd/                   # Argo CD Helm values + root-app-region-{a,b}.yaml
├── clusters/                     # COMPOSITION (thin Applications per region)
│   ├── region-a/                 # cert-manager, external-secrets, cnpg-operator, barman-cloud-plugin,
│   │                             #   vault-secrets, database, umami-db, umami (waves -5..2)
│   └── region-b/                 # umami (standby, replicas 0) — M5 adds shared modules here
├── platform/                     # REUSABLE MODULES
│   ├── cert-manager/values.yaml
│   ├── external-secrets/values.yaml
│   ├── cnpg-operator/values.yaml
│   ├── barman-cloud-plugin/values.yaml
│   ├── vault-secrets/            # base/ + overlays/region-a (ClusterSecretStore + ExternalSecrets)
│   ├── database/                 # base/ + overlays/region-a (CNPG Cluster, ObjectStore, ScheduledBackup)
│   └── umami-db/                 # base/ + overlays/region-a (ESO kubernetes-provider cross-ns bridge)
├── apps/
│   └── umami/                    # base/ (Deployment, Service, Ingress) + overlays/region-{a,b}
├── chaos/                        # (M3) Chaos Mesh experiment manifests
├── load/k6/                      # (M2) ingest + read scenarios
├── docs/
│   ├── modules/                  # per-module execution briefs (M1.md, ...)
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
- [ADR-0002: Umami on PostgreSQL with CloudNativePG and the Barman Cloud Plugin](docs/adr/0002-umami-postgres-cnpg-barman-plugin.md)
- [ADR-0003: Vault + External Secrets Operator for runtime secrets](docs/adr/0003-vault-eso-approle.md)
- [ADR-0004: Repository layout — component modules + thin per-region composition](docs/adr/0004-repo-layout-modules-and-composition.md)
- [Module 1 execution brief](docs/modules/M1.md)
