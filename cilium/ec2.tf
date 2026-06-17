# ============================================================
# Ubuntu 22.04 LTS AMI (x86_64)
# ============================================================

data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*"]
  }

  filter {
    name   = "architecture"
    values = ["x86_64"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }

  filter {
    name   = "state"
    values = ["available"]
  }
}

# ============================================================
# SSH Key Pair
# ============================================================

locals {
  create_key_pair    = var.ssh_public_key != ""
  effective_key_name = local.create_key_pair ? aws_key_pair.generated[0].key_name : var.key_pair_name
}

resource "aws_key_pair" "generated" {
  count      = local.create_key_pair ? 1 : 0
  key_name   = "${var.cluster_name}-key"
  public_key = var.ssh_public_key

  tags = { Name = "${var.cluster_name}-key" }
}

# ============================================================
# SSM Parameter (join command 저장소, 초기값 없이 생성)
# - terraform destroy 시 자동 삭제됨
# ============================================================

resource "aws_ssm_parameter" "join_command" {
  name        = var.ssm_join_command_path
  description = "kubeadm join command for ${var.cluster_name} worker nodes"
  type        = "SecureString"
  value       = "placeholder"  # control-plane user_data가 실제 값으로 덮어씀
  overwrite   = true

  lifecycle {
    ignore_changes = [value]
  }

  tags = { Name = "${var.cluster_name}-join-command" }
}

# ============================================================
# User Data 렌더링
# ============================================================

locals {
  control_plane_user_data_full = templatefile("${path.module}/user_data_control_plane.sh.tpl", {
    kubernetes_version     = var.kubernetes_version
    pod_network_cidr       = var.pod_network_cidr
    cilium_cli_version     = var.cilium_cli_version
    cilium_version         = var.cilium_version
    enable_hubble          = var.enable_hubble
    enable_cilium_l7_proxy = var.enable_cilium_l7_proxy
    kube_proxy_replacement = var.kube_proxy_replacement
    ssm_param_path         = var.ssm_join_command_path
    aws_region             = var.aws_region
    worker_count           = var.worker_count
    hubble_ui_port          = var.hubble_ui_port
    hubble_relay_port       = var.hubble_relay_port
    hubble_ui_target_port   = var.hubble_ui_target_port
    hubble_relay_svc_port   = var.hubble_relay_svc_port
  })

  practice1_cilium_network_policy = templatefile(
    "${path.module}/practice1_cilium_network_policy.sh.tpl",
    {
      cilium_version = var.cilium_version
    }
  )

  practice2_cilium_transparent_encryption = templatefile(
    "${path.module}/practice2_cilium_transparent_encryption.sh.tpl",
    {}
  )

  practice3_cilium_ebpf_networking = templatefile(
    "${path.module}/practice3_cilium_ebpf_networking.sh.tpl",
    {}
  )

  practice3_worker_script_install = <<-INSTALL
cat <<'__P3_WORKER_SCRIPT__' > /root/practice3-pod-ingress-worker.sh
${file("${path.module}/scripts/practice3-pod-ingress-worker.sh")}
__P3_WORKER_SCRIPT__
chmod +x /root/practice3-pod-ingress-worker.sh
INSTALL

  practice3_env_script_install = <<-INSTALL
cat <<'__P3_ENV_SCRIPT__' > /root/practice3-pod-ingress-env.sh
${file("${path.module}/scripts/practice3-pod-ingress-env.sh")}
__P3_ENV_SCRIPT__
chmod +x /root/practice3-pod-ingress-env.sh
INSTALL

  starwars_assets_install = <<-INSTALL
mkdir -p /root/manifests/starwars
cat <<'__STARWARS_KUST__' > /root/manifests/starwars/kustomization.yaml
${file("${path.module}/../manifests/starwars/kustomization.yaml")}
__STARWARS_KUST__
cat <<'__STARWARS_PATCH__' > /root/manifests/starwars/scheduling-patch.yaml
${file("${path.module}/../manifests/starwars/scheduling-patch.yaml")}
__STARWARS_PATCH__
cat <<'__STARWARS_SETUP__' > /root/setup-starwars-demo.sh
${file("${path.module}/../scripts/setup-starwars-demo.sh")}
__STARWARS_SETUP__
chmod +x /root/setup-starwars-demo.sh
cat <<'__STARWARS_CLEAN__' > /root/cleanup-starwars-demo.sh
${file("${path.module}/../scripts/cleanup-starwars-demo.sh")}
__STARWARS_CLEAN__
chmod +x /root/cleanup-starwars-demo.sh
INSTALL

  # kubeadm+Cilium+Hubble → practice1 → practice2 Encryption → practice3 eBPF
  # CP user_data gzip ≤16KB — worker 스크립트(~24KB)는 worker EC2에만 (deathstar는 worker)
  control_plane_user_data_plain = join("\n", [
    local.control_plane_user_data_full,
    local.starwars_assets_install,
    local.practice1_cilium_network_policy,
    local.practice2_cilium_transparent_encryption,
    local.practice3_cilium_ebpf_networking,
    local.practice3_env_script_install,
  ])


  worker_user_data_plain = join("\n", [
    templatefile("${path.module}/user_data_worker.sh.tpl", {
      kubernetes_version = var.kubernetes_version
      ssm_param_path     = var.ssm_join_command_path
      aws_region         = var.aws_region
      cluster_name       = var.cluster_name
    }),
    "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tcpdump iproute2 jq bridge-utils 2>/dev/null || true",
    local.practice3_worker_script_install,
  ])
}

