# ADR-0001: Local two-region simulation over real cloud infrastructure

- Status: Accepted
- Date: 2026-12-16

## Context

`two-region-tango` is a portfolio project for senior DevOps/SRE roles. It must
demonstrate multi-region disaster recovery, stateful failover, and chaos
engineering, while being:

- completely free to run (no cloud account, no trial credits, no idle spend),
- reproducible on a laptop by anyone reviewing the repository,
- deep enough to produce real measurements (RTO, RPO, SLO burn, error rate).

## Decision

Simulate two regions locally:

- **Regions**: two `k3d` clusters (`region-a`, `region-b`) on a shared Docker
  network (`tango-net`), each with one server and one agent node labeled with
  `topology.kubernetes.io/region` and `topology.kubernetes.io/zone`.
- **Global edge**: HAProxy container with `primary`/`backup` backends and HTTP
  health checks against Umami's `/api/heartbeat`, replacing Route 53 failover
  records + health checks.
- **Database**: CloudNativePG primary in `region-a`, streaming replica cluster
  in `region-b`, WAL archiving and base backups to an S3-compatible store.
- **Object store**: Garage (`dxflrs/garage`), a lightweight self-hosted
  S3-compatible store, replacing S3. MinIO was the first choice, but
  `minio/minio` Docker images are no longer published on Docker Hub.
- **Observability**: trimmed kube-prometheus-stack in each region, so the
  surviving region retains its own metrics and dashboards.
- **No cloud resources at all**; 1:1 AWS equivalents and cost comparison are
  documented later in `docs/aws-mapping.md`.

## Consequences

Positive:

- Zero cost, full teardown with `make down`, no leaked cloud resources.
- Complete control over failure injection (stop containers, drain nodes, apply
  Chaos Mesh experiments) and fast iteration.
- Reviewers can reproduce every result with one `make up`.

Negative / accepted trade-offs:

- No real cross-region latency or cloud network partitions; failure is simulated
  by stopping local containers or draining nodes.
- No managed-service failure modes (EKS control plane, Route 53, RDS/Aurora).
- Laptop memory is the limiting resource (~16 GB WSL2 recommended).
- HAProxy health check intervals (3s) contribute to measured RTO and are part of
  the learning (detection time is real, not hidden).

## Alternatives considered

- **Real AWS multi-region** (EKS + Route 53 + RDS/Aurora + NAT): rejected - two
  EKS clusters, NAT gateways, and a cross-region database exceed $200/month and
  are easy to leave running.
- **Single kind/minikube cluster with namespaces as "regions"**: rejected - does
  not exercise cluster-level failure, separate GitOps control planes, or
  cross-cluster database replication.
- **Managed Kafka/object-store free tiers**: rejected - free tiers expire and
  introduce external dependencies into a lab that should run offline.
