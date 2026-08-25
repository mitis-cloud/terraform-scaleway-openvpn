locals {
  enabled = var.create

  tags = [for k, v in var.tags : "${k}=${v}"]

  vpn_user_emails       = [for e in var.vpn_user_emails : lower(trimspace(e))]
  profile_reader_emails = [for e in var.profile_reader_emails : lower(trimspace(e))]

  raw_slugs = {
    for e in local.vpn_user_emails :
    e => trim(replace(e, "/[^a-z0-9]+/", "-"), "-")
  }

  client_slugs = {
    for e, slug in local.raw_slugs :
    e => trim(substr(slug, 0, 40), "-")
  }

  clients = local.enabled ? local.client_slugs : {}

  readers = local.enabled ? toset(local.profile_reader_emails) : toset([])

  reader_slugs = {
    for e in local.profile_reader_emails :
    e => trim(substr(trim(replace(e, "/[^a-z0-9]+/", "-"), "-"), 0, 40), "-")
  }

  reader_policy_names = {
    for e, slug in local.reader_slugs :
    e => substr("${var.name}-reader-${slug}", 0, 64)
  }

  client_common_names = {
    for e, slug in local.clients :
    e => "${slug}-${substr(sha256(tls_private_key.client[e].public_key_pem), 0, 12)}"
  }

  server_common_name = "${var.name}-server"

  tun_device = "tun0"

  routed_routes = [
    for cidr in var.routed_cidrs : {
      network = cidrhost(cidr, 0)
      netmask = cidrnetmask(cidr)
    }
  ]

  leaf_key_usages = var.pki_key_algorithm == "RSA" ? ["digital_signature", "key_encipherment"] : ["digital_signature"]

  ca_certificate_pem = one(tls_self_signed_cert.ca[*].cert_pem)
  server_certificate = one(tls_locally_signed_cert.server[*].cert_pem)
  server_private_key = one(tls_private_key.server[*].private_key_pem)

  tls_crypt_hex = one(random_id.tls_crypt[*].hex)

  tls_crypt_key = local.enabled ? join("\n", concat(
    ["-----BEGIN OpenVPN Static key V1-----"],
    [for i in range(16) : substr(local.tls_crypt_hex, i * 32, 32)],
    ["-----END OpenVPN Static key V1-----", ""],
  )) : null

  bucket_name = var.bucket_name != null ? var.bucket_name : (
    local.enabled ? "${var.name}-openvpn-${one(random_id.bucket_suffix[*].hex)}" : null
  )

  manifest_key = "authorization/clients.txt"

  profile_object_keys = { for e, slug in local.clients : e => "profiles/${slug}.ovpn" }

  public_ip      = one(scaleway_instance_ip.this[*].address)
  public_ip_cidr = one([for address in scaleway_instance_ip.this[*].address : "${address}/32"])

  private_ip            = one(scaleway_ipam_ip.this[*].address)
  private_prefix_length = one([for cidr in scaleway_ipam_ip.this[*].address_cidr : try(split("/", cidr)[1], "")])

  # Scaleway resource IDs are {region}/{uuid}, but the S3 SSE-KMS field wants the bare
  # UUID. Passing the composite form is accepted at apply and then fails every PutObject
  # with an opaque HTTP 500 InternalError.
  kms_key_uuid = one([for id in scaleway_key_manager_key.profiles[*].id : element(split("/", id), length(split("/", id)) - 1)])

  manifest_content = local.enabled ? join("\n", concat(
    sort(values(local.client_common_names)),
    [""],
  )) : null

  profiles = {
    for e, slug in local.clients :
    e => templatefile("${path.module}/templates/client.ovpn.tftpl", {
      endpoint               = local.public_ip
      listen_port            = var.listen_port
      server_common_name     = local.server_common_name
      ca_certificate_pem     = local.ca_certificate_pem
      client_certificate_pem = tls_locally_signed_cert.client[e].cert_pem
      client_private_key_pem = tls_private_key.client[e].private_key_pem
      tls_crypt_key          = local.tls_crypt_key
    })
  }

  server_config = local.enabled ? templatefile("${path.module}/templates/openvpn-server.conf.tftpl", {
    listen_port = var.listen_port
    vpn_network = cidrhost(var.vpn_cidr, 0)
    vpn_netmask = cidrnetmask(var.vpn_cidr)
    routes      = local.routed_routes
    tun_device  = local.tun_device
  }) : null

  nftables_config = local.enabled ? templatefile("${path.module}/templates/nftables.conf.tftpl", {
    listen_port  = var.listen_port
    vpn_cidr     = var.vpn_cidr
    vpn_gateway  = cidrhost(var.vpn_cidr, 1)
    routed_cidrs = var.routed_cidrs
    tun_device   = local.tun_device
    admin_cidrs  = var.admin_ssh_cidrs
  }) : null

  network_env = local.enabled ? join("\n", [
    "PUBLIC_IP='${local.public_ip}'",
    "PRIVATE_IP='${local.private_ip}'",
    "PRIVATE_PREFIX_LEN='${local.private_prefix_length}'",
    "NIC_WAIT_SECONDS='${var.nic_wait_seconds}'",
    "",
  ]) : null

  manifest_env = local.enabled ? join("\n", [
    "BUCKET_NAME='${local.bucket_name}'",
    "MANIFEST_KEY='${local.manifest_key}'",
    "S3_ENDPOINT='${one(scaleway_object_bucket.this[*].api_endpoint)}'",
    "CCD_ROOT='/etc/openvpn/server'",
    "CCD_LINK='/etc/openvpn/server/ccd'",
    "MGMT_SOCKET='/run/openvpn-server/mgmt.sock'",
    "STATE_DIR='/var/lib/openvpn-manifest'",
    "",
  ]) : null

  s3_env = local.enabled ? join("\n", [
    "AWS_ACCESS_KEY_ID='${one(scaleway_iam_api_key.server[*].access_key)}'",
    "AWS_SECRET_ACCESS_KEY='${one(scaleway_iam_api_key.server[*].secret_key)}'",
    "AWS_DEFAULT_REGION='${one(scaleway_object_bucket.this[*].region)}'",
    "",
  ]) : null

  instance_files = local.enabled ? [
    {
      path        = "/etc/openvpn/server/pki/ca.crt"
      permissions = "0644"
      content     = local.ca_certificate_pem
    },
    {
      path        = "/etc/openvpn/server/pki/server.crt"
      permissions = "0644"
      content     = local.server_certificate
    },
    {
      path        = "/etc/openvpn/server/pki/server.key"
      permissions = "0600"
      content     = local.server_private_key
    },
    {
      path        = "/etc/openvpn/server/pki/tls-crypt.key"
      permissions = "0600"
      content     = local.tls_crypt_key
    },
    {
      path        = "/etc/openvpn/server/vpn.conf"
      permissions = "0600"
      content     = local.server_config
    },
    {
      path        = "/etc/nftables.conf"
      permissions = "0600"
      content     = local.nftables_config
    },
    {
      path        = "/etc/sysctl.d/99-openvpn-forwarding.conf"
      permissions = "0644"
      content     = "net.ipv4.ip_forward = 1\n"
    },
    {
      path        = "/etc/openvpn-scaleway/network.env"
      permissions = "0600"
      content     = local.network_env
    },
    {
      path        = "/etc/openvpn-scaleway/manifest.env"
      permissions = "0600"
      content     = local.manifest_env
    },
    {
      path        = "/etc/openvpn-scaleway/s3.env"
      permissions = "0600"
      content     = local.s3_env
    },
    {
      path        = "/usr/local/sbin/openvpn-pn-route-guard"
      permissions = "0700"
      content     = file("${path.module}/templates/openvpn-pn-route-guard.sh")
    },
    {
      path        = "/usr/local/sbin/openvpn-manifest-sync"
      permissions = "0700"
      content     = file("${path.module}/templates/openvpn-manifest-sync.sh")
    },
    {
      path        = "/etc/systemd/system/openvpn-pn-route-guard.service"
      permissions = "0644"
      content     = file("${path.module}/templates/openvpn-pn-route-guard.service")
    },
    {
      path        = "/etc/systemd/system/openvpn-manifest-bootstrap.service"
      permissions = "0644"
      content     = file("${path.module}/templates/openvpn-manifest-bootstrap.service")
    },
    {
      path        = "/etc/systemd/system/openvpn-manifest-sync.service"
      permissions = "0644"
      content     = file("${path.module}/templates/openvpn-manifest-sync.service")
    },
    {
      path        = "/etc/systemd/system/openvpn-manifest-sync.timer"
      permissions = "0644"
      content = templatefile("${path.module}/templates/openvpn-manifest-sync.timer.tftpl", {
        interval_seconds = var.manifest_sync_interval_seconds
      })
    },
    {
      path        = "/etc/systemd/system/openvpn-server@vpn.service.d/10-mitis.conf"
      permissions = "0644"
      content     = file("${path.module}/templates/openvpn-server-override.conf")
    },
  ] : []

  cloud_init = local.enabled ? templatefile("${path.module}/templates/cloud-init.yaml.tftpl", {
    files                          = local.instance_files
    manifest_sync_interval_seconds = var.manifest_sync_interval_seconds
  }) : null

  reader_principals = [for e in local.profile_reader_emails : "user_id:${data.scaleway_iam_user.reader[e].id}"]

  admin_principals = local.enabled ? var.bucket_admin_principals : []

  reader_statement_keys = local.enabled && length(local.profile_reader_emails) > 0 ? ["readers"] : []

  server_statement_keys = local.enabled ? ["server"] : []

  bucket_policy_statements = concat(
    [
      for index, principal in local.admin_principals : {
        Sid       = "Administer${index}"
        Effect    = "Allow"
        Principal = { SCW = principal }
        Action    = ["s3:*"]
        Resource = [
          local.bucket_name,
          "${local.bucket_name}/*",
        ]
        Condition = { Bool = { "aws:SecureTransport" = "true" } }
      }
    ],
    [
      for _ in local.reader_statement_keys : {
        Sid       = "ReadProfiles"
        Effect    = "Allow"
        Principal = { SCW = local.reader_principals }
        Action    = ["s3:GetObject"]
        Resource  = ["${local.bucket_name}/profiles/*"]
        Condition = { Bool = { "aws:SecureTransport" = "true" } }
      }
    ],
    [
      for _ in local.reader_statement_keys : {
        Sid       = "ListProfiles"
        Effect    = "Allow"
        Principal = { SCW = local.reader_principals }
        Action    = ["s3:ListBucket"]
        Resource  = [local.bucket_name]
        Condition = {
          Bool       = { "aws:SecureTransport" = "true" }
          StringLike = { "s3:prefix" = ["profiles/*"] }
        }
      }
    ],
    [
      for _ in local.server_statement_keys : {
        Sid       = "ReadAuthorizationManifest"
        Effect    = "Allow"
        Principal = { SCW = "application_id:${one(scaleway_iam_application.server[*].id)}" }
        Action    = ["s3:GetObject"]
        Resource  = ["${local.bucket_name}/${local.manifest_key}"]
        Condition = { Bool = { "aws:SecureTransport" = "true" } }
      }
    ],
  )
}

