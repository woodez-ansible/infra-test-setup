# admin: full access, for the human administrator (userpass login). Used instead of
# the root token, which is revoked after setup (playbooks/hashivault-config.yml).
path "*" {
  capabilities = ["create", "read", "update", "patch", "delete", "list", "sudo"]
}
