output "endpoint" {
  description = "`address:port` clients connect to over UDP. Identical to the `remote` line baked into every profile."
  value       = local.enabled ? "${local.public_ip}:${var.listen_port}" : null
}

output "public_ip" {
  description = "Reserved routed IPv4 of the VPN server. It is allocated separately from the Instance, so it survives Instance replacement."
  value       = local.public_ip
}

output "public_ip_cidr" {
  description = "Public IPv4 as a /32, ready to drop into an allowlist such as a Kapsule ACL so tunnelled traffic can reach the cluster API."
  value       = local.public_ip_cidr
}

output "private_ip" {
  description = "Address reserved in the private network's IPAM pool and pinned onto the Instance's private NIC."
  value       = local.private_ip
}

output "bucket_name" {
  description = "Name of the private Object Storage bucket holding the profiles and the authorization manifest."
  value       = local.enabled ? local.bucket_name : null
}

output "profile_object_keys" {
  description = "Map of VPN user email to the object key of that user's `.ovpn` profile inside `bucket_name`. The profiles themselves are never exposed as outputs."
  value       = local.profile_object_keys
}

output "client_common_names" {
  description = "Map of VPN user email to the certificate common name currently authorized for them. The trailing hash is derived from the client public key, so removing and re-adding a user produces a different name and retires the old profile."
  value       = local.client_common_names
}
