# Terraform — Andira prod instance bootstrap

Provisions the dedicated OCI production instance and its network, then runs
`cloud-init.yaml` which installs the k3s cluster, Argo CD, Argo Rollouts and
Sealed Secrets. Everything after that is GitOps (Argo CD reconciles this repo).

## Prerequisites (staging host)

- `terraform` or `opentofu` (not installed on this host yet — install with the
  user's approval; any version >= 1.5 works).
- OCI auth: this staging host is itself an OCI instance (`auth_type =
  instance_principal` in `~/.oci/config`), so the provider authenticates as
  `InstancePrincipal` by default. The instance principal's dynamic group must
  have policies allowing `manage compute` in the target compartment. If not,
  create an API key instead and set `oci_auth = "APIKey"`.
- An SSH public key for the new instance, and the staging host's public egress
  IP (CIDR /32) for `staging_cidr` (SSH + kube API 6443 ingress are limited to it).

## Apply

```bash
cp terraform.tfvars.example terraform.tfvars   # fill real values (gitignored)
export TF_VAR_k3s_token="$(openssl rand -hex 24)"   # or set k3s_token in tfvars
cd terraform && terraform init && terraform plan && terraform apply
```

`terraform apply` creates/updates:
- VCN `10.0.0.0/24` + internet gateway + default route
- Security list: ingress SSH 22 / kube API 6443 from `staging_cidr` only;
  egress allowlist 443/80/53/123 + ICMP (see `policies/egress-allowlist.md`
  for the in-cluster per-domain layer)
- `VM.Standard.E3.Flex` (2 OCPU / 16 GB) Ubuntu 24.04 instance, 100 GB boot
  volume, public IP, cloud-init bootstrap of the cluster controllers

After apply, continue with `scripts/bootstrap-prod.sh` (fetch kubeconfig,
register this GitHub repo in Argo CD, apply the root Application) and
`scripts/seal-secrets.sh` (encrypt prod secrets).

## Destroy / rebuild

The instance is disposable by design: all application state lives in git
(GitOps) plus the Postgres PVC and object-storage backups. `terraform destroy`
tears down the VCN and instance; re-applying rebuilds everything and Argo CD
re-syncs the apps from `gitops/` (restore Postgres from backup — see
`docs/rollback-runbook.md`).