data "external" "control_plane_user_data_gzip" {
  program = ["python3", "${path.module}/scripts/gzip_user_data_b64.py"]

  query = {
    content = local.control_plane_user_data_plain
  }
}

data "external" "worker_user_data_gzip" {
  program = ["python3", "${path.module}/scripts/gzip_user_data_b64.py"]

  query = {
    content = local.worker_user_data_plain
  }
}

locals {
  # EC2 user_data: API 한도 16KB(=gzip 바이너리, base64 전). cloud-init이 gzip 자동 해제.
  control_plane_user_data_gzip_base64 = data.external.control_plane_user_data_gzip.result.base64
  worker_user_data_gzip_base64        = data.external.worker_user_data_gzip.result.base64
  control_plane_user_data_gzip_bytes  = tonumber(data.external.control_plane_user_data_gzip.result.gzip_bytes)
  worker_user_data_gzip_bytes          = tonumber(data.external.worker_user_data_gzip.result.gzip_bytes)
}

check "control_plane_user_data_size" {
  assert {
    condition     = local.control_plane_user_data_gzip_bytes <= 16384
    error_message = "control-plane user_data gzip ${local.control_plane_user_data_gzip_bytes} bytes exceeds EC2 limit 16384 — shrink tpl/scripts or split bootstrap"
  }
}

check "worker_user_data_size" {
  assert {
    condition     = local.worker_user_data_gzip_bytes <= 16384
    error_message = "worker user_data gzip ${local.worker_user_data_gzip_bytes} bytes exceeds EC2 limit 16384"
  }
}

# ============================================================
# Control Plane EC2
# ============================================================

resource "aws_instance" "control_plane" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = var.control_plane_instance_type
  subnet_id              = aws_subnet.public.id
  vpc_security_group_ids = [aws_security_group.k8s.id]
  key_name               = local.effective_key_name
  iam_instance_profile   = aws_iam_instance_profile.control_plane.name
  user_data_base64            = local.control_plane_user_data_gzip_base64
  user_data_replace_on_change = false

  dynamic "instance_market_options" {
    for_each = var.enable_spot ? [1] : []
    content {
      market_type = "spot"
      spot_options {
        instance_interruption_behavior = "terminate"
      }
    }
  }

  credit_specification {
    cpu_credits = "standard"
  }

  root_block_device {
    volume_type           = var.root_volume_type
    volume_size           = var.root_volume_size
    encrypted             = var.enable_ebs_encryption
    delete_on_termination = true
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"  # IMDSv2 강제
    http_put_response_hop_limit = 2
  }

  tags = {
    Name = "${var.cluster_name}-control-plane"
    Role = "control-plane"
  }

  depends_on = [aws_ssm_parameter.join_command]
}

# ============================================================
# Worker EC2
# ============================================================

resource "aws_instance" "workers" {
  count                  = var.worker_count
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = var.worker_instance_type
  subnet_id              = aws_subnet.public.id
  vpc_security_group_ids = [aws_security_group.k8s.id]
  key_name               = local.effective_key_name
  iam_instance_profile   = aws_iam_instance_profile.worker.name
  user_data_base64            = local.worker_user_data_gzip_base64
  user_data_replace_on_change = false

  dynamic "instance_market_options" {
    for_each = var.enable_spot ? [1] : []
    content {
      market_type = "spot"
      spot_options {
        instance_interruption_behavior = "terminate"
      }
    }
  }

  credit_specification {
    cpu_credits = "standard"
  }

  root_block_device {
    volume_type           = var.root_volume_type
    volume_size           = var.root_volume_size
    encrypted             = var.enable_ebs_encryption
    delete_on_termination = true
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"  # IMDSv2 강제
    http_put_response_hop_limit = 2
  }

  tags = {
    Name = "${var.cluster_name}-worker-${count.index + 1}"
    Role = "worker"
  }
}
