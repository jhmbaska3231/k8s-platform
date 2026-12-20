#!/usr/bin/env bash
# k8s-platform bootstrap: apply everything in order onto a fresh cluster.
# Prereqs: kubeconfig working, Sealed Secrets files present in the repo,
# and the sealing key pair (tls.crt + tls.key) in SEALED_KEY_DIR, kept OFF
# the repo. The same key pair is loaded on every build and rebuild, so the
# SealedSecrets committed here always decrypt.
set -euo pipefail
cd "$(dirname "$0")"   # all paths below are relative to the repo root

# Pin every chart deliberately. Find current versions with:
#   helm search repo <repo>/<chart> --versions | head -5
METALLB_CHART_VERSION="0.16.2"
TRAEFIK_CHART_VERSION="43.3.1"         # Helm only installs CRDs on first install; on upgrades apply them first (see chart release notes)
LONGHORN_CHART_VERSION="1.13.0"        # re-check defaultBackupStore keys if the minor changes
CERTMANAGER_CHART_VERSION="v1.21.3"    # jetstack versions start with "v"
SEALEDSECRETS_CHART_VERSION="2.22.0"   # kubeseal on the host must match its appVersion
MONITORING_CHART_VERSION="96.2.1"
CNPG_CHART_VERSION="0.30.0"            # appVersion = operator 1.31.0 (supports K8s 1.35-1.37)
BARMAN_PLUGIN_CHART_VERSION="0.9.0"    # appVersion = plugin v0.16.0 (needs operator >= 1.30 + cert-manager)

for v in METALLB_CHART_VERSION TRAEFIK_CHART_VERSION LONGHORN_CHART_VERSION \
         CERTMANAGER_CHART_VERSION SEALEDSECRETS_CHART_VERSION MONITORING_CHART_VERSION \
         CNPG_CHART_VERSION BARMAN_PLUGIN_CHART_VERSION; do
  [[ -n "${!v}" ]] || { echo "ERROR: ${v} is not set" >&2; exit 1; }
done


# Fail fast, before anything is installed, if the sealing key pair is missing.
SEALED_KEY_DIR="${SEALED_KEY_DIR:-$HOME/.secrets/sealed-secrets}"
for f in tls.crt tls.key; do
  [[ -f "${SEALED_KEY_DIR}/${f}" ]] || {
    echo "ERROR: ${SEALED_KEY_DIR}/${f} not found (sealing key pair)" >&2
    exit 1
  }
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
helm repo add traefik https://traefik.github.io/charts --force-update
helm repo add longhorn https://charts.longhorn.io --force-update
helm repo add jetstack https://charts.jetstack.io --force-update
helm repo add sealed-secrets https://bitnami.github.io/sealed-secrets --force-update
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
helm repo add cnpg https://cloudnative-pg.github.io/charts --force-update
helm repo update

echo "--- 00: namespaces and labels"
kubectl apply -f infrastructure/00-namespaces/

echo "--- 01: MetalLB"
helm upgrade --install metallb metallb/metallb \
  -n metallb-system --create-namespace --version "${METALLB_CHART_VERSION}" \
  -f infrastructure/01-metallb/helm-values.yaml \
  --wait --timeout 5m
retry kubectl apply -f infrastructure/01-metallb/ipaddresspool.yaml

echo "--- 02: Traefik ingress controller (pinned to 192.168.100.221)"
helm upgrade --install traefik traefik/traefik \
  -n traefik --create-namespace --version "${TRAEFIK_CHART_VERSION}" \
  -f infrastructure/02-traefik/helm-values.yaml \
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
# Load sealing key before the controller starts, the label tells the
# controller to use it instead of generating a new one.
kubectl -n kube-system create secret tls sealed-secrets-byo-key \
  --cert="${SEALED_KEY_DIR}/tls.crt" --key="${SEALED_KEY_DIR}/tls.key" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n kube-system label secret sealed-secrets-byo-key \
  sealedsecrets.bitnami.com/sealed-secrets-key=active --overwrite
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
# Alertmanager mounts its SMTP password secret at start-up.
retry kubectl apply -f infrastructure/06-monitoring/alertmanager-smtp-sealed.yaml
helm upgrade --install prometheus prometheus-community/kube-prometheus-stack \
  -n monitoring --create-namespace --version "${MONITORING_CHART_VERSION}" \
  -f infrastructure/06-monitoring/helm-values.yaml \
  --wait --timeout 10m
retry kubectl apply -f infrastructure/06-monitoring/servicemonitors.yaml
retry kubectl apply -f infrastructure/06-monitoring/longhorn-metrics-netpol.yaml
retry kubectl apply -f infrastructure/06-monitoring/tuition-prometheus-rules.yaml
retry kubectl apply -f infrastructure/06-monitoring/storage-prometheus-rules.yaml

echo "--- 07: CloudNativePG operator + Barman Cloud plugin"
# Installed after cert-manager (the plugin's certificates) and monitoring
# (PodMonitor CRD), and before the app, whose Cluster resources need the CRDs.
helm upgrade --install cnpg cnpg/cloudnative-pg \
  -n cnpg-system --create-namespace --version "${CNPG_CHART_VERSION}" \
  -f infrastructure/07-cloudnative-pg/operator-helm-values.yaml \
  --wait --timeout 5m
helm upgrade --install plugin-barman-cloud cnpg/plugin-barman-cloud \
  -n cnpg-system --version "${BARMAN_PLUGIN_CHART_VERSION}" \
  -f infrastructure/07-cloudnative-pg/plugin-helm-values.yaml \
  --wait --timeout 5m

echo "--- app: tuition-app production overlay"
retry kubectl apply -k apps/tuition-app/overlays/production

echo ""
echo "Bootstrap complete. Pods not yet Running/Completed (may take a few minutes):"
kubectl get pods -A --no-headers | grep -vE 'Running|Completed' || echo "  none"
