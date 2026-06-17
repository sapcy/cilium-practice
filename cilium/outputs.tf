output "cluster_name" {
  description = "클러스터 이름"
  value       = var.cluster_name
}

output "region" {
  description = "AWS 리전"
  value       = var.aws_region
}

output "control_plane_public_ip" {
  description = "Control Plane 공개 IP"
  value       = aws_instance.control_plane.public_ip
}

output "worker_public_ips" {
  description = "Worker 노드 공개 IP 목록"
  value       = aws_instance.workers[*].public_ip
}

output "ssh_command" {
  description = "Control Plane SSH 접속 명령어"
  value       = "ssh -i <your-private-key> ubuntu@${aws_instance.control_plane.public_ip}"
}

output "kubeconfig_fetch_command" {
  description = "kubeconfig 로컬 복사 명령어"
  value       = "scp -i <your-private-key> ubuntu@${aws_instance.control_plane.public_ip}:/home/ubuntu/.kube/config ./kubeconfig-${var.cluster_name}"
}

output "ami_id" {
  description = "사용된 Ubuntu AMI ID"
  value       = data.aws_ami.ubuntu.id
}

output "ami_name" {
  description = "사용된 Ubuntu AMI 이름"
  value       = data.aws_ami.ubuntu.name
}

output "ssm_join_command_path" {
  description = "kubeadm join command가 저장된 SSM Parameter 경로"
  value       = var.ssm_join_command_path
}

output "vpc_id" {
  description = "VPC ID"
  value       = aws_vpc.main.id
}

output "public_subnet_id" {
  description = "Public Subnet ID"
  value       = aws_subnet.public.id
}

output "security_group_id" {
  description = "Security Group ID"
  value       = aws_security_group.k8s.id
}

output "hubble_ui_port" {
  description = "Hubble UI port-forward 로컬·SG 포트 (hubble-ports.env HUBBLE_UI_PORT)"
  value       = var.hubble_ui_port
}

output "hubble_relay_port" {
  description = "Hubble Relay port-forward 로컬 포트 (hubble CLI)"
  value       = var.hubble_relay_port
}

output "hubble_ui_target_port" {
  description = "hubble-ui Pod 컨테이너 포트 (port-forward 원격)"
  value       = var.hubble_ui_target_port
}

output "hubble_ui_url" {
  description = "Mac 브라우저 접속 URL (start-hubble-ui-port-forward.sh 실행 후, SG·스크립트 포트 일치)"
  value       = var.enable_hubble ? "http://${aws_instance.control_plane.public_ip}:${var.hubble_ui_port}" : null
}
