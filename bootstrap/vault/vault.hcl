# Local lab Vault server config (single node, file storage).
# NOTE: HTTP only, manual unseal, secret zero in .env - see docs/adr/0003.
ui = true
disable_mlock = true

storage "file" {
  # /home/vault exists in the image and is owned by the non-root `vault` user;
  # the named volume is mounted there so file storage is writable without root.
  path = "/home/vault/vault-data"
}

listener "tcp" {
  address     = "0.0.0.0:8200"
  tls_disable = true
}

api_addr = "http://tango-vault:8200"
