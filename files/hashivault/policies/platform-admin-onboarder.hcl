# platform-admin-onboarder: the onboard-app / offboard-app workflows in
# apexkube-devops/platform-admin (GitHub OIDC login, auth/jwt-github role platform-admin).
# They create one Kubernetes auth role and one k8s-<ns> policy per app, and read the
# GHCR pull token for the app's image pull secret. Nothing else.
path "auth/kubernetes/role/*" {
  capabilities = ["create", "update", "read", "delete", "list"]
}

path "sys/policies/acl/k8s-*" {
  capabilities = ["create", "update", "read", "delete"]
}

path "secret/data/platform/ghcr-pull" {
  capabilities = ["read"]
}
