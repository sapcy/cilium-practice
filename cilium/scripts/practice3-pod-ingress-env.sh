#!/usr/bin/env bash
# Practice 3-7 — control-plane에서 변수 수집 → worker.env (Part A·B 공통)
set -euo pipefail
export KUBECONFIG=/root/.kube/config
bash /root/setup-starwars-demo.sh 2>/dev/null || true

export SERVER_PORT=80
export CLIENT_NS=starwars
export SERVER_NS=starwars
export CLIENT_POD=tiefighter
export SERVER_SVC=deathstar

export TIE_NODE=$(kubectl -n starwars get pod tiefighter -o jsonpath='{.spec.nodeName}')
export TIE_IP=$(kubectl -n starwars get pod tiefighter -o jsonpath='{.status.podIP}')
export DS_NODE=$(kubectl -n starwars get pod -l class=deathstar -o jsonpath='{.items[0].spec.nodeName}')
export DS_IP=$(kubectl -n starwars get pod -l class=deathstar -o jsonpath='{.items[0].status.podIP}')
export DS_SVC_IP=$(kubectl -n starwars get svc deathstar -o jsonpath='{.spec.clusterIP}')
export DS_CILIUM_POD=$(kubectl -n kube-system get pod -l k8s-app=cilium \
  --field-selector "spec.nodeName=$DS_NODE" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
export DS_POD=$(kubectl -n starwars get pod -l class=deathstar -o jsonpath='{.items[0].metadata.name}')

# cilium-dbg endpoint JSON은 배열 — .[0].status.networking."interface-name" (예: lxcb1ac326b299e)
_jq_cilium_endpoint_id() {
  jq -r '(if type == "array" then .[0] else . end) | .id // empty' 2>/dev/null
}
_jq_cilium_host_iface() {
  jq -r '
    (if type == "array" then .[0] else . end) |
    .status.networking."interface-name" //
    .status.networking.interface //
    empty' 2>/dev/null
}

CILIUM_ENDPOINT_ID=""
SERVER_VETH=""
if [ -n "${DS_CILIUM_POD:-}" ] && [ -n "$DS_IP" ]; then
  _cilium_json=$(kubectl -n kube-system exec "$DS_CILIUM_POD" -c cilium-agent -- \
    cilium-dbg endpoint get -l "ipv4=$DS_IP" -o json 2>/dev/null || true)
  CILIUM_ENDPOINT_ID=$(echo "$_cilium_json" | _jq_cilium_endpoint_id || true)
  SERVER_VETH=$(echo "$_cilium_json" | _jq_cilium_host_iface || true)

  if [ -z "$CILIUM_ENDPOINT_ID" ] || [ "$CILIUM_ENDPOINT_ID" = "null" ]; then
    _list_json=$(kubectl -n kube-system exec "$DS_CILIUM_POD" -c cilium-agent -- \
      cilium-dbg endpoint list -o json 2>/dev/null || true)
    CILIUM_ENDPOINT_ID=$(echo "$_list_json" | jq -r --arg ip "$DS_IP" '
      .[] | select(.status.networking.addressing[]?.ipv4 == $ip) | .id' 2>/dev/null | head -1)
    if [ -z "$SERVER_VETH" ] || [ "$SERVER_VETH" = "null" ]; then
      SERVER_VETH=$(echo "$_list_json" | jq -r --arg ip "$DS_IP" '
        .[] | select(.status.networking.addressing[]?.ipv4 == $ip) |
        .status.networking."interface-name" //
        .status.networking.interface // empty' 2>/dev/null | head -1)
    fi
  fi

  if [ -z "$CILIUM_ENDPOINT_ID" ] || [ "$CILIUM_ENDPOINT_ID" = "null" ]; then
    CILIUM_ENDPOINT_ID=$(kubectl -n kube-system exec "$DS_CILIUM_POD" -c cilium-agent -- \
      cilium-dbg endpoint list 2>/dev/null | awk -v ip="$DS_IP" '
      $0 ~ ip && $1 ~ /^[0-9]+$/ { print $1; exit }')
  fi

  # endpoint ID만으로 lxc 이름 추정 불가 (예: 353 ≠ lxcb1ac326b299e) — jq 결과만 사용
  if [ -n "$SERVER_VETH" ]; then
    kubectl -n kube-system exec "$DS_CILIUM_POD" -c cilium-agent -- \
      ip link show "${SERVER_VETH%%@*}" &>/dev/null || {
      echo "[WARN] $SERVER_VETH not on $DS_NODE (endpoint $CILIUM_ENDPOINT_ID)" >&2
      SERVER_VETH=""
    }
  fi
  if [ -z "$SERVER_VETH" ] && [ -n "$CILIUM_ENDPOINT_ID" ]; then
    SERVER_VETH=$(kubectl -n kube-system exec "$DS_CILIUM_POD" -c cilium-agent -- \
      cilium-dbg endpoint get "$CILIUM_ENDPOINT_ID" -o json 2>/dev/null | _jq_cilium_host_iface || true)
    if [ -n "$SERVER_VETH" ]; then
      kubectl -n kube-system exec "$DS_CILIUM_POD" -c cilium-agent -- \
        ip link show "${SERVER_VETH%%@*}" &>/dev/null || SERVER_VETH=""
    fi
  fi
fi

export CLIENT_NODE=$TIE_NODE
export SERVER_NODE=$DS_NODE
export SERVER_IP=$DS_IP

WORKER_ENV=/root/practice3-pod-ingress-worker.env
cat > "$WORKER_ENV" <<ENVEOF
export CLIENT_NS='$CLIENT_NS'
export SERVER_NS='$SERVER_NS'
export CLIENT_POD='$CLIENT_POD'
export SERVER_SVC='$SERVER_SVC'
export SERVER_PORT=$SERVER_PORT
export TIE_NODE='$TIE_NODE'
export TIE_IP='$TIE_IP'
export DS_NODE='$DS_NODE'
export DS_IP='$DS_IP'
export DS_SVC_IP='$DS_SVC_IP'
export DS_POD='$DS_POD'
export CLIENT_NODE='$CLIENT_NODE'
export SERVER_NODE='$SERVER_NODE'
export SERVER_IP='$SERVER_IP'
export SERVER_VETH='$SERVER_VETH'
export CILIUM_ENDPOINT_ID='$CILIUM_ENDPOINT_ID'
ENVEOF
chmod 644 "$WORKER_ENV"

THIS=$(hostname -s)
echo "=========================================="
echo "Practice 3-7 — Pod ingress 변수 (control-plane)"
echo "=========================================="
echo "TIE_NODE=$TIE_NODE ($TIE_IP) → DS_NODE=$DS_NODE ($DS_IP)"
echo "DS_CILIUM_POD=${DS_CILIUM_POD:-n/a}  CILIUM_ENDPOINT_ID=${CILIUM_ENDPOINT_ID:-?}  SERVER_VETH=${SERVER_VETH:-미확인}"
echo "worker.env → $WORKER_ENV"
kubectl get pods -n starwars -o wide

if [ "$THIS" = "$SERVER_NODE" ]; then
  echo "[OK] deathstar on this node — source $WORKER_ENV && bash /root/practice3-pod-ingress-worker.sh check-node"
else
  echo ""
  echo "deathstar on **$SERVER_NODE** — worker SSH + scp:"
  echo "  scp -i <key> $WORKER_ENV /root/practice3-pod-ingress-worker.sh ubuntu@<worker-ip>:/tmp/"
  echo "  worker: sudo cp /tmp/practice3-pod-ingress-worker.* /root/ && sudo -i"
  echo "  source /root/practice3-pod-ingress-worker.env"
  echo "  bash /root/practice3-pod-ingress-worker.sh discover-pod-path"
  echo "  bash /root/practice3-pod-ingress-worker.sh capture-ingress   # NIC+veth pcap/log"
  echo "  control-plane: kubectl exec -n starwars tiefighter -- curl ...  # 터미널2"
fi
