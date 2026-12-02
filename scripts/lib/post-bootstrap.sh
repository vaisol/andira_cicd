#!/usr/bin/env bash
# post-bootstrap.sh — shared phases after the remote bootstrap completes
# (used by bootstrap-prod.sh, bootstrap-existing.sh).
# Cluster access is SSH-tunnel only: kubeconfig points at
# https://127.0.0.1:6443 and an `ssh -L` forward provides it — the kube API
# never needs to be reachable from outside.
# Expected inputs: PUBLIC_IP, SSH_USER, SSH_KEY, KUBECONFIG path, GITHUB_TOKEN.

ssh_cmd() {
  ssh -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 "$@"
}

wait_bootstrap_done() {
  local ip="$1" user="${2:-ubuntu}"
  echo "waiting for remote bootstrap completion (up to 15 min)…"
  for i in $(seq 1 90); do
    if ssh_cmd "$user@$ip" 'sudo test -f /root/andira-bootstrap.done' 2>/dev/null; then
      echo "bootstrap complete (attempt $i)"
      return 0
    fi
    [ "$i" = "90" ] && { echo "bootstrap timed out — check /var/log/andira-bootstrap.log on the instance"; return 1; }
    sleep 10
  done
}

fetch_kubeconfig() {
  local ip="$1" user="${2:-ubuntu}" kubeconfig="$3"
  ssh_cmd "$user@$ip" "sudo sed 's/127.0.0.1/127.0.0.1/' /etc/rancher/k3s/k3s.yaml" > "$kubeconfig"
  # keep server=https://127.0.0.1:6443 — access goes through the SSH tunnel
  chmod 600 "$kubeconfig"
  export KUBECONFIG="$kubeconfig"
}

start_kube_tunnel() {
  local ip="$1" user="${2:-ubuntu}"
  if ! pgrep -f "ssh .* -L 6443:127.0.0.1:6443 $user@$ip" >/dev/null 2>&1; then
    echo "starting SSH tunnel for kube API (6443)…"
    ssh -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new -fN -L 6443:127.0.0.1:6443 "$user@$ip"
    sleep 2
  fi
  kubectl get nodes
}

register_argocd() {
  local repo_root="$1" kubeconfig="$2"
  export KUBECONFIG="$kubeconfig"
  kubectl -n argocd rollout status deployment/argocd-repo-server --timeout=120s
  if [ -z "${GITHUB_TOKEN:-}" ]; then
    echo "GITHUB_TOKEN unset — create the Argo CD repo credential manually (see docs/devsecops-setup-guide.md) and apply:"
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

✔ Bootstrap complete. Next steps (see docs/devsecops-setup-guide.md):
  1. Argo CD runs in CORE mode (no UI — operators use kubectl/argocd CLI
     through the SSH tunnel: ./scripts/kube-tunnel.sh up).
     To add the web UI later: swap core-install.yaml for install.yaml in
     terraform/remote-bootstrap.sh.tpl and re-run.
  2. ./scripts/seal-secrets.sh           (encrypt prod secrets; needs the tunnel)
  3. Cloudflare Tunnel: create a remote-managed tunnel with token -> .secrets/prod.env
     CLOUDFLARED_TOKEN, then re-run seal script; set CF ingress:
       *.DOMAIN -> http://traefik.kube-system.svc.cluster.local:80
  4. Install templates/oca-wl-build-production.yml in oca_wl (already on branch
     feat/ci-cd-workflow) + push \`production\` (first release pins the digests)
  5. Register the GitHub runner (container on this host) + repo secrets
  6. Complete docs/production-readiness-checklist.md before cutover
EOF
}
