# ADR-0002: Umami on PostgreSQL with CloudNativePG and the Barman Cloud Plugin

- Status: Accepted
- Date: 2026-12-16

## Context

The lab needs a prebuilt, realistic workload with real stateful writes so that
replication lag, RPO, promotion and PITR are meaningful. We explicitly do not
want to write and maintain a custom demo app.

We also need a backup mechanism that is current in CloudNativePG 1.31 (the
operator version pinned by Helm chart `0.30.0`). Native object-store backups
(`.spec.backup.barmanObjectStore`) are deprecated since CNPG 1.26 and are
removed in CNPG 1.32.

## Decision

- **Application: Umami v3.5.1** (`docker.io/umamisoftware/umami:3.5.1`).
  - Prebuilt, single-container Next.js app with a Postgres backend.
  - Stateless container; tracks pageviews/events (write-heavy ingest
    `POST /api/collect`), so k6 generates real database writes.
  - Runs Prisma migrations automatically on startup (`check-db.js`), so no
    separate migration Job is required.
  - 2 replicas in region-a, 0 replicas in region-b via Kustomize overlays.
- **Database: CloudNativePG** (operator chart `0.30.0` / operator `1.31.0`),
  one instance per region in the lab (`pg-primary` in region-a).
  - Connection credentials come from the operator-generated `pg-primary-app`
    secret (`uri` key feeds `DATABASE_URL`).
  - App secret is not committed to Git.
- **Backups: Barman Cloud Plugin** (`plugin-barman-cloud` chart `0.9.0` /
  v0.16.0) with an `ObjectStore` CRD in the `database` namespace.
  - WAL archiving enabled via `spec.plugins` (`barman-cloud.cloudnative-pg.io`,
    `isWALArchiver: true`).
  - `ScheduledBackup` uses `method: plugin`, runs every 5 minutes with
    `immediate: true` (short interval is for lab feedback; production would be
    daily/weekly depending on RTO), 7-day retention on the `ObjectStore`.
  - Destination: Garage bucket `cnpg-backups` via S3 API
    (`http://tango-garage:3900`), credentials in the `garage-creds` secret.
- **cert-manager** (`v1.21.3`) is installed because the Barman Cloud Plugin
  uses cert-manager `Certificate`/`Issuer` resources for mTLS between plugin
  and operator.

## Consequences

Positive:

- Modern, future-proof backup path (no reliance on an API removed in CNPG 1.32).
- Real stateful dataset for M3–M6 drills (lag, promotion, PITR, failover).
- No custom application code or migration scripts.

Negative / trade-offs:

- One more operator (cert-manager) in region-a, ~100–200 MB of RAM.
- Umami's built-in migrations run at pod startup; with 2 replicas both run
  `prisma migrate deploy` concurrently, which Prisma serialises safely.
- Umami is a single container image with Node.js; it is heavier than a Go
  service (~256–512 MiB limit) but predictable and standard.
- `pg-primary` is a single instance in region-a; it is not HA inside the
  region by design (in-region resilience is the subject of M3, cross-region
  failover is M5/M6). RAM in a 16 GB WSL2 host is the constraint.
