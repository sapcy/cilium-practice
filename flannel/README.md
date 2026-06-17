# Kubernetes + Flannel 실습 환경 (AWS + Terraform)

**Cilium 실습** [`../cilium`](../cilium) README **Practice 3-7 Part A**(Standard CNI Pod ingress)를 AWS에서 수행하기 위한 **최소** kubeadm + **Flannel** + **kube-proxy** 클러스터입니다.

Cilium·Hubble·Encryption·eBPF 실습은 포함하지 않습니다.

## 목적

- 보유 Standard CNI 클러스터가 없을 때 **3-7 Part A**를 AWS에서 재현
- **tiefighter → deathstar** (`starwars` NS)로 Cilium 클러스터(Part B)와 **동일 워크로드** 비교
- iptables **FORWARD 증가**, `flannel.1` / `veth`, **kube-proxy Running** 확인

## 아키텍처

```
ap-northeast-2 (기본)
└── VPC (10.0.0.0/16)
    └── Public Subnet
        ├── control-plane (kubeadm init)
        └── worker × N (SSM join)
```

| 구성 | 값 |
|------|-----|
| CNI | **Flannel** (`kube-flannel-ds`) |
| Service LB | **kube-proxy** (kubeadm 기본) |
| Pod CIDR | `10.244.0.0/16` (tfvars `pod_network_cidr`) |
| 워크로드 | **Star Wars Demo** → `starwars` NS (`tiefighter`, `deathstar`, `xwing`) — Cilium Part B와 **동일** |

## Star Wars Demo (3-7 비교용)

부팅 시 `starwars_setup.sh.tpl`이 다음을 수행합니다.

1. Cilium 공식 manifest 다운로드 → `/root/manifests/starwars-http-sw-app.yaml`
2. Kustomize 패치(`manifests/starwars/`) — **tiefighter=control-plane**, **deathstar=worker**, podAntiAffinity
3. `/root/setup-starwars-demo.sh` 실행 — `starwars` NS 배포 + 노드 분리 검증

> **3-7 ingress 실습**: `worker_count = 1`(control-plane + worker 1대). bootstrap이 **CP taint를 제거**하고, Kustomize **nodeAffinity**로 tiefighter→CP·deathstar→worker 분리.

**수동 재설치** (Pod 삭제·재실습 시):

```bash
sudo -i
bash /root/setup-starwars-demo.sh
kubectl get pods,svc -n starwars -o wide
```

**정리**:

```bash
bash /root/cleanup-starwars-demo.sh
```

## 배포

```bash
cd cilium-practice/flannel
cp terraform.tfvars.example terraform.tfvars
# allowed_ssh_cidr, ssh_public_key 수정

terraform init
terraform plan
terraform apply
```

부팅 완료 마커 (control-plane):

- `/root/flannel-cluster-ready` — kubeadm + Flannel + kube-proxy
- `/root/flannel-starwars-ready` — Star Wars Demo
- `/root/flannel-practice3-ready` — tcpdump + `practice3-pod-ingress-env.sh`

### 접속

```bash
terraform output ssh_command
ssh -i <key> ubuntu@<control-plane-ip>
sudo -i
bash /root/practice3-pod-ingress-env.sh
```

## Practice 3-7 Part A 실습

상세 절차: **[Cilium README 3-7 Part A](../cilium/README.md#part-a--standard-cni-클러스터-보유-환경-또는-aws-flannel)**.

### 1) control-plane — 변수 수집

```bash
sudo -i
bash /root/practice3-pod-ingress-env.sh
cat /root/practice3-pod-ingress-worker.env
```

### 2) worker — env 복사·관측 (deathstar Pod가 worker에 있을 때)

```bash
# control-plane
scp -i <key> /root/practice3-pod-ingress-worker.env \
           /root/practice3-pod-ingress-worker.sh ubuntu@<worker-ip>:/tmp/

# worker
sudo cp /tmp/practice3-pod-ingress-worker.* /root/
sudo -i
source /root/practice3-pod-ingress-worker.env
bash /root/practice3-pod-ingress-worker.sh discover-pod-path
bash /root/practice3-pod-ingress-worker.sh iptables-before
bash /root/practice3-pod-ingress-worker.sh capture-ingress   # 30s, NIC+pod-veth → /var/log/practice3-ingress/last/*.log
# 캡처 중 control-plane: kubectl exec -n starwars tiefighter -- curl -sf -XPOST http://deathstar.starwars.svc.cluster.local/v1/request-landing
less /var/log/practice3-ingress/last/nic.log
less /var/log/practice3-ingress/last/pod-veth.log   # Pod TCP — Flannel이면 cni0일 수 있음 (00-discover.txt POD_CAP_DEV)
bash /root/practice3-pod-ingress-worker.sh iptables-after
less /var/log/practice3-ingress/last/04-iptables-compare.txt
```

> control-plane에서 `tcpdump`만 돌리면 **0건** — 반드시 **deathstar worker**에서 `source worker.env` 후 캡처.

**예상 (Part A)**

| 항목 | 이 클러스터 |
|------|-------------|
| CNI | `kube-flannel-ds` |
| kube-proxy | **Running** |
| `cilium_host` | **없음** |
| curl 후 FORWARD | **증가** |

Part B는 [`../cilium`](../cilium) Terraform 클러스터에서 동일 README **3-7 Part B** 진행.

## 부트스트랩 스크립트

| 경로 | 설명 |
|------|------|
| `/root/manifests/starwars-http-sw-app.yaml` | Star Wars Demo base manifest |
| `/root/manifests/starwars/` | Kustomize — tiefighter↔deathstar **노드 분리** 패치 |
| `/root/setup-starwars-demo.sh` | `starwars` NS 배포 + 노드 분리 검증 + 워밍업 curl |
| `/root/cleanup-starwars-demo.sh` | Star Wars 삭제 |
| `/root/practice3-pod-ingress-env.sh` | **control-plane** — kubectl 변수 → `worker.env` |
| `/root/practice3-pod-ingress-worker.env` | master에서 생성·worker로 scp |
| `/root/practice3-pod-ingress-worker.sh` | **worker** — tcpdump/iptables (`source` 후) |

## user_data 변경 반영

`user_data_replace_on_change = false` 이므로 tpl 수정 후:

```bash
terraform apply -replace='aws_instance.control_plane' -replace='aws_instance.workers[0]'
```

## 정리

```bash
terraform destroy
```

## 예상 비용

Cilium 실습 환경과 동일 규모 (t3a.large × 3, On-Demand 기준 시간당 수 USD). Spot(`enable_spot=true`)으로 절감 가능.
