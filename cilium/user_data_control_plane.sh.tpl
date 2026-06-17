#!/usr/bin/env bash
set -euxo pipefail

LOGFILE="/var/log/k8s-init.log"
exec > >(tee -a "$LOGFILE") 2>&1

echo "=========================================="
echo "[INFO] Control Plane init started: $(date)"
echo "=========================================="

# ============================================================
# 0. 변수
# ============================================================

K8S_VERSION="${kubernetes_version}"
POD_CIDR="${pod_network_cidr}"
CILIUM_CLI_VERSION="${cilium_cli_version}"
CILIUM_VERSION="${cilium_version}"
ENABLE_HUBBLE="${enable_hubble}"
ENABLE_L7_PROXY="${enable_cilium_l7_proxy}"
KUBE_PROXY_REPLACEMENT="${kube_proxy_replacement}"
SSM_PARAM_PATH="${ssm_param_path}"
AWS_REGION="${aws_region}"
WORKER_COUNT="${worker_count}"

# IMDSv2 토큰으로 Private IP 조회
IMDS_TOKEN=$(curl -sf -X PUT "http://169.254.169.254/latest/api/token" \
  -H "X-aws-ec2-metadata-token-ttl-seconds: 60")
PRIVATE_IP=$(curl -sf -H "X-aws-ec2-metadata-token: $IMDS_TOKEN" \
  http://169.254.169.254/latest/meta-data/local-ipv4)

echo "[INFO] Private IP: $PRIVATE_IP"

# ============================================================
# 1. 시스템 기본 설정
# ============================================================

# Swap 비활성화
swapoff -a
sed -i '/\bswap\b/d' /etc/fstab

# kernel modules
cat > /etc/modules-load.d/k8s.conf <<'EOF'
overlay
br_netfilter
EOF
modprobe overlay
modprobe br_netfilter

# sysctl
cat > /etc/sysctl.d/k8s.conf <<'EOF'
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system

# ============================================================
# 2. containerd 설치
# ============================================================

apt-get update -y
apt-get install -y ca-certificates curl gnupg lsb-release apt-transport-https

install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
  | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg

echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" \
  > /etc/apt/sources.list.d/docker.list

apt-get update -y
apt-get install -y containerd.io

# containerd 설정: SystemdCgroup=true
mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml

systemctl enable --now containerd
systemctl restart containerd

# crictl 설정
cat > /etc/crictl.yaml <<'EOF'
runtime-endpoint: unix:///run/containerd/containerd.sock
image-endpoint: unix:///run/containerd/containerd.sock
timeout: 30
debug: false
EOF

# ============================================================
# 3. kubelet / kubeadm / kubectl 설치
# ============================================================

curl -fsSL "https://pkgs.k8s.io/core:/stable:/v$${K8S_VERSION}/deb/Release.key" \
  | gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
chmod a+r /etc/apt/keyrings/kubernetes-apt-keyring.gpg

echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] \
https://pkgs.k8s.io/core:/stable:/v$${K8S_VERSION}/deb/ /" \
  > /etc/apt/sources.list.d/kubernetes.list

apt-get update -y
apt-get install -y kubelet kubeadm kubectl cri-tools
apt-mark hold kubelet kubeadm kubectl

# apt 설치 시 kubelet이 자동 기동되며 API server 없이 standalone 모드로 뜸 → init 전 중지
systemctl stop kubelet 2>/dev/null || true
systemctl disable kubelet 2>/dev/null || true

# kubelet이 containerd socket을 사용하도록 (kubeadm init이 이후 설정을 덮어씀)
mkdir -p /etc/systemd/system/kubelet.service.d
cat > /etc/systemd/system/kubelet.service.d/10-containerd.conf <<'EOF'
[Service]
Environment="KUBELET_EXTRA_ARGS=--container-runtime-endpoint=unix:///run/containerd/containerd.sock"
EOF

systemctl daemon-reload

