variable "create" {
  type        = bool
  description = "Whether to create any resources. When false the module creates nothing and every output is null or empty."
  default     = true
}

variable "name" {
  type        = string
  description = "Short name used for every resource, for the derived bucket name and as the server certificate common name. Must be a DNS label because it becomes part of an Object Storage bucket name."

  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9-]{1,30}[a-z0-9])$", var.name))
    error_message = "`name` must be 3 to 32 characters of lowercase letters, digits and hyphens, and must start and end with a letter or digit."
  }
}

variable "project_id" {
  type        = string
  description = "Scaleway Project ID. Defaults to the provider's project when null. Object Storage is scoped per Project, so this must match the Project the readers' API keys belong to."
  default     = null
}

variable "organization_id" {
  type        = string
  description = "Scaleway Organization ID used for the IAM application, IAM policies and the IAM user lookups. Defaults to the provider's Organization when null."
  default     = null
}

variable "region" {
  type        = string
  description = "Region for the regional resources: the private IPAM booking, the Object Storage bucket and the Key Manager key. Defaults to the provider's region when null."
  default     = null
}

variable "zone" {
  type        = string
  description = "Availability zone for the zonal resources: the flexible IP, the security group, the Instance and its private NIC. Must be a zone of `region`. Defaults to the provider's zone when null."
  default     = null
}

variable "tags" {
  type        = map(string)
  description = "Tags applied to every taggable resource. Rendered as `key=value` strings, since Scaleway tags are a list rather than a map."
  default     = {}
}

variable "private_network_id" {
  type        = string
  description = "Composite ID of the private network the VPN server attaches to. The reserved private address is booked from this network's IPAM pool, which also fixes the prefix length used to configure the private NIC."

  validation {
    condition     = can(regex("^[0-9a-f-]{36}$", var.private_network_id)) || can(regex("^[a-z0-9-]+/[0-9a-f-]{36}$", var.private_network_id))
    error_message = "`private_network_id` must be a UUID or a `{region}/{uuid}` composite ID."
  }
}

variable "private_ip_address" {
  type        = string
  description = "Request a specific address from the private network's IPAM pool instead of letting IPAM choose. Scaleway does not guarantee a requested address is still free, so leaving this null is safer."
  default     = null

  validation {
    condition     = var.private_ip_address == null || can(cidrhost("${var.private_ip_address}/32", 0))
    error_message = "`private_ip_address` must be a bare IPv4 address."
  }
}

variable "instance_type" {
  type        = string
  description = "Instance commercial type. PLAY2-PICO is the cheapest offer that supports Block Storage root volumes and comfortably saturates a 100 Mbit/s tunnel."
  default     = "PLAY2-PICO"
}

variable "instance_image" {
  type        = string
  description = "Marketplace image label or local image UUID. `ubuntu_resolute` is Ubuntu 26.04 LTS, the current LTS label in the Scaleway Marketplace. The cloud-init payload assumes an Ubuntu image that uses netplan and ships OpenVPN 2.6 or newer."
  default     = "ubuntu_resolute"
}

variable "root_volume_type" {
  type        = string
  description = "Root volume type. `sbs_volume` is Scaleway Block Storage, which survives the Instance and can be snapshotted; `l_ssd` is local storage that dies with the hypervisor."
  default     = "sbs_volume"

  validation {
    condition     = contains(["sbs_volume", "l_ssd"], var.root_volume_type)
    error_message = "`root_volume_type` must be `sbs_volume` or `l_ssd`."
  }
}

variable "root_volume_size_in_gb" {
  type        = number
  description = "Root volume size in GB."
  default     = 20

  validation {
    condition     = var.root_volume_size_in_gb >= 10 && var.root_volume_size_in_gb <= 1000
    error_message = "`root_volume_size_in_gb` must be between 10 and 1000."
  }
}

