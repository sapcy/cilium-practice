#!/bin/bash
set -euxo pipefail
exec > >(tee -a /var/log/user-data-control-plane.log) 2>&1

echo "=========================================="
echo "[INFO] Cilium eBPF networking practice bootstrap (part 3): $(date)"
echo "=========================================="

# Practice 3 실습 명령은 README.md — 호스트에서 bpftool·tc 확인용 패키지만 설치
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq bpftool iproute2 jq tcpdump bridge-utils 2>/dev/null || true
bpftool version 2>/dev/null || true

cat <<'EOF' > /root/show-pod-datapath-interfaces.sh
#!/usr/bin/env bash
# Practice 3-9 — Pod veth(lxc*) / tc / bpftool attach 확인 (현재 SSH 노드 기준)
set -euo pipefail
export KUBECONFIG=/root/.kube/config

THIS_HOST=$(hostname -s)
echo "=========================================="
echo "[INFO] Hostname (short): $THIS_HOST"
echo "=========================================="

echo ""
echo "--- Kubernetes node name (match hostname) ---"
kubectl get nodes -o custom-columns=NAME:.metadata.name,INTERNAL-IP:.status.addresses[0].address,ROLE:.metadata.labels.node-role\\.kubernetes\\.io/control-plane

NODE_NAME=""
for n in $(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}'); do
  if [ "$n" = "$THIS_HOST" ] || [ "$n" = "$(hostname -f)" ] || [ "$n" = "$(hostname)" ]; then
    NODE_NAME=$n
    break
  fi
done
if [ -z "$${NODE_NAME:-}" ]; then
  NODE_NAME=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
  echo "[WARN] hostname과 node name 자동 매칭 실패 — 첫 노드 사용: $NODE_NAME"
else
  echo "[OK] This Kubernetes node: $NODE_NAME"
fi

echo ""
echo "--- starwars Pod placement (Practice 3-9: Pod veth는 Pod가 있는 노드에만 보임) ---"
kubectl get pods -n starwars -o wide 2>/dev/null || echo "[WARN] namespace starwars 없음 — bash /root/setup-starwars-demo.sh"

echo ""
echo "--- Host link: lxc* (Pod veth, NOT lxc_health) ---"
ip -br link | grep -E '^lxc[0-9a-f]{6,}' || echo "(이 노드에 Pod용 lxc* 없음 — Pod가 worker에 있으면 worker SSH 필요)"

echo ""
echo "--- Cilium endpoint → interface (이 노드의 cilium agent) ---"
CILIUM_POD=$(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector "spec.nodeName=$NODE_NAME" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
if [ -n "$${CILIUM_POD:-}" ]; then
  kubectl -n kube-system exec "$CILIUM_POD" -- cilium-dbg endpoint list -o json 2>/dev/null | \
    jq -r '.[] | select(.status.identity.id != 1) | [.status.identity.labels["k8s:io.kubernetes.pod.namespace"]?, .status.identity.labels["k8s:app.kubernetes.io/name"]?, .status.networking."interface-name" // .status.networking.interface // "n/a"] | @tsv' 2>/dev/null \
    || kubectl -n kube-system exec "$CILIUM_POD" -- cilium-dbg endpoint list
else
  echo "[WARN] cilium pod on $NODE_NAME not found"
fi

echo ""
echo "--- tc / bpftool (이 노드) ---"
export NODE_IF=$(ip -o route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')
echo "NODE_IF=$NODE_IF"
for dev in cilium_host cilium_vxlan "$NODE_IF"; do
  [ -n "$dev" ] || continue
  ip link show "$dev" &>/dev/null || continue
  echo "### tc $dev ingress (first lines)"
  sudo tc filter show dev "$dev" ingress 2>/dev/null | head -5 || true
done
echo "### bpftool net"
sudo bpftool net show 2>/dev/null | head -20 || true

echo ""
echo "--- Worker SSH hint (Pod가 worker에 있을 때) ---"
kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o custom-columns=NAME:.metadata.name,IP:.status.addresses[0].address 2>/dev/null || true
echo "[INFO] terraform output worker_public_ips  → worker에 SSH 후 동일 명령(ip -br link | grep lxc) 실행"
EOF
chmod +x /root/show-pod-datapath-interfaces.sh

# practice3-pod-ingress-env.sh → scripts/ (worker.sh 는 ec2.tf 에서 설치)

touch /root/cilium-practice3-ready
echo "[INFO] Practice 3 helpers: practice3-pod-ingress-env.sh (master), practice3-pod-ingress-worker.sh (worker)"