# ============================================================
# 4. kubeadm init
# ============================================================

cat > /tmp/kubeadm-config.yaml <<EOF
apiVersion: kubeadm.k8s.io/v1beta3
kind: InitConfiguration
localAPIEndpoint:
  advertiseAddress: "$PRIVATE_IP"
  bindPort: 6443
nodeRegistration:
  criSocket: unix:///run/containerd/containerd.sock
---
apiVersion: kubeadm.k8s.io/v1beta3
kind: ClusterConfiguration
networking:
  podSubnet: "$POD_CIDR"
  serviceSubnet: "10.96.0.0/12"
---
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
cgroupDriver: systemd
EOF

kubeadm init --config /tmp/kubeadm-config.yaml --upload-certs \
  2>&1 | tee /var/log/kubeadm-init.log

# kubeadm init이 /etc/kubernetes/kubelet.conf 생성 후 kubelet을 API server에 연결
systemctl enable kubelet
systemctl restart kubelet

echo "[INFO] Waiting for control plane static pods..."
for i in $(seq 1 60); do
  if crictl ps 2>/dev/null | grep -qE 'kube-apiserver|etcd'; then
    echo "[INFO] Control plane containers are running (attempt $i)"
    break
  fi
  sleep 5
done

# ============================================================
# 5. kubeconfig 설정 (ubuntu 사용자)
# ============================================================

mkdir -p /home/ubuntu/.kube
cp /etc/kubernetes/admin.conf /home/ubuntu/.kube/config
chown ubuntu:ubuntu /home/ubuntu/.kube/config

export KUBECONFIG=/etc/kubernetes/admin.conf

# templatefile에서 awk '$2' 이스케이프가 깨지므로 jsonpath 사용
count_ready_nodes() {
  kubectl get nodes -o jsonpath='{range .items[*]}{range .status.conditions[?(@.type=="Ready")]}{.status}{"\n"}{end}{end}' 2>/dev/null \
    | grep -c '^True$' || true
}

# ============================================================
# 5b. join command → SSM (worker가 Cilium 설치 전에 join 할 수 있도록)
# ============================================================

install_aws_cli_if_needed() {
  if command -v aws &>/dev/null; then
    return 0
  fi
  apt-get install -y unzip
  AWSCLI_ARCH=$(uname -m)
  case "$AWSCLI_ARCH" in
    x86_64) AWSCLI_ARCH=x86_64 ;;
    aarch64) AWSCLI_ARCH=aarch64 ;;
  esac
  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$${AWSCLI_ARCH}.zip" -o /tmp/awscliv2.zip
  unzip -q /tmp/awscliv2.zip -d /tmp/awscli
  /tmp/awscli/aws/install
}

install_aws_cli_if_needed

echo "[INFO] Waiting for Kubernetes API before publishing join command..."
JOIN_CMD=""
for i in $(seq 1 60); do
  if kubectl cluster-info &>/dev/null; then
    if JOIN_CMD=$(kubeadm token create --print-join-command 2>/dev/null) && [[ "$JOIN_CMD" == kubeadm\ join* ]]; then
      echo "[INFO] Join command created (attempt $i)"
      break
    fi
  fi
  echo "[INFO] API/join token not ready (attempt $i/60), sleep 5s..."
  sleep 5
done

if [[ -z "$JOIN_CMD" || "$JOIN_CMD" != kubeadm\ join* ]]; then
  echo "[ERROR] Failed to create kubeadm join command" >&2
  exit 1
fi

echo "[INFO] Storing join command to SSM: $SSM_PARAM_PATH"
aws ssm put-parameter \
  --region "$AWS_REGION" \
  --name "$SSM_PARAM_PATH" \
  --value "$JOIN_CMD" \
  --type "SecureString" \
  --overwrite

SSM_CHECK=$(aws ssm get-parameter \
  --region "$AWS_REGION" \
  --name "$SSM_PARAM_PATH" \
  --with-decryption \
  --query "Parameter.Value" \
  --output text)
