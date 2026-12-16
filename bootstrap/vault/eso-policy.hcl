# Policy used by ESO's AppRole: read-only on the lab KV v2 secrets.
path "secret/data/tango/*" {
  capabilities = ["read"]
}
