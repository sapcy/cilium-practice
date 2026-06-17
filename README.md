# Cilium Practice

AWS EC2 + kubeadm 기반 **Cilium·Flannel 실습 환경**을 Terraform으로 구성하는 저장소입니다.  
Star Wars Demo 워크로드와 Practice 3-7(Pod ingress) 비교 실습에 쓰이는 **공통 manifest·스크립트**와, CNI별 **독립 Terraform 스택**으로 나뉩니다.

## 디렉터리 구조

```
cilium-practice/
├── cilium/          # Cilium CNI + Hubble + Encryption + eBPF 실습 (메인)
├── flannel/         # Flannel CNI + kube-proxy (3-7 Part A 비교용 최소 스택)
├── manifests/       # Star Wars Demo Kustomize (노드 분리 패치)
└── scripts/         # Star Wars Demo 배포·정리 스크립트 (양 스택 공통)
```

## `cilium/` — Cilium 실습 환경

Cilium을 CNI로 쓰는 **풀 스택** 실습입니다.

| 항목 | 내용 |
|------|------|
| 인프라 | VPC, control-plane + worker, SSM join |
| CNI | Cilium (kube-proxy replacement 기본) |
| 부가 기능 | Hubble Relay/UI, L7 proxy, Transparent Encryption |
| 실습 | Practice 1 Star Wars L3/L4/L7 정책, Practice 2 IPsec, Practice 3 eBPF·ingress |
| 상세 가이드 | [`cilium/README.md`](cilium/README.md) |

부팅 시 `user_data`가 kubeadm·Cilium 설치, practice tpl, 공통 `manifests/`·`scripts/`를 EC2에 배치합니다.

## `flannel/` — Flannel 비교 환경

**Cilium README Practice 3-7 Part A**(Standard CNI Pod ingress)를 Flannel + kube-proxy 환경에서 재현하는 **최소 스택**입니다.

| 항목 | 내용 |
|------|------|
| CNI | Flannel (`kube-flannel-ds`) |
| Service LB | kube-proxy (kubeadm 기본) |
| 목적 | Cilium(Part B)과 **동일 Star Wars 워크로드**로 iptables FORWARD·VXLAN·veth 비교 |
| 상세 가이드 | [`flannel/README.md`](flannel/README.md) |

Cilium·Hubble·Encryption 실습은 포함하지 않습니다.

## `manifests/` — 공통 Kubernetes manifest

Terraform `cilium/`·`flannel/` 양쪽에서 참조하는 **Star Wars Demo Kustomize**입니다.

```
manifests/
└── starwars/
    ├── kustomization.yaml      # Cilium 공식 http-sw-app + 패치 병합
    └── scheduling-patch.yaml   # tiefighter→CP, deathstar→worker (3-7 ingress)
```

- **tiefighter**: control-plane 노드에 스케줄 (`nodeAffinity`)
- **deathstar**: worker 노드에 스케줄 + podAntiAffinity로 tiefighter와 분리
- 부팅 후 EC2에서는 `/root/manifests/starwars/`로 복사되어 `kubectl apply -k`에 사용됩니다.

## `scripts/` — 공통 운영 스크립트

클러스터 부트스트랩·수동 재실습 시 사용하는 셸 스크립트입니다. `cilium/`·`flannel/`의 `user_data`가 동일 파일을 설치합니다.

| 파일 | 역할 |
|------|------|
| `setup-starwars-demo.sh` | Cilium 공식 manifest 확보 → `starwars` NS 배포, 노드 분리 검증 |
| `cleanup-starwars-demo.sh` | Star Wars NS·CNP·ready 마커 제거 |

EC2 control-plane에서의 일반적인 사용:

```bash
sudo -i
bash /root/setup-starwars-demo.sh
kubectl get pods,svc -n starwars -o wide

# 정리
bash /root/cleanup-starwars-demo.sh
```

## 어떤 스택을 쓸까?

| 목적 | 디렉터리 |
|------|----------|
| CiliumNetworkPolicy, Hubble, Encryption, eBPF 전체 실습 | [`cilium/`](cilium/) |
| Flannel vs Cilium ingress 경로 비교 (3-7) | [`flannel/`](flannel/) + [`cilium/`](cilium/) |
| 워크로드 YAML·노드 스케줄링만 수정 | [`manifests/starwars/`](manifests/starwars/) |
| Demo 배포/삭제 로직 수정 | [`scripts/`](scripts/) |

## 빠른 시작

**Cilium 클러스터**

```bash
cd cilium
cp terraform.tfvars.example terraform.tfvars
# allowed_ssh_cidr, ssh_public_key 등 수정
terraform init && terraform apply
```

**Flannel 클러스터** (비교용)

```bash
cd flannel
cp terraform.tfvars.example terraform.tfvars
terraform init && terraform apply
```

배포·실습 절차·변수 설명은 각 하위 [`cilium/README.md`](cilium/README.md), [`flannel/README.md`](flannel/README.md)를 참고하세요.
