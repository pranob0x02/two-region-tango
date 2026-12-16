# Local lab admin policy for the Vault UI user (userpass auth).
# Full access so you can browse/edit KV, policies and auth methods from the UI.
# NOT for production - see docs/adr/0003.
path "*" {
  capabilities = ["create", "read", "update", "patch", "delete", "list", "sudo"]
}
