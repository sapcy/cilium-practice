# ============================================================
# Security Group
# ============================================================

resource "aws_security_group" "k8s" {
  name        = "${var.cluster_name}-sg"
  description = "Security group for CKS lab Kubernetes cluster nodes"
  vpc_id      = aws_vpc.main.id

  tags = {
    Name = "${var.cluster_name}-sg"
  }
}

# ────────────────────────────────────────────────────────────
# Inbound: SSH (22) - allowed_ssh_cidr 에서만
# ────────────────────────────────────────────────────────────
resource "aws_vpc_security_group_ingress_rule" "ssh" {
  for_each          = toset(var.allowed_ssh_cidr)
  security_group_id = aws_security_group.k8s.id
  description       = "SSH from allowed CIDR"
  from_port         = 22
  to_port           = 22
  ip_protocol       = "tcp"
  cidr_ipv4         = each.value

  tags = { Name = "${var.cluster_name}-sg-ssh" }
}

# ────────────────────────────────────────────────────────────
# Inbound: K8s API Server (6443) - allowed_ssh_cidr 에서
# ────────────────────────────────────────────────────────────
resource "aws_vpc_security_group_ingress_rule" "k8s_api_external" {
  for_each          = toset(var.allowed_ssh_cidr)
  security_group_id = aws_security_group.k8s.id
  description       = "K8s API Server from allowed CIDR"
  from_port         = 6443
  to_port           = 6443
  ip_protocol       = "tcp"
  cidr_ipv4         = each.value

  tags = { Name = "${var.cluster_name}-sg-api-external" }
}

# ────────────────────────────────────────────────────────────
# Inbound: Hubble UI port-forward (Mac → control-plane public IP)
# ────────────────────────────────────────────────────────────
resource "aws_vpc_security_group_ingress_rule" "hubble_ui" {
  for_each          = var.enable_hubble ? toset(var.allowed_ssh_cidr) : toset([])
  security_group_id = aws_security_group.k8s.id
  description       = "Hubble UI port-forward from allowed CIDR (local Mac browser)"
  from_port         = var.hubble_ui_port
  to_port           = var.hubble_ui_port
  ip_protocol       = "tcp"
  cidr_ipv4         = each.value

  tags = { Name = "${var.cluster_name}-sg-hubble-ui" }
}

# ────────────────────────────────────────────────────────────
# Inbound: K8s API Server (6443) - 같은 SG 내부 노드 간
# ────────────────────────────────────────────────────────────
resource "aws_vpc_security_group_ingress_rule" "k8s_api_internal" {
  security_group_id            = aws_security_group.k8s.id
  description                  = "K8s API Server from cluster nodes"
  from_port                    = 6443
  to_port                      = 6443
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.k8s.id

  tags = { Name = "${var.cluster_name}-sg-api-internal" }
}

# ────────────────────────────────────────────────────────────
# Inbound: 같은 SG 내부 노드 간 ALL traffic 허용
# (Cilium VXLAN/Geneve/health-check, kubelet, etcd, etc.)
# ────────────────────────────────────────────────────────────
resource "aws_vpc_security_group_ingress_rule" "all_internal" {
  security_group_id            = aws_security_group.k8s.id
  description                  = "All traffic between cluster nodes (Cilium, kubelet, etcd, etc.)"
  ip_protocol                  = "-1"
  referenced_security_group_id = aws_security_group.k8s.id

  tags = { Name = "${var.cluster_name}-sg-all-internal" }
}

# ────────────────────────────────────────────────────────────
# Outbound: 전체 허용
# ────────────────────────────────────────────────────────────
resource "aws_vpc_security_group_egress_rule" "all_outbound" {
  security_group_id = aws_security_group.k8s.id
  description       = "All outbound traffic"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"

  tags = { Name = "${var.cluster_name}-sg-egress" }
}
