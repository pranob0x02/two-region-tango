# ADR-0003: Vault + External Secrets Operator for runtime secrets

- Status: Accepted
- Date: 2026-12-16

## Context

M1 originally created Kubernetes Secrets directly from `.env` with a Makefile
target. Secrets should instead live in a central secret manager and be synced
into Kubernetes by an operator — the common industry pattern for multi-cluster
platforms (Vault + External Secrets Operator, or ESO with a cloud secrets
manager).

Constraints:

- must run locally at $0 (no HCP Vault, no cloud Secrets Manager);
- secrets must be available in **both** regions independently (M5/M6: region-b
  must still be able to materialize secrets when region-a is down);
- downstream manifests (CNPG `ObjectStore`, Umami `Deployment`) should keep
  consuming ordinary Kubernetes Secrets so no app-level coupling is introduced.

## Decision

- **Vault** (`hashicorp/vault:2.2.2`) runs as an independent Docker container
  (`tango-vault`) on `tango-net`, outside both k3d clusters (own failure
  domain). File storage, single node, HTTP listener bound to
  `127.0.0.1:8200` on the host and `tango-vault:8200` on `tango-net`.
- **External Secrets Operator** (Helm chart `external-secrets` 2.15.0 /
  v2.15.0) is installed via Argo CD in region-a (region-b in M5).
- **Secrets layout (KV v2, mount `secret/`)**:
  - `secret/tango/garage` → `ACCESS_KEY_ID`, `ACCESS_SECRET_KEY` (Garage S3
    credentials used by CNPG/Barman Cloud Plugin)
  - `secret/tango/umami` → `APP_SECRET`, `TWO_FACTOR_ENCRYPTION_KEY`
  - Policy `tango-eso`: read-only on `secret/data/tango/*`
- **Auth: AppRole** for ESO, not Kubernetes auth.
  - Reason: Vault runs in Docker, not in-cluster. Kubernetes auth would require
    Vault → k3s API TokenReview calls with per-region CA/certificate wiring
    across the Docker network. AppRole keeps Vault fully decoupled from cluster
    API servers and is a standard pattern for external clients.
  - ESO `ClusterSecretStore` (`vault`) reads `role-id`/`secret-id` from the
    bootstrap Secret `external-secrets/vault-approle`.
  - The AppRole `secret-id` is rotated on every `make vault-bootstrap` run and
    the bootstrap Secret is updated in both clusters.
- **Local UI login**: `userpass` auth is enabled with a lab admin user
  (`VAULT_UI_USER`/`VAULT_UI_PASSWORD`, default `admin`/`admin`) bound to a
  full-access lab policy `tango-admin`, so the Vault UI is usable without
  copying generated tokens. ESO still uses AppRole; production would use
  OIDC/LDAP and drop the shared admin user.
- **Secret zero (accepted lab trade-off)**: `make vault-bootstrap` initializes
  Vault once (`-key-shares=1 -key-threshold=1`), then stores the unseal key and
  root token in the gitignored `.env`. Vault starts sealed after a container
  restart; re-running `make vault-bootstrap` unseals it and re-syncs bootstrap
  data. Production uses auto-unseal (cloud KMS/HSM) and TLS.
- **Application sources of truth**:
  - Runtime delivery: Vault → ESO `ExternalSecret` → Kubernetes `Secret`
    (`garage-creds` in `database`, `umami-app` in `umami`).
  - **Umami secrets are owned by Vault**: `make vault-bootstrap` generates
    `APP_SECRET` and `TWO_FACTOR_ENCRYPTION_KEY` inside `secret/tango/umami`
    the first time and never overwrites existing values. `.env` no longer
    carries them.
  - `.env` is reduced to the local secret zero and bootstrap inputs that must
    exist before Vault/ESO can run: `VAULT_*` (unseal key, root token, local UI
    admin user), Garage bootstrap key/bucket (needed by the Garage container
    itself) and random seeds for tunnel/admin endpoints.
  - **Argo CD admin credentials are Vault-owned**: `secret/tango/argocd` holds
    `admin_username`, `admin_password`, `admin_password_bcrypt` and
    `admin_password_mtime`; `make vault-bootstrap` generates them once and
    `make argocd-up` passes the bcrypt hash from Vault to the Helm release
    (`configs.secret.argocdServerAdminPassword`). The chart's auto-generated
    `argocd-initial-admin-secret` is deleted. (Production would use SSO/Dex
    with a Vault-backed IdP and break-glass creds in Vault.)
  - **Operator-owned secrets stay with their operators**: CNPG's
    `pg-primary-app`, `pg-primary-ca` and pgpass, Barman plugin mTLS
    certificates, cert-manager's own webhook/CA bundles. Mirroring those into
    Vault is an anti-pattern because the operator owns their rotation and
    lifecycle.
- **Certificates / CA (staged as M1b, right after M1 core is verified)**:
  Vault PKI secrets engine (`pki/`) acts as the lab internal CA and issues the
  leaf certificate for `localhost` (the lab app URL); cert-manager (already installed for
  the Barman plugin) uses a Vault `ClusterIssuer` with its own AppRole/policy to
  obtain the certificate; Traefik serves TLS for the Umami ingress. Static
  private keys/certs are never committed to Git; operator-generated certs stay
  operator-managed.
- Sync order in region-a: `cert-manager (-5) → external-secrets (-4) →
  cnpg-operator (-3) → barman-cloud-plugin (-2) → vault-secrets (-1) →
  database (0) → umami (1)`.

## Consequences

Positive:

- Secrets are centrally stored/audited in Vault; no plaintext secret manifests
  in Git; rotation/refresh path is Vault → ESO (`refreshInterval: 1h`).
- Both clusters can authenticate to the same external Vault, which is exactly
  what M5/M6 need for regional independence.
- Directly reusable in interviews: Vault KV v2, AppRole, ESO
  `ClusterSecretStore`/`ExternalSecret`, sync-wave ordering.

Negative / trade-offs:

- Extra footprint: Vault (~100–150 MB) + ESO controller/webhook (~150 MB) and
  two more Argo CD apps.
- Single Vault container is a global dependency (though ESO-cached Kubernetes
  Secrets keep working if Vault is temporarily unavailable).
- Manual unseal with secret zero in `.env` is lab-only; documented as such.
- AppRole ids live in Kubernetes Secrets (bootstrap credential); the
  Kubernetes-auth variant belongs in an ADR/iteration on a real cluster.
