#!/usr/bin/env bash
# k8s-platform bootstrap: everything Argo CD cannot get from git, then Argo CD.
# Argo CD then installs every component from argocd/apps, in sync-wave order,
# and keeps the cluster in sync with this repo from that point on.
# Prereqs: kubeconfig working, and two keys kept OFF the repo:
#   SEALED_KEY_DIR   the sealing key pair (tls.crt + tls.key): the committed
#                    SealedSecrets only decrypt with this exact pair
#   ARGOCD_KEY_FILE  Argo CD's read-only deploy key for this repo
set -euo pipefail
cd "$(dirname "$0")"   # all paths below are relative to the repo root

# = Argo CD v3.6.7. Must equal targetRevision in argocd/apps/argocd.yaml, the
# Application through which Argo CD manages its own upgrades afterwards.
ARGOCD_CHART_VERSION="10.20.14"
# Must match repoURL in argocd/root.yaml and argocd/apps/*.yaml exactly:
# Argo CD finds the repository credential by this URL.
REPO_URL="git@github.com:jhmbaska3231/k8s-platform.git"
SEALED_KEY_DIR="${SEALED_KEY_DIR:-$HOME/.secrets/sealed-secrets}"
ARGOCD_KEY_FILE="${ARGOCD_KEY_FILE:-$HOME/.secrets/argocd/repo-key}"
WAIT_MINUTES="${WAIT_MINUTES:-30}"

# Fail fast, before anything is installed.
for f in "${SEALED_KEY_DIR}/tls.crt" "${SEALED_KEY_DIR}/tls.key" "${ARGOCD_KEY_FILE}"; do
  [[ -f "${f}" ]] || { echo "ERROR: ${f} not found" >&2; exit 1; }
done
grep -q "targetRevision: ${ARGOCD_CHART_VERSION}\$" argocd/apps/argocd.yaml || {
  echo "ERROR: ARGOCD_CHART_VERSION differs from argocd/apps/argocd.yaml" >&2; exit 1; }
kubectl get nodes > /dev/null

echo "--- namespaces (Pod Security labels in place before any pod starts)"
kubectl apply --server-side --field-manager=bootstrap -f infrastructure/00-namespaces/

echo "--- sealing key (loaded before the Sealed Secrets controller starts)"
# The label tells the controller to use this key instead of generating one.
kubectl -n kube-system create secret tls sealed-secrets-byo-key \
  --cert="${SEALED_KEY_DIR}/tls.crt" --key="${SEALED_KEY_DIR}/tls.key" \
  --dry-run=client -o yaml | kubectl apply --server-side --field-manager=bootstrap -f -
kubectl -n kube-system label secret sealed-secrets-byo-key \
  sealedsecrets.bitnami.com/sealed-secrets-key=active --overwrite

echo "--- Argo CD ${ARGOCD_CHART_VERSION}"
helm repo add argo https://argoproj.github.io/argo-helm --force-update
helm repo update argo
helm upgrade --install argocd argo/argo-cd -n argocd \
  --version "${ARGOCD_CHART_VERSION}" -f argocd/values.yaml --wait --timeout 10m

echo "--- repository credential (read-only deploy key)"
# Server-side apply keeps the private key out of the last-applied annotation.
kubectl -n argocd create secret generic repo-k8s-platform \
  --from-literal=type=git --from-literal=url="${REPO_URL}" \
  --from-file=sshPrivateKey="${ARGOCD_KEY_FILE}" \
  --dry-run=client -o yaml | kubectl apply --server-side --field-manager=bootstrap -f -
kubectl -n argocd label secret repo-k8s-platform \
  argocd.argoproj.io/secret-type=repository --overwrite

echo "--- root Application: Argo CD takes over from here"
kubectl apply --server-side --field-manager=bootstrap -f argocd/root.yaml

expected=$(( $(find argocd/apps -maxdepth 1 -name '*.yaml' | wc -l) + 1 ))   # + root
echo "--- waiting up to ${WAIT_MINUTES} minutes for all ${expected} Applications to be Synced and Healthy"
deadline=$(( SECONDS + WAIT_MINUTES * 60 ))
while :; do
  ready=$(kubectl -n argocd get applications \
    -o jsonpath='{range .items[*]}{.status.sync.status}/{.status.health.status}{"\n"}{end}' \
    2> /dev/null | grep -c '^Synced/Healthy$' || true)
  echo "  $(date +%H:%M:%S)  ${ready}/${expected} Synced and Healthy"
  [[ "${ready}" -eq "${expected}" ]] && break
  if (( SECONDS > deadline )); then
    echo "ERROR: not all Applications became Synced and Healthy in time:" >&2
    kubectl -n argocd get applications >&2
    exit 1
  fi
  sleep 30
done

# Argo CD now manages its own install (the "argocd" Application). Removing
# Helm's release record means a stray "helm uninstall argocd" cannot delete
# what Argo CD manages.
kubectl -n argocd delete secret -l owner=helm,name=argocd --ignore-not-found

echo ""
echo "Bootstrap complete. Argo CD keeps the cluster in sync with git from now on."
kubectl -n argocd get applications