if [[ "$SSM_CHECK" != kubeadm\ join* ]]; then
  echo "[ERROR] SSM verify failed (got: $SSM_CHECK)" >&2
  exit 1
fi
echo "[INFO] Join command stored and verified in SSM"

# ============================================================
# 5c. Worker가 클러스터에 등록될 때까지 대기 (NotReady 허용 — CNI 미설치 상태)
#     Ready 대기는 Cilium 설치 후에 수행 (NetworkPluginNotReady 해소 후)
# ============================================================

if [ "$WORKER_COUNT" -gt 0 ]; then
  EXPECTED_NODES=$((WORKER_COUNT + 1))
  echo "[INFO] Waiting for $WORKER_COUNT worker(s) to register (target nodes: $EXPECTED_NODES, NotReady OK)..."
  for i in $(seq 1 120); do
    NODE_COUNT=$(kubectl get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')
    if [ "$${NODE_COUNT:-0}" -ge "$EXPECTED_NODES" ]; then
      echo "[INFO] All nodes registered ($NODE_COUNT/$EXPECTED_NODES)"
      kubectl get nodes -o wide
      break
    fi
    echo "[INFO] Registered nodes: $${NODE_COUNT:-0}/$EXPECTED_NODES (attempt $i/120), sleep 10s..."
    sleep 10
  done
  NODE_COUNT=$(kubectl get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')
  if [ "$${NODE_COUNT:-0}" -lt "$EXPECTED_NODES" ]; then
    echo "[WARN] Worker registration incomplete ($NODE_COUNT/$EXPECTED_NODES). Continuing Cilium install."
  fi
fi

# ============================================================
# 6. Cilium CLI 설치
# ============================================================

echo "[INFO] Installing Cilium CLI $CILIUM_CLI_VERSION"

CILIUM_CLI_ARCH=$(uname -m)
if [ "$CILIUM_CLI_ARCH" = "x86_64" ]; then
  CILIUM_CLI_ARCH="amd64"
elif [ "$CILIUM_CLI_ARCH" = "aarch64" ]; then
  CILIUM_CLI_ARCH="arm64"
fi

CILIUM_CLI_TARBALL="cilium-linux-$${CILIUM_CLI_ARCH}.tar.gz"
CILIUM_CLI_SHA="$${CILIUM_CLI_TARBALL}.sha256sum"

cd /tmp
curl -fsSL \
  "https://github.com/cilium/cilium-cli/releases/download/$${CILIUM_CLI_VERSION}/$${CILIUM_CLI_TARBALL}" \
  -o "$${CILIUM_CLI_TARBALL}"
curl -fsSL \
  "https://github.com/cilium/cilium-cli/releases/download/$${CILIUM_CLI_VERSION}/$${CILIUM_CLI_SHA}" \
  -o "$${CILIUM_CLI_SHA}"

sha256sum --check "$${CILIUM_CLI_SHA}"
tar -xzf "$${CILIUM_CLI_TARBALL}" -C /usr/local/bin
chmod +x /usr/local/bin/cilium
rm -f "$${CILIUM_CLI_TARBALL}" "$${CILIUM_CLI_SHA}"

# ============================================================
# 7. Cilium 설치
# ============================================================

echo "[INFO] Installing Cilium $CILIUM_VERSION"

CILIUM_INSTALL_ARGS=(
  "--version" "$CILIUM_VERSION"
  "--set" "ipam.mode=kubernetes"
  "--set" "kubeProxyReplacement=$KUBE_PROXY_REPLACEMENT"
)

if [ "$ENABLE_HUBBLE" = "true" ]; then
  CILIUM_INSTALL_ARGS+=(
    "--set" "hubble.enabled=true"
    "--set" "hubble.relay.enabled=true"
    "--set" "hubble.ui.enabled=true"
  )
  # worker가 있으면 Hubble Relay/UI는 control-plane이 아닌 worker에만 스케줄
  if [ "$WORKER_COUNT" -gt 0 ]; then
    CILIUM_INSTALL_ARGS+=(
      "--set" "hubble.relay.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].key=node-role.kubernetes.io/control-plane"
      "--set" "hubble.relay.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].operator=DoesNotExist"
      "--set" "hubble.ui.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].key=node-role.kubernetes.io/control-plane"
      "--set" "hubble.ui.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].operator=DoesNotExist"
    )
  fi
fi

if [ "$ENABLE_L7_PROXY" = "true" ]; then
  CILIUM_INSTALL_ARGS+=("--set" "l7Proxy=true")
fi

KUBECONFIG=/etc/kubernetes/admin.conf cilium install "$${CILIUM_INSTALL_ARGS[@]}"

# kube-proxy replacement 시 kubeadm 기본 kube-proxy 제거 (Cilium이 Service LB 담당)
if [ "$KUBE_PROXY_REPLACEMENT" = "true" ]; then
  echo "[INFO] Removing kube-proxy DaemonSet (kube-proxy replacement)"
  KUBECONFIG=/etc/kubernetes/admin.conf kubectl -n kube-system delete daemonset kube-proxy --ignore-not-found=true
fi

# ============================================================
# 8. Cilium 상태 대기
# ============================================================

echo "[INFO] Waiting for Cilium to be ready..."
KUBECONFIG=/etc/kubernetes/admin.conf cilium status --wait \
  --wait-duration 10m 2>&1 | tee /var/log/cilium-status.log || true

# ============================================================
# 8b. Cilium(CNI) 설치 후 노드 Ready 대기
# ============================================================

if [ "$WORKER_COUNT" -gt 0 ]; then
  EXPECTED_NODES=$((WORKER_COUNT + 1))
  echo "[INFO] Waiting for all nodes to become Ready ($EXPECTED_NODES total)..."
  for i in $(seq 1 120); do
    READY_COUNT=$(count_ready_nodes)
    if [ "$${READY_COUNT:-0}" -ge "$EXPECTED_NODES" ]; then
      echo "[INFO] All nodes Ready ($READY_COUNT/$EXPECTED_NODES)"
      kubectl get nodes -o wide
      break
    fi
    echo "[INFO] Ready nodes: $${READY_COUNT:-0}/$EXPECTED_NODES (attempt $i/120), sleep 10s..."
    sleep 10
  done
  READY_COUNT=$(count_ready_nodes)
  if [ "$${READY_COUNT:-0}" -lt "$EXPECTED_NODES" ]; then
    echo "[WARN] Not all nodes Ready ($READY_COUNT/$EXPECTED_NODES). Check: kubectl describe node; cilium status"
  fi
fi

# root / practice 스크립트용 kubeconfig + 셸 편의 설정
mkdir -p /root/.kube
cp -f /etc/kubernetes/admin.conf /root/.kube/config
chown root:root /root/.kube/config
chmod 600 /root/.kube/config

if ! grep -q 'CKS_LAB_KUBECTL_ENV' /root/.bashrc 2>/dev/null; then
  cat >> /root/.bashrc <<'EOF'

# CKS_LAB_KUBECTL_ENV — root SSH 시 kubectl 기본 설정
export KUBECONFIG=/root/.kube/config
alias k=kubectl
if command -v kubectl &>/dev/null; then
  source <(kubectl completion bash)
  complete -o default -F __start_kubectl k 2>/dev/null || true
fi
EOF
fi

# login shell에서도 적용 (Ubuntu root)
if [ -f /root/.profile ] && ! grep -q 'CKS_LAB_KUBECTL_ENV' /root/.profile 2>/dev/null; then
  cat >> /root/.profile <<'EOF'

# CKS_LAB_KUBECTL_ENV
[ -f /root/.bashrc ] && . /root/.bashrc
EOF
fi

# Lab: control-plane taint 제거 (worker_count=0 단일 노드·worker_count>=1 모두 CP 스케줄 허용)
# Star Wars tiefighter→CP / deathstar→worker 분리는 manifests/starwars Kustomize nodeAffinity
echo "[INFO] Removing control-plane taints (worker_count=$WORKER_COUNT, lab schedulable CP)"
KUBECONFIG=/etc/kubernetes/admin.conf kubectl taint nodes --all node-role.kubernetes.io/control-plane- 2>/dev/null || true
KUBECONFIG=/etc/kubernetes/admin.conf kubectl taint nodes --all node-role.kubernetes.io/master- 2>/dev/null || true

# ============================================================
# 8c. Hubble CLI + port-forward helper (enable_hubble=true)
# ============================================================

if [ "$ENABLE_HUBBLE" = "true" ]; then
  echo "[INFO] Installing Hubble CLI and port-forward helpers..."
  HUBBLE_VERSION="v$${CILIUM_VERSION}"
  HUBBLE_FALLBACK="v0.12.1"
  HUBBLE_ARCH=$(uname -m)
  case "$${HUBBLE_ARCH}" in
    x86_64) HUBBLE_ARCH=amd64 ;;
    aarch64) HUBBLE_ARCH=arm64 ;;
  esac
  HUBBLE_TARBALL="hubble-linux-$${HUBBLE_ARCH}.tar.gz"
  HUBBLE_SHA="$${HUBBLE_TARBALL}.sha256sum"
  HUBBLE_URL="https://github.com/cilium/hubble/releases/download/$${HUBBLE_VERSION}/$${HUBBLE_TARBALL}"
  FALLBACK_URL="https://github.com/cilium/hubble/releases/download/$${HUBBLE_FALLBACK}/$${HUBBLE_TARBALL}"
  cd /tmp
  if curl -fsSL "$HUBBLE_URL" -o "$HUBBLE_TARBALL"; then
    curl -fsSL "https://github.com/cilium/hubble/releases/download/$${HUBBLE_VERSION}/$${HUBBLE_SHA}" -o "$HUBBLE_SHA" || true
  else
    echo "[WARN] $HUBBLE_URL not found — using $FALLBACK_URL"
    curl -fsSL "$FALLBACK_URL" -o "$HUBBLE_TARBALL"
    curl -fsSL "https://github.com/cilium/hubble/releases/download/$${HUBBLE_FALLBACK}/$${HUBBLE_SHA}" -o "$HUBBLE_SHA" || true
  fi
  if [ -f "$HUBBLE_SHA" ]; then
    sha256sum --check "$HUBBLE_SHA" || true
  fi
  tar -xzf "$HUBBLE_TARBALL" -C /usr/local/bin
  chmod +x /usr/local/bin/hubble
  rm -f "$HUBBLE_TARBALL" "$HUBBLE_SHA"
  hubble version || true

  cat > /root/hubble-ports.env <<EOF
