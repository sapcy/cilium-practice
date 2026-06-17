#!/usr/bin/env bash
# Star Wars Demo — starwars NS, tiefighter(CP) / deathstar(worker) 분리 (3-7 ingress)
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-/root/.kube/config}"

STARWARS_NS=starwars
KUSTOMIZE_DIR="${STARWARS_KUSTOMIZE_DIR:-/root/manifests/starwars}"
DEMO_YAML="${STARWARS_DEMO_YAML:-${KUSTOMIZE_DIR}/starwars-http-sw-app.yaml}"
LEGACY_DEMO_YAML="/root/manifests/starwars-http-sw-app.yaml"
STARWARS_FALLBACK_TAG="${STARWARS_FALLBACK_TAG:-v1.19.4}"
DEMO_REL="examples/minikube/http-sw-app.yaml"

ensure_dirs() {
  mkdir -p "$KUSTOMIZE_DIR"
  mkdir -p "$(dirname "$LEGACY_DEMO_YAML")"
}

ensure_demo_yaml() {
  ensure_dirs

  if [ -s "$DEMO_YAML" ]; then
    return 0
  fi

  # 구 bootstrap: /root/manifests/starwars-http-sw-app.yaml (일반 파일)
  if [ -f "$LEGACY_DEMO_YAML" ] && [ ! -L "$LEGACY_DEMO_YAML" ]; then
    cp -a "$LEGACY_DEMO_YAML" "$DEMO_YAML"
    echo "[INFO] Migrated legacy manifest → $DEMO_YAML"
    return 0
  fi

  local ver=""
  if [ -f /root/.cilium-demo-version ]; then
    ver=$(tr -d ' \n\r' < /root/.cilium-demo-version)
  fi
  ver="${CILIUM_DEMO_VERSION:-$ver}"

  if [ ! -w "$(dirname "$DEMO_YAML")" ]; then
    echo "[ERROR] cannot write to $(dirname "$DEMO_YAML") — sudo -i 또는 root로 실행하세요" >&2
    exit 1
  fi

  if [ -n "$ver" ]; then
    local url="https://raw.githubusercontent.com/cilium/cilium/v${ver}/${DEMO_REL}"
    if curl -fsSL "$url" -o "$DEMO_YAML"; then
      echo "[INFO] Downloaded $url"
      return 0
    fi
    echo "[WARN] $url not found — fallback $STARWARS_FALLBACK_TAG"
  fi
  curl -fsSL "https://raw.githubusercontent.com/cilium/cilium/${STARWARS_FALLBACK_TAG}/${DEMO_REL}" -o "$DEMO_YAML"
}

link_legacy_yaml() {
  ensure_dirs
  ln -sfn "$DEMO_YAML" "$LEGACY_DEMO_YAML"
}

verify_node_split() {
  local tie_node ds_node
  tie_node=$(kubectl -n "$STARWARS_NS" get pod tiefighter -o jsonpath='{.spec.nodeName}')
  ds_node=$(kubectl -n "$STARWARS_NS" get pod -l class=deathstar -o jsonpath='{.items[0].spec.nodeName}')
  if [ -z "$tie_node" ] || [ -z "$ds_node" ]; then
    echo "[ERROR] tiefighter or deathstar pod not scheduled" >&2
    kubectl get pods -n "$STARWARS_NS" -o wide >&2 || true
    exit 1
  fi
  if [ "$tie_node" = "$ds_node" ]; then
    echo "[ERROR] tiefighter and deathstar on same node ($tie_node) — need control-plane + worker (worker_count>=1)" >&2
    kubectl get pods -n "$STARWARS_NS" -o wide >&2
    exit 1
  fi
  echo "[OK] Node split: tiefighter@$tie_node → deathstar@$ds_node"
}

ensure_demo_yaml
link_legacy_yaml

if [ ! -f "$KUSTOMIZE_DIR/kustomization.yaml" ]; then
  echo "[ERROR] $KUSTOMIZE_DIR/kustomization.yaml missing — terraform bootstrap 또는 manifests/starwars/ 복사 필요" >&2
  exit 1
fi

echo "[INFO] Waiting for Kubernetes API..."
for _ in $(seq 1 60); do
  kubectl cluster-info &>/dev/null && break
  sleep 5
done
kubectl cluster-info

# Cilium practice1 CNP (ignore if CRD absent)
kubectl delete cnp rule1 --ignore-not-found 2>/dev/null || true

kubectl create namespace "$STARWARS_NS" --dry-run=client -o yaml | kubectl apply -f -

kubectl delete cnp rule1 -n "$STARWARS_NS" --ignore-not-found 2>/dev/null || true
kubectl delete -n "$STARWARS_NS" -k "$KUSTOMIZE_DIR" --ignore-not-found=true 2>/dev/null || true
kubectl delete -n "$STARWARS_NS" -f "$DEMO_YAML" --ignore-not-found=true 2>/dev/null || true
kubectl delete -f "$DEMO_YAML" --ignore-not-found=true 2>/dev/null || true

kubectl apply -n "$STARWARS_NS" -k "$KUSTOMIZE_DIR"

echo "[INFO] Waiting for Star Wars pods (scheduling: tiefighter=control-plane, deathstar=worker)..."
kubectl wait -n "$STARWARS_NS" --for=condition=Ready pod/tiefighter --timeout=300s
kubectl wait -n "$STARWARS_NS" --for=condition=Ready pod/xwing --timeout=300s
kubectl wait -n "$STARWARS_NS" --for=condition=Available deployment/deathstar --timeout=300s

verify_node_split

kubectl exec -n "$STARWARS_NS" tiefighter -- \
  curl -sf -XPOST "http://deathstar.${STARWARS_NS}.svc.cluster.local/v1/request-landing" >/dev/null \
  || kubectl exec -n "$STARWARS_NS" tiefighter -- \
  curl -sf -XPOST deathstar/v1/request-landing >/dev/null

echo ""
echo "=========================================="
echo "[OK] Star Wars Demo — namespace: $STARWARS_NS"
echo "=========================================="
kubectl get pods,svc -n "$STARWARS_NS" -o wide
echo ""
kubectl get pods -n "$STARWARS_NS" -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,IP:.status.podIP

TIE_NODE=$(kubectl -n "$STARWARS_NS" get pod tiefighter -o jsonpath='{.spec.nodeName}')
TIE_IP=$(kubectl -n "$STARWARS_NS" get pod tiefighter -o jsonpath='{.status.podIP}')
DS_NODE=$(kubectl -n "$STARWARS_NS" get pod -l class=deathstar -o jsonpath='{.items[0].spec.nodeName}')
DS_IP=$(kubectl -n "$STARWARS_NS" get pod -l class=deathstar -o jsonpath='{.items[0].status.podIP}')
DS_SVC_IP=$(kubectl -n "$STARWARS_NS" get svc deathstar -o jsonpath='{.spec.clusterIP}')

echo ""
echo "tiefighter@$TIE_NODE ($TIE_IP) → deathstar@$DS_NODE ($DS_IP) svc=$DS_SVC_IP"
echo "[INFO] 3-7: deathstar 노드($DS_NODE)에서 tcpdump — worker면: terraform output worker_public_ips"

touch /root/flannel-starwars-ready /root/cilium-starwars-ready 2>/dev/null || true
