terraform {
  required_version = ">= 1.5.0"

  required_providers {
    scaleway = {
      source  = "scaleway/scaleway"
      version = ">= 2.81, < 3.0"
    }
  }
}

provider "scaleway" {
  region     = "fr-par"
  zone       = "fr-par-1"
  project_id = "11111111-1111-1111-1111-111111111111"
}

variable "private_network_id" {
  type        = string
  description = "Composite ID of an existing private network. Create one with mitis-cloud/vpc/scaleway."
  default     = "fr-par/22222222-2222-2222-2222-222222222222"
}

variable "kapsule_api_cidr" {
  type        = string
  description = "The /32 of the Kapsule control plane endpoint, so tunnelled clients can reach the cluster API through the VPN's public IP."
  default     = "203.0.113.10/32"
}

module "openvpn" {
  source = "../../"

  name               = "platform-vpn"
  region             = "fr-par"
  zone               = "fr-par-1"
  private_network_id = var.private_network_id

  routed_cidrs = [
    "10.10.0.0/20",
    var.kapsule_api_cidr,
  ]

  vpn_user_emails = [
    "ada@example.com",
    "grace@example.com",
  ]

  profile_reader_emails = [
    "ada@example.com",
  ]

  manifest_sync_interval_seconds = 60

  tags = {
    environment = "example"
    component   = "vpn"
  }
}

output "endpoint" {
  description = "Where clients connect."
  value       = module.openvpn.endpoint
}

output "public_ip_cidr" {
  description = "Allowlist this on the Kapsule ACL so tunnelled clients reach the cluster API."
  value       = module.openvpn.public_ip_cidr
}

output "profile_object_keys" {
  description = "Where each user picks up their profile inside the bucket."
  value       = module.openvpn.profile_object_keys
}

output "bucket_name" {
  description = "Bucket the profiles live in."
  value       = module.openvpn.bucket_name
}