data "scaleway_iam_user" "vpn_user" {
  for_each = local.clients

  email           = each.key
  organization_id = var.organization_id
}

data "scaleway_iam_user" "reader" {
  for_each = local.readers

  email           = each.key
  organization_id = var.organization_id
}

resource "random_id" "bucket_suffix" {
  count = local.enabled && var.bucket_name == null ? 1 : 0

  byte_length = 4

  keepers = {
    name = var.name
  }
}

resource "random_id" "tls_crypt" {
  count = local.enabled ? 1 : 0

  byte_length = 256

  keepers = {
    name = var.name
  }
}

resource "tls_private_key" "ca" {
  count = local.enabled ? 1 : 0

  algorithm   = var.pki_key_algorithm
  ecdsa_curve = var.pki_ecdsa_curve
  rsa_bits    = var.pki_rsa_bits
}

resource "tls_self_signed_cert" "ca" {
  count = local.enabled ? 1 : 0

  private_key_pem       = tls_private_key.ca[0].private_key_pem
  is_ca_certificate     = true
  set_subject_key_id    = true
  validity_period_hours = var.ca_validity_days * 24
  early_renewal_hours   = var.certificate_early_renewal_days * 24

  allowed_uses = [
    "cert_signing",
    "crl_signing",
    "digital_signature",
  ]

  subject {
    common_name  = "${var.name}-openvpn-ca"
    organization = var.name
  }
}

