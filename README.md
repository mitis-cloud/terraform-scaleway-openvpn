<a href="https://mitis.dev/en/open-source/#terraform">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/banner-dark.png">
    <img src="docs/assets/banner-light.png" width="100%" alt="mitis — OpenVPN split tunnel.">
  </picture>
</a>

# terraform-scaleway-openvpn

Runs a self-hosted OpenVPN Community server on a Scaleway Instance, generates the whole
PKI, and hands every named user a ready-to-import `.ovpn` profile through a private
Object Storage bucket.

It is a **split tunnel** for reaching private things: a VPC private network, a Kapsule
API endpoint pinned to an ACL, a database that only listens on RFC1918. It is not a
privacy VPN and never pretends to be one.

## Usage

```hcl
module "openvpn" {
  source  = "mitis-cloud/openvpn/scaleway"
  version = "~> 1.0"

  name               = "platform-vpn"
  private_network_id = module.vpc.private_network_ids["main"]

  routed_cidrs = [
    "10.10.0.0/20",
    "${module.kapsule.api_ip}/32",
  ]

  vpn_user_emails = [
    "ada@example.com",
    "grace@example.com",
  ]

  profile_reader_emails = ["ada@example.com"]
}
```

Onboarding and offboarding are `vpn_user_emails` edits followed by `terraform apply`.
Nothing else is a supported workflow.

## How it fits together

**Terraform is the certificate authority.** It generates an ECDSA CA, a server key pair,
one key pair per user, and a 256-byte `tls-crypt` static key. Every certificate is signed
locally by the `tls` provider. There is no Easy-RSA, no shell step and no manual key
ceremony.

**Profiles live in a bucket, not in outputs.** Each user gets one object at
`profiles/{slug}.ovpn`, self-contained with inline `<ca>`, `<cert>`, `<key>` and
`<tls-crypt>`. The bucket is private, versioning is off, and default encryption is
SSE-KMS backed by a dedicated Key Manager key. The profile bytes are never an output.

**Authorization is a manifest the server polls.** The list of currently valid certificate
common names is written to `authorization/clients.txt`. The Instance downloads only that
one object on a timer, materialises an empty file per common name in OpenVPN's
`client-config-dir`, and runs with `ccd-exclusive`, so a certificate that is not in the
manifest cannot complete a connection. Removed common names that still hold a session are
killed through OpenVPN's local management socket.

That split is the point: **membership changes touch bucket objects only.** The Instance,
its cloud-init payload and its user data are identical whether you have one user or fifty,
so adding somebody never reboots the VPN for everybody else.

**Common names carry a public key hash.** A user's common name is `{slug}-{hash}` where
the hash comes from that client's own public key. Remove a user and add them back and they
get a new key, a new hash, a new common name — and the profile they kept a copy of is no
longer in the manifest, so it is dead.

## What you get

- A reserved routed IPv4, allocated separately from the Instance so the endpoint survives
  Instance replacement.
- A security group that admits **only** the OpenVPN UDP port. There is no SSH rule, and
  no SSH key is installed.
- A reserved IPAM address on your private network, pinned onto a dedicated private NIC.
- A protected Instance on an SBS root volume with `delete_on_termination = false`.
- nftables with a default-deny `forward` chain: established and related traffic, plus the
  VPN range to `routed_cidrs`, and nothing else. Source NAT follows the selected output
  route, so private destinations see the private NIC address and public destinations see
  the public IP.
- A dedicated IAM application and API key whose only job is fetching the manifest.

## The Public Gateway default-route problem

A Public Gateway attached to a private network with `push_default_route` hands out a
default route over DHCP. On a VPN server that would replace the public default route,
black-hole the listener, and do it again on every reboot.

This module does not fight DHCP; it removes the question. A boot-time systemd unit finds
the private NIC by looking for the address reserved in IPAM, writes a netplan file that
configures that interface **statically** with `dhcp4: false` and no routes, reapplies
netplan, deletes any default route the interface managed to learn, and then verifies the
default route sits on the public interface. Every step that cannot be verified fails the
unit loudly in the journal rather than leaving a half-configured host.

OpenVPN is ordered after that unit, so it never starts on a host whose routing is wrong.

## Security properties, stated plainly

