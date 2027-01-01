# Dedicated metadata login only. No default policy or approver group membership.
path "sys/control-group/request" {
  capabilities = ["update"]
}
path "auth/token/revoke-self" {
  capabilities = ["update"]
}
