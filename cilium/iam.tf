# ============================================================
# SSM Parameter ARN (권한 범위 제한용)
# ============================================================

locals {
  ssm_param_arn = "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter${var.ssm_join_command_path}"
}

data "aws_caller_identity" "current" {}

# ============================================================
# Control Plane IAM Role
# ============================================================

data "aws_iam_policy_document" "ec2_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "control_plane" {
  name               = "${var.cluster_name}-control-plane-role"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role.json

  tags = { Name = "${var.cluster_name}-control-plane-role" }
}

data "aws_iam_policy_document" "control_plane_ssm_put" {
  statement {
    sid    = "ManageJoinCommand"
    effect = "Allow"
    actions = [
      "ssm:PutParameter",
      "ssm:GetParameter",
      "ssm:DeleteParameter",
    ]
    resources = [local.ssm_param_arn]
  }
  statement {
    sid     = "DescribeParameters"
    effect  = "Allow"
    actions = ["ssm:DescribeParameters"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "control_plane_ssm" {
  name        = "${var.cluster_name}-control-plane-ssm-policy"
  description = "Allow control plane to write and verify kubeadm join command in SSM"
  policy      = data.aws_iam_policy_document.control_plane_ssm_put.json

  tags = { Name = "${var.cluster_name}-control-plane-ssm-policy" }
}

resource "aws_iam_role_policy_attachment" "control_plane_ssm" {
  role       = aws_iam_role.control_plane.name
  policy_arn = aws_iam_policy.control_plane_ssm.arn
}

resource "aws_iam_role_policy_attachment" "control_plane_ssm_managed" {
  count      = var.enable_ssm_managed_instance ? 1 : 0
  role       = aws_iam_role.control_plane.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "control_plane" {
  name = "${var.cluster_name}-control-plane-profile"
  role = aws_iam_role.control_plane.name

  tags = { Name = "${var.cluster_name}-control-plane-profile" }
}

# ============================================================
# Worker IAM Role
# ============================================================

resource "aws_iam_role" "worker" {
  name               = "${var.cluster_name}-worker-role"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role.json

  tags = { Name = "${var.cluster_name}-worker-role" }
}

data "aws_iam_policy_document" "worker_ssm_get" {
  statement {
    sid     = "GetJoinCommand"
    effect  = "Allow"
    actions = ["ssm:GetParameter"]
    resources = [local.ssm_param_arn]
  }
  statement {
    sid     = "DescribeParameters"
    effect  = "Allow"
    actions = ["ssm:DescribeParameters"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "worker_ssm" {
  name        = "${var.cluster_name}-worker-ssm-policy"
  description = "Allow worker nodes to read kubeadm join command from SSM"
  policy      = data.aws_iam_policy_document.worker_ssm_get.json

  tags = { Name = "${var.cluster_name}-worker-ssm-policy" }
}

resource "aws_iam_role_policy_attachment" "worker_ssm" {
  role       = aws_iam_role.worker.name
  policy_arn = aws_iam_policy.worker_ssm.arn
}

resource "aws_iam_role_policy_attachment" "worker_ssm_managed" {
  count      = var.enable_ssm_managed_instance ? 1 : 0
  role       = aws_iam_role.worker.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "worker" {
  name = "${var.cluster_name}-worker-profile"
  role = aws_iam_role.worker.name

  tags = { Name = "${var.cluster_name}-worker-profile" }
}