**OpenVPN 3 is a client, not a server.** The server here is OpenVPN Community 2.x with a
configuration deliberately restricted to what an OpenVPN 3 client accepts: UDP, `topology
subnet`, `tls-crypt`, `data-ciphers AES-256-GCM:AES-128-GCM`, `tls-version-min 1.2`,
`remote-cert-tls`, `verify-client-cert require`. No `tls-auth`, no static DH, no CBC, no
compression, and `duplicate-cn` is deliberately absent so one certificate means one
session.

**Every private key in this system is in your Terraform state.** The CA key, the server
key and every client key are `tls_private_key` resources. State is a credential store;
encrypt it, restrict it, and treat a state leak as a full PKI compromise requiring a
`terraform taint` of the CA and a reissue of everything.

**Profiles are bearer credentials.** A `.ovpn` file contains a usable private key. Anyone
who obtains one is that user until the manifest says otherwise. They are stored encrypted
and private, bucket versioning is off so old profiles are not downloadable after a
rotation, and reads are restricted to named IAM users — but once a file is on a laptop it
is out of your control.

**Revocation is the manifest, not a CRL.** There is no CRL and no OCSP. Removing an email
from `vpn_user_emails` deletes the profile object and drops the common name from the
manifest; the server picks that up on its next sync, which is
`manifest_sync_interval_seconds` (60 by default). That window is the honest revocation
latency. Certificate expiry, driven by `client_certificate_validity_days`, is the backstop.

**There is no SSH.** No inbound rule, no key, no bastion path. Recovery is the Scaleway
serial console or `terraform apply` — which is fine, because the Instance holds nothing
that is not reproducible from state.

**Cloud-init carries secrets.** The server key, the `tls-crypt` key and the Instance's
Object Storage credentials are written into user data at `0600`. Anyone who can read
Instance metadata through the Scaleway API can read them. No client key ever goes there.

**Bucket policies are allow-only.** Scaleway policy version `2023-04-17` denies anything a
statement does not explicitly allow, and `Deny` statements do nothing. The Instance's
application is allowed exactly `s3:GetObject` on `authorization/clients.txt`; it therefore
cannot read a single profile. Readers are allowed `s3:GetObject` under `profiles/` and
`s3:ListBucket` restricted by an `s3:prefix` condition. Every statement additionally
requires `aws:SecureTransport`, which makes the bucket TLS-only.

## Things that will bite you

**A bucket policy can lock you out.** Only the Organization Owner keeps implicit access.
If your pipeline authenticates as an IAM application, put it in `bucket_admin_principals`
before the first apply or the module loses the ability to manage its own objects.

**SSE-KMS needs Key Manager permissions.** Whoever runs `terraform apply` needs
`KeyManagerKeyEncrypt` to write objects into an SSE-KMS bucket; Object Storage permission
sets alone return access denied. Readers and the Instance are given
`KeyManagerKeyDecrypt` by this module.

**IAM permission sets are Project-wide.** Scaleway grants `ObjectStorageObjectsRead` at
Project scope; only the bucket policy narrows it to this bucket. Give the VPN its own
Project if other buckets in it hold anything a profile reader should not see.

**Protection makes destroy a two-step.** `instance_protected` and the Key Manager key
default to protected. Destroying requires an apply with `instance_protected = false`,
`kms_key_unprotected = true` and `bucket_force_destroy = true` first.

**The root volume outlives the Instance.** `root_volume_delete_on_termination` defaults to
false, so a destroy leaves a billable SBS volume behind on purpose.

**Replacing the Instance is safe; losing state is not.** The public IP, the private IPAM
booking, the bucket and the whole PKI are separate resources, so the Instance can be
replaced without reissuing anything or changing the endpoint. Lose the state and you lose
the CA: the recovery is a fresh CA, fresh profiles for everybody, and a new `.ovpn` for
every user.

**Slugs must stay distinct.** Object names are derived from the email local part with
non-alphanumerics collapsed to hyphens and truncated to 40 characters. Two addresses that
collapse to the same slug fail the plan with an explicit message.

## Using a profile

```bash
scw object bucket list                       # or any S3 client
aws --endpoint-url https://s3.fr-par.scw.cloud \
    s3api get-object --bucket "$BUCKET" --key profiles/ada-example-com.ovpn ada.ovpn

openvpn3 config-import --config ada.ovpn --persistent --name platform-vpn
openvpn3 session-start --config platform-vpn
```

Readers listing the bucket must pass the prefix, because the bucket policy only allows
`s3:ListBucket` under `profiles/`:

```bash
aws --endpoint-url https://s3.fr-par.scw.cloud s3api list-objects-v2 \
    --bucket "$BUCKET" --prefix profiles/
```

## Examples

- [complete](examples/complete) — VPN fronting a private network plus a Kapsule API `/32`,
  with two users and one profile reader.

<!-- BEGIN_TF_DOCS -->
## Requirements

| Name | Version |
|------|---------|
| terraform | >= 1.5.0 |
| random | >= 3.5, < 4.0 |
| scaleway | >= 2.81, < 3.0 |
| tls | >= 4.0, < 5.0 |

## Providers

| Name | Version |
|------|---------|
| random | >= 3.5, < 4.0 |
| scaleway | >= 2.81, < 3.0 |
| terraform | n/a |
| tls | >= 4.0, < 5.0 |

## Resources

| Name | Type |
|------|------|
| [random_id.bucket_suffix](https://registry.terraform.io/providers/hashicorp/random/latest/docs/resources/id) | resource |
| [random_id.tls_crypt](https://registry.terraform.io/providers/hashicorp/random/latest/docs/resources/id) | resource |
| [scaleway_iam_api_key.server](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/resources/iam_api_key) | resource |
| [scaleway_iam_application.server](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/resources/iam_application) | resource |
| [scaleway_iam_policy.reader](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/resources/iam_policy) | resource |
| [scaleway_iam_policy.server](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/resources/iam_policy) | resource |
| [scaleway_instance_ip.this](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/resources/instance_ip) | resource |
| [scaleway_instance_private_nic.this](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/resources/instance_private_nic) | resource |
| [scaleway_instance_security_group.this](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/resources/instance_security_group) | resource |
| [scaleway_instance_server.this](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/resources/instance_server) | resource |
| [scaleway_ipam_ip.this](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/resources/ipam_ip) | resource |
| [scaleway_key_manager_key.profiles](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/resources/key_manager_key) | resource |
| [scaleway_object.manifest](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/resources/object) | resource |
| [scaleway_object.profile](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/resources/object) | resource |
| [scaleway_object_bucket.this](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/resources/object_bucket) | resource |
| [scaleway_object_bucket_policy.this](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/resources/object_bucket_policy) | resource |
| [scaleway_object_bucket_server_side_encryption_configuration.this](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/resources/object_bucket_server_side_encryption_configuration) | resource |
| [terraform_data.manifest_version](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.profile_version](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [tls_cert_request.client](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/cert_request) | resource |
| [tls_cert_request.server](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/cert_request) | resource |
| [tls_locally_signed_cert.client](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/locally_signed_cert) | resource |
| [tls_locally_signed_cert.server](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/locally_signed_cert) | resource |
| [tls_private_key.ca](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/private_key) | resource |
| [tls_private_key.client](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/private_key) | resource |
| [tls_private_key.server](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/private_key) | resource |
| [tls_self_signed_cert.ca](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/self_signed_cert) | resource |
| [scaleway_iam_user.reader](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/data-sources/iam_user) | data source |
| [scaleway_iam_user.vpn_user](https://registry.terraform.io/providers/scaleway/scaleway/latest/docs/data-sources/iam_user) | data source |

## Inputs

| Name | Description | Type | Default | Required |
|------|-------------|------|---------|:--------:|
| name | Short name used for every resource, for the derived bucket name and as the server certificate common name. Must be a DNS label because it becomes part of an Object Storage bucket name. | `string` | n/a | yes |
| private\_network\_id | Composite ID of the private network the VPN server attaches to. The reserved private address is booked from this network's IPAM pool, which also fixes the prefix length used to configure the private NIC. | `string` | n/a | yes |
| routed\_cidrs | Destinations pushed to clients and permitted through the firewall.<br/><br/>This module is split tunnel only: the server never pushes a default route and<br/>never pushes DNS, so anything absent from this list keeps using the client's own<br/>connection. Typical entries are the private network prefix and the `/32` of a<br/>Kapsule public API endpoint that has an ACL pinned to this server's public IP.<br/><br/>`0.0.0.0/0` is rejected. Redirecting the default gateway would turn every laptop's<br/>entire traffic into this Instance's problem, which is exactly what split tunnel<br/>avoids. | `list(string)` | n/a | yes |
| vpn\_user\_emails | Scaleway IAM user email addresses that get a client certificate and a profile.<br/><br/>Addresses are lowercased and trimmed before use. Each one is resolved through<br/>`data.scaleway_iam_user`, so an address that does not belong to an IAM user of the<br/>Organization fails the plan instead of silently minting a credential.<br/><br/>Membership lives entirely in Object Storage: adding or removing an address rewrites<br/>bucket objects and the authorization manifest, and never touches the Instance or<br/>its cloud-init payload. | `list(string)` | n/a | yes |
| admin\_ssh\_cidrs | Source ranges permitted to reach SSH on this Instance.<br/><br/>Intended for **private** ranges only, reached over an existing VPN. SSH is not the<br/>control plane here — membership is an OpenTofu apply — but a host with no way in is<br/>undiagnosable when cloud-init or the route guard fails, and "use the serial console"<br/>is not a workable answer during an outage.<br/><br/>Leave empty to drop SSH entirely. Never put a public range here: the firewall is the<br/>only thing standing between this host and the internet. | `list(string)` | `[]` | no |
| allowed\_client\_cidrs | Source CIDRs allowed to reach the OpenVPN UDP port. Defaults to the whole internet because roaming clients have no fixed address; narrow it when every client egresses from known networks. | `list(string)` | <pre>[<br/>  "0.0.0.0/0"<br/>]</pre> | no |
| bucket\_admin\_principals | Extra principals granted full access in the bucket policy, written as<br/>`user_id:{uuid}` or `application_id:{uuid}`.<br/><br/>Bucket policies are allow-only: anything the policy does not name is denied, and the<br/>Organization Owner is the sole implicit exception. If the credentials running this<br/>module belong to an IAM application rather than the Owner, list that application here<br/>or the first apply will lock the module out of its own bucket. | `list(string)` | `[]` | no |
| bucket\_force\_destroy | Allow `terraform destroy` to delete the bucket together with every profile it still holds. | `bool` | `false` | no |
| bucket\_name | Explicit name for the profile bucket. Bucket names are unique per region, so leaving this null derives `{name}-openvpn-{random}` with a random suffix that is stable for the life of the state. | `string` | `null` | no |
| ca\_validity\_days | Lifetime of the self-signed CA certificate. Rotating it invalidates every issued certificate at once, so it is deliberately long. | `number` | `3650` | no |
| certificate\_early\_renewal\_days | How long before expiry a certificate is treated as needing renewal, so an apply inside that window reissues it instead of waiting for an outage. | `number` | `30` | no |
| client\_certificate\_validity\_days | Lifetime of each client certificate. There is no CRL: expiry and the authorization manifest are the only revocation mechanisms, so a shorter lifetime is a real safety net. | `number` | `365` | no |
| create | Whether to create any resources. When false the module creates nothing and every output is null or empty. | `bool` | `true` | no |
| instance\_image | Marketplace image label or local image UUID. `ubuntu_resolute` is Ubuntu 26.04 LTS, the current LTS label in the Scaleway Marketplace. The cloud-init payload assumes an Ubuntu image that uses netplan and ships OpenVPN 2.6 or newer. | `string` | `"ubuntu_resolute"` | no |
| instance\_protected | Enable Scaleway's Instance deletion protection. A protected Instance cannot be deleted until the flag is cleared, so `terraform destroy` requires an apply with this set to false first. | `bool` | `true` | no |
| instance\_type | Instance commercial type. PLAY2-PICO is the cheapest offer that supports Block Storage root volumes and comfortably saturates a 100 Mbit/s tunnel. | `string` | `"PLAY2-PICO"` | no |
| kms\_key\_unprotected | Clear Key Manager deletion protection on the bucket encryption key. The key is protected by default, which also means `terraform destroy` fails until this is set to true and applied. | `bool` | `false` | no |
| listen\_port | UDP port OpenVPN listens on. This is the only port the security group admits. | `number` | `1194` | no |
| manifest\_sync\_interval\_seconds | How often the Instance re-reads the authorization manifest. This is the upper bound on how long a revoked client keeps a usable session, since a removed common name is disconnected on the next successful sync. | `number` | `60` | no |
| nic\_wait\_seconds | How long the boot-time route guard waits for the public and private NICs to settle before giving up and failing the unit. The private NIC is hot-plugged after the Instance exists, so the first boot needs more patience than later ones. | `number` | `300` | no |
| organization\_id | Scaleway Organization ID used for the IAM application, IAM policies and the IAM user lookups. Defaults to the provider's Organization when null. | `string` | `null` | no |
| pki\_ecdsa\_curve | Curve used when `pki_key_algorithm` is ECDSA. | `string` | `"P256"` | no |
| pki\_key\_algorithm | Key algorithm for the CA, the server and every client. ECDSA keys are smaller and faster and are supported by every OpenVPN 3 client; RSA exists for policies that still mandate it. | `string` | `"ECDSA"` | no |
| pki\_rsa\_bits | Modulus size used when `pki_key_algorithm` is RSA. | `number` | `3072` | no |
| private\_ip\_address | Request a specific address from the private network's IPAM pool instead of letting IPAM choose. Scaleway does not guarantee a requested address is still free, so leaving this null is safer. | `string` | `null` | no |
| profile\_reader\_emails | Scaleway IAM user email addresses allowed to download profiles from the bucket.<br/><br/>Each address gets an IAM policy granting `ObjectStorageObjectsRead` and<br/>`KeyManagerKeyDecrypt` in the Project, narrowed by the bucket policy to listing and<br/>reading the `profiles/` prefix of this bucket only. Readers still need a personal<br/>API key to talk to the S3 endpoint.<br/><br/>Leave empty when profiles are distributed by whoever runs the apply. | `list(string)` | `[]` | no |
| project\_id | Scaleway Project ID. Defaults to the provider's project when null. Object Storage is scoped per Project, so this must match the Project the readers' API keys belong to. | `string` | `null` | no |
| region | Region for the regional resources: the private IPAM booking, the Object Storage bucket and the Key Manager key. Defaults to the provider's region when null. | `string` | `null` | no |
| root\_volume\_delete\_on\_termination | Delete the root volume when the Instance is destroyed. Defaults to false so that an accidental `terraform destroy` leaves the disk behind; the orphaned volume then keeps billing until it is removed by hand. | `bool` | `false` | no |
| root\_volume\_iops | Provisioned IOPS for an `sbs_volume` root volume. Null leaves Scaleway's default (5000). Ignored for `l_ssd`. | `number` | `null` | no |
| root\_volume\_size\_in\_gb | Root volume size in GB. | `number` | `20` | no |
| root\_volume\_type | Root volume type. `sbs_volume` is Scaleway Block Storage, which survives the Instance and can be snapshotted; `l_ssd` is local storage that dies with the hypervisor. | `string` | `"sbs_volume"` | no |
| server\_certificate\_validity\_days | Lifetime of the server certificate. Terraform renews it on the apply after it expires, not before, so keep it well inside `ca_validity_days`. | `number` | `1825` | no |
| tags | Tags applied to every taggable resource. Rendered as `key=value` strings, since Scaleway tags are a list rather than a map. | `map(string)` | `{}` | no |
| vpn\_cidr | IPv4 range handed out to VPN clients. It must not overlap anything in `routed_cidrs` or any network a client uses at home. | `string` | `"10.80.0.0/24"` | no |
| zone | Availability zone for the zonal resources: the flexible IP, the security group, the Instance and its private NIC. Must be a zone of `region`. Defaults to the provider's zone when null. | `string` | `null` | no |

## Outputs

| Name | Description |
|------|-------------|
| bucket\_name | Name of the private Object Storage bucket holding the profiles and the authorization manifest. |
| client\_common\_names | Map of VPN user email to the certificate common name currently authorized for them. The trailing hash is derived from the client public key, so removing and re-adding a user produces a different name and retires the old profile. |
| endpoint | `address:port` clients connect to over UDP. Identical to the `remote` line baked into every profile. |
| private\_ip | Address reserved in the private network's IPAM pool and pinned onto the Instance's private NIC. |
| profile\_object\_keys | Map of VPN user email to the object key of that user's `.ovpn` profile inside `bucket_name`. The profiles themselves are never exposed as outputs. |
| public\_ip | Reserved routed IPv4 of the VPN server. It is allocated separately from the Instance, so it survives Instance replacement. |
| public\_ip\_cidr | Public IPv4 as a /32, ready to drop into an allowlist such as a Kapsule ACL so tunnelled traffic can reach the cluster API. |
<!-- END_TF_DOCS -->

## License

Apache 2.0. See [LICENSE](LICENSE).