variable "root_volume_iops" {
  type        = number
  description = "Provisioned IOPS for an `sbs_volume` root volume. Null leaves Scaleway's default (5000). Ignored for `l_ssd`."
  default     = null

  validation {
    condition     = var.root_volume_iops == null || contains([5000, 15000], coalesce(var.root_volume_iops, 5000))
    error_message = "`root_volume_iops` must be 5000 or 15000."
  }
}

variable "root_volume_delete_on_termination" {
  type        = bool
  description = "Delete the root volume when the Instance is destroyed. Defaults to false so that an accidental `terraform destroy` leaves the disk behind; the orphaned volume then keeps billing until it is removed by hand."
  default     = false
}

variable "instance_protected" {
  type        = bool
  description = "Enable Scaleway's Instance deletion protection. A protected Instance cannot be deleted until the flag is cleared, so `terraform destroy` requires an apply with this set to false first."
  default     = true
}

variable "listen_port" {
  type        = number
  description = "UDP port OpenVPN listens on. This is the only port the security group admits."
  default     = 1194

  validation {
    condition     = var.listen_port >= 1 && var.listen_port <= 65535 && floor(var.listen_port) == var.listen_port
    error_message = "`listen_port` must be an integer between 1 and 65535."
  }
}

variable "allowed_client_cidrs" {
  type        = list(string)
  description = "Source CIDRs allowed to reach the OpenVPN UDP port. Defaults to the whole internet because roaming clients have no fixed address; narrow it when every client egresses from known networks."
  default     = ["0.0.0.0/0"]

  validation {
    condition     = length(var.allowed_client_cidrs) > 0 && alltrue([for c in var.allowed_client_cidrs : can(cidrnetmask(c))])
    error_message = "`allowed_client_cidrs` must be a non-empty list of IPv4 CIDRs."
  }
}

variable "vpn_cidr" {
  type        = string
  description = "IPv4 range handed out to VPN clients. It must not overlap anything in `routed_cidrs` or any network a client uses at home."
  default     = "10.80.0.0/24"

  validation {
    condition     = can(cidrnetmask(var.vpn_cidr)) && tonumber(split("/", var.vpn_cidr)[1]) <= 29
    error_message = "`vpn_cidr` must be an IPv4 CIDR with a prefix of /29 or shorter."
  }
}

variable "routed_cidrs" {
  type        = list(string)
  description = <<-EOT
    Destinations pushed to clients and permitted through the firewall.

    This module is split tunnel only: the server never pushes a default route and
    never pushes DNS, so anything absent from this list keeps using the client's own
    connection. Typical entries are the private network prefix and the `/32` of a
    Kapsule public API endpoint that has an ACL pinned to this server's public IP.

    `0.0.0.0/0` is rejected. Redirecting the default gateway would turn every laptop's
    entire traffic into this Instance's problem, which is exactly what split tunnel
    avoids.
  EOT

  validation {
    condition     = length(var.routed_cidrs) > 0
    error_message = "`routed_cidrs` must contain at least one destination, otherwise the tunnel routes nothing."
  }

  validation {
    condition     = alltrue([for c in var.routed_cidrs : can(cidrnetmask(c))])
    error_message = "Every entry of `routed_cidrs` must be an IPv4 CIDR."
  }

  validation {
    condition     = alltrue([for c in var.routed_cidrs : tonumber(split("/", c)[1]) > 0])
    error_message = "`routed_cidrs` must not contain `0.0.0.0/0`; this module is split tunnel only."
  }

  validation {
    condition     = length(distinct(var.routed_cidrs)) == length(var.routed_cidrs)
    error_message = "`routed_cidrs` must not contain duplicates."
  }
}