# Terraform 변수와 동일 — SG 인바운드는 HUBBLE_UI_PORT 와 일치
HUBBLE_UI_PORT=${hubble_ui_port}
HUBBLE_RELAY_PORT=${hubble_relay_port}
HUBBLE_UI_TARGET_PORT=${hubble_ui_target_port}
HUBBLE_RELAY_SVC_PORT=${hubble_relay_svc_port}
EOF
  chmod 644 /root/hubble-ports.env

  cat <<'EOF' > /root/start-hubble-relay-port-forward.sh
#!/usr/bin/env bash
set -euo pipefail
source /root/hubble-ports.env
export KUBECONFIG=/root/.kube/config

PF_LOG=/var/log/hubble-relay-port-forward.log
PID_FILE=/var/run/hubble-relay-pf.pid

if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
  echo "[INFO] Hubble Relay port-forward already running (PID $(cat "$PID_FILE"))"
  hubble status || true
  exit 0
fi

pkill -f 'port-forward.*hubble-relay' 2>/dev/null || true
sleep 1

kubectl -n kube-system wait --for=condition=available deployment/hubble-relay --timeout=120s 2>/dev/null || true

kubectl -n kube-system port-forward svc/hubble-relay "$${HUBBLE_RELAY_PORT}:$${HUBBLE_RELAY_SVC_PORT}" >"$PF_LOG" 2>&1 &
echo $! >"$PID_FILE"
sleep 3

