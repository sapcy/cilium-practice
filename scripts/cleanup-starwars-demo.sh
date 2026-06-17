#!/usr/bin/env bash
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-/root/.kube/config}"

STARWARS_NS=starwars
KUSTOMIZE_DIR="/root/manifests/starwars"
DEMO_YAML="${KUSTOMIZE_DIR}/starwars-http-sw-app.yaml"

kubectl delete cnp rule1 -n "$STARWARS_NS" --ignore-not-found 2>/dev/null || true
kubectl delete cnp rule1 --ignore-not-found 2>/dev/null || true
kubectl delete -n "$STARWARS_NS" -k "$KUSTOMIZE_DIR" --ignore-not-found=true 2>/dev/null || true
kubectl delete -n "$STARWARS_NS" -f "$DEMO_YAML" --ignore-not-found=true 2>/dev/null || true
kubectl delete namespace "$STARWARS_NS" --ignore-not-found=true
rm -f /root/flannel-starwars-ready /root/cilium-starwars-ready
echo "[INFO] Star Wars Demo removed"
