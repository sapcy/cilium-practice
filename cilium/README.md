# Kubernetes + Cilium 실습 환경 (AWS + Terraform)

AWS EC2 + kubeadm + Cilium으로 CKS **CiliumNetworkPolicy(Star Wars Demo)**, **Hubble**, **Transparent Encryption(IPsec)**, **eBPF 네트워킹 스택** 실습 환경을 구성합니다.

## 목차

1. [아키텍처 및 환경 구성](#아키텍처-및-환경-구성)
2. [사전 준비](#사전-준비)
3. [클러스터 배포 (Terraform)](#클러스터-배포-terraform)
4. [Cilium 실습 가이드 (CLI)](#cilium-실습-가이드-cli)
5. [문제 해결](#문제-해결)
6. [변수 참고](#변수-참고)
7. [예상 비용](#예상-비용)

---

## 아키텍처 및 환경 구성

### 인프라

```
ap-northeast-2 (기본)
└── VPC (10.0.0.0/16)
    └── Public Subnet (10.0.1.0/24)
        ├── control-plane  (t3a.large, Ubuntu 22.04)
        ├── worker-1       (t3a.large)
        └── worker-N       (worker_count, 기본 1 — CP+worker 2노드)
```

| 구성 요소         | 선택                                                                    |
| ----------------- | ----------------------------------------------------------------------- |
| OS                | Ubuntu 22.04 LTS (Jammy)                                                |
| Container Runtime | containerd (`SystemdCgroup=true`)                                     |
| CNI               | Cilium (+ Hubble Relay/UI, tfvars `enable_hubble`)                    |
| Service LB        | **kube-proxy replacement** (`kube_proxy_replacement=true` 기본) |
| Worker Join       | control-plane →**SSM Parameter** → worker `user_data` 폴링    |
| 접속              | EC2 Public IP (EIP / NAT / LB 없음)                                     |

### 부트스트랩 흐름

**Control-plane** `user_data` (순서대로 실행):

| 순서 | tpl                                                | 내용                                                                                                                                   |
| ---- | -------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| 1    | `user_data_control_plane.sh.tpl`                 | kubeadm → SSM join → Cilium(**kubeProxyReplacement**) → **kube-proxy 제거** → Cilium Ready → Hubble CLI·port-forward |
| 2    | `practice1_cilium_network_policy.sh.tpl`         | Star Wars Demo manifest·정책 YAML·setup/cleanup 스크립트                                                                             |
| 3    | `practice2_cilium_transparent_encryption.sh.tpl` | encryption 데모 Pod 스크립트                                                                                                           |
| 4    | `practice3_cilium_ebpf_networking.sh.tpl`        | Practice 3용 `bpftool`·`iproute2` 설치 (실습 명령은 README)                                                                       |

**Worker** `user_data_worker.sh.tpl`: SSM에서 join 명령을 받을 때까지 폴링 후 `kubeadm join`.

> practice tpl을 합치면 user_data가 **16KB를 초과**하므로 **gzip + user_data_base64**로 전달합니다. tpl만 수정했을 때는 cloud-init이 재실행되지 않습니다 (`user_data_replace_on_change = false`) → EC2 **replace** 필요.

### 실습 방식

| 자동화 (부팅 시)                                                      | CLI로 수행 (README 실습 가이드)                                   |
| --------------------------------------------------------------------- | ----------------------------------------------------------------- |
| Star Wars Demo manifest·정책 YAML·스크립트 배치                     | `bash /root/setup-starwars-demo.sh`, `kubectl apply` 정책     |
| Hubble CLI 설치                                                       | `hubble observe`, Star Wars 트래픽 관찰, Hubble UI port-forward |
| encryption 데모 Pod 스크립트                                          | IPsec secret,`cilium upgrade`, tcpdump ESP                      |
| `bpftool`·`iproute2`·`jq`·`tcpdump` (Practice 3 bootstrap) | README 3-1~3-10, ingress 경로·tc·tcpdump                        |

control-plane **root** SSH 시: `KUBECONFIG`, `k`(kubectl alias), bash completion 자동 설정 (`/root/.bashrc`)

부팅 완료 마커: `cilium-hubble-ready`, `cilium-practice1-ready`, `cilium-practice2-encryption-ready`, `cilium-practice3-ready` (Star Wars 배포 후 `cilium-starwars-ready` 추가)

---

## 사전 준비

### 필요 도구

```bash
brew install terraform awscli kubectl   # Terraform 1.6+
```

### AWS 자격 증명

```bash
# 방법 A
aws configure

# 방법 B
export AWS_ACCESS_KEY_ID="AKIA..."
export AWS_SECRET_ACCESS_KEY="..."
export AWS_DEFAULT_REGION="ap-northeast-2"

# 방법 C (SSO)
aws sso login --profile my-profile
export AWS_PROFILE=my-profile
```

**최소 IAM 권한**: EC2, VPC/Subnet/IGW/RouteTable/SG, IAM Role·Policy·InstanceProfile, SSM ParameterStore (Put/Get/Delete).

### SSH Key

```bash
ssh-keygen -t ed25519 -f ~/.ssh/cilium-k8s -C "cilium-k8s"
cat ~/.ssh/cilium-k8s.pub   # tfvars ssh_public_key 또는 AWS 콘솔 등록
```

### 공인 IP (Security Group용)

```bash
curl -s https://checkip.amazonaws.com   # allowed_ssh_cidr에 /32로 추가
```

---

## 클러스터 배포 (Terraform)

작업 디렉터리: `cilium-practice/cilium`

### 1. `terraform.tfvars` 준비

```bash
cd cilium-practice/cilium
cp terraform.tfvars.example terraform.tfvars
```

**반드시 수정할 항목**:

| 변수                                      | 설명                                                                                    |
| ----------------------------------------- | --------------------------------------------------------------------------------------- |
| `allowed_ssh_cidr`                      | SSH(22)·API(6443)·Hubble UI 포트 허용 IP. 예:`["1.2.3.4/32"]` — `0.0.0.0/0` 금지 |
| `hubble_ui_port`                        | Hubble UI 로컬·SG 포트 (기본 `12000`, `/root/hubble-ports.env`와 동일)             |
| `hubble_relay_port`                     | Hubble Relay 로컬 포트 (기본 `4245`, localhost)                                       |
| `hubble_ui_target_port`                 | hubble-ui Pod 포트 (기본 `8081`, port-forward 원격)                                   |
| `ssh_public_key` 또는 `key_pair_name` | 새 Key Pair / 기존 Key Pair                                                             |
| `owner`                                 | 리소스 태그 식별자                                                                      |
| `worker_count`                          | 기본**`1`** (CP+worker). Practice 2 ESP 노드 간 관측은 **`2` 이상** 권장      |

전체 변수는 [변수 참고](#변수-참고)를 보세요.

### 2. `terraform init`

Provider·플러그인 설치 (**최초 1회**).

```bash
terraform init
```

### 3. `terraform plan`

생성·변경될 리소스 미리보기 (VPC, Subnet, SG, IAM, EC2, SSM 등).

```bash
terraform plan
```

### 4. `terraform apply`

```bash
terraform apply
# terraform apply -auto-approve
```

`yes` 후 control-plane `user_data`가 kubeadm · Cilium · 실습 파일을 설치합니다. **apply 직후에도 cloud-init 완료까지 약 3~8분** 더 걸릴 수 있습니다.

### 5. Output

```bash
terraform output
```

| Output                       | 설명                                | 활용                                        |
| ---------------------------- | ----------------------------------- | ------------------------------------------- |
| `cluster_name`             | 리소스 이름 접두사                  | kubeconfig 파일명 등                        |
| `region`                   | AWS 리전                            | CLI `--region`                            |
| `control_plane_public_ip`  | Control Plane 공인 IP               | SSH, API                                    |
| `worker_public_ips`        | Worker 공인 IP 목록                 | 노드별 확인                                 |
| `ssh_command`              | SSH 예시                            | `<your-private-key>` 교체                 |
| `kubeconfig_fetch_command` | kubeconfig `scp` 예시             | 로컬 kubectl                                |
| `ami_id` / `ami_name`    | Ubuntu 22.04 AMI                    | 문서화                                      |
| `ssm_join_command_path`    | join 명령 SSM 경로                  | Worker join                                 |
| `vpc_id`                   | VPC ID                              | 네트워크 확인                               |
| `public_subnet_id`         | Subnet ID                           |                                             |
| `security_group_id`        | Security Group ID                   |                                             |
| `hubble_ui_port`           | Hubble UI 로컬·SG 포트             | `hubble-ports.env`·port-forward·SG 일치 |
| `hubble_relay_port`        | Hubble Relay 로컬 포트              | `hubble observe` (localhost)              |
| `hubble_ui_url`            | `http://<cp-ip>:<hubble_ui_port>` | Practice 2-6 (`terraform output`)         |

**접속 예시**:

```bash
terraform output -raw control_plane_public_ip

ssh -i ~/.ssh/cilium-k8s ubuntu@$(terraform output -raw control_plane_public_ip)

scp -i ~/.ssh/cilium-k8s \
  ubuntu@$(terraform output -raw control_plane_public_ip):/home/ubuntu/.kube/config \
  ./kubeconfig-$(terraform output -raw cluster_name)
export KUBECONFIG=./kubeconfig-$(terraform output -raw cluster_name)
```

### 6. 배포 후 검증

**로컬 kubectl** (kubeconfig 복사 후):

```bash
kubectl get nodes -o wide
kubectl get pods -n kube-system -o wide
kubectl -n kube-system get pods -l k8s-app=cilium
kubectl -n kube-system get pods | grep -E 'cilium|hubble'
```

**예상 결과**

- `kubectl get nodes`: control-plane 1 + worker N,**STATUS=Ready**, VERSION`v1.30.x`
- `cilium` DaemonSet: 노드 수만큼`Running` (예: worker 2면 3/3)
- `hubble-relay`,`hubble-ui`:`Running` (worker에 스케줄,`enable_hubble=true`일 때)

```text
NAME            STATUS   ROLES           AGE   VERSION
ip-10-0-1-xx    Ready    control-plane   ...   v1.30.14
ip-10-0-1-yy    Ready    <none>          ...   v1.30.14

NAME           READY   STATUS    RESTARTS   AGE
cilium-xxxxx   1/1     Running   0          ...
hubble-relay-... 1/1   Running   0          ...
```

**control-plane SSH** (실습·Cilium CLI):

```bash
ls /root/cilium-practice1-ready /root/cilium-practice2-encryption-ready /root/cilium-practice3-ready
sudo tail -50 /var/log/k8s-init.log

# root 로그인 시 KUBECONFIG·k alias 자동 적용. 새 셸이면: source /root/.bashrc
k get nodes
cilium status --wait
hubble version
ls /root/setup-starwars-demo.sh /root/cleanup-starwars-demo.sh \
  /root/policy-starwars-l3-l4.yaml /root/policy-starwars-l7.yaml \
  /root/manifests/starwars-http-sw-app.yaml \
  /root/start-hubble-relay-port-forward.sh /root/start-hubble-ui-port-forward.sh \
  /root/setup-encryption-demo-pods.sh
command -v bpftool
```

**예상 결과**

- `cilium-practice1-ready`,`cilium-practice2-encryption-ready`,`cilium-practice3-ready` 파일 존재 (`practice3-ready` =`bpftool` 설치 완료)
- `cilium status --wait`:`Cluster Pods: ... OK`,`KubeProxyReplacement: True|Strict` (기본 tfvars)
- `kubectl -n kube-system get ds kube-proxy`:**Not found** (kube-proxy replacement 기본)
- `hubble version`: 버전 문자열 출력 (예:`hubble v1.x.x`)

검증이 끝나면 [Cilium 실습 가이드 (CLI)](#cilium-실습-가이드-cli)로 진행합니다.

### 7. 리소스 삭제

```bash
terraform destroy
# terraform destroy -auto-approve
```

**삭제 확인** (선택):

```bash
aws ec2 describe-instances \
  --filters "Name=tag:Project,Values=cilium-k8s" "Name=instance-state-name,Values=running" \
  --query "Reservations[].Instances[].{ID:InstanceId,State:State.Name}" \
  --output table

aws ssm get-parameter --name "/cilium-k8s/kubeadm/join-command" --region ap-northeast-2 2>/dev/null \
  && echo "SSM parameter still exists" || echo "SSM parameter deleted OK"
```

---

## Cilium 실습 가이드 (CLI)

control-plane에 **root**로 SSH하면 `k`(`kubectl` alias)와 tab completion이 적용됩니다. (`/root/.kube/config` 자동 사용)

### Hubble CLI 연결 (Practice 1·2·3 공통, 실습 전 1회)

`hubble observe`는 **Hubble Relay**에 연결되어야 합니다. Relay port-forward 없이 실행하면 `connection refused`(localhost:4245) 등이 납니다.

클러스터가 **Cilium 1.16.x**이고 Hubble CLI가 **1.18+**이면 기본 field mask 때문에 `invalid fieldmask`가 납니다. 아래 예시는 모두 **`--use-default-field-masks=false`** 를 포함합니다. (Hubble CLI **1.16.x**만 설치된 경우 `--experimental-use-default-field-masks=false`로 바꿉니다.)

```bash
# 별도 터미널에서 실행하거나 백그라운드(&)로 유지
bash /root/start-hubble-relay-port-forward.sh

hubble status
hubble version
```

**예상 결과**

```text
Healthcheck: OK
Relay:       OK
```

**`hubble observe` 필터 주의**

| 사용                                | 비고                                                                                                                                          |
| ----------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------- |
| `--use-default-field-masks=false` | Cilium**1.16.x** + Hubble CLI 1.18+ 조합에서 `invalid fieldmask` 방지 (1.16.x CLI는 `--experimental-use-default-field-masks=false`) |
| `--to-pod starwars/deathstar`     | deathstar**백엔드 Pod**로 향하는 트래픽 (권장)                                                                                          |
| `--from-pod starwars/tiefighter`  | tiefighter에서**나가는** 트래픽                                                                                                         |
| `--follow` (또는 `-f`)          | 실시간 출력                                                                                                                                   |
| `--namespace` + `--pod`         | **동시 사용 불가** — `starwars/deathstar` 형식만 사용                                                                                |
| `--protocol tcp` / `http`       | 소문자 (Hubble 1.16.x 기준)                                                                                                                   |

명령 전체를 따옴표로 감싸지 마세요. (`"hubble observe ..."` 한 덩어리로 실행하면 `command not found` 발생)

### Practice 1 — Star Wars Demo: CiliumNetworkPolicy

[Cilium 공식 Star Wars Demo](https://docs.cilium.io/en/stable/gettingstarted/demo/) 기반입니다.

데모 앱 YAML은 bootstrap 시 `/root/manifests/starwars-http-sw-app.yaml`에 저장됩니다. **`kubectl apply -k /root/manifests/starwars`** 로 배포하며, Kustomize가 **tiefighter=control-plane / deathstar=worker** 분리를 적용합니다. Terraform lab은 **`worker_count = 1`**(CP+worker)이며 bootstrap에서 **control-plane taint를 제거**해 CP에도 Pod 스케줄이 가능합니다.

> L7 HTTP 정책(1-6)에는 **`enable_cilium_l7_proxy = true`**(기본)가 필요합니다. Cilium L7 proxy(Envoy)가 HTTP method/path를 검사합니다.
>
> Hubble CLI는 bootstrap에서 설치됩니다. 아래 단계마다 **`hubble observe --use-default-field-masks=false`** 로 정책 적용 전/후 트래픽을 함께 확인할 수 있습니다.

#### 1-1. 데모 애플리케이션 배포

| 구성요소             | 설명                                                                                                    |
| -------------------- | ------------------------------------------------------------------------------------------------------- |
| **deathstar**  | HTTP Service + Deployment (**replica 1**, worker 노드), label `org=empire`, `class=deathstar` |
| **tiefighter** | 허용 client Pod (**control-plane**), label `org=empire` — 3-7용 nodeAffinity·toleration       |
| **xwing**      | 비허용 client Pod, label `org=alliance`                                                               |

데모는 **`starwars` 네임스페이스**에 배포됩니다 (`default` 아님). Hubble UI 네임스페이스 선택 목록에서 **`starwars`** 를 고릅니다.

```bash
bash /root/setup-starwars-demo.sh
```

**검증**

```bash
kubectl get pods,svc -n starwars
kubectl get ciliumendpoints
kubectl -n kube-system get pods -l k8s-app=cilium
kubectl -n kube-system exec ds/cilium -- cilium-dbg endpoint list
```

**예상 결과**

- `deathstar` Deployment Pod 1**개**`Running`
- `tiefighter`,`xwing` Pod 각**1개**`Running`
- `service/deathstar` ClusterIP 생성 (예:`10.96.x.x:80`)
- `/root/cilium-starwars-ready` 파일 생성
- 정책 적용**전** deathstar endpoint: ingress/egress policy enforcement**Disabled** (또는`none`)

```text
NAME                          READY   STATUS    ...
deathstar-xxxxxxxx-xxxxx      1/1     Running   ...
tiefighter                    1/1     Running   ...
xwing                         1/1     Running   ...

NAME       TYPE        CLUSTER-IP     PORT(S)   AGE
deathstar  ClusterIP   10.96.x.x      80/TCP    ...
```

#### 1-2. 정책 적용 전 요청 테스트

아직 `CiliumNetworkPolicy`가 없으므로 deathstar에 대한 ingress policy enforcement가 꺼져 있어 **tiefighter·xwing 모두** 접근 가능합니다.

**터미널 1**

```bash
kubectl port-forward -n kube-system deployment/hubble-relay 4245:4245
hubble observe --use-default-field-masks=false --follow --to-pod starwars/deathstar --protocol tcp
```

**터미널 2**

```bash
kubectl exec -n starwars tiefighter -- curl -s -XPOST deathstar.starwars.svc.cluster.local/v1/request-landing
kubectl exec -n starwars xwing -- curl -s -XPOST deathstar.starwars.svc.cluster.local/v1/request-landing
```

**예상 결과**

| client     | curl stdout     | Hubble                                  |
| ---------- | --------------- | --------------------------------------- |
| tiefighter | `Ship landed` | **FORWARDED** / **ALLOWED** |
| xwing      | `Ship landed` | **FORWARDED** / **ALLOWED** |

정책 적용 전이므로 **DROPPED** 이벤트 없음.

#### 1-3. L3/L4 정책 적용

deathstar(`org=empire`, `class=deathstar`)에 대해 **`org=empire` source만 TCP 80** ingress 허용:

```yaml
apiVersion: "cilium.io/v2"
kind: CiliumNetworkPolicy
metadata:
  name: "rule1"
spec:
  description: "L3-L4 policy to restrict deathstar access to empire ships only"
  endpointSelector:
    matchLabels:
      org: empire
      class: deathstar
  ingress:
  - fromEndpoints:
    - matchLabels:
        org: empire
    toPorts:
    - ports:
      - port: "80"
        protocol: TCP
```

```bash
kubectl apply -n starwars -f /root/policy-starwars-l3-l4.yaml
kubectl get cnp -n starwars
kubectl describe cnp rule1
```

xwing은 `org=alliance`라 `fromEndpoints org=empire` 조건에 맞지 않아 차단됩니다.

**터미널 1**

```bash
hubble observe --follow --from-pod starwars/xwing --verdict DROPPED
```

**터미널 2**

```bash
kubectl exec -n starwars tiefighter -- curl -s -XPOST --connect-timeout 2 deathstar.starwars.svc.cluster.local/v1/request-landing
kubectl exec -n starwars xwing -- curl -s -XPOST --connect-timeout 2 deathstar.starwars.svc.cluster.local/v1/request-landing
```

**예상 결과**

| client     | curl                        | Hubble                                                                                 |
| ---------- | --------------------------- | -------------------------------------------------------------------------------------- |
| tiefighter | `Ship landed`             | **FORWARDED** / **ALLOWED** (또는 `--from-pod starwars/tiefighter` 관찰) |
| xwing      | timeout / connection failed | **DROPPED**, destination deathstar/backend Pod:80                                |

curl timeout과 Hubble drop 이벤트 시점이 대략 일치합니다.

#### 1-4. 정책 적용 상태 확인

```bash
kubectl -n kube-system exec ds/cilium -- cilium-dbg endpoint list
kubectl -n kube-system exec ds/cilium -- cilium-dbg policy get
kubectl describe cnp rule1 -n starwars
```

**확인 포인트**

- deathstar endpoint의**ingress policy enforcement**가**Enabled**로 바뀌는지
- Cilium은 Pod IP가 아니라**label identity** 기반으로 정책 적용
- stateful connection tracking으로**허용된 요청의 응답 패킷**은 자동 허용

#### 1-5. L7 정책 적용 전 위험 요청 테스트

L3/L4만으로는 HTTP method/path 제어가 불가능함을 확인합니다. `org=empire`인 tiefighter는 TCP 80 접근이 허용되므로 **PUT /v1/exhaust-port** 같은 위험 HTTP 호출을 막을 수 없습니다.

**터미널 1**

```bash
hubble observe --follow --to-pod starwars/deathstar --protocol tcp
```

**터미널 2**

```bash
kubectl exec -n starwars tiefighter -- curl -s -XPUT deathstar.starwars.svc.cluster.local/v1/exhaust-port
```

**예상 결과**

| 항목        | 예상                                                                                    |
| ----------- | --------------------------------------------------------------------------------------- |
| curl stdout | `Panic: deathstar exploded` 또는 유사 응답                                            |
| Hubble      | method `PUT`, path `/v1/exhaust-port` — **허용/FORWARDED** (L7 정책 적용 전) |

1-6 L7 적용 후 동일 요청은 drop/deny로 바뀝니다.

#### 1-6. L7 HTTP 정책 적용

`POST /v1/request-landing`만 허용 (`enable_cilium_l7_proxy=true` 필요):

```yaml
apiVersion: "cilium.io/v2"
kind: CiliumNetworkPolicy
metadata:
  name: "rule1"
spec:
  description: "L7 policy to restrict access to specific HTTP call"
  endpointSelector:
    matchLabels:
      org: empire
      class: deathstar
  ingress:
  - fromEndpoints:
    - matchLabels:
        org: empire
    toPorts:
    - ports:
      - port: "80"
        protocol: TCP
      rules:
        http:
        - method: "POST"
          path: "/v1/request-landing"
```

```bash
kubectl apply -n starwars -f /root/policy-starwars-l7.yaml
kubectl describe cnp rule1 -n starwars
```

L7 정책은 **deathstar ingress**에서 cilium-envoy가 HTTP method/path를 검사합니다. xwing은 source label이 허용 대상이 아니므로 L3/L4 단계에서 계속 차단됩니다.

**터미널 1**

```bash
hubble observe --follow --to-pod starwars/deathstar --protocol http
```

**터미널 2**

```bash
kubectl exec -n starwars tiefighter -- curl -s -XPOST deathstar.starwars.svc.cluster.local/v1/request-landing
kubectl exec -n starwars tiefighter -- curl -s -XPUT deathstar.starwars.svc.cluster.local/v1/exhaust-port
kubectl exec -n starwars xwing -- curl -s -XPOST --connect-timeout 2 deathstar.starwars.svc.cluster.local/v1/request-landing
```

**예상 결과**

| 트래픽                                  | curl                                 | Hubble                                                      |
| --------------------------------------- | ------------------------------------ | ----------------------------------------------------------- |
| tiefighter `POST /v1/request-landing` | `Ship landed`                      | method `POST`, path `/v1/request-landing`, 허용 verdict |
| tiefighter `PUT /v1/exhaust-port`     | `Access denied` 또는 **403** | method `PUT`, path `/v1/exhaust-port`, drop/deny        |
| xwing `POST`                          | timeout / drop                       | L3/L4에서**DROPPED** (HTTP 이벤트 없을 수 있음)       |

```bash
# L3/L4 drop만 따로 보려면
hubble observe --from-pod starwars/xwing --verdict DROPPED --last 10
```

**문제 발생 시**

```bash
cilium status | grep -i KubeProxyReplacement
kubectl -n kube-system get pods -l k8s-app=cilium-envoy 2>/dev/null || true
kubectl describe cnp rule1 -n starwars | grep -A30 Rules
```

### Practice 2 — Transparent Encryption (IPsec)

**worker_count >= 2** 권장. Hubble CLI/UI는 bootstrap에서 이미 사용 가능합니다 (2-4, 2-6).

#### 2-1. IPsec secret

```bash
KEY_HEX=$(dd if=/dev/urandom count=20 bs=1 2>/dev/null | xxd -p -c 64)

kubectl create -n kube-system secret generic cilium-ipsec-keys \
  --from-literal=keys="3 rfc4106(gcm(aes)) ${KEY_HEX} 128"
```

**예상 결과**

```text
secret/cilium-ipsec-keys created
```

#### 2-2. Cilium encryption 활성화

`pod_network_cidr`와 동일하게 설정 (기본 `10.244.0.0/16`).

```bash
cilium upgrade --reuse-values \
  --set encryption.enabled=true \
  --set encryption.type=ipsec \
  --set ipv4NativeRoutingCIDR=10.244.0.0/16

cilium status --wait
kubectl -n kube-system rollout status daemonset/cilium --timeout=300s
```

**예상 결과**

```text
# cilium status (요약)
Encryption: Enabled (ipsec)
Cluster Pods: ... OK

# rollout
daemon set "cilium" successfully rolled out
```

#### 2-3. Pod 배치

```bash
bash /root/setup-encryption-demo-pods.sh
kubectl -n default get pod -l 'app in (nginx-enc,curl-enc)' -o wide
cat /root/encryption-demo-nodes.env
```

**예상 결과**

- `NODE_CURL`,`NODE_NGINX`가**서로 다른 노드** hostname
- Pod 2개`Running`,**NODE 컬럼이 서로 다름**
- `worker_count >= 2`: curl·nginx 모두**worker**
- `worker_count = 1`: curl=**worker**, nginx=**control-plane** (스크립트가 control-plane**toleration**을 Pod에 추가)

```text
# worker_count=2 예
NODE_CURL=ip-10-0-1-101
NODE_NGINX=ip-10-0-1-102

# worker_count=1 예
NODE_CURL=ip-10-0-1-101
NODE_NGINX=ip-10-0-1-xx   # control-plane hostname

NAME                        READY   STATUS    NODE
curl-enc-...                1/1     Running   ip-10-0-1-101
nginx-enc-...               1/1     Running   ip-10-0-1-xx
```

> 같은 노드에 배치되면 ESP가 안 보일 수 있음 — 스크립트가 `[WARN] curl·nginx same node` 출력

#### 2-4. Pod 간 통신 (Hubble)

노드가 분리된 상태(`encryption-demo-nodes.env` 확인)에서 Pod 간 TCP 흐름을 관찰합니다. Hubble은 **Pod 관점의 흐름**을 보여 주며, ESP/IPsec 캡슐화 자체는 [2-5 tcpdump](#2-5-tcpdump--esp-확인)에서 확인합니다.

**터미널 1**

```bash
hubble observe --follow --from-pod default/curl-enc --to-pod default/nginx-enc --protocol tcp
```

**터미널 2**

```bash
kubectl -n default exec deploy/curl-enc -- curl -s http://nginx-enc/ >/dev/null
```

**예상 결과**

| 항목   | 예상                                                                       |
| ------ | -------------------------------------------------------------------------- |
| curl   | exit code `0`, HTTP 200                                                  |
| Hubble | curl-enc → nginx-enc:80**FORWARDED** / **ALLOWED** TCP 이벤트 |

같은 노드에 Pod가 있으면 노드 간 ESP가 안 보일 수 있음 — 2-5와 함께 `encryption-demo-nodes.env` 확인.

#### 2-5. tcpdump — ESP(Encryption Security Payload) 확인

```bash
CURL_NODE=$(kubectl -n default get pod -l app=curl-enc -o jsonpath='{.items[0].spec.nodeName}')
kubectl debug "node/$CURL_NODE" -it --image=nicolaka/netshoot -- \
  tcpdump -ni any -c 20 'ip proto 50 or esp'
```

**터미널 2** (tcpdump 실행 중):

```bash
kubectl -n default exec deploy/curl-enc -- curl -s http://nginx-enc/ >/dev/null
```

**예상 결과** (터미널 1 tcpdump)

- curl 실행**직후** 패킷 캡처에**ESP** 또는**`proto 50`** 포함

```text
IP ... > ...: ESP(spi=...,seq=...), length ...
# 또는
IP ... > ...: proto 50
```

- curl·nginx가**같은 노드**면 ESP가**없을 수 있음** →`encryption-demo-nodes.env`로 노드 분리 확인
- `kubectl debug node`가 막힌 환경이면 worker 노드에 SSH 후`sudo tcpdump -ni any 'ip proto 50 or esp'`로 확인

**로그 읽는 법**

한 줄 예시:

```text
12:34:56.789012 cilium_vxlan Out IP 10.244.1.145 > 10.244.0.204: ESP(spi=0x00000003,seq=0x10), length 96
```

| 필드                         | 의미                                                                                                                                               |
| ---------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------- |
| `cilium_vxlan`             | Cilium 오버레이(VXLAN) 인터페이스 —**노드 간** Pod 트래픽이 지나가는 지점                                                                   |
| `Out` / `In`(또는 `P`) | tcpdump를 실행한 노드 기준**송신** / **수신**                                                                                          |
| `10.244.x.x` (출발·도착)  | 각 노드 `cilium_host`에 붙은 Pod CIDR 대역 IP. worker·control-plane이 다르면 **서로 다른 /24** (예: `10.244.1.145` ↔ `10.244.0.204`) |
| `ESP(...)`                 | IP 프로토콜**50** — IPsec으로 **암호화된** 페이로드                                                                                   |
| `length N`                 | IP 패킷 길이(바이트). HTTP 요청·응답 크기에 따라 88, 324, 984 등으로 달라짐                                                                       |

**해석 요약**

- `10.244.1.145`(worker) ↔`10.244.0.204`(control-plane)**양방향**으로`ESP`가 보이면,`curl-enc` →`nginx-enc` HTTP가**노드 간 IPsec**으로 전달된 것입니다.
- Hubble(2-4)은 Pod 관점 흐름, 2-5는**노드 간 ESP 캡슐** 확인용입니다.

**용어 정리**

| 용어                                       | 설명                                                                                                         |
| ------------------------------------------ | ------------------------------------------------------------------------------------------------------------ |
| **ESP**                              | Encapsulating Security Payload. 평문 TCP/HTTP 대신 노드 간에**암호화된** IP 패킷(proto 50)             |
| **SPI** (`spi=0x00000003` 등)      | Security Parameters Index. “이 패킷을**어떤 IPsec 보안 연결(SA)** 로 복호화할지” 구분하는 4바이트 ID |
| **seq** (`seq=0x10`, `0x11`, …) | Sequence number. 같은 SPI 안에서 패킷마다 증가 —**재전송·리플레이 공격 방지**용                      |
| **SA**                               | Security Association. SPI·암호 알고리즘·키·방향이 묶인 “암호화 채널” (Cilium이 노드 쌍마다 관리)        |
| **cilium_host**                      | 노드 로컬 Pod/호스트 라우팅용 Cilium 인터페이스 — Pod IP가 여기 매핑됨                                      |
| **cilium_vxlan**                     | 노드 간 오버레이. Transparent encryption 시**이 구간**에서 ESP로 감쌈                                  |

**확인 체크리스트**

| 항목     | 정상 시                                                  |
| -------- | -------------------------------------------------------- |
| 프로토콜 | `ESP` 또는 `proto 50`                                |
| 노드     | 출발·도착 IP가**서로 다른 노드**의 `10.244.x.x` |
| 방향     | curl 실행 직후**Out/In 양방향** ESP 다수           |
| SPI      | 양방향에 SPI 존재 (값은 환경마다 다를 수 있음)           |
| seq      | 같은 SPI 안에서**증가** (`0xf`, `0x10`, …)    |

#### 2-6. Hubble UI

**포트 정렬**: `terraform.tfvars`의 `hubble_ui_port` = Security Group 인바운드 = `/root/hubble-ports.env`의 `HUBBLE_UI_PORT` = port-forward **로컬** 포트. UI **원격** 포트는 `HUBBLE_UI_TARGET_PORT`(기본 **8081**, `cilium hubble ui`와 동일)입니다.

> Star Wars Demo는 **`starwars` 네임스페이스**에 있습니다. UI에 `starwars`라는 이름의 NS가 없으면 [Hubble UI에 starwars가 안 보일 때](#hubble-ui에-starwars-네임스페이스가-안-보일-때)를 참고하세요.

**사전 조건**

- `enable_hubble = true`
- `terraform.tfvars`의`allowed_ssh_cidr`에**Mac 공인 IP `/32`** 포함
- Hubble Relay/UI Pod`Running` (`kubectl -n kube-system get pods | grep hubble`)
- **Star Wars 배포 완료**:`bash /root/setup-starwars-demo.sh` (스크립트가 워밍업 curl 포함)

**1) control-plane (root SSH)**

```bash
kubectl get ns starwars
kubectl get pods -n starwars

cat /root/hubble-ports.env
bash /root/start-hubble-ui-port-forward.sh

# flow가 UI에 반영됐는지 CLI로 확인 (선택)
bash /root/start-hubble-relay-port-forward.sh
hubble observe --namespace starwars --last 20
```

종료: `pkill -f 'port-forward.*hubble-ui'`

**2) 로컬 브라우저**

```bash
terraform output hubble_ui_url
```

왼쪽 **Namespace** 드롭다운에서 **`starwars`** 선택 (목록에 없으면 아래 트래픽 생성 후 새로고침).

```bash
# UI에 NS가 비어 있을 때 — control-plane에서 한 번 더 트래픽
kubectl exec -n starwars tiefighter -- \
  curl -sf -XPOST deathstar.starwars.svc.cluster.local/v1/request-landing
```

**예상 결과**

- Namespace**`starwars`**:`deathstar`,`tiefighter`,`xwing` 서비스 맵/flow
- Namespace**`default`**: Practice 2`curl-enc` /`nginx-enc` (배포한 경우)



### 실습 파일 요약

| 경로                                          | 용도                                                                      |
| --------------------------------------------- | ------------------------------------------------------------------------- |
| `/root/setup-starwars-demo.sh`              | Star Wars Demo →**`starwars` 네임스페이스** + Hubble 워밍업 curl |
| `/root/policy-starwars-l3-l4.yaml`          | deathstar에 `org=empire` source만 허용하는 L3/L4 정책                   |
| `/root/policy-starwars-l7.yaml`             | `POST /v1/request-landing`만 허용하는 L7 HTTP 정책                      |
| `/root/cleanup-starwars-demo.sh`            | Star Wars Demo와 `rule1` 정책 삭제                                      |
| `/root/manifests/starwars-http-sw-app.yaml` | bootstrap 시 다운로드된 공식 데모 manifest                                |
| `/root/hubble-ports.env`                    | Terraform과 동일한 Hubble 포트 (UI·Relay·target)                        |
| `/root/start-hubble-relay-port-forward.sh`  | Relay →`localhost:hubble_relay_port`                                   |
| `/root/start-hubble-ui-port-forward.sh`     | UI →`0.0.0.0:hubble_ui_port` → Pod `8081` (Mac 브라우저)            |
| `/root/setup-encryption-demo-pods.sh`       | Practice 2 Transparent Encryption Pod 준비                                |
| `/root/practice3-pod-ingress-env.sh`        | Practice 3-7**control-plane** — 변수 수집 + `worker.env` 생성    |
| `/root/practice3-pod-ingress-worker.sh`     | Practice 3-7**worker** — tcpdump/iptables (env `source` 후)      |
| `/root/show-pod-datapath-interfaces.sh`     | Practice 3-9 노드·lxc·tc·bpftool 확인 헬퍼                             |

---

### Practice 3 — eBPF 네트워킹 스택

**목적**: Linux 커널의 기존 netfilter/iptables·kube-proxy 경로 대신, Cilium이 **eBPF**로 endpoint·Service LB·정책·연결 추적을 처리하는지 직접 확인합니다. 기본 tfvars는 **`kube_proxy_replacement=true`** 이므로 kube-proxy가 제거된 상태에서 실습하는 것이 핵심입니다.

**사전 조건**

- Star Wars Demo 필수 (`bash /root/setup-starwars-demo.sh`) —**3-4~3-6**은`tiefighter`→`deathstar` curl 후 endpoint·LB·CT·ipcache 확인
- **3-7 Pod ingress**: (선택)**Standard CNI** — 보유 클러스터 또는[`cilium-practice/flannel`](../flannel) AWS 배포 + 이**Cilium** 클러스터 — Part A는**tcpdump·iptables**, Part B는**bpftool** 비교
- **3-8~3-9**:`bpftool`·`tc`는**호스트**에서 실행

**실습 방식**: 아래 **3-1 ~ 3-10**을 순서대로 직접 실행합니다.

#### 3-1. Cilium 상태

```bash
cilium status

cilium config view | grep -E 'kube-proxy-replacement|routing-mode|bpf|masquerade'
```

**예상 결과**

- `KubeProxyReplacement: True` 또는`Strict`
- `routing-mode`:`tunnel` 또는`native` 등
- `bpf-lb-*`,`enable-bpf-masquerade` 등 BPF 관련 설정 표시

#### 3-2. kube-proxy 제거 여부

```bash
kubectl -n kube-system get ds kube-proxy
```

**예상 결과**

```text
Error from server (NotFound): ... kube-proxy
```

또는 리소스 없음 — Service LB는 Cilium BPF map이 담당합니다.

#### 3-3. Cilium Pod 선택 (tiefighter와 같은 노드)

**3-4 ~ 3-6**은 `tiefighter` → `deathstar` 트래픽을 해당 노드의 Cilium agent에서 확인합니다. **첫 번째 cilium Pod**가 아니라 **tiefighter가 스케줄된 노드**의 agent를 씁니다.

```bash
bash /root/setup-starwars-demo.sh

kubectl get pods,svc -n starwars -o wide

export TIE_NODE=$(kubectl -n starwars get pod tiefighter -o jsonpath='{.spec.nodeName}')
export TIE_IP=$(kubectl -n starwars get pod tiefighter -o jsonpath='{.status.podIP}')
export DS_SVC_IP=$(kubectl -n starwars get svc deathstar -o jsonpath='{.spec.clusterIP}')

echo "TIE_NODE=$TIE_NODE  TIE_IP=$TIE_IP  deathstar ClusterIP=$DS_SVC_IP"

export CILIUM_POD=$(kubectl -n kube-system get pod -l k8s-app=cilium \
  --field-selector "spec.nodeName=$TIE_NODE" -o jsonpath='{.items[0].metadata.name}')
echo "CILIUM_POD=$CILIUM_POD (on $TIE_NODE)"
kubectl -n kube-system get pod "$CILIUM_POD" -o wide
```

#### 3-4. Endpoint 확인 (starwars Pod)

배포된 Pod가 Cilium **endpoint**로 등록됐는지 확인합니다.

```bash
kubectl -n kube-system exec "$CILIUM_POD" -- cilium-dbg endpoint list

# starwars 워크로드만 (label / IP로 필터)
kubectl -n kube-system exec "$CILIUM_POD" -- cilium-dbg endpoint list | grep -E 'starwars|tiefighter|deathstar|xwing|empire|alliance' || true
kubectl -n kube-system exec "$CILIUM_POD" -- cilium-dbg endpoint list | grep "$TIE_IP" || true
```

**예상 결과**

- `tiefighter`,`xwing`,`deathstar` 백엔드 Pod에 해당하는**ENDPOINT** 행 (IPv4가`10.244.x.x`)
- `TIE_IP`와 일치하는 endpoint 1행 (`tiefighter`)
- 정책 미적용 시 ingress/egress**Disabled** 또는`(enabled)` — Practice 1 정책 적용 후에는**Enabled** + policy ID

#### 3-5. Service LB BPF map (deathstar ClusterIP)

`deathstar` Service VIP가 **BPF LB map**에 백엔드 Pod로 매핑되는지 확인합니다.

```bash
kubectl -n kube-system exec "$CILIUM_POD" -- cilium-dbg bpf lb list

# deathstar ClusterIP:80 (환경마다 IP는 다름)
kubectl -n kube-system exec "$CILIUM_POD" -- cilium-dbg bpf lb list | grep -E "$DS_SVC_IP|:80" || true
kubectl -n starwars get svc deathstar
kubectl -n starwars get po deathstar-xxxxxxxx-xxxxx -o yaml | grep podIP:
```

**터미널 2** — 트래픽 발생 (LB·CT·ipcache 실습 공통):

```bash
kubectl exec -n starwars tiefighter -- \
  curl -sv -XPOST "http://deathstar.starwars.svc.cluster.local/v1/request-landing" 2>&1 | tail -5
```

**예상 결과**

- `bpf lb list`에**`$DS_SVC_IP:80`** (또는`0.0.0.0:80` 프론트) → deathstar Pod IP:80 백엔드
- curl: HTTP**200**, body에`Ship landed` 등
- kube-proxy 없이도 Service VIP → Pod가**BPF map**으로 처리됨

#### 3-6. Conntrack · ipcache (curl 후 확인)

Cilium 1.16.x: 전체 map 목록은 **`cilium-dbg map list`** (`bpf map list` 아님).

**1) map 종류 확인**

```bash
kubectl -n kube-system exec "$CILIUM_POD" -- cilium-dbg map list | grep -E 'ipcache|ct4|policy|lb4'
```

**2) curl 직후 conntrack** — `tiefighter` Pod IP가 CT에 보이는지

```bash
kubectl -n kube-system exec "$CILIUM_POD" -- cilium-dbg bpf ct list global | grep "$TIE_IP" || \
  kubectl -n kube-system exec "$CILIUM_POD" -- cilium-dbg bpf ct list global | grep -E "deathstar|${DS_SVC_IP}" | head -20
```

CT에 없으면 [3-5](#3-5-service-lb-bpf-map-deathstar-clusterip) curl을 다시 실행한 뒤 5초 이내에 재확인합니다.

**3) ipcache** — `tiefighter` IP → security identity

```bash
kubectl -n kube-system exec "$CILIUM_POD" -- cilium-dbg bpf ipcache list | grep "$TIE_IP"
```

**4) (선택) 정책 map** — Practice 1 L3/L4 적용 후

```bash
kubectl apply -n starwars -f /root/policy-starwars-l3-l4.yaml   # 이미 적용됐으면 생략
kubectl -n kube-system exec "$CILIUM_POD" -- cilium-dbg bpf policy get --all 2>/dev/null | head -30
```

**예상 결과**

| 확인                            | 예상                                                                                    |
| ------------------------------- | --------------------------------------------------------------------------------------- |
| `map list`                    | `cilium_ipcache`, `cilium_ct4_global`, `cilium_lb4_*`, `cilium_policy_*` 등     |
| `ct list global grep $TIE_IP` | TCP OUT 10.244.0.xxx:33160 -> 10.244.1.xxx:80 expires=9545 Packets=0 Bytes=0 ...        |
| `ipcache list grep $TIE_IP`   | 10.244.0.xxx/32     identity=3731 encryptkey=3 tunnelendpoint=0.0.0.0, flags=`<none>` |
| curl 없이 CT 비어 있음          | 정상 —**트래픽 발생 후** 다시 grep                                               |

> CT/ipcache는 **해당 노드의** `$CILIUM_POD`에서만 보입니다. `TIE_NODE`가 worker면 control-plane의 cilium Pod exec로는 안 보일 수 있습니다.

#### 3-7. Pod ingress 경로 — Standard vs Cilium (처음부터 끝까지 비교)

**목표**: **동일한 관측 순서**로 Standard CNI(bridge/veth/iptables)와 Cilium eBPF 경로를 각각 처음부터 끝까지 수행한 뒤, 결과를 **나란히 비교**합니다.

| 구분                  | Standard (Calico / Flannel / Canal 등)                                                 | Cilium eBPF (이 실습 클러스터)                          |
| --------------------- | -------------------------------------------------------------------------------------- | ------------------------------------------------------- |
| 기본 구조             | bridge / veth /**iptables**                                                      | **eBPF** + BPF map + Cilium agent                 |
| 처리 위치             | host**netfilter** (iptables/conntrack)                                           | **NIC·cilium_host·lxc** eBPF hook               |
| **Pod ingress** | NIC →**PREROUTING** → conntrack → routing → **FORWARD** → veth → Pod | NIC →**eBPF** → routing → **lxc** → Pod |
| **Pod egress**  | Pod → veth → host stack → iptables → routing → NIC                                | Pod → veth →**eBPF** → NIC                     |
| kube-proxy            | 보통**DaemonSet 존재**                                                           | 이 실습:**제거** (KPR)                            |
| Pod veth 이름         | `veth*`, `cali*`, `cni0` 하위 등                                                 | `lxc` + hex ID                                        |
| Cilium 전용           | `cilium_host` / `cilium_vxlan` **없음**                                      | **있음**                                          |

**전제**

- **Part A**: Standard CNI 클러스터에서 수행. (1)**이미 보유한** Calico/Flannel 등, 또는 (2) AWS에**[`cilium-practice/flannel`](../flannel)** 로 Flannel+kube-proxy 클러스터 배포 (`starwars` NS·`practice3-pod-ingress-env.sh` 포함). 없으면**Part B만** 진행.
- **Part B**: 이 README의 Terraform**Cilium** 클러스터 (`bash /root/setup-starwars-demo.sh` 선행).
- **`setup-starwars-demo.sh`** — tiefighter**control-plane**, deathstar**worker** (Kustomize nodeAffinity·podAntiAffinity).**`worker_count = 1`**(CP+worker 2노드) 권장.
- 양쪽 모두**수신 Pod가 있는 노드**에 root SSH +`tcpdump` 필요 (Part B는**bpftool** 추가).
- **deathstar가 worker에 있으면**`kubectl`·변수 수집은**control-plane**,**tcpdump·iptables**는**worker**에서 수행 (`practice3-pod-ingress-env.sh` →`worker.env` scp).

**공통 준비**

| 역할       | 노드                                   | 할 일                                                              |
| ---------- | -------------------------------------- | ------------------------------------------------------------------ |
| 변수·curl | **control-plane**                | `bash /root/practice3-pod-ingress-env.sh` → `worker.env` 생성 |
| 관측       | **deathstar 노드** (보통 worker) | `worker.env` + `practice3-pod-ingress-worker.sh` scp 후 실행   |

```bash
# control-plane (root) — A-2 직후 1회
bash /root/practice3-pod-ingress-env.sh
# 출력된 scp/ssh 안내 따름

# worker (root) — env 반영 후
source /root/practice3-pod-ingress-worker.env
bash /root/practice3-pod-ingress-worker.sh check-node
export NODE_IF=$(ip -o route get 1.1.1.1 | awk '{for (i=1;i<=NF;i++) if ($i=="dev") print $(i+1)}')
```

> control-plane에서 `tcpdump … host $SERVER_IP`를 돌리면 **패킷 0건**이 정상입니다 — deathstar Pod IP는 **수신 worker**에만 ingress 됩니다.

---

##### Part A — Standard CNI 클러스터 (AWS Flannel Cluster)

> Calico·Flannel·Canal 등 **iptables/bridge 기반** Pod 네트워킹.
>
> **AWS Flannel 클러스터**: [`cilium-practice/flannel`](../flannel) — `terraform apply` 후 control-plane에서 `bash /root/practice3-pod-ingress-env.sh` 로 `starwars`·노드 변수 확인. 아래 **A-2** 변수는 이미 `CLIENT_NS=starwars`, `CLIENT_POD=tiefighter`, `SERVER_SVC=deathstar` 로 맞춰져 있음.

**A-1. CNI·kube-proxy 확인**

```bash
export KUBECONFIG=<standard-cluster-kubeconfig>

kubectl get nodes
kubectl get pods -n kube-system | grep -E 'calico|flannel|canal|weave|cilium|kube-proxy'
# 예: calico-node / kube-flannel-ds / kube-proxy Running
```

**A-2. client → server 워크로드 지정**

**권장 — starwars (Flannel Terraform·Cilium 클러스터 공통)**

```bash
# Flannel AWS: 부팅 시 자동 설치 — 없으면 수동 실행
bash /root/setup-starwars-demo.sh

# 변수 일괄 확인 (Flannel: practice3-pod-ingress-env.sh / Cilium: 동명 스크립트)
bash /root/practice3-pod-ingress-env.sh

echo "tiefighter@$CLIENT_NODE → deathstar@$SERVER_NODE ($SERVER_IP)"
kubectl get pods -n starwars -o wide
```

**A-3. control-plane → worker 변수 전달·SSH**

**3-1) control-plane** — `kubectl`로 변수 수집 + `worker.env` 생성:

```bash
bash /root/practice3-pod-ingress-env.sh
cat /root/practice3-pod-ingress-worker.env
```

**3-2) deathstar 노드가 worker이면** — env·스크립트 복사 후 worker SSH:

```bash
# control-plane (자신의 worker IP로 변경)
terraform output worker_public_ips
scp -i <key> /root/practice3-pod-ingress-worker.env \
           /root/practice3-pod-ingress-worker.sh \
    ubuntu@<worker-ip>:/tmp/

ssh -i <key> ubuntu@<worker-ip>
sudo cp /tmp/practice3-pod-ingress-worker.env /tmp/practice3-pod-ingress-worker.sh /root/
sudo chmod +x /root/practice3-pod-ingress-worker.sh
sudo -i
```

**3-3) worker** — 마스터에서 찍은 값과 **동일** 변수 로드:

```bash
source /root/practice3-pod-ingress-worker.env
bash /root/practice3-pod-ingress-worker.sh check-node
# SERVER_NODE와 hostname -s 일치 확인

export NODE_IF=$(ip -o route get 1.1.1.1 | awk '{for (i=1;i<=NF;i++) if ($i=="dev") print $(i+1)}')
echo "SERVER_IP=$SERVER_IP SERVER_PORT=$SERVER_PORT NODE_IF=$NODE_IF"
```

> **A-4~A-7은 worker(root)** 에서 진행. **curl은 control-plane** 에서 `kubectl exec` (worker에 kubeconfig 없음).

**A-4. deathstar Pod ↔ veth·route 사전 확인** (worker)

FORWARD 전체 카운터만 보면 다른 Pod 트래픽과 섞입니다. **curl 전에** deathstar(`$SERVER_IP`)에 매핑된 인터페이스를 확인합니다.

```bash
source /root/practice3-pod-ingress-worker.env
bash /root/practice3-pod-ingress-worker.sh discover-pod-path
```

**확인 포인트** (출력·`/var/log/practice3-ingress/snapshot/01-discover.txt` 또는 capture 후 `last/00-discover.txt`):

| 항목            | 의미                                                                 |
| --------------- | -------------------------------------------------------------------- |
| `NODE_IF`     | 호스트 NIC (AWS `ens5` / 일부 `ens3`)                            |
| `ROUTE_DEV`   | `ip route get $SERVER_IP` 의 dev (`cni0` / `veth*` / `lxc*`) |
| `SERVER_VETH` | deathstar Pod에 연결된**호스트 측 veth** (가능하면)            |
| `POD_MAC`     | `ip neigh` — cni0 브리지에서 Pod L2                               |

**A-5. iptables — before 저장** (worker, curl 전)

```bash
bash /root/practice3-pod-ingress-worker.sh iptables-before
```

**저장 파일** (`/var/log/practice3-ingress/snapshot/`):

| 파일                               | 용도                                              |
| ---------------------------------- | ------------------------------------------------- |
| `iptables-save-before.txt`       | `iptables-save -c` (카운터 포함, diff용)        |
| `iptables-list-before.txt`       | `FORWARD` / `KUBE-SERVICES` **-v** 목록 |
| `02-iptables-before-summary.txt` | deathstar 관련 요약 (화면 출력과 동일)            |

**A-6. tcpdump + curl — NIC·Pod veth 동시 캡처 (로그 저장)**

| 터미널      | 노드                    | 역할                                                          |
| ----------- | ----------------------- | ------------------------------------------------------------- |
| **1** | **worker**        | `capture-ingress` (30s, **NIC + pod-veth** pcap→log) |
| **2** | **control-plane** | 캡처**시작 직후** curl (여러 번 가능)                   |

```bash
# 터미널 1 (worker)
source /root/practice3-pod-ingress-worker.env
bash /root/practice3-pod-ingress-worker.sh capture-ingress
# "30s 안에 curl" 안내가 나오면 즉시 터미널 2

# 터미널 2 (control-plane)
kubectl exec -n starwars tiefighter -- \
  curl -sf -XPOST "http://deathstar.starwars.svc.cluster.local/v1/request-landing"
```

**생성 파일** — `capture-ingress` 후 **`/var/log/practice3-ingress/last`** 는 최신 `run-*` 디렉터리로 **심볼릭 링크** (`ls -la last` 확인):

| 파일                                  | 내용                                                                                                         |
| ------------------------------------- | ------------------------------------------------------------------------------------------------------------ |
| `00-discover.txt`                   | veth·`POD_CAP_DEV`·route·iptables                                                                       |
| **`nic.log`**                 | **`$NODE_IF`** — Flannel **VXLAN(udp/8472)** + TCP (ens*는 Pod TCP만으로는 빈 파일일 수 있음) |
| **`pod-veth.log`**            | **`POD_CAP_DEV`**(veth 또는 **cni0**) — **Pod IP TCP** (`$TIE_IP→$SERVER_IP:80`)     |
| `cni0.log`                          | veth와 별도로 cni0 캡처 (보조)                                                                               |
| `flannel.log`                       | `flannel.1` VXLAN (보조)                                                                                   |
| `iptables-save-before/after.txt`    | curl 전후**iptables-save -c**                                                                          |
| `iptables-list-before/after.txt`    | curl 전후**-v** 목록                                                                                         |
| **`04-iptables-compare.txt`** | **pkts/bytes 증가량** (before→after)                                                                  |

```bash
less /var/log/practice3-ingress/last/nic.log
less /var/log/practice3-ingress/last/pod-veth.log
```

**실시간만** 볼 때: `bash /root/practice3-pod-ingress-worker.sh tcpdump-watch` (켠 채로 curl).

> **왜 NIC + veth 둘 다?** Terraform/Flannel/Cilium bootstrap이 **tiefighter(CP) ↔ deathstar(worker)** 로 분리해 노드 간 트래픽이 ens*를 탑니다. **ens*** 에는 Flannel **VXLAN(UDP)** 가, **Pod IP TCP** 는 **cni0/veth**(또는 Cilium **lxc**)에 더 잘 보입니다.

**A-7. iptables — after 저장 + 카운터 비교** (worker)

```bash
bash /root/practice3-pod-ingress-worker.sh iptables-after
less /var/log/practice3-ingress/last/04-iptables-compare.txt
```

`04-iptables-compare.txt` 예시 형식:

```
+3/+180  0→3 pkts  0→180 bytes
    -A FORWARD -s 10.244.0.4 -d 10.244.1.6 -p tcp --dport 80 -j ACCEPT

+3 pkts (0→3)  [7] ACCEPT ... 10.244.0.0/16 ...
```

- **섹션 1**: deathstar IP/SVC 관련`iptables-save -c` 줄의**Δpkts/Δbytes**
- **섹션 2**:**FORWARD** 체인`-L -v` 줄별 증가 (Standard Part A에서 여기가 핵심)
- **섹션 3**: raw`diff -u` (save grep)

`capture-ingress`만 썼다면 run 디렉터리에 before/after/compare가 **자동 생성**됩니다.

**Part A 예상 결과 (Standard ingress)**

| 단계                                  | 눈으로 확인할 것                                                                      |
| ------------------------------------- | ------------------------------------------------------------------------------------- |
| CNI                                   | `calico-node` 또는 `kube-flannel` 등                                              |
| kube-proxy                            | `kube-proxy` DaemonSet **Running**                                            |
| 인터페이스                            | `veth*` / `cali*` / `cni0`·`flannel.1` 등, **no cilium_host**          |
| iptables**deathstar 관련** diff | `iptables-before/after` 에 **Pod IP·SVC IP** 줄만 비교                       |
| `nic.log` + `pod-veth.log`        | **ens*** VXLAN(udp/8472) vs **cni0/veth** Pod TCP `$TIE_IP→$SERVER_IP` |

```
Standard Pod ingress:
  NIC → iptables PREROUTING → conntrack → routing → iptables FORWARD → veth → Pod
        ↑ A-7 FORWARD 카운터 증가로 확인
```

---

##### Part B — Cilium 실습 클러스터 (Terraform)

> **3-3 ~ 3-6**까지 완료했다면 `TIE_*`·`DS_*` 변수가 있습니다. 처음이면 아래부터 순서대로.

**B-1. Cilium·kube-proxy 확인**

```bash
bash /root/practice3-pod-ingress-env.sh

cilium status | grep -i KubeProxyReplacement
kubectl -n kube-system get ds kube-proxy
# kube-proxy NotFound, KPR True/Strict
```

> **B-3 ~ B-7은 worker(root)** 에서 진행. **curl은 control-plane** 에서 `kubectl exec` (worker에 kubeconfig 없음).

**B-2. control-plane → worker 변수 전달** (Part A **A-3**와 동일)

`practice3-pod-ingress-env.sh` 가 Cilium Pod(`-c cilium-agent`) 안에서 **endpoint JSON → `status.networking.interface-name`** (예: `lxcb1ac326b299e`)을 `SERVER_VETH`로 `worker.env`에 넣습니다. `endpoint list` 텍스트에는 lxc 이름이 없습니다.

```bash
bash /root/practice3-pod-ingress-env.sh
grep -E 'SERVER_VETH|CILIUM_ENDPOINT' /root/practice3-pod-ingress-worker.env
# 수동 확인 (JSON은 배열 — .[0] 필요):
kubectl -n kube-system exec "$DS_CILIUM_POD" -c cilium-agent -- cilium-dbg endpoint get 353 -o json | \
  jq '.[0].status.networking."interface-name"'
# worker SSH: ip link show lxcb1ac326b299e
scp -i <key> /root/practice3-pod-ingress-worker.env \
           /root/practice3-pod-ingress-worker.sh ubuntu@<worker-ip>:/tmp/
# worker: sudo cp /tmp/practice3-pod-ingress-worker.* /root/ && sudo -i
source /root/practice3-pod-ingress-worker.env
bash /root/practice3-pod-ingress-worker.sh check-node
```

**B-3. 호스트·Pod veth (Cilium, worker)**

```bash
bash /root/practice3-pod-ingress-worker.sh show-interfaces
# lxc 이름은 control-plane practice3-pod-ingress-env.sh 가 worker.env SERVER_VETH 로 전달
# (cilium-dbg는 Cilium Pod 안에서만: kubectl exec "$DS_CILIUM_POD" -- cilium-dbg endpoint list | grep "$DS_IP")
```

**B-4. iptables — Cilium은 FORWARD 우회 (curl 전, worker)**

```bash
bash /root/practice3-pod-ingress-worker.sh iptables-before
```

**B-5. bpftool · tc — eBPF hook (curl 전, worker)**

```bash
export NODE_IF=$(ip -o route get 1.1.1.1 | awk '{for (i=1;i<=NF;i++) if ($i=="dev") print $(i+1)}')
sudo bpftool prog show | grep -Ei 'cil_from|cil_to|bpf_host|bpf_lxc' | head -10
sudo bpftool net show | head -25
sudo tc filter show dev cilium_host ingress 2>/dev/null | head -8
sudo tc filter show dev "$NODE_IF" ingress 2>/dev/null | head -8
```

**B-6. tcpdump + curl — NIC·Pod veth 동시 캡처 (로그 저장)**

| 터미널      | 노드                    | 역할                                                          |
| ----------- | ----------------------- | ------------------------------------------------------------- |
| **1** | **worker**        | `capture-ingress` (30s, **NIC + pod-veth** pcap→log) |
| **2** | **control-plane** | 캡처**시작 직후** curl (여러 번 가능)                   |

```bash
# 터미널 1 (worker)
source /root/practice3-pod-ingress-worker.env
bash /root/practice3-pod-ingress-worker.sh capture-ingress
# "30s 안에 curl" 안내가 나오면 즉시 터미널 2

# 터미널 2 (control-plane)
kubectl exec -n starwars tiefighter -- \
  curl -sf -XPOST "http://deathstar.starwars.svc.cluster.local/v1/request-landing"
```

**생성 파일** — `capture-ingress` 후 **`/var/log/practice3-ingress/last`** 는 최신 `run-*` 디렉터리로 **심볼릭 링크** (`ls -la last` 확인):

| 파일                                  | 내용                                                                                                                                               |
| ------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------- |
| `00-discover.txt`                   | veth·`POD_CAP_DEV`·route·iptables                                                                                                             |
| **`nic.log`**                 | **`$NODE_IF`** — Flannel **VXLAN(udp/8472)** + TCP (ens*는 Pod TCP만으로는 빈 파일일 수 있음)                                       |
| **`pod-veth.log`**            | **`POD_CAP_DEV`**(Flannel: veth/cni0 · Cilium: **`lxc*`** = `networking.interface-name`, 예: `lxcb1ac326b299e`) — Pod IP TCP |
| `pod-any.log`                       | Cilium 보조 —**`-i any`** Pod TCP (lxc에서 0건일 때 확인)                                                                                 |
| `cilium-host.log`                   | Cilium 보조 —**`cilium_host`** ingress eBPF 경로                                                                                          |
| `cni0.log`                          | veth와 별도로 cni0 캡처 (보조)                                                                                                                     |
| `flannel.log`                       | `flannel.1` VXLAN (보조)                                                                                                                         |
| `cilium-vxlan.log`                  | Cilium**`cilium_vxlan`** VXLAN (노드 간, 보조)                                                                                             |
| `iptables-save-before/after.txt`    | curl 전후**iptables-save -c**                                                                                                                |
| `iptables-list-before/after.txt`    | curl 전후**-v** 목록                                                                                                                               |
| **`04-iptables-compare.txt`** | **pkts/bytes 증가량** (before→after)                                                                                                        |

```bash
less /var/log/practice3-ingress/last/nic.log
less /var/log/practice3-ingress/last/pod-veth.log
# lxc 특정 시 cilium-host.log 도 생성 (cilium_host ingress eBPF)
```

**`pod-veth.log` 비어 있을 때** — `POD_CAP_DEV`가 `cilium_host` 등 잘못된 인터페이스일 수 있습니다. **control-plane**에서 endpoint ID·lxc 확인:

```bash
bash /root/practice3-pod-ingress-env.sh
grep -E 'SERVER_VETH|CILIUM_ENDPOINT' /root/practice3-pod-ingress-worker.env
# endpoint list 첫 열 = ID (lxc 이름 아님). 예: 353 + 10.244.1.100
kubectl -n kube-system exec "$DS_CILIUM_POD" -c cilium-agent -- cilium-dbg endpoint get 353 -o json | \
  jq '.[0] | {id, iface: .status.networking."interface-name"}'
# worker: ip link show lxcb1ac326b299e   # interface-name 값과 동일
# worker.env 재 scp 후 capture-ingress
```

worker에서 `pod-any.log`에 패킷이 있으면 curl은 성공한 것이고, **`SERVER_VETH=lxc…`** 만 맞추면 `pod-veth.log`에도 동일 TCP가 보입니다.

**실시간만** 볼 때: `bash /root/practice3-pod-ingress-worker.sh tcpdump-watch` (켠 채로 curl).

> **왜 NIC + veth 둘 다?** Terraform/Flannel/Cilium bootstrap이 **tiefighter(CP) ↔ deathstar(worker)** 로 분리해 노드 간 트래픽이 ens*를 탑니다. **ens*** 에는 Flannel **VXLAN(UDP)** 또는 Cilium **cilium_vxlan** 이, **Pod IP TCP** 는 **cni0/veth**(또는 Cilium **`lxc` / `cilium_host`**)에 더 잘 보입니다.

**B-7. iptables — after 저장 + 카운터 비교** (worker)

```bash
bash /root/practice3-pod-ingress-worker.sh iptables-after
less /var/log/practice3-ingress/last/04-iptables-compare.txt
```

`04-iptables-compare.txt` 예시 형식:

```
+3/+180  0→3 pkts  0→180 bytes
    -A FORWARD -s 10.244.0.4 -d 10.244.1.6 -p tcp --dport 80 -j ACCEPT

+3 pkts (0→3)  [7] ACCEPT ... 10.244.0.0/16 ...
```

- **섹션 1**: deathstar IP/SVC 관련`iptables-save -c` 줄의**Δpkts/Δbytes**
- **섹션 2**:**FORWARD** 체인`-L -v` 줄별 증가 (Standard Part A에서 여기가 핵심; Cilium은**거의 증가 없음**)
- **섹션 3**: raw`diff -u` (save grep)

`capture-ingress`만 썼다면 run 디렉터리에 before/after/compare가 **자동 생성**됩니다.

**Part B 예상 결과 (Cilium ingress)**

| 단계                      | 눈으로 확인할 것                                                               |
| ------------------------- | ------------------------------------------------------------------------------ |
| CNI                       | `cilium` DaemonSet, **kube-proxy 없음**                                |
| 인터페이스                | **`cilium_host`**, **`cilium_vxlan`**, Pod **`lxc…`** |
| iptables**curl 후** | FORWARD**거의 증가 없음** (Standard와 대비)                              |
| bpftool net/tc            | **cilium_host** / NIC / **lxc**에 prog attach                      |
| tcpdump                   | NIC +**lxc** + (노드 간) **vxlan**                                 |
| map (선택)                | 3-6 CT·ipcache에 tiefighter IP                                                |

```
Cilium Pod ingress:
  NIC → eBPF @ cilium_host/NIC → routing → lxc → Pod
        ↑ bpftool net/tc 로 확인, FORWARD 우회
```

---

##### Part C — 나란히 비교 (체크리스트)

Part A·B를 모두 수행했다면 아래를 채워 봅니다.

| 관측 항목           | Part A Standard           | Part B Cilium           |
| ------------------- | ------------------------- | ----------------------- |
| CNI Pod             | calico / flannel / …     | **cilium**        |
| kube-proxy          | **있음**            | **없음** (KPR)    |
| `cilium_host`     | 없음                      | **있음**          |
| Pod veth            | veth / cali…             | **lxc** + hex     |
| FORWARD after curl  | **증가**            | **정체**          |
| bpftool Cilium prog | 없음                      | **cil_*/bpf_*** |
| tcpdump NIC         | Pod IP TCP                | Pod IP TCP              |
| tcpdump veth        | veth/cali**In**     | **lxc In**        |
| 오버레이            | flannel.1 / vxlan (CNI별) | **cilium_vxlan**  |

**Part C (선택) Hubble** — Cilium 클러스터만:

```bash
bash /root/start-hubble-relay-port-forward.sh
hubble observe --use-default-field-masks=false --follow --to-pod starwars/deathstar --protocol tcp
```

#### 3-8. eBPF program 확인

control-plane **호스트**에서 (Cilium agent가 올린 프로그램):

```bash
sudo bpftool prog show | grep -Ei 'cilium|cil_|bpf_lxc|bpf_host'
```

**예상 결과**

- `bpf_host`,`bpf_lxc`,`cil_from_*`,`cil_to_*` 등 Cilium 관련 prog ID·attach 정보

#### 3-9. interface / tc attach

**호스트**에서 실행합니다 (Cilium Pod `exec` 아님).

> **Pod용 `lxc*`가 안 보이는 가장 흔한 이유**: Star Wars Pod가 **worker**에 있는데 **control-plane**에만 SSH한 경우입니다. Pod veth는 **Pod가 올라간 그 노드**에만 생성됩니다 (`lxc_health`만 보이면 이 케이스).

```bash
bash /root/setup-starwars-demo.sh

# 노드 배치 + (가능하면) 이 노드의 lxc / tc / bpftool 일괄 확인
bash /root/show-pod-datapath-interfaces.sh
```

**1) Pod가 어느 노드에 있는지**

```bash
kubectl get pods -n starwars -o wide
hostname -s   # SSH 중인 노드 이름과 NODE 컬럼 비교
```

| NODE 컬럼                                     | 조치                                                                        |
| --------------------------------------------- | --------------------------------------------------------------------------- |
| **현재 SSH 노드와 동일**                | 아래 2) 계속                                                                |
| **worker 이름** (예: `ip-10-0-1-101`) | `terraform output worker_public_ips` → **worker SSH** 후 동일 명령 |

**2) Pod veth (`lxc` + 16진수 ID)**

`lxc_health`는 Cilium 헬스용 — **Pod veth 아님**.

```bash
ip -br link | grep -E '^lxc[0-9a-f]{6,}'
```

**3) Cilium이 알려 주는 Pod 인터페이스 이름** (노드가 맞으면 여기 `lxc…` 표시)

```bash
NODE_NAME=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')   # 또는 hostname과 일치하는 NAME
CILIUM_POD=$(kubectl -n kube-system get pod -l k8s-app=cilium \
  --field-selector "spec.nodeName=$NODE_NAME" -o jsonpath='{.items[0].metadata.name}')

kubectl -n kube-system exec "$CILIUM_POD" -- cilium-dbg endpoint list
# starwars Pod endpoint 행 확인 (이 노드에 없으면 endpoint list에도 없음)
```

**4) tc / bpftool** (AWS는 `eth0` 대신 `ens5` 등)

```bash
export NODE_IF=$(ip -o route get 1.1.1.1 | awk '{for (i=1;i<=NF;i++) if ($i=="dev") print $(i+1)}')
sudo tc filter show dev cilium_host ingress 2>/dev/null | head -10
sudo tc filter show dev cilium_vxlan ingress 2>/dev/null | head -10
sudo tc filter show dev "$NODE_IF" ingress 2>/dev/null | head -10
sudo bpftool net show | head -20
```

Pod veth에 tc가 없고 `cilium_host` / `bpftool net`에만 attach 되어도 **정상**일 수 있습니다 (Cilium 1.16·tcx).

**5) worker에서 확인 (control-plane에 lxc* 없을 때)**

```bash
# Mac/로컬 — worker IP 확인
terraform output worker_public_ips

# worker SSH (control-plane과 동일 키)
ssh -i <key> ubuntu@<worker-public-ip>
sudo ip -br link | grep -E '^lxc[0-9a-f]{6,}'
sudo tc filter show dev cilium_host ingress | head -10
```

**예상 결과**

- Pod가 있는 노드:`lxc` + hex ID 다수 (Pod 수만큼)
- 모든 노드:`cilium_host`,`cilium_vxlan`,`ens5`(등)
- attach:`tc` 또는`bpftool net` /[3-8](#3-8-ebpf-program-확인)`bpftool prog show`

#### 3-10. Hubble flow 확인

**터미널 1** — Relay 연결 후 flow 관찰:

```bash
bash /root/start-hubble-relay-port-forward.sh
hubble observe --use-default-field-masks=false -f
```

**터미널 2** — Star Wars 트래픽 발생:

```bash
kubectl exec -n starwars tiefighter -- curl -s -XPOST deathstar/v1/request-landing >/dev/null
```

**예상 결과**

- `tiefighter` →`deathstar` TCP/HTTP**FORWARDED** /**ALLOWED** (또는 정책 적용 시**DROPPED**)
- [3-7](#3-7-pod-ingress-경로--standard-vs-cilium-처음부터-끝까지-비교)·[3-8](#3-8-ebpf-program-확인)·[3-9](#3-9-interface--tc-attach)와**동일 트래픽**이 Hubble flow로 보임

**해석 요약**

| 계층                  | 확인 도구                                                    | 의미                                                          |
| --------------------- | ------------------------------------------------------------ | ------------------------------------------------------------- |
| 설정                  | `cilium status`, `cilium config view`                    | KPR·routing·BPF 모드                                        |
| 데이터 플레인         | endpoint /`bpf lb` / `ct`·`ipcache` + curl            | BPF map에 실제 Pod·트래픽 반영                               |
| **Pod ingress** | **tcpdump** + **bpftool net** + iptables FORWARD | Standard FORWARD**우회**, eBPF hook **육안 확인** |
| 커널                  | `bpftool prog`, `tc filter`                              | NIC·cilium_host·lxc에 prog attach                           |
| 관측                  | `hubble observe`                                           | datapath flow 가시화                                          |

---

## 문제 해결

### cloud-init / 초기화 로그

```bash
sudo cat /var/log/cloud-init-output.log
sudo cat /var/log/k8s-init.log
sudo cat /var/log/kubeadm-init.log
sudo cat /var/log/cilium-status.log
sudo cat /var/log/user-data-control-plane.log
```

### user_data / tpl 변경 반영

```bash
terraform apply -replace='aws_instance.control_plane' -replace='aws_instance.workers[0]'
```

### kubelet / containerd

```bash
sudo systemctl status kubelet
sudo journalctl -u kubelet -f
sudo crictl ps -a
```

`NetworkPluginNotReady` / `NetworkReady=false`는 **Cilium 설치 전**에는 정상입니다. Cilium 설치 후에도 계속되면 `cilium status`, `kubectl -n kube-system get pods -l k8s-app=cilium`을 확인하세요.

control-plane이 `Ready nodes: 0/N`에서 멈추는데 `kubectl get nodes`에는 Ready가 보이면, **awk `$$2` 버그**(항상 0 반환)일 수 있습니다. 최신 `user_data_control_plane.sh.tpl`은 `kubectl jsonpath`로 Ready 노드를 셉니다. `terraform apply -replace='aws_instance.control_plane'`로 교체하거나, 아래처럼 cloud-init을 수동으로 이어갑니다.

```bash
# 버그 확인 (0이 나오면 스크립트가 잘못된 awk를 쓰는 중)
kubectl get nodes --no-headers | awk '$$2=="Ready"{print}'
kubectl get nodes --no-headers | awk '$2=="Ready"{print}'   # 정상이면 2줄
```

### Worker가 SSM `placeholder`만 반복 수신

**원인**: control-plane cloud-init이 join 명령을 SSM에 쓰기 **전에 실패**했거나, 아직 `kubeadm init`/API 대기 중입니다.

**1) control-plane 로그 확인**

```bash
ssh -i <key> ubuntu@<control-plane-ip>
sudo tail -100 /var/log/k8s-init.log
sudo grep -E 'SSM|join command|ERROR' /var/log/k8s-init.log
```

**2) 수동으로 SSM 갱신** (control-plane에서 API가 뜬 상태)

```bash
export KUBECONFIG=/etc/kubernetes/admin.conf
JOIN_CMD=$(sudo kubeadm token create --print-join-command)
aws ssm put-parameter \
  --region ap-northeast-2 \
  --name "/cilium-k8s/kubeadm/join-command" \
  --value "$JOIN_CMD" \
  --type SecureString --overwrite

aws ssm get-parameter --name "/cilium-k8s/kubeadm/join-command" --with-decryption --query Parameter.Value --output text
```

worker cloud-init이 다시 join을 시도하거나, worker에서 직접:

```bash
JOIN_CMD=$(aws ssm get-parameter --name "/cilium-k8s/kubeadm/join-command" --with-decryption --query Parameter.Value --output text --region ap-northeast-2)
sudo bash -c "eval \"$JOIN_CMD\""
```

**3) 재배포** — tpl 수정 반영 시 control-plane replace 필요.

### Cilium

```bash
cilium status
kubectl -n kube-system logs -l k8s-app=cilium --tail=50
```

### `hubble observe` 오류

**`Error "invalid fieldmask" on N nodes: kubernetes/ip-10-0-1-...`**

Hubble CLI **1.18+**가 기본 field mask를 쓰는데, **Cilium 1.16.x** Hubble peer(agent)는 이를 지원하지 않습니다.

```bash
hubble version
# 예: hubble v1.19.3 ...  ← 클러스터 Cilium 1.16.5와 불일치

# 해결: 모든 observe 명령에 플래그 추가 (README 예시와 동일)
hubble observe --use-default-field-masks=false --follow --to-pod starwars/deathstar --protocol tcp

# Hubble CLI 1.16.x만 있는 경우
hubble observe --experimental-use-default-field-masks=false --follow --to-pod starwars/deathstar --protocol tcp

# 또는 CLI를 Cilium과 동일 버전으로 재설치 (bootstrap / EC2 replace)
# bootstrap에서 hubble CLI를 v1.16.5 바이너리로 설치
```

**`connection refused` / `localhost:4245`**

Hubble Relay port-forward가 없습니다.

```bash
bash /root/start-hubble-relay-port-forward.sh
hubble status
kubectl -n kube-system get pods -l k8s-app=hubble-relay
```

**`invalid argument ... filters --namespace and --pod cannot be combined`**

`--namespace`와 `--pod`를 같이 쓰지 마세요. Pod는 `네임스페이스/이름` 형식으로 지정합니다.

```bash
# 잘못된 예
hubble observe --use-default-field-masks=false --namespace starwars --pod deathstar

# 올바른 예
hubble observe --use-default-field-masks=false --follow --to-pod starwars/deathstar --protocol tcp
```

**`command not found: hubble observe ...` (명령 전체가 따옴표 안)**

따옴표 없이 실행합니다.

```bash
hubble observe --use-default-field-masks=false --follow --to-pod starwars/deathstar --protocol tcp
```

**이벤트가 안 보임**

- Star Wars Demo 배포:`bash /root/setup-starwars-demo.sh` → 네임스페이스**`starwars`**
- deathstar는**Deployment**이므로 Pod 이름은`deathstar-xxxxx-yyyy` —`--to-pod starwars/deathstar`는**prefix** 매칭
- L7 HTTP 이벤트:`enable_cilium_l7_proxy=true`, L7 정책 적용 후`--protocol http`

### 2-5 ESP tcpdump 오류

**`tcpdump: executable file not found in $PATH`**

Cilium Pod 이미지에 `tcpdump`가 없어서 발생합니다. 2-5처럼 Cilium Pod exec 대신 **node debug** 또는 **worker SSH** 방식으로 확인하세요.

```bash
# 권장: node debug
CURL_NODE=$(kubectl -n default get pod -l app=curl-enc -o jsonpath='{.items[0].spec.nodeName}')
kubectl debug "node/$CURL_NODE" -it --image=nicolaka/netshoot -- \
  tcpdump -ni any -c 20 'ip proto 50 or esp'
```

`kubectl debug` 사용이 제한된 환경이면 worker 노드에서 직접:

```bash
sudo tcpdump -ni any -c 20 'ip proto 50 or esp'
```

### Practice 3-6: `bpf map` / `map command` 없음

Cilium 1.16.x CLI 구조:

| 잘못된 명령                 | 올바른 명령                          |
| --------------------------- | ------------------------------------ |
| `cilium-dbg bpf map list` | `cilium-dbg map list`              |
| `cilium bpf map list`     | `cilium-dbg map list` (Pod 안에서) |

상세는 `cilium-dbg bpf ct list`, `cilium-dbg bpf ipcache list` 등 **`bpf` 하위** 서브커맨드를 사용합니다.

### Practice 3-9: Star Wars 배포 후에도 `lxc*` 없음

| 원인                              | 확인·조치                                                                       |
| --------------------------------- | -------------------------------------------------------------------------------- |
| **Pod가 다른 노드**         | `kubectl get pods -n starwars -o wide` → NODE가 worker면 **worker SSH** |
| **`lxc_health`만 있음**   | 헬스 veth만 있는 것 — Pod veth 아님                                             |
| **control-plane만 SSH**     | `worker_count >= 1`이면 워크로드는 보통 worker에 스케줄                        |
| **이 노드가 맞는데도 없음** | `bash /root/show-pod-datapath-interfaces.sh` · `cilium-dbg endpoint list`   |
| **tc는 cilium_host만**      | 정상 가능 —`sudo bpftool net show`로 attach 확인                              |

### Practice 3-9: `Cannot find device eth0` / `lxc_health@if8`

| 증상                                  | 원인                                     | 조치                                                               |
| ------------------------------------- | ---------------------------------------- | ------------------------------------------------------------------ |
| `Cannot find device eth0`           | AWS EC2 기본 NIC가 `ens5` 등           | [3-9](#3-9-interface--tc-attach)의 `NODE_IF` 사용                   |
| `LXC_IF=lxc_health@if8`             | `awk '/^lxc/'`가 헬스 veth를 먼저 선택 | `lxc_health` 제외 + `lxc[0-9a-f]+` 패턴, `@` 제거            |
| `Cannot find device lxc_health@if8` | `tc`는 `@` 포함 이름 불가            | `LXC_IF`는 `lxc…`만 (`sub(/@.*/, "", $1)`)                  |
| `tc filter` 출력 없음               | attach가 `cilium_host` 또는 tcx        | `tc filter show dev cilium_host ingress` / `bpftool prog show` |

### Hubble Relay/UI가 Pending (`untolerated taint control-plane`)

**원인**: 클러스터에 control-plane **1대만** 있거나, worker가 아직 join되지 않았는데 Hubble이 control-plane taint 때문에 스케줄되지 못함.

```bash
kubectl get nodes -o wide
kubectl -n kube-system get pods -l 'app.kubernetes.io/name in (hubble-relay,hubble-ui)' -o wide
```

1. **worker가 없으면** — worker EC2·`/var/log/k8s-init.log`(join) 확인, SSM join 명령 확인.
2. **worker가 Ready인데 Pending** — 아래로 Relay/UI를 worker에 재배치:

```bash
cilium upgrade --reuse-values \
  --set hubble.relay.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].key=node-role.kubernetes.io/control-plane \
  --set hubble.relay.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].operator=DoesNotExist \
  --set hubble.ui.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].key=node-role.kubernetes.io/control-plane \
  --set hubble.ui.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].operator=DoesNotExist

