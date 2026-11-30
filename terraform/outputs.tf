output "instance_id" {
  description = "OCI instance OCID"
  value       = oci_core_instance.andira_prod.id
}

output "public_ip" {
  description = "Public IP of the prod instance (SSH management only)"
  value       = oci_core_instance.andira_prod.public_ip
}

output "private_ip" {
  description = "Private IP of the prod instance"
  value       = oci_core_instance.andira_prod.private_ip
}

output "ssh_command" {
  description = "SSH command to reach the instance"
  value       = "ssh ubuntu@${oci_core_instance.andira_prod.public_ip}"
}

output "next_steps" {
  description = "Post-bootstrap steps"
  value = [
    "kubectl kubeconfig: scp ubuntu@${oci_core_instance.andira_prod.public_ip}:/etc/rancher/k3s/k3s.yaml (then fix server: URL)",
    "Argo CD initial password: ssh ubuntu@${oci_core_instance.andira_prod.public_ip} 'sudo cat /root/argocd-initial-admin-password.txt'",
    "Run scripts/bootstrap-prod.sh post-install phase to register this repo and apply the root Application",
    "Run scripts/seal-secrets.sh to encrypt production secrets",
    "Configure Cloudflare Tunnel ingress: *.${var.domain_name} -> http://traefik.kube-system.svc.cluster.local:80",
  ]
}
