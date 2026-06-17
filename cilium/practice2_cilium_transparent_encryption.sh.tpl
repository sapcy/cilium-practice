#!/bin/bash
set -euxo pipefail
exec > >(tee -a /var/log/user-data-control-plane.log) 2>&1

echo "=========================================="
echo "[INFO] Cilium Transparent Encryption practice (part 2): $(date)"
echo "=========================================="

export KUBECONFIG=/root/.kube/config

# worker(curl) / 다른 노드(nginx) Pod 배치 — control-plane taint 시 toleration 적용
cat <<'EOF' > /root/setup-encryption-demo-pods.sh
#!/bin/bash
set -euo pipefail
export KUBECONFIG=/root/.kube/config

# 이전 실습 템플릿에서만 쓰이던 미사용 네임스페이스 정리
for _ns in l7-demo dns-demo app-demo data-demo network-policy-demo curl-demo encryption-demo; do
  kubectl delete namespace "$_ns" --ignore-not-found=true 2>/dev/null || true
done

CP_TOLERATIONS='      tolerations:
      - key: node-role.kubernetes.io/control-plane
        operator: Exists
        effect: NoSchedule
      - key: node-role.kubernetes.io/master
        operator: Exists
        effect: NoSchedule'

mapfile -t ALL_NODES < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
WORKER_NODES=()
CONTROL_PLANE_NODE=""
for n in "$${ALL_NODES[@]}"; do
  if kubectl get node "$n" -o jsonpath='{.metadata.labels.node-role\.kubernetes\.io/control-plane}' 2>/dev/null | grep -q .; then
    CONTROL_PLANE_NODE="$n"
  else
    WORKER_NODES+=("$n")
  fi
done

if [ $${#WORKER_NODES[@]} -ge 2 ]; then
  NODE_CURL=$${WORKER_NODES[0]}
  NODE_NGINX=$${WORKER_NODES[1]}
  echo "[INFO] worker 2대 이상: curl·nginx 각각 다른 worker"
elif [ $${#WORKER_NODES[@]} -eq 1 ] && [ -n "$CONTROL_PLANE_NODE" ]; then
  NODE_CURL=$${WORKER_NODES[0]}
  NODE_NGINX="$CONTROL_PLANE_NODE"
  echo "[INFO] worker 1대: curl=worker, nginx=control-plane (CP taint 제거·toleration으로 CP 배치)"
elif [ $${#WORKER_NODES[@]} -eq 1 ]; then
  NODE_CURL=$${WORKER_NODES[0]}
  NODE_NGINX=$${WORKER_NODES[0]}
  echo "[WARN] control-plane 미식별 — curl·nginx 같은 worker에 배치 (ESP 미관찰 가능)"
else
  NODE_CURL=$${ALL_NODES[0]}
  NODE_NGINX=$${ALL_NODES[1]:-$${ALL_NODES[0]}}
  echo "[INFO] worker 없음(단일 노드): CP taint 제거됨 — curl·nginx 같은 노드 가능 (ESP 미관찰)"
fi

echo "NODE_CURL=$NODE_CURL" > /root/encryption-demo-nodes.env
echo "NODE_NGINX=$NODE_NGINX" >> /root/encryption-demo-nodes.env
cat /root/encryption-demo-nodes.env

cat <<YAML | kubectl apply -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: nginx-enc
  labels:
    app: nginx-enc
spec:
  replicas: 1
  selector:
    matchLabels:
      app: nginx-enc
  template:
    metadata:
      labels:
        app: nginx-enc
    spec:
      nodeSelector:
        kubernetes.io/hostname: $NODE_NGINX
$CP_TOLERATIONS
      containers:
      - name: nginx
        image: nginx:alpine
        ports:
        - containerPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: nginx-enc
spec:
  selector:
    app: nginx-enc
  ports:
  - port: 80
    targetPort: 80
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: curl-enc
  labels:
    app: curl-enc
spec:
  replicas: 1
  selector:
    matchLabels:
      app: curl-enc
  template:
    metadata:
      labels:
        app: curl-enc
    spec:
      nodeSelector:
        kubernetes.io/hostname: $NODE_CURL
$CP_TOLERATIONS
      containers:
      - name: curl
        image: curlimages/curl:8.5.0
        command: ["sleep", "infinity"]
YAML

kubectl -n default wait --for=condition=available deployment/nginx-enc --timeout=180s
kubectl -n default wait --for=condition=available deployment/curl-enc --timeout=180s
kubectl -n default get pod -l 'app in (nginx-enc,curl-enc)' -o wide
if [ "$NODE_CURL" = "$NODE_NGINX" ]; then
  echo "[WARN] curl·nginx same node — ESP may not appear; worker_count>=2 권장"
fi
EOF
chmod +x /root/setup-encryption-demo-pods.sh

touch /root/cilium-practice2-encryption-ready
echo "[INFO] Practice 2 (Transparent Encryption) assets ready — follow README.md Practice 2 (CLI)"
ls -l /root/setup-encryption-demo-pods.sh