kubectl -n kube-system rollout restart deploy/hubble-relay deploy/hubble-ui
```

`worker_count = 0`(단일 노드)일 때는 worker가 없어 deathstar가 스케줄되지 않을 수 있습니다 — **3-7·Star Wars는 worker_count >= 1**을 사용하세요.

### Hubble UI에 `starwars` 네임스페이스가 안 보일 때

| 원인                              | 확인·조치                                                                                                                   |
| --------------------------------- | ---------------------------------------------------------------------------------------------------------------------------- |
| Demo 미배포                       | `bash /root/setup-starwars-demo.sh` → `kubectl get pods -n starwars`                                                    |
| **`default`만 찾는 경우** | Star Wars는**`starwars` NS** (공식 YAML을 별도 NS에 apply)                                                                 |
| flow 없음                         | `kubectl exec -n starwars tiefighter -- curl -sf -XPOST deathstar/v1/request-landing` 후 UI **새로고침**             |
| Relay 문제                        | `kubectl -n kube-system get pods -l k8s-app=hubble-relay` · `kubectl -n kube-system logs deploy/hubble-relay --tail=30` |
| CLI로 검증                        | `hubble observe --use-default-field-masks=false --namespace starwars --last 20`                                            |

UI는 클러스터 **내부**에서 Relay에 붙습니다. Mac port-forward는 **UI Pod**만 열면 되고, Relay용 `start-hubble-relay-port-forward.sh`는 **CLI**용입니다.

### Mac에서 Hubble UI 접속 불가 (`connection refused` / 타임아웃)

1. **Security Group** —`terraform output hubble_ui_port`와 SG 인바운드 포트가**동일**한지 확인.
2. **port-forward** —`cat /root/hubble-ports.env` 후`start-hubble-ui-port-forward.sh` 실행; CP에서`curl -s "http://127.0.0.1:${HUBBLE_UI_PORT}/"` (스크립트가`deploy/hubble-ui:8081` 사용,`svc:80`만 쓰면 실패할 수 있음).
3. **바인딩** — 스크립트는`--address 0.0.0.0` 사용.`127.0.0.1`만 바인딩한 수동 port-forward는 Mac에서 공인 IP로 접속 불가.
4. **기존 클러스터** — SG만 추가해도 되지만`/root/start-hubble-ui-port-forward.sh`는 bootstrap user_data에 포함됩니다. 스크립트가 없으면 README[2-6](#2-6-hubble-ui-mac-브라우저)의 port-forward 명령을 수동 실행하거나 control-plane을 replace합니다.

---

## 변수 참고

| 변수                            | 기본값             | 설명                               |
| ------------------------------- | ------------------ | ---------------------------------- |
| `aws_region`                  | `ap-northeast-2` | AWS 리전                           |
| `cluster_name`                | `cilium-k8s`        | 리소스 이름 접두사                 |
| `control_plane_instance_type` | `t3a.large`      | Control Plane 타입                 |
| `worker_instance_type`        | `t3a.large`      | Worker 타입                        |
| `worker_count`                | `1`              | Worker 수 (기본 CP+worker 2노드)   |
| `kubernetes_version`          | `1.30`           | Kubernetes 마이너 버전             |
| `cilium_cli_version`          | `v0.16.24`       | Cilium CLI                         |
| `cilium_version`              | `1.16.5`         | Cilium                             |
| `enable_hubble`               | `true`           | Hubble                             |
| `hubble_ui_port`              | `12000`          | UI 로컬·SG (`hubble-ports.env`) |
| `hubble_relay_port`           | `4245`           | Relay 로컬 (CLI)                   |
| `hubble_ui_target_port`       | `8081`           | UI Pod port-forward 원격           |
| `enable_cilium_l7_proxy`      | `true`           | L7 Proxy                           |
| `kube_proxy_replacement`      | `true`           | kube-proxy 대체 (Service LB)       |
| `enable_spot`                 | `false`          | Spot 사용                          |
| `enable_ebs_encryption`       | `true`           | EBS 암호화                         |
| `enable_ssm_managed_instance` | `false`          | SSM Session Manager                |
| `pod_network_cidr`            | `10.244.0.0/16`  | Pod CIDR                           |
| `allowed_ssh_cidr`            | (필수)             | SSH/API 허용 CIDR                  |
| `ssh_public_key`              | `""`             | SSH 공개키                         |
| `key_pair_name`               | `""`             | 기존 Key Pair                      |

`kube_proxy_replacement` 또는 L7 정책 형식을 바꾼 경우 기존 클러스터는 `terraform destroy` 후 재배포(또는 control-plane **replace**)가 필요합니다.

### `kube_proxy_replacement = false` 일 때 다른 실습 영향

bootstrap 동작: Cilium은 `kubeProxyReplacement=false`로 설치되고, **kube-proxy DaemonSet은 그대로** 둡니다 (`user_data_control_plane.sh.tpl`).

| 실습                               | 영향              | 설명                                                                                                                                                     |
| ---------------------------------- | ----------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **1 Star Wars L3/L4**        | 없음 (일반적)     | deathstar**ingress** L3/L4 — Service DNS(`deathstar.starwars.svc.cluster.local`)는 kube-proxy 또는 Cilium LB 모두 동작                          |
| **1 Star Wars L7**           | 없음 (일반적)     | deathstar**ingress** L7 — `enable_cilium_l7_proxy=true`면 cilium-envoy가 처리. egress L7과 달리 kube-proxy 유무와 무관하게 동작하는 것이 일반적 |
| **1 Star Wars (Hubble)**     | 없음              | Star Wars 트래픽 관찰 — kube-proxy 환경에서도 동일                                                                                                      |
| **2 Transparent Encryption** | 없음 (일반적)     | `curl http://nginx-enc/`는 Service DNS → kube-proxy LB; ESP는 노드 간 Pod 트래픽                                                                      |
| **3 eBPF networking**        | KPR `true` 권장 | kube-proxy 없을 때 BPF LB map·KPR 설정이 실습 목적과 일치                                                                                               |

**정리**

- Star Wars Demo는 공식 문서와 동일하게**deathstar ingress** 정책을 사용하므로, 이전 자체 L7 egress 실습과 달리**`kube_proxy_replacement=false`여도 L7 실습이 동작**하는 것이 일반적입니다.
- `true`(기본)는 kube-proxy를 제거하고 Cilium이 Service LB를 담당 — Star Wars Demo·Practice 3 eBPF 실습과**일치**합니다.
- L7 정책에는**`enable_cilium_l7_proxy = true`**(기본)가 필요합니다.
- Practice 2 ESP는**worker 2대 + curl/nginx 다른 노드** 조건이 KPR보다 중요합니다 (`worker_count >= 2`).

---

## 예상 비용

| 리소스                          | 시간당 (ap-northeast-2) |
| ------------------------------- | ----------------------- |
| t3a.large × (1 + worker_count) | ~$0.066/hr × 노드 수   |
| EBS gp3 30GB × 노드 수         | ~$0.01/hr               |
| **예: worker 2대**        | **약 $0.21/hr**   |

사용 후 `terraform destroy`를 실행하세요.