if hubble status 2>&1 | grep -qiE 'Healthcheck.*OK|Relay.*OK'; then
  echo "[OK] Hubble Relay: localhost:$${HUBBLE_RELAY_PORT} (log: $PF_LOG)"
  hubble status
  echo "[INFO] hubble version: $(hubble version 2>/dev/null | head -1)"
  echo "[INFO] Use: hubble observe --use-default-field-masks=false --follow --to-pod starwars/deathstar --protocol tcp"
else
  echo "[WARN] hubble status failed. Log: $PF_LOG"
  hubble status || true
  exit 1
fi
EOF
  chmod +x /root/start-hubble-relay-port-forward.sh

  cat <<'EOF' > /root/start-hubble-ui-port-forward.sh
#!/usr/bin/env bash
set -euo pipefail
source /root/hubble-ports.env
export KUBECONFIG=/root/.kube/config

PF_LOG=/var/log/hubble-ui-port-forward.log
PID_FILE=/var/run/hubble-ui-pf.pid

if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
  echo "[INFO] Hubble UI port-forward already running (PID $(cat "$PID_FILE"))"
  echo "[INFO] Open from Mac: http://<control-plane-public-ip>:$${HUBBLE_UI_PORT}"
  exit 0
fi

pkill -f 'port-forward.*hubble-ui' 2>/dev/null || true
sleep 1