resource "tls_private_key" "server" {
  count = local.enabled ? 1 : 0

  algorithm   = var.pki_key_algorithm
  ecdsa_curve = var.pki_ecdsa_curve
  rsa_bits    = var.pki_rsa_bits
}

resource "tls_cert_request" "server" {
  count = local.enabled ? 1 : 0

  private_key_pem = tls_private_key.server[0].private_key_pem

  subject {
    common_name  = local.server_common_name
    organization = var.name
  }
}

resource "tls_locally_signed_cert" "server" {
  count = local.enabled ? 1 : 0

  cert_request_pem      = tls_cert_request.server[0].cert_request_pem
  ca_private_key_pem    = tls_private_key.ca[0].private_key_pem
  ca_cert_pem           = tls_self_signed_cert.ca[0].cert_pem
  set_subject_key_id    = true
  validity_period_hours = var.server_certificate_validity_days * 24
  early_renewal_hours   = var.certificate_early_renewal_days * 24

  allowed_uses = concat(local.leaf_key_usages, ["server_auth"])
}

resource "tls_private_key" "client" {
  for_each = local.clients

  algorithm   = var.pki_key_algorithm
  ecdsa_curve = var.pki_ecdsa_curve
  rsa_bits    = var.pki_rsa_bits
}

resource "tls_cert_request" "client" {
  for_each = local.clients

  private_key_pem = tls_private_key.client[each.key].private_key_pem

  subject {
    common_name  = local.client_common_names[each.key]
    organization = var.name
  }
}

