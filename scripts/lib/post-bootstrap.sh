#!/usr/bin/env bash
# post-bootstrap.sh — shared phases after the remote bootstrap completes
# (used by both bootstrap-prod.sh and bootstrap-existing.sh).
# Expected inputs: PUBLIC_IP, SSH_USER, KUBECONFIG path, GITHUB_TOKEN (optional).

wait_bootstrap_done() {
  local ip="$1" user="${2:-ubuntu}"
  echo "waiting for remote bootstrap completion (up to 15 min)…"
  for i in $(seq 1 90); do
    if ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 "$user@$ip" \
         'sudo test -f /root/argocd-initial-admin-password.txt' 2>/dev/null; then
      echo "bootstrap complete (attempt $i)"
      return 0
    fi
    [ "$i" = "90" ] && { echo "bootstrap timed out — check /var/log/andira-bootstrap.log on the instance"; return 1; }
    sleep 10
  done
}

fetch_kubeconfig() {
  local ip="$1" user="${2:-ubuntu}" kubeconfig="$3"
  ssh "$user@$ip" "sudo sed 's/127.0.0.1/$ip/' /etc/rancher/k3s/k3s.yaml" > "$kubeconfig"
  chmod 600 "$kubeconfig"
  export KUBECONFIG="$kubeconfig"
  kubectl get nodes
}

register_argocd() {
  local repo_root="$1" kubeconfig="$2"
  export KUBECONFIG="$kubeconfig"
  kubectl -n argocd rollout status deployment/argocd-server --timeout=120s
  if [ -z "${GITHUB_TOKEN:-}" ]; then
    echo "GITHUB_TOKEN unset — create the Argo CD repo credential manually (see docs/deployment-guide.md) and apply:"
    echo "  kubectl apply -f $repo_root/gitops/bootstrap/root-app.yaml"
    return 0
  fi
  kubectl -n argocd create secret generic andira-repo-creds \
    --from-literal=url=https://github.com/vaisol/andira_cicd \
    --from-literal=username=x-access-token \
    --from-literal=password="$GITHUB_TOKEN" \
    --from-literal=type=git \
    --dry-run=client -o yaml | kubectl -n argocd apply -f -
  kubectl -n argocd label secret andira-repo-creds argocd.argoproj.io/secret-type=repository --overwrite
  kubectl apply -f "$repo_root/gitops/bootstrap/root-app.yaml"
  kubectl -n argocd get application root
}

print_next_steps() {
  local ip="$1"
  cat <<EOF

✔ Bootstrap complete. Next steps:
  1. Argo CD UI password: ssh ubuntu@$ip 'sudo cat /root/argocd-initial-admin-password.txt'
  2. ./scripts/seal-secrets.sh           (encrypt prod secrets)
  3. Cloudflare Tunnel: create a remote-managed tunnel with token -> .secrets/prod.env
     CLOUDFLARED_TOKEN, then re-run seal script; set CF ingress:
       *.DOMAIN -> http://traefik.kube-system.svc.cluster.local:80
  4. Install templates/oca-wl-build-production.yml in oca_wl + push \`production\`
     (first release populates the pinned digests)
  5. Complete docs/production-readiness-checklist.md before cutover
EOF
}