kubectl -n kube-system wait --for=condition=available deployment/hubble-ui --timeout=120s 2>/dev/null || true

# cilium hubble ui 와 동일: 로컬 HUBBLE_UI_PORT → Pod 8081 (Service :80 경유 시 실패하는 환경 대비)
kubectl -n kube-system port-forward --address 0.0.0.0 deploy/hubble-ui "$${HUBBLE_UI_PORT}:$${HUBBLE_UI_TARGET_PORT}" >"$PF_LOG" 2>&1 &
echo $! >"$PID_FILE"
sleep 2

if curl -sf --max-time 3 "http://127.0.0.1:$${HUBBLE_UI_PORT}/" >/dev/null; then
  echo "[OK] Hubble UI listening on 0.0.0.0:$${HUBBLE_UI_PORT} -> deploy/hubble-ui:$${HUBBLE_UI_TARGET_PORT} (log: $PF_LOG)"
  echo "[INFO] From your Mac browser (allowed_ssh_cidr, SG port $${HUBBLE_UI_PORT}):"
  echo "       http://<control-plane-public-ip>:$${HUBBLE_UI_PORT}"
  echo "[INFO] terraform output hubble_ui_url"
  cat /root/hubble-ports.env
else
  echo "[WARN] Hubble UI not responding on :$${HUBBLE_UI_PORT}. Log: $PF_LOG"
  tail -20 "$PF_LOG" 2>/dev/null || true
  exit 1
fi
EOF
  chmod +x /root/start-hubble-ui-port-forward.sh
  touch /root/cilium-hubble-ready
  ls -l /usr/local/bin/hubble /root/hubble-ports.env /root/start-hubble-relay-port-forward.sh /root/start-hubble-ui-port-forward.sh
fi

# ============================================================
# 9. 완료
# ============================================================

echo "=========================================="
echo "[INFO] Control Plane init DONE: $(date)"
echo "[INFO] Node status:"
KUBECONFIG=/etc/kubernetes/admin.conf kubectl get nodes || true
echo "=========================================="
