# ansible-read: Ansible playbooks (AppRole 'ansible') read secrets under secret/ansible/.
path "secret/data/ansible/*" {
  capabilities = ["read"]
}

path "secret/metadata/ansible/*" {
  capabilities = ["read", "list"]
}
