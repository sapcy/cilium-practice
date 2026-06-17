# ============================================================
# 기본 설정
# ============================================================

variable "aws_region" {
  description = "AWS 리전"
  type        = string
  default     = "ap-northeast-2"
}

variable "cluster_name" {
  description = "클러스터 이름 (태그 및 리소스 명칭에 사용)"
  type        = string
  default     = "cilium-k8s"
}

variable "owner" {
  description = "리소스 소유자 (태그에 사용)"
  type        = string
  default     = "cks-user"
}

# ============================================================
# 네트워크
# ============================================================

variable "vpc_cidr" {
  description = "VPC CIDR 블록"
  type        = string
  default     = "10.0.0.0/16"
}

variable "public_subnet_cidr" {
  description = "Public Subnet CIDR 블록"
  type        = string
  default     = "10.0.1.0/24"
}

variable "availability_zone" {
  description = "사용할 가용 영역 (비워두면 리전 첫 번째 AZ 자동 선택)"
  type        = string
  default     = ""
}

variable "pod_network_cidr" {
  description = "kubeadm --pod-network-cidr 값"
  type        = string
  default     = "10.244.0.0/16"
}

# ============================================================
# 보안
# ============================================================

variable "allowed_ssh_cidr" {
  description = "SSH(22), K8s API(6443), Hubble UI port-forward 접근을 허용할 CIDR 목록 (보통 Mac 공인 IP /32)"
  type        = list(string)
  # 반드시 tfvars에서 자신의 IP로 제한할 것
  # 예: ["1.2.3.4/32"]
}

variable "hubble_ui_port" {
  description = "Hubble UI port-forward 로컬·Mac 브라우저 포트 (0.0.0.0 바인딩, SG 인바운드와 동일해야 함)"
  type        = number
  default     = 12000
}

variable "hubble_relay_port" {
  description = "Hubble Relay port-forward 로컬 포트 (hubble CLI, localhost만 사용)"
  type        = number
  default     = 4245
}

variable "hubble_ui_target_port" {
  description = "hubble-ui Pod 컨테이너 포트 (cilium hubble ui 와 동일, port-forward 원격 포트)"
  type        = number
  default     = 8081
}

variable "hubble_relay_svc_port" {
  description = "hubble-relay Service 포트 (port-forward 원격 포트, 보통 80)"
  type        = number
  default     = 80
}

# ============================================================
# SSH Key
# ============================================================

variable "ssh_public_key" {
  description = "AWS Key Pair 생성에 사용할 SSH 공개키 (내용 전체). key_pair_name과 함께 사용 불가"
  type        = string
  default     = ""
  sensitive   = true
}

variable "key_pair_name" {
  description = "기존 AWS Key Pair 이름 (ssh_public_key를 지정하면 새 Key Pair를 생성하므로 비워둘 것)"
  type        = string
  default     = ""
}

# ============================================================
# EC2 인스턴스
# ============================================================

variable "control_plane_instance_type" {
  description = "Control Plane EC2 인스턴스 타입"
  type        = string
  default     = "t3a.large"
}

variable "worker_instance_type" {
  description = "Worker EC2 인스턴스 타입"
  type        = string
  default     = "t3a.large"
}

variable "worker_count" {
  description = "Worker 노드 수"
  type        = number
  default     = 2
}

variable "root_volume_size" {
  description = "Root EBS 볼륨 크기 (GiB)"
  type        = number
  default     = 30
}

variable "root_volume_type" {
  description = "Root EBS 볼륨 타입"
  type        = string
  default     = "gp3"
}

variable "enable_ebs_encryption" {
  description = "EBS 볼륨 암호화 활성화 여부"
  type        = bool
  default     = true
}

variable "enable_spot" {
  description = "Spot Instance 사용 여부 (true: Spot, false: On-Demand)"
  type        = bool
  default     = false
}

# ============================================================
# Kubernetes
# ============================================================

variable "kubernetes_version" {
  description = "설치할 Kubernetes 마이너 버전 (apt repo 경로에 사용, 예: 1.30)"
  type        = string
  default     = "1.30"
}

# ============================================================
# Cilium
# ============================================================

variable "cilium_cli_version" {
  description = "Cilium CLI 버전 (GitHub release tag)"
  type        = string
  default     = "v0.16.24"
}

variable "cilium_version" {
  description = "Cilium 설치 버전"
  type        = string
  default     = "1.16.5"
}

variable "enable_hubble" {
  description = "Hubble 활성화 여부"
  type        = bool
  default     = true
}

variable "enable_cilium_l7_proxy" {
  description = "Cilium L7 Proxy 활성화 여부"
  type        = bool
  default     = true
}

variable "kube_proxy_replacement" {
  description = "Cilium kube-proxy replacement (true 권장 — Cilium Service LB)"
  type        = bool
  default     = true
}

# ============================================================
# IAM
# ============================================================

variable "enable_ssm_managed_instance" {
  description = "AmazonSSMManagedInstanceCore 정책을 EC2 Role에 추가할지 여부 (SSM Session Manager 접속 가능)"
  type        = bool
  default     = false
}

# ============================================================
# SSM Parameter Store
# ============================================================

variable "ssm_join_command_path" {
  description = "kubeadm join command를 저장할 SSM Parameter Store 경로"
  type        = string
  default     = "/cilium-k8s/kubeadm/join-command"
}
