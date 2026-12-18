# Example policy for a dedicated approver. Review before deployment.
# Attach to a distinct userpass identity enrolled in the existing approver group.
# No KV, unwrap, identity administration, policy or auth-management permission.
path "sys/control-group/request" {
  capabilities = ["update"]
}
path "sys/control-group/authorize" {
  capabilities = ["update"]
}
path "auth/token/revoke-self" {
  capabilities = ["update"]
}
