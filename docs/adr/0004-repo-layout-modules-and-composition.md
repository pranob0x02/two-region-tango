# ADR-0004: Repository layout — component modules + thin per-region composition

- Status: Accepted
- Date: 2026-12-16

## Context

M1 started with a working but mixed layout: reusable app manifests lived under
`apps/base` + `apps/overlays`, while database/secret manifests were placed in
region-named directories (`platform/database/region-a`,
`platform/secrets/region-a`) and third-party Helm components were defined inline
inside each region's Argo CD Application.

Region-b will need most of the same components in M5 (Vault/ESO auth,
CloudNativePG operator + Barman plugin, replica cluster, secret bridge), and M2
adds observability, M3 adds Chaos Mesh. Copying manifests per region would drift.

## Decision

Split the repo by responsibility:

- **Modules** define *what* a component looks like (reusable, region-agnostic):
  - `platform/<component>/` for platform components:
    - Helm modules: `values.yaml` per component (`cert-manager`,
      `external-secrets`, `cnpg-operator`, `barman-cloud-plugin`); chart
      name/version stays pinned in the thin Application.
    - Kustomize modules: `base/` + `overlays/<region>/`
      (`vault-secrets`, `database`, `umami-db`).
  - `apps/<app>/` for workloads: `base/` + `overlays/<region>/` (`apps/umami`).
- **Composition** lives in `clusters/<region>/` and contains only thin Argo CD
  `Application` objects: module path/values reference, destination namespace,
  sync-wave, syncPolicy. Region differences are overlays/values, not forks.
- Helm modules are referenced from Applications using Argo CD **multi-source**:
  the chart is one source and the git repo is a second source with `ref: values`;
  Helm `valueFiles` then points at `$values/platform/<component>/values.yaml`.
  (`charts.external-secrets.io` / `charts.jetstack.io` require remote chart
  sources, so multi-source is the clean way to keep values in Git modules.)
- Each region still runs its own Argo CD (independent failure domain, ADR-0001).
- App names and sync waves are unchanged by the refactor.

## Alternatives considered

- **Flat per-region manifests**: rejected — duplicated state between regions,
  drift risk as region-b gains components.
- **ApplicationSets with cluster generators**: the right pattern for fleets of
  clusters (one Application template per component, generators inject
  per-cluster values). Overkill for 2 k3d clusters and harder to follow for a
  learning lab; can be introduced later without changing the module layout.
- **Umbrella Helm chart per region**: rejected — we only want Helm for
  third-party charts; our own manifests are simpler as Kustomize bases.

## Consequences

Positive:

- Adding a component to region-b (M5) is a thin Application (or an overlay
  update), not copying manifests.
- One place to read/change a component's desired state; regions show only
  composition and differences.
- Clear interview narrative: modules vs composition, Kustomize overlays,
  Argo CD multi-source, sync waves, app-of-apps.

Negative / trade-offs:

- Helm Applications have two sources (chart + git values) — slightly more YAML
  per component and requires Argo CD >= 2.6 (we pin v3.6.6).
- Chart name/version still lives in each region's Application; truly central
  version pinning needs ApplicationSets or a small generator (accepted for two
  regions; documented as the scale-out path).
- Kustomize modules with only one region overlay today (`overlays/region-a`);
  region-b overlays/Applications arrive in M5.
