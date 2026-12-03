#!/bin/bash
# ───────────────────────────────────────────────────────────────────────
# Andira prod bootstrap — single source of truth for BOTH paths:
#   • new instance:  rendered by Terraform as user-data (__K3S_TOKEN__
#     substituted by terraform/main.tf)
#   • existing instance: rendered by scripts/bootstrap-existing.sh and run
#     over SSH with sudo.
# Idempotent re-run safe: k3s/argocd/rollouts/sealed-secrets installs are
# pinned and kubectl apply is idempotent. Full log:
#   /var/log/andira-bootstrap.log  (new instance, user-data path)
#   /tmp/andira-bootstrap.log      (existing-instance path)
# ───────────────────────────────────────────────────────────────────────
set -euo pipefail

# ── preflight: egress must reach GitHub over 443 ───────────────────────
curl -sf -m 10 -o /dev/null https://github.com || {
  echo "[bootstrap] EGRESS BLOCKED: cannot reach github.com:443 —"
  echo "             fix the security list egress rules (TCP 80/443, UDP 53/123) and re-run"
  exit 1
}

LOG=/tmp/andira-bootstrap.log
exec > >(tee -a "$LOG") 2>&1

echo "[bootstrap] start $(date -u +%FT%TZ)"

# ── base packages + sysctl ─────────────────────────────────────────────
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q curl ca-certificates gnupg jq

cat > /etc/sysctl.d/99-andira.conf <<'EOF'
vm.max_map_count=262144
EOF
sysctl --system >/dev/null || true

# ── k3s (single node; servicelb disabled — cloudflared reaches Traefik
#    via its ClusterIP, no node ports are exposed) ──────────────────────
if [ ! -x /usr/local/bin/k3s ]; then
  echo "[bootstrap] installing k3s v1.37.2+k3s1"
  curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION=v1.37.2+k3s1 sh -s - server \
    --disable servicelb \
    --write-kubeconfig-mode 0600 \
    --kubelet-arg seccomp-default=true \
    --token "__K3S_TOKEN__"
fi
ln -sf /usr/local/bin/k3s /usr/local/bin/kubectl

# ── private registry mirror — Zot runs in-cluster (gitops/addons/zot.yaml,
#    hostNetwork on :5000, reachable only in-cluster + via SSH tunnel).
#    Image refs use zot.addons.svc.cluster.local:5000; containerd pulls them
#    from the node's own Zot over plain HTTP on loopback. ────────────────
if ! grep -q "zot.addons.svc.cluster.local" /etc/rancher/k3s/registries.yaml 2>/dev/null; then
  mkdir -p /etc/rancher/k3s
  cat > /etc/rancher/k3s/registries.yaml <<'EOF'
mirrors:
  "zot.addons.svc.cluster.local:5000":
    endpoint:
      - "http://127.0.0.1:5000"
EOF
  echo "[bootstrap] registries.yaml written — restarting k3s"
  systemctl restart k3s
fi

# ── wait for the cluster API ───────────────────────────────────────────
for i in $(seq 1 60); do
  if kubectl get --raw=/healthz >/dev/null 2>&1; then break; fi
  sleep 5
done
kubectl get --raw=/healthz
kubectl get nodes

# ── kubeseal (for encrypting secrets on the staging host) ──────────────
if [ ! -x /usr/local/bin/kubeseal ]; then
  case "$(uname -m)" in
    aarch64|arm64) ASSET=kubeseal-0.41.2-linux-arm64.tar.gz ;;
    *)             ASSET=kubeseal-0.41.2-linux-amd64.tar.gz ;;
  esac
  cd /tmp
  curl -sfLO "https://github.com/bitnami-labs/sealed-secrets/releases/download/v0.41.2/$ASSET"
  tar xzf "$ASSET" kubeseal
  install -m 0755 kubeseal /usr/local/bin/kubeseal
  rm -f kubeseal "$ASSET"
fi

# ── Argo CD (v3.6.3, CORE install — lightest footprint: no UI server, no
#    dex, no redis; operators drive it with kubectl/argocd CLI from the
#    staging host. Swap core-install.yaml -> install.yaml to add the UI.) ──
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
kubectl apply --server-side --force-conflicts -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.3/manifests/core-install.yaml

# core-install ships no AppProject; without `default` every app stays Unknown.
# Scoped to the single GitOps repo + in-cluster destination: a compromised or
# careless merge must not be able to deploy arbitrary cluster-scoped kinds
# (no '*' whitelist — that is cluster-admin via GitOps).
kubectl -n argocd apply -f - <<'EOF'
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: default
  namespace: argocd
spec:
  sourceRepos:
    - https://github.com/vaisol/andira_cicd
  destinations:
    - namespace: '*'
      server: https://kubernetes.default.svc
  clusterResourceWhitelist:
    - group: ''
      kind: Namespace
    - group: argoproj.io
      kind: Rollout
    - group: argoproj.io
      kind: AnalysisTemplate
    - group: argoproj.io
      kind: AnalysisRun
    - group: networking.k8s.io
      kind: Ingress
    - group: networking.k8s.io
      kind: NetworkPolicy
EOF
kubectl -n argocd rollout status deployment/argocd-repo-server --timeout=300s
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=300s

# ── Argo Rollouts controller (v1.10.2) ─────────────────────────────────
kubectl create namespace argo-rollouts --dry-run=client -o yaml | kubectl apply -f -
kubectl apply --server-side --force-conflicts -n argo-rollouts -f https://raw.githubusercontent.com/argoproj/argo-rollouts/v1.10.2/manifests/install.yaml
# upstream install.yaml tags the controller image :latest — pin it
kubectl -n argo-rollouts set image deployment/argo-rollouts argo-rollouts=quay.io/argoproj/argo-rollouts:v1.10.2
kubectl -n argo-rollouts rollout status deployment/argo-rollouts --timeout=120s

# ── Sealed Secrets controller (v0.41.2) ────────────────────────────────
kubectl apply --server-side --force-conflicts -f https://github.com/bitnami-labs/sealed-secrets/releases/download/v0.41.2/controller.yaml
kubectl -n kube-system rollout status deployment/sealed-secrets-controller --timeout=120s

# ── completion marker (post-bootstrap scripts wait for this) ───────────
touch /root/andira-bootstrap.done
chmod 600 /root/andira-bootstrap.done

echo "[bootstrap] DONE — Argo CD (core) ready; see /root/andira-bootstrap.done"
kubectl get pods -A