variable "vpn_user_emails" {
  type        = list(string)
  description = <<-EOT
    Scaleway IAM user email addresses that get a client certificate and a profile.

    Addresses are lowercased and trimmed before use. Each one is resolved through
    `data.scaleway_iam_user`, so an address that does not belong to an IAM user of the
    Organization fails the plan instead of silently minting a credential.

    Membership lives entirely in Object Storage: adding or removing an address rewrites
    bucket objects and the authorization manifest, and never touches the Instance or
    its cloud-init payload.
  EOT

  validation {
    condition     = length(var.vpn_user_emails) > 0
    error_message = "`vpn_user_emails` must contain at least one address."
  }

  validation {
    condition     = alltrue([for e in var.vpn_user_emails : can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+$", lower(trimspace(e))))])
    error_message = "Every entry of `vpn_user_emails` must look like an email address."
  }

  validation {
    condition     = length(distinct([for e in var.vpn_user_emails : lower(trimspace(e))])) == length(var.vpn_user_emails)
    error_message = "`vpn_user_emails` must not contain duplicates after lowercasing and trimming."
  }
}

variable "profile_reader_emails" {
  type        = list(string)
  description = <<-EOT
    Scaleway IAM user email addresses allowed to download profiles from the bucket.

    Each address gets an IAM policy granting `ObjectStorageObjectsRead` and
    `KeyManagerKeyDecrypt` in the Project, narrowed by the bucket policy to listing and
    reading the `profiles/` prefix of this bucket only. Readers still need a personal
    API key to talk to the S3 endpoint.

    Leave empty when profiles are distributed by whoever runs the apply.
  EOT
  default     = []

  validation {
    condition     = alltrue([for e in var.profile_reader_emails : can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+$", lower(trimspace(e))))])
    error_message = "Every entry of `profile_reader_emails` must look like an email address."
  }

  validation {
    condition     = length(distinct([for e in var.profile_reader_emails : lower(trimspace(e))])) == length(var.profile_reader_emails)
    error_message = "`profile_reader_emails` must not contain duplicates after lowercasing and trimming."
  }
}

variable "bucket_name" {
  type        = string
  description = "Explicit name for the profile bucket. Bucket names are unique per region, so leaving this null derives `{name}-openvpn-{random}` with a random suffix that is stable for the life of the state."
  default     = null

  validation {
    condition     = var.bucket_name == null || can(regex("^[a-z0-9]([a-z0-9.-]{1,61}[a-z0-9])$", coalesce(var.bucket_name, "unset")))
    error_message = "`bucket_name` must be 3 to 63 characters of lowercase letters, digits, dots and hyphens, starting and ending with a letter or digit."
  }
}

variable "bucket_force_destroy" {
  type        = bool
  description = "Allow `terraform destroy` to delete the bucket together with every profile it still holds."
  default     = false
}

variable "bucket_admin_principals" {
  type        = list(string)
  description = <<-EOT
    Extra principals granted full access in the bucket policy, written as
    `user_id:{uuid}` or `application_id:{uuid}`.

    Bucket policies are allow-only: anything the policy does not name is denied, and the
    Organization Owner is the sole implicit exception. If the credentials running this
    module belong to an IAM application rather than the Owner, list that application here
    or the first apply will lock the module out of its own bucket.
  EOT
  default     = []

  validation {
    condition     = alltrue([for p in var.bucket_admin_principals : can(regex("^(user_id|application_id):[0-9a-f-]{36}$", p))])
    error_message = "Every entry of `bucket_admin_principals` must be `user_id:{uuid}` or `application_id:{uuid}`."
  }
}

variable "kms_key_unprotected" {
  type        = bool
  description = "Clear Key Manager deletion protection on the bucket encryption key. The key is protected by default, which also means `terraform destroy` fails until this is set to true and applied."
  default     = false
}

variable "manifest_sync_interval_seconds" {
  type        = number
  description = "How often the Instance re-reads the authorization manifest. This is the upper bound on how long a revoked client keeps a usable session, since a removed common name is disconnected on the next successful sync."
  default     = 60

  validation {
    condition     = var.manifest_sync_interval_seconds >= 15 && var.manifest_sync_interval_seconds <= 3600 && floor(var.manifest_sync_interval_seconds) == var.manifest_sync_interval_seconds
    error_message = "`manifest_sync_interval_seconds` must be an integer between 15 and 3600."
  }
}

variable "nic_wait_seconds" {
  type        = number
  description = "How long the boot-time route guard waits for the public and private NICs to settle before giving up and failing the unit. The private NIC is hot-plugged after the Instance exists, so the first boot needs more patience than later ones."
  default     = 300

  validation {
    condition     = var.nic_wait_seconds >= 30 && var.nic_wait_seconds <= 1800 && floor(var.nic_wait_seconds) == var.nic_wait_seconds
    error_message = "`nic_wait_seconds` must be an integer between 30 and 1800."
  }
}

variable "pki_key_algorithm" {
  type        = string
  description = "Key algorithm for the CA, the server and every client. ECDSA keys are smaller and faster and are supported by every OpenVPN 3 client; RSA exists for policies that still mandate it."
  default     = "ECDSA"

  validation {
    condition     = contains(["ECDSA", "RSA"], var.pki_key_algorithm)
    error_message = "`pki_key_algorithm` must be `ECDSA` or `RSA`."
  }
}

variable "pki_ecdsa_curve" {
  type        = string
  description = "Curve used when `pki_key_algorithm` is ECDSA."
  default     = "P256"

  validation {
    condition     = contains(["P256", "P384", "P521"], var.pki_ecdsa_curve)
    error_message = "`pki_ecdsa_curve` must be `P256`, `P384` or `P521`."
  }
}

variable "pki_rsa_bits" {
  type        = number
  description = "Modulus size used when `pki_key_algorithm` is RSA."
  default     = 3072

  validation {
    condition     = contains([2048, 3072, 4096], var.pki_rsa_bits)
    error_message = "`pki_rsa_bits` must be 2048, 3072 or 4096."
  }
}

variable "ca_validity_days" {
  type        = number
  description = "Lifetime of the self-signed CA certificate. Rotating it invalidates every issued certificate at once, so it is deliberately long."
  default     = 3650

  validation {
    condition     = var.ca_validity_days >= 365 && var.ca_validity_days <= 7300
    error_message = "`ca_validity_days` must be between 365 and 7300."
  }
}

variable "server_certificate_validity_days" {
  type        = number
  description = "Lifetime of the server certificate. Terraform renews it on the apply after it expires, not before, so keep it well inside `ca_validity_days`."
  default     = 1825

  validation {
    condition     = var.server_certificate_validity_days >= 30 && var.server_certificate_validity_days <= 3650
    error_message = "`server_certificate_validity_days` must be between 30 and 3650."
  }
}

variable "client_certificate_validity_days" {
  type        = number
  description = "Lifetime of each client certificate. There is no CRL: expiry and the authorization manifest are the only revocation mechanisms, so a shorter lifetime is a real safety net."
  default     = 365

  validation {
    condition     = var.client_certificate_validity_days >= 7 && var.client_certificate_validity_days <= 3650
    error_message = "`client_certificate_validity_days` must be between 7 and 3650."
  }
}

variable "certificate_early_renewal_days" {
  type        = number
  description = "How long before expiry a certificate is treated as needing renewal, so an apply inside that window reissues it instead of waiting for an outage."
  default     = 30

  validation {
    condition     = var.certificate_early_renewal_days >= 0 && var.certificate_early_renewal_days <= 365
    error_message = "`certificate_early_renewal_days` must be between 0 and 365."
  }
}

variable "admin_ssh_cidrs" {
  type        = list(string)
  description = <<-EOT
    Source ranges permitted to reach SSH on this Instance.

    Intended for **private** ranges only, reached over an existing VPN. SSH is not the
    control plane here — membership is an OpenTofu apply — but a host with no way in is
    undiagnosable when cloud-init or the route guard fails, and "use the serial console"
    is not a workable answer during an outage.

    Leave empty to drop SSH entirely. Never put a public range here: the firewall is the
    only thing standing between this host and the internet.
  EOT
  default     = []

  validation {
    condition     = alltrue([for c in var.admin_ssh_cidrs : can(cidrhost(c, 0))])
    error_message = "Each entry in `admin_ssh_cidrs` must be a valid IPv4 CIDR."
  }
}
