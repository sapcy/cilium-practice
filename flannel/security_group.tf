resource "aws_security_group" "k8s" {
  name        = "${var.cluster_name}-sg"
  description = "Security group for Flannel Kubernetes lab nodes"
  vpc_id      = aws_vpc.main.id

  tags = {
    Name = "${var.cluster_name}-sg"
  }
}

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

resource "aws_vpc_security_group_ingress_rule" "k8s_api_internal" {
  security_group_id            = aws_security_group.k8s.id
  description                  = "K8s API Server from cluster nodes"
  from_port                    = 6443
  to_port                      = 6443
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.k8s.id

  tags = { Name = "${var.cluster_name}-sg-api-internal" }
}

resource "aws_vpc_security_group_ingress_rule" "all_internal" {
  security_group_id            = aws_security_group.k8s.id
  description                  = "All traffic between cluster nodes (Flannel VXLAN, kubelet, etc.)"
  ip_protocol                  = "-1"
  referenced_security_group_id = aws_security_group.k8s.id

  tags = { Name = "${var.cluster_name}-sg-all-internal" }
}

resource "aws_vpc_security_group_egress_rule" "all_outbound" {
  security_group_id = aws_security_group.k8s.id
  description       = "All outbound traffic"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"

  tags = { Name = "${var.cluster_name}-sg-egress" }
}
