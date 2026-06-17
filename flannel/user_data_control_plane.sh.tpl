#!/usr/bin/env bash
set -euxo pipefail

LOGFILE="/var/log/k8s-init.log"
exec > >(tee -a "$LOGFILE") 2>&1

echo "=========================================="
echo "[INFO] Flannel control-plane init: $(date)"
echo "=========================================="

K8S_VERSION="${kubernetes_version}"
POD_CIDR="${pod_network_cidr}"
FLANNEL_URL="${flannel_manifest_url}"
SSM_PARAM_PATH="${ssm_param_path}"
AWS_REGION="${aws_region}"
WORKER_COUNT="${worker_count}"

IMDS_TOKEN=$(curl -sf -X PUT "http://169.254.169.254/latest/api/token" \
  -H "X-aws-ec2-metadata-token-ttl-seconds: 60")
PRIVATE_IP=$(curl -sf -H "X-aws-ec2-metadata-token: $IMDS_TOKEN" \
  http://169.254.169.254/latest/meta-data/local-ipv4)

echo "[INFO] Private IP: $PRIVATE_IP"

swapoff -a
sed -i '/\bswap\b/d' /etc/fstab

cat > /etc/modules-load.d/k8s.conf <<'EOF'
overlay
br_netfilter
EOF
modprobe overlay
modprobe br_netfilter

cat > /etc/sysctl.d/k8s.conf <<'EOF'
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system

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

mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
systemctl enable --now containerd
systemctl restart containerd

cat > /etc/crictl.yaml <<'EOF'
runtime-endpoint: unix:///run/containerd/containerd.sock
image-endpoint: unix:///run/containerd/containerd.sock
timeout: 30
debug: false
EOF

curl -fsSL "https://pkgs.k8s.io/core:/stable:/v$${K8S_VERSION}/deb/Release.key" \
  | gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
chmod a+r /etc/apt/keyrings/kubernetes-apt-keyring.gpg

echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] \
https://pkgs.k8s.io/core:/stable:/v$${K8S_VERSION}/deb/ /" \
  > /etc/apt/sources.list.d/kubernetes.list

apt-get update -y
apt-get install -y kubelet kubeadm kubectl cri-tools
apt-mark hold kubelet kubeadm kubectl

systemctl stop kubelet 2>/dev/null || true
systemctl disable kubelet 2>/dev/null || true

mkdir -p /etc/systemd/system/kubelet.service.d
cat > /etc/systemd/system/kubelet.service.d/10-containerd.conf <<'EOF'
[Service]
Environment="KUBELET_EXTRA_ARGS=--container-runtime-endpoint=unix:///run/containerd/containerd.sock"
EOF
systemctl daemon-reload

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

systemctl enable kubelet
systemctl restart kubelet

echo "[INFO] Waiting for control plane static pods..."
for i in $(seq 1 60); do
  if crictl ps 2>/dev/null | grep -qE 'kube-apiserver|etcd'; then
    echo "[INFO] Control plane containers running (attempt $i)"
    break
  fi
  sleep 5
done

mkdir -p /home/ubuntu/.kube
cp /etc/kubernetes/admin.conf /home/ubuntu/.kube/config
chown ubuntu:ubuntu /home/ubuntu/.kube/config
export KUBECONFIG=/etc/kubernetes/admin.conf

count_ready_nodes() {
  kubectl get nodes -o jsonpath='{range .items[*]}{range .status.conditions[?(@.type=="Ready")]}{.status}{"\n"}{end}{end}' 2>/dev/null \
    | grep -c '^True$' || true
}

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

echo "[INFO] Publishing kubeadm join command to SSM..."
JOIN_CMD=""
for i in $(seq 1 60); do
  if kubectl cluster-info &>/dev/null; then
    if JOIN_CMD=$(kubeadm token create --print-join-command 2>/dev/null) && [[ "$JOIN_CMD" == kubeadm\ join* ]]; then
      break
    fi
  fi
  sleep 5
done

if [[ -z "$JOIN_CMD" || "$JOIN_CMD" != kubeadm\ join* ]]; then
  echo "[ERROR] Failed to create kubeadm join command" >&2
  exit 1
fi

aws ssm put-parameter \
  --region "$AWS_REGION" \
  --name "$SSM_PARAM_PATH" \
  --value "$JOIN_CMD" \
  --type "SecureString" \
  --overwrite

if [ "$WORKER_COUNT" -gt 0 ]; then
  EXPECTED_NODES=$((WORKER_COUNT + 1))
  echo "[INFO] Waiting for $WORKER_COUNT worker(s) to register..."
  for i in $(seq 1 120); do
    NODE_COUNT=$(kubectl get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')
    if [ "$${NODE_COUNT:-0}" -ge "$EXPECTED_NODES" ]; then
      kubectl get nodes -o wide
      break
    fi
    sleep 10
  done
fi

echo "[INFO] Installing Flannel CNI from $FLANNEL_URL"
kubectl apply -f "$FLANNEL_URL"

echo "[INFO] Waiting for Flannel DaemonSet..."
kubectl -n kube-flannel rollout status daemonset/kube-flannel-ds --timeout=300s || true

echo "[INFO] Verifying kube-proxy (Standard Service LB)..."
kubectl -n kube-system get ds kube-proxy -o wide
kubectl -n kube-system rollout status daemonset/kube-proxy --timeout=300s || true

EXPECTED_NODES=$((WORKER_COUNT + 1))
echo "[INFO] Waiting for all nodes Ready ($EXPECTED_NODES)..."
for i in $(seq 1 120); do
  READY_COUNT=$(count_ready_nodes)
  if [ "$${READY_COUNT:-0}" -ge "$EXPECTED_NODES" ]; then
    kubectl get nodes -o wide
    break
  fi
  sleep 10
done

mkdir -p /root/.kube
cp -f /etc/kubernetes/admin.conf /root/.kube/config
chmod 600 /root/.kube/config

if ! grep -q 'CKS_FLANNEL_KUBECTL_ENV' /root/.bashrc 2>/dev/null; then
  cat >> /root/.bashrc <<'EOF'

# CKS_FLANNEL_KUBECTL_ENV
export KUBECONFIG=/root/.kube/config
alias k=kubectl
if command -v kubectl &>/dev/null; then
  source <(kubectl completion bash)
  complete -o default -F __start_kubectl k 2>/dev/null || true
fi
EOF
fi

# Lab (worker_count>=1 포함): control-plane taint 제거 → CP에도 워크로드 스케줄 가능
# 3-7 tiefighter↔deathstar 노드 분리는 starwars Kustomize nodeAffinity가 담당
echo "[INFO] Removing control-plane taints (worker_count=$WORKER_COUNT)"
kubectl taint nodes --all node-role.kubernetes.io/control-plane- 2>/dev/null || true
kubectl taint nodes --all node-role.kubernetes.io/master- 2>/dev/null || true

kubectl get pods -n kube-system -o wide | grep -E 'flannel|kube-proxy|coredns' || true
touch /root/flannel-cluster-ready
echo "[INFO] Flannel cluster bootstrap DONE: $(date)"
