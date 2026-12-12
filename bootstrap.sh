#!/usr/bin/env bash
# k8s-platform bootstrap: apply everything in order onto a fresh cluster.
# Prereqs: kubeconfig working; Sealed Secrets files present in the repo;
# on a REBUILD, the original sealed-secrets master key applied first
# (see docs/runbooks/full-restore.md).
set -euo pipefail
cd "$(dirname "$0")"   # all paths below are relative to the repo root

# Pin every chart deliberately. Find current versions with:
#   helm search repo <repo>/<chart> --versions | head -5
METALLB_CHART_VERSION="0.16.2"
INGRESS_CHART_VERSION="1.15.1"
LONGHORN_CHART_VERSION="1.10.5"          # re-check defaultBackupStore keys if the minor changes
CERTMANAGER_CHART_VERSION="1.21.3"       # jetstack versions start with "v"
SEALEDSECRETS_CHART_VERSION="0.41.2"     # kubeseal on the host must match its appVersion
MONITORING_CHART_VERSION="4.6.3"

for v in METALLB_CHART_VERSION INGRESS_CHART_VERSION LONGHORN_CHART_VERSION \
         CERTMANAGER_CHART_VERSION SEALEDSECRETS_CHART_VERSION MONITORING_CHART_VERSION; do
  [[ -n "${!v}" ]] || { echo "ERROR: ${v} is not set" >&2; exit 1; }
done

# Admission webhooks can refuse connections for a few seconds after their
# pods report Ready, so applies that hit a webhook are retried.
retry() {
  local attempts=10 delay=10 i
  for ((i = 1; i <= attempts; i++)); do
    "$@" && return 0
    echo "  attempt ${i}/${attempts} failed, retrying in ${delay}s..."
    sleep "${delay}"
  done
  echo "ERROR: gave up on: $*" >&2
  return 1
}

helm repo add metallb https://metallb.github.io/metallb --force-update
helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx --force-update
helm repo add longhorn https://charts.longhorn.io --force-update
helm repo add jetstack https://charts.jetstack.io --force-update
helm repo add sealed-secrets https://bitnami-labs.github.io/sealed-secrets --force-update
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
helm repo update

echo "--- 00: namespaces and labels"
kubectl apply -f infrastructure/00-namespaces/

echo "--- 01: MetalLB"
helm upgrade --install metallb metallb/metallb \
  -n metallb-system --create-namespace --version "${METALLB_CHART_VERSION}" \
  -f infrastructure/01-metallb/helm-values.yaml \
  --wait --timeout 5m
retry kubectl apply -f infrastructure/01-metallb/ipaddresspool.yaml

echo "--- 02: ingress-nginx (pinned to 192.168.100.221)"
helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
  -n ingress-nginx --create-namespace --version "${INGRESS_CHART_VERSION}" \
  -f infrastructure/02-ingress-nginx/helm-values.yaml \
  --wait --timeout 5m

echo "--- 03: Longhorn"
helm upgrade --install longhorn longhorn/longhorn \
  -n longhorn-system --create-namespace --version "${LONGHORN_CHART_VERSION}" \
  -f infrastructure/03-longhorn/helm-values.yaml \
  --wait --timeout 10m
retry kubectl apply -f infrastructure/03-longhorn/storageclasses.yaml
retry kubectl apply -f infrastructure/03-longhorn/recurringjobs.yaml

echo "--- 04: cert-manager"
helm upgrade --install cert-manager jetstack/cert-manager \
  -n cert-manager --create-namespace --version "${CERTMANAGER_CHART_VERSION}" \
  -f infrastructure/04-cert-manager/helm-values.yaml \
  --wait --timeout 5m
retry kubectl apply -f infrastructure/04-cert-manager/cluster-issuer.yaml

echo "--- 05: Sealed Secrets controller + infrastructure secrets"
helm upgrade --install sealed-secrets sealed-secrets/sealed-secrets \
  -n kube-system --version "${SEALEDSECRETS_CHART_VERSION}" \
  -f infrastructure/05-sealed-secrets/helm-values.yaml \
  --wait --timeout 5m
# Longhorn's backup target shows unavailable until this exists; it recovers
# on its own at the next poll (pollInterval 300s).
retry kubectl apply -f infrastructure/03-longhorn/longhorn-backup-credentials-sealed.yaml

echo "--- 06: monitoring"
# Grafana's chart expects this secret to exist before it starts.
retry kubectl apply -f infrastructure/06-monitoring/grafana-admin-credentials-sealed.yaml
helm upgrade --install prometheus prometheus-community/kube-prometheus-stack \
  -n monitoring --create-namespace --version "${MONITORING_CHART_VERSION}" \
  -f infrastructure/06-monitoring/helm-values.yaml \
  --wait --timeout 10m
retry kubectl apply -f infrastructure/06-monitoring/servicemonitors.yaml
retry kubectl apply -f infrastructure/06-monitoring/alert-rules-configmap.yaml

echo "--- app: tuition-app production overlay"
retry kubectl apply -k apps/tuition-app/overlays/production

echo ""
echo "Bootstrap complete. Pods not yet Running/Completed (may take a few minutes):"
kubectl get pods -A --no-headers | grep -vE 'Running|Completed' || echo "  none"
