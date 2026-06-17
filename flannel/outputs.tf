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

output "ssm_join_command_path" {
  description = "kubeadm join command SSM Parameter 경로"
  value       = var.ssm_join_command_path
}

output "setup_starwars_command" {
  description = "Star Wars Demo 수동(재)설치 — Cilium 3-7 Part B와 동일 워크로드"
  value       = "ssh ... && sudo -i && bash /root/setup-starwars-demo.sh"
}

output "practice_3_7_hint" {
  description = "Cilium README Practice 3-7 Part A 시작 명령"
  value       = "sudo -i && bash /root/practice3-pod-ingress-env.sh  # README: cilium-practice/cilium 3-7 Part A"
}
