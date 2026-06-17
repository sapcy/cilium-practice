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
  default     = "cks-flannel"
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
  description = "kubeadm --pod-network-cidr 및 Flannel CIDR (기본 10.244.0.0/16)"
  type        = string
  default     = "10.244.0.0/16"
}

# ============================================================
# 보안
# ============================================================

variable "allowed_ssh_cidr" {
  description = "SSH(22), K8s API(6443) 접근을 허용할 CIDR 목록 (보통 Mac 공인 IP /32)"
  type        = list(string)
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
  description = "Worker 노드 수 (3-7 노드 간 트래픽 비교 시 1 이상 권장)"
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

variable "flannel_manifest_url" {
  description = "Flannel CNI manifest URL"
  type        = string
  default     = "https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml"
}

# ============================================================
# IAM
# ============================================================

variable "enable_ssm_managed_instance" {
  description = "AmazonSSMManagedInstanceCore 정책을 EC2 Role에 추가할지 여부"
  type        = bool
  default     = false
}

variable "ssm_join_command_path" {
  description = "kubeadm join command를 저장할 SSM Parameter Store 경로"
  type        = string
  default     = "/cks-flannel/kubeadm/join-command"
}
