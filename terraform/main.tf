# ───────────────────────────────────────────────────────────────────────
# Andira prod instance — OCI bootstrap for the Blue-Green k3s cluster.
# Network posture: NO public ingress except SSH (22) + kube API (6443) from
# the staging CIDR. All application traffic arrives via the outbound-only
# Cloudflare Tunnel. Egress is allowlisted to 80/443/53/123 + ICMP.
# ───────────────────────────────────────────────────────────────────────

terraform {
  required_version = ">= 1.5"
  required_providers {
    oci = {
      source  = "oracle/oci"
      version = "~> 6.0"
    }
  }
}

provider "oci" {
  auth   = var.oci_auth
  region = var.region
}

locals {
  compartment_ocid = var.compartment_ocid != "" ? var.compartment_ocid : var.tenancy_ocid
}

# ── Lookups ─────────────────────────────────────────────────────────────
data "oci_identity_availability_domains" "ads" {
  compartment_id = local.compartment_ocid
}

data "oci_core_images" "ubuntu_24_04" {
  compartment_id           = local.compartment_ocid
  operating_system         = "Canonical Ubuntu"
  operating_system_version = "24.04"
  shape                    = var.instance_shape
  sort_by                  = "TIMECREATED"
  sort_order               = "DESC"
}

# ── Network ─────────────────────────────────────────────────────────────
resource "oci_core_vcn" "andira_vcn" {
  compartment_id = local.compartment_ocid
  cidr_blocks    = [var.vcn_cidr]
  display_name   = "andira-prod-vcn"
  dns_label      = "andiracicd"
}

resource "oci_core_internet_gateway" "andira_igw" {
  compartment_id = local.compartment_ocid
  vcn_id         = oci_core_vcn.andira_vcn.id
  display_name   = "andira-prod-igw"
}

resource "oci_core_default_route_table" "andira_rt" {
  manage_default_resource_id = oci_core_vcn.andira_vcn.default_route_table_id

  route_rules {
    destination       = "0.0.0.0/0"
    destination_type  = "CIDR_BLOCK"
    network_entity_id = oci_core_internet_gateway.andira_igw.id
  }
}

resource "oci_core_security_list" "andira_sl" {
  compartment_id = local.compartment_ocid
  vcn_id         = oci_core_vcn.andira_vcn.id
  display_name   = "andira-prod-sl"

  dynamic "ingress_security_rules" {
    for_each = var.staging_cidr != "" ? [1] : []
    content {
      protocol    = "6"
      source      = var.staging_cidr
      source_type = "CIDR_BLOCK"
      description = "SSH (22) from staging host"

      tcp_options {
        min = 22
        max = 22
      }
    }
  }

  dynamic "ingress_security_rules" {
    for_each = var.staging_cidr != "" ? [1] : []
    content {
      protocol    = "6"
      source      = var.staging_cidr
      source_type = "CIDR_BLOCK"
      description = "k3s API (6443) from staging host"

      tcp_options {
        min = 6443
        max = 6443
      }
    }
  }

  # Egress allowlist — HTTPS/TCP-80 (Cloudflare Tunnel, apt,
  # app endpoints), DNS, NTP, ICMP. Per-domain egress policy for app/AI
  # traffic is enforced in-cluster (see policies/egress-allowlist.md).
  egress_security_rules {
    protocol    = "6"
    destination = "0.0.0.0/0"
    description = "HTTPS out (tunnel, app endpoints)"

    tcp_options {
      min = 443
      max = 443
    }
  }

  egress_security_rules {
    protocol    = "6"
    destination = "0.0.0.0/0"
    description = "HTTP out (apt mirrors, redirects)"

    tcp_options {
      min = 80
      max = 80
    }
  }

  egress_security_rules {
    protocol    = "17"
    destination = "0.0.0.0/0"
    description = "DNS over UDP"

    udp_options {
      min = 53
      max = 53
    }
  }

  egress_security_rules {
    protocol    = "6"
    destination = "0.0.0.0/0"
    description = "DNS over TCP"

    tcp_options {
      min = 53
      max = 53
    }
  }

  egress_security_rules {
    protocol    = "17"
    destination = "0.0.0.0/0"
    description = "NTP"

    udp_options {
      min = 123
      max = 123
    }
  }

  egress_security_rules {
    protocol    = "1"
    destination = "0.0.0.0/0"
    description = "ICMP"

    icmp_options {
      type = 3
      code = 4
    }
  }
}

resource "oci_core_subnet" "andira_subnet" {
  cidr_block                 = var.vcn_cidr
  compartment_id             = local.compartment_ocid
  vcn_id                     = oci_core_vcn.andira_vcn.id
  display_name               = "andira-prod-subnet"
  dns_label                  = "andiraprod"
  route_table_id             = oci_core_default_route_table.andira_rt.id
  security_list_ids          = [oci_core_security_list.andira_sl.id]
  prohibit_public_ip_on_vnic = false
}

# ── Compute ─────────────────────────────────────────────────────────────
resource "oci_core_instance" "andira_prod" {
  availability_domain  = var.availability_domain != "" ? var.availability_domain : data.oci_identity_availability_domains.ads.availability_domains[0].name
  compartment_id       = local.compartment_ocid
  display_name         = "andira-prod"
  shape                = var.instance_shape
  preserve_boot_volume = true

  shape_config {
    ocpus         = var.ocpus
    memory_in_gbs = var.memory_in_gbs
  }

  source_details {
    source_type             = "image"
    image_id                = data.oci_core_images.ubuntu_24_04.images[0].id
    boot_volume_size_in_gbs = var.boot_volume_size_in_gbs
  }

  create_vnic_details {
    subnet_id        = oci_core_subnet.andira_subnet.id
    assign_public_ip = true
  }

  metadata = {
    ssh_authorized_keys = var.ssh_public_key
    user_data = base64encode(replace(
      file("${path.module}/remote-bootstrap.sh.tpl"),
      "__K3S_TOKEN__", var.k3s_token
    ))
  }
}