resource "tls_locally_signed_cert" "client" {
  for_each = local.clients

  cert_request_pem      = tls_cert_request.client[each.key].cert_request_pem
  ca_private_key_pem    = tls_private_key.ca[0].private_key_pem
  ca_cert_pem           = tls_self_signed_cert.ca[0].cert_pem
  set_subject_key_id    = true
  validity_period_hours = var.client_certificate_validity_days * 24
  early_renewal_hours   = var.certificate_early_renewal_days * 24

  allowed_uses = concat(local.leaf_key_usages, ["client_auth"])

  lifecycle {
    precondition {
      condition     = length(distinct(values(local.client_slugs))) == length(local.client_slugs)
      error_message = "Two addresses in `vpn_user_emails` normalise to the same object name. Shorten or disambiguate the local parts."
    }
  }
}

resource "scaleway_key_manager_key" "profiles" {
  count = local.enabled ? 1 : 0

  name        = "${var.name}-openvpn-profiles"
  description = "Encrypts the OpenVPN profile bucket for ${var.name}."
  region      = var.region
  project_id  = var.project_id
  usage       = "symmetric_encryption"
  algorithm   = "aes_256_gcm"
  unprotected = var.kms_key_unprotected
  tags        = local.tags
}

resource "scaleway_object_bucket" "this" {
  count = local.enabled ? 1 : 0

  name          = local.bucket_name
  region        = var.region
  project_id    = var.project_id
  force_destroy = var.bucket_force_destroy
  tags          = var.tags

  versioning {
    enabled = false
  }
}

resource "scaleway_object_bucket_server_side_encryption_configuration" "this" {
  count = local.enabled ? 1 : 0

  bucket     = scaleway_object_bucket.this[0].name
  region     = var.region
  project_id = var.project_id

  rule {
    bucket_key_enabled = true

    apply_server_side_encryption_by_default {
      kms_master_key_id = local.kms_key_uuid
      sse_algorithm     = "aws:kms"
    }
  }
}

resource "scaleway_iam_application" "server" {
  count = local.enabled ? 1 : 0

  name            = "${var.name}-openvpn-server"
  description     = "Lets the ${var.name} OpenVPN Instance read its authorization manifest."
  organization_id = var.organization_id
  tags            = local.tags
}

resource "scaleway_iam_api_key" "server" {
  count = local.enabled ? 1 : 0

  application_id     = scaleway_iam_application.server[0].id
  description        = "Object Storage credentials baked into the ${var.name} OpenVPN Instance."
  default_project_id = scaleway_object_bucket.this[0].project_id
}

resource "scaleway_iam_policy" "server" {
  count = local.enabled ? 1 : 0

  name            = "${var.name}-openvpn-server"
  description     = "Read-only Object Storage access for the ${var.name} OpenVPN Instance."
  organization_id = var.organization_id
  application_id  = scaleway_iam_application.server[0].id
  tags            = local.tags

  rule {
    project_ids          = [scaleway_object_bucket.this[0].project_id]
    permission_set_names = ["ObjectStorageObjectsRead", "KeyManagerKeyDecrypt"]
  }
}

resource "scaleway_iam_policy" "reader" {
  for_each = local.readers

  name            = local.reader_policy_names[each.key]
  description     = "Lets ${each.key} download OpenVPN profiles for ${var.name}."
  organization_id = var.organization_id
  user_id         = data.scaleway_iam_user.reader[each.key].id
  tags            = local.tags

  rule {
    project_ids          = [scaleway_object_bucket.this[0].project_id]
    permission_set_names = ["ObjectStorageObjectsRead", "KeyManagerKeyDecrypt"]
  }

  lifecycle {
    precondition {
      condition     = length(distinct(values(local.reader_policy_names))) == length(local.reader_policy_names)
      error_message = "Two addresses in `profile_reader_emails` produce the same IAM policy name. Shorten `name` or disambiguate the local parts."
    }
  }
}

