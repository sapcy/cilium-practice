#!/usr/bin/env bash
set -euxo pipefail
exec > >(tee -a /var/log/user-data-control-plane.log) 2>&1

echo "=========================================="
echo "[INFO] Star Wars Demo bootstrap (Flannel / 3-7 Part A): $(date)"
echo "=========================================="

export KUBECONFIG=/root/.kube/config
mkdir -p /root/manifests/starwars

STARWARS_FALLBACK_TAG="v1.19.4"
DEMO_REL="examples/minikube/http-sw-app.yaml"
DEMO_URL="https://raw.githubusercontent.com/cilium/cilium/${STARWARS_FALLBACK_TAG}/${DEMO_REL}"
DEMO_YAML="/root/manifests/starwars/starwars-http-sw-app.yaml"

echo "[INFO] Downloading Star Wars Demo manifest ($STARWARS_FALLBACK_TAG)"
curl -fsSL "$DEMO_URL" -o "$DEMO_YAML"
ls -l "$DEMO_YAML"

echo "[INFO] Waiting for flannel-cluster-ready..."
for i in $(seq 1 90); do
  [ -f /root/flannel-cluster-ready ] && kubectl get nodes --no-headers 2>/dev/null | grep -q Ready && break
  sleep 10
done

echo "[INFO] Installing Star Wars (tiefighter=control-plane, deathstar=worker)..."
for attempt in 1 2 3; do
  if bash /root/setup-starwars-demo.sh; then
    break
  fi
  echo "[WARN] setup-starwars-demo attempt $attempt failed, retry in 30s..."
  sleep 30
  [ "$attempt" -eq 3 ] && { echo "[ERROR] Star Wars bootstrap failed" >&2; exit 1; }
done

kubectl get ns starwars
kubectl get pod -n starwars tiefighter xwing
kubectl get deploy,svc -n starwars deathstar
test -f /root/flannel-starwars-ready

touch /root/flannel-starwars-bootstrap-ready
echo "[INFO] Star Wars bootstrap DONE — bash /root/setup-starwars-demo.sh 재실행 가능"
