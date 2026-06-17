#!/usr/bin/env bash
set -euxo pipefail

LOGFILE="/var/log/k8s-init.log"
exec > >(tee -a "$LOGFILE") 2>&1

echo "=========================================="
echo "[INFO] Worker init started: $(date)"
echo "=========================================="

# ============================================================
# 0. 변수
# ============================================================

K8S_VERSION="${kubernetes_version}"
SSM_PARAM_PATH="${ssm_param_path}"
AWS_REGION="${aws_region}"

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

# init/join 전 standalone kubelet 기동 방지
systemctl stop kubelet 2>/dev/null || true
systemctl disable kubelet 2>/dev/null || true

mkdir -p /etc/systemd/system/kubelet.service.d
cat > /etc/systemd/system/kubelet.service.d/10-containerd.conf <<'EOF'
[Service]
Environment="KUBELET_EXTRA_ARGS=--container-runtime-endpoint=unix:///run/containerd/containerd.sock"
EOF

systemctl daemon-reload

# ============================================================
# 4. AWS CLI 설치
# ============================================================

if ! command -v aws &> /dev/null; then
  apt-get install -y unzip
  AWSCLI_ARCH=$(uname -m)
  case "$AWSCLI_ARCH" in
    x86_64) AWSCLI_ARCH=x86_64 ;;
    aarch64) AWSCLI_ARCH=aarch64 ;;
  esac
  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$${AWSCLI_ARCH}.zip" -o /tmp/awscliv2.zip
  unzip -q /tmp/awscliv2.zip -d /tmp/awscli
  /tmp/awscli/aws/install
fi

# ============================================================
# 5. SSM에서 join command 폴링 후 kubeadm join 실행
#    control-plane보다 먼저 기동될 수 있으므로 최대 30분 재시도
# ============================================================

echo "[INFO] Waiting for join command in SSM: $SSM_PARAM_PATH"

MAX_ATTEMPTS=180   # 10초 간격 × 180 = 30분
ATTEMPT=0

while true; do
  ATTEMPT=$(( ATTEMPT + 1 ))

  JOIN_CMD=$(aws ssm get-parameter \
    --region "$AWS_REGION" \
    --name "$SSM_PARAM_PATH" \
    --with-decryption \
    --query "Parameter.Value" \
    --output text 2>/dev/null || true)

  # placeholder·빈값·kubeadm join 형식이 아니면 대기
  if [[ -n "$JOIN_CMD" && "$JOIN_CMD" != "placeholder" && "$JOIN_CMD" == kubeadm\ join* ]]; then
    echo "[INFO] Join command received (attempt $ATTEMPT)"
    break
  fi

  if [ "$ATTEMPT" -ge "$MAX_ATTEMPTS" ]; then
    echo "[ERROR] Timed out waiting for join command after $ATTEMPT attempts." >&2
    exit 1
  fi

  echo "[INFO] Attempt $ATTEMPT/$MAX_ATTEMPTS — join command not ready, retrying in 10s..."
  sleep 10
done

# ============================================================
# 6. kubeadm join 실행
# ============================================================

echo "[INFO] Executing: $JOIN_CMD"
eval "$JOIN_CMD" 2>&1 | tee /var/log/kubeadm-join.log

JOIN_EXIT=$${PIPESTATUS[0]}
if [ "$JOIN_EXIT" -eq 0 ]; then
  systemctl enable kubelet
  systemctl restart kubelet
  echo "[INFO] kubeadm join SUCCESS: $(date)"
else
  echo "[ERROR] kubeadm join FAILED with exit code $JOIN_EXIT" >&2
  exit "$JOIN_EXIT"
fi

echo "=========================================="
echo "[INFO] Worker init DONE: $(date)"
echo "=========================================="
