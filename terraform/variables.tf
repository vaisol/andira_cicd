variable "region" {
  description = "OCI region for the production instance (prod is in Brazil)"
  type        = string
  default     = "sa-saopaulo-1"
}

variable "availability_domain" {
  description = "Availability domain. Empty = first AD of the region (recommended)."
  type        = string
  default     = ""
}

variable "tenancy_ocid" {
  description = "OCI tenancy OCID (identifier, not a secret)"
  type        = string
}

variable "compartment_ocid" {
  description = "Compartment for the instance/VCN. Defaults to the tenancy (root)."
  type        = string
  default     = ""
}

variable "oci_auth" {
  description = "OCI provider auth: InstancePrincipal (this host) or APIKey (config file)"
  type        = string
  default     = "InstancePrincipal"

  validation {
    condition     = contains(["InstancePrincipal", "APIKey"], var.oci_auth)
    error_message = "oci_auth must be InstancePrincipal or APIKey."
  }
}

variable "staging_cidr" {
  description = "CIDR allowed to reach SSH (22) and the k3s API (6443). Empty disables both ingress rules."
  type        = string
  default     = ""
}

variable "ssh_public_key" {
  description = "Public SSH key injected into the instance (one per line ok)"
  type        = string
}

variable "k3s_token" {
  description = "K3s cluster join token. Generate with: openssl rand -hex 24. Required."
  type        = string
}

variable "domain_name" {
  description = "Public domain served via Cloudflare Tunnel (tenants are <slug>.<domain>)"
  type        = string
  default     = "oca.example.com"
}

variable "instance_shape" {
  description = "OCI compute shape"
  type        = string
  default     = "VM.Standard.E3.Flex"
}

variable "ocpus" {
  description = "OCPUs for the flex shape"
  type        = number
  default     = 2
}

variable "memory_in_gbs" {
  description = "Memory (GB) for the flex shape"
  type        = number
  default     = 16
}

variable "boot_volume_size_in_gbs" {
  description = "Boot volume size (GB)"
  type        = number
  default     = 100
}

variable "vcn_cidr" {
  description = "CIDR block for the prod VCN"
  type        = string
  default     = "10.0.0.0/24"
}