resource "terraform_data" "profile_version" {
  for_each = local.clients

  triggers_replace = sha256(local.profiles[each.key])
}

resource "scaleway_object" "profile" {
  for_each = local.clients

  bucket       = scaleway_object_bucket.this[0].name
  key          = local.profile_object_keys[each.key]
  region       = var.region
  project_id   = var.project_id
  content      = sensitive(local.profiles[each.key])
  content_type = "application/x-openvpn-profile"
  visibility   = "private"

  tags = merge(var.tags, {
    user = each.value
  })

  metadata = {
    iam-user-id = data.scaleway_iam_user.vpn_user[each.key].id
  }

  depends_on = [scaleway_object_bucket_server_side_encryption_configuration.this]

  lifecycle {
    replace_triggered_by = [terraform_data.profile_version[each.key]]
  }
}

resource "terraform_data" "manifest_version" {
  count = local.enabled ? 1 : 0

  triggers_replace = sha256(local.manifest_content)
}

resource "scaleway_object" "manifest" {
  count = local.enabled ? 1 : 0

  bucket       = scaleway_object_bucket.this[0].name
  key          = local.manifest_key
  region       = var.region
  project_id   = var.project_id
  content      = local.manifest_content
  content_type = "text/plain"
  visibility   = "private"
  tags         = var.tags

  depends_on = [scaleway_object_bucket_server_side_encryption_configuration.this]

  lifecycle {
    replace_triggered_by = [terraform_data.manifest_version[0]]
  }
}

resource "scaleway_object_bucket_policy" "this" {
  count = local.enabled ? 1 : 0

  bucket     = scaleway_object_bucket.this[0].name
  region     = var.region
  project_id = var.project_id

  policy = jsonencode({
    Version   = "2023-04-17"
    Id        = "${var.name}-openvpn-profiles"
    Statement = local.bucket_policy_statements
  })

  depends_on = [
    scaleway_object.profile,
    scaleway_object.manifest,
  ]
}

resource "scaleway_instance_ip" "this" {
  count = local.enabled ? 1 : 0

  type       = "routed_ipv4"
  zone       = var.zone
  project_id = var.project_id
  tags       = local.tags
}

resource "scaleway_ipam_ip" "this" {
  count = local.enabled ? 1 : 0

  address    = var.private_ip_address
  region     = var.region
  project_id = var.project_id
  tags       = local.tags

  source {
    private_network_id = var.private_network_id
  }
}

resource "scaleway_instance_security_group" "this" {
  count = local.enabled ? 1 : 0

  name                    = "${var.name}-openvpn"
  description             = "Admits only the OpenVPN UDP listener for ${var.name}."
  zone                    = var.zone
  project_id              = var.project_id
  inbound_default_policy  = "drop"
  outbound_default_policy = "accept"
  stateful                = true
  tags                    = local.tags

  dynamic "inbound_rule" {
    for_each = var.allowed_client_cidrs

    content {
      action   = "accept"
      protocol = "UDP"
      port     = var.listen_port
      ip_range = inbound_rule.value
    }
  }
}

resource "scaleway_instance_server" "this" {
  count = local.enabled ? 1 : 0

  name              = var.name
  type              = var.instance_type
  image             = var.instance_image
  zone              = var.zone
  project_id        = var.project_id
  ip_ids            = [scaleway_instance_ip.this[0].id]
  enable_dynamic_ip = false
  security_group_id = scaleway_instance_security_group.this[0].id
  protected         = var.instance_protected
  tags              = local.tags

  root_volume {
    volume_type           = var.root_volume_type
    size_in_gb            = var.root_volume_size_in_gb
    sbs_iops              = var.root_volume_type == "sbs_volume" ? var.root_volume_iops : null
    delete_on_termination = var.root_volume_delete_on_termination
  }

  user_data = {
    cloud-init = local.cloud_init
  }

  lifecycle {
    precondition {
      condition     = can(tonumber(local.private_prefix_length))
      error_message = "IPAM did not return a usable CIDR for the reserved private address."
    }

    precondition {
      condition     = !contains(var.routed_cidrs, var.vpn_cidr)
      error_message = "`vpn_cidr` must not also appear in `routed_cidrs`; the tunnel network is not a destination behind the tunnel."
    }
  }
}

resource "scaleway_instance_private_nic" "this" {
  count = local.enabled ? 1 : 0

  server_id          = scaleway_instance_server.this[0].id
  private_network_id = var.private_network_id
  zone               = var.zone
  ipam_ip_ids        = [scaleway_ipam_ip.this[0].id]
  tags               = local.tags
}
