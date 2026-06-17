#!/usr/bin/env bash
# Practice 3-7 — deathstar(SERVER) 수신 worker (kubectl 불필요)
set -euo pipefail

ENV_FILE="${PRACTICE3_WORKER_ENV:-/root/practice3-pod-ingress-worker.env}"
LOG_ROOT="${PRACTICE3_LOG_ROOT:-/var/log/practice3-ingress}"
SNAPSHOT_DIR="${LOG_ROOT}/snapshot"
LAST_RUN="${LOG_ROOT}/last"

load_env() {
  if [ ! -f "$ENV_FILE" ]; then
    echo "[ERROR] $ENV_FILE 없음 — control-plane: bash /root/practice3-pod-ingress-env.sh 후 scp" >&2
    exit 1
  fi
  # shellcheck disable=SC1090
  source "$ENV_FILE"
}

this_host_short() { hostname -s; }

check_node() {
  load_env
  local th; th=$(this_host_short)
  echo "host=$th  SERVER_NODE=$SERVER_NODE  SERVER_IP=$SERVER_IP"
  [ "$th" = "$SERVER_NODE" ] || {
    echo "[ERROR] deathstar는 $SERVER_NODE — 이 worker($th) 아님" >&2
    exit 1
  }
}

export_node_if() {
  NODE_IF=$(ip -o route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')
  export NODE_IF
}

# A-5/A-6 공용 — last가 디렉터리면 symlink로 교체
_link_last_run() {
  local target="$1"
  if [ -e "$LAST_RUN" ] && [ ! -L "$LAST_RUN" ]; then
    rm -rf "$LAST_RUN"
  fi
  ln -sfn "$target" "$LAST_RUN"
}

_resolve_log_dir() {
  if [ -L "$LAST_RUN" ]; then
    readlink -f "$LAST_RUN"
  elif [ -d "$SNAPSHOT_DIR" ]; then
    echo "$SNAPSHOT_DIR"
  else
    mkdir -p "$SNAPSHOT_DIR"
    echo "$SNAPSHOT_DIR"
  fi
}

# Cilium: worker.env 의 SERVER_VETH 우선 (interface-name 은 endpoint ID와 무관)
discover_cilium_pod_iface() {
  local ip="$1"
  local f iface mac sid

  ip link show cilium_host &>/dev/null || return 1

  if [ -n "${SERVER_VETH:-}" ] && ip link show "${SERVER_VETH%%@*}" &>/dev/null; then
    echo "${SERVER_VETH%%@*}"
    return 0
  fi

  # /var/run/cilium/state — agent가 쓰는 endpoint 상태
  if [ -d /var/run/cilium/state ]; then
    while IFS= read -r f; do
      [ -f "$f" ] || continue
      if command -v jq &>/dev/null && jq -e . "$f" &>/dev/null 2>&1; then
        iface=$(jq -r --arg ip "$ip" '
          (if type == "array" then .[0] else . end) |
          select(
            ([.status.networking.addressing[]?.ipv4?] | index($ip)) or
            (.status.ipv4? == $ip)
          ) |
          .status.networking."interface-name" //
          .status.networking.interface // empty' "$f" 2>/dev/null | head -1)
        if [ -n "$iface" ] && [ "$iface" != "null" ] && ip link show "${iface%%@*}" &>/dev/null; then
          echo "${iface%%@*}"
          return 0
        fi
      fi
      if grep -q "$ip" "$f" 2>/dev/null; then
        iface=$(grep -oE 'lxc[0-9a-f]{6,}' "$f" 2>/dev/null | head -1)
        if [ -n "$iface" ] && ip link show "$iface" &>/dev/null; then
          echo "$iface"
          return 0
        fi
      fi
    done < <(grep -rl -- "$ip" /var/run/cilium/state 2>/dev/null | head -30)
  fi

  # crictl — deathstar sandbox (호스트 lxc 이름은 annotation·endpoint id로 추정)
  if command -v crictl &>/dev/null; then
    for sid in $(crictl pods --namespace "${SERVER_NS:-starwars}" -q 2>/dev/null); do
      crictl inspectp "$sid" 2>/dev/null | grep -q "$ip" || continue
      iface=$(crictl inspectp "$sid" -o json 2>/dev/null | jq -r '
        (.info.runtimeSpec.annotations // {}) | to_entries[] |
        select(.value | test("^lxc[0-9a-f]+$")) | .value' 2>/dev/null | head -1)
      if [ -n "$iface" ] && ip link show "${iface%%@*}" &>/dev/null; then
        echo "${iface%%@*}"
        return 0
      fi
      if [ -n "${iface:-}" ] && ip link show "${iface%%@*}" &>/dev/null; then
        echo "${iface%%@*}"
        return 0
      fi
    done
  fi

  # ip neigh MAC → lxc veth (cilium_host 우선)
  for dev in cilium_host ""; do
    if [ -n "$dev" ]; then
      mac=$(ip neigh show "$ip" dev "$dev" 2>/dev/null | awk '/lladdr/ {print $5; exit}')
    else
      mac=$(ip neigh show "$ip" 2>/dev/null | awk '/lladdr/ {print $5; exit}')
    fi
    [ -n "$mac" ] && [ "$mac" != "FAILED" ] && break
  done
  if [ -n "${mac:-}" ] && [ "$mac" != "FAILED" ]; then
    while read -r iface; do
      [[ "$iface" == lxc_health* ]] && continue
      local ifmac
      ifmac=$(ip -o link show "$iface" 2>/dev/null | awk '{print $(NF-2)}')
      if [ "${ifmac,,}" = "${mac,,}" ]; then
        echo "$iface"
        return 0
      fi
    done < <(ip -o link show type veth 2>/dev/null | awk -F': ' '/: lxc[0-9a-f]/ {split($2,a,"@"); print a[1]}')
  fi

  # bpftool net — lxc* attach 목록 (단일 후보일 때만)
  if command -v bpftool &>/dev/null; then
    iface=$(sudo bpftool net show 2>/dev/null | grep -oE 'lxc[0-9a-f]{6,}' | grep -v lxc_health | sort -u)
    if [ "$(echo "$iface" | wc -l | tr -d ' ')" = "1" ] && [ -n "$iface" ]; then
      echo "$iface"
      return 0
    fi
  fi

  return 1
}

# deathstar Pod ↔ 호스트 veth / bridge / route
discover_server_veth() {
  load_env
  export ROUTE_DEV SERVER_VETH CNI_BRIDGE POD_MAC POD_CAP_DEV
  local preset_veth="${SERVER_VETH:-}"
  ROUTE_DEV=$(ip -o route get "$SERVER_IP" 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')
  SERVER_VETH=""
  CNI_BRIDGE=""
  POD_CAP_DEV=""
  POD_MAC=$(ip neigh show "$SERVER_IP" 2>/dev/null | awk '{print $5}' | head -1)

  # control-plane env: SERVER_VETH (networking.interface-name, 예: lxcb1ac326b299e)
  if [ -n "$preset_veth" ] && ip link show "${preset_veth%%@*}" &>/dev/null; then
    SERVER_VETH=${preset_veth%%@*}
  fi

  if ip link show cni0 &>/dev/null; then
    CNI_BRIDGE=cni0
  fi

  case "$ROUTE_DEV" in
    veth*|cali*|lxc*)
      SERVER_VETH=${ROUTE_DEV%%@*}
      ;;
  esac

  # Flannel bridge: FDB MAC → veth (dev 필드)
  if [ -z "$SERVER_VETH" ] && [ -n "${CNI_BRIDGE:-}" ] && [ -n "${POD_MAC:-}" ]; then
    SERVER_VETH=$(bridge fdb show br "$CNI_BRIDGE" 2>/dev/null | awk -v m="$POD_MAC" '
      tolower($1) == tolower(m) && $2 == "dev" { print $3; exit }')
  fi

  # CNI IP → 인터페이스 매핑 파일
  if [ -z "$SERVER_VETH" ]; then
    local f content
    for f in /var/lib/cni/networks/*/"$SERVER_IP"; do
      [ -f "$f" ] || continue
      content=$(tr -d ' \n' < "$f")
      if ip link show "$content" &>/dev/null 2>&1; then
        SERVER_VETH=$content
        break
      fi
    done
  fi

  # Cilium: route는 cilium_host, 실제 Pod veth는 lxc*
  if [ -z "$SERVER_VETH" ] && ip link show cilium_host &>/dev/null; then
    if [[ "${ROUTE_DEV:-}" == lxc* ]]; then
      SERVER_VETH=${ROUTE_DEV%%@*}
    else
      SERVER_VETH=$(discover_cilium_pod_iface "$SERVER_IP" || true)
    fi
  fi

  # crictl — sandbox 네트워크 디바이스 이름
  if [ -z "$SERVER_VETH" ] && command -v crictl &>/dev/null; then
    local sid ifname
    sid=$(crictl pods --namespace "$SERVER_NS" -q 2>/dev/null | while read -r s; do
      crictl inspectp "$s" 2>/dev/null | grep -q "$SERVER_IP" && echo "$s" && break
    done | head -1)
    if [ -n "${sid:-}" ]; then
      ifname=$(crictl inspectp "$sid" 2>/dev/null | jq -r '
        (.info.runtimeSpec.linux.interfaces[]?.device // empty),
        (.info.runtimeSpec.linux.netDevices[]?.name // empty),
        (.status.network.interfaces[]?.interface // empty)
      ' 2>/dev/null | head -1)
      if [ -n "${ifname:-}" ] && ip link show "$ifname" &>/dev/null 2>&1; then
        SERVER_VETH=$ifname
      fi
    fi
  fi

  # tcpdump 대상: veth/lxc 우선, Flannel은 cni0, Cilium은 lxc 또는 cilium_host
  if [ -n "${SERVER_VETH:-}" ]; then
    POD_CAP_DEV=$SERVER_VETH
  elif [ -n "${CNI_BRIDGE:-}" ]; then
    POD_CAP_DEV=$CNI_BRIDGE
  elif [[ "${ROUTE_DEV:-}" == lxc* ]]; then
    POD_CAP_DEV=${ROUTE_DEV%%@*}
  elif ip link show cilium_host &>/dev/null; then
    POD_CAP_DEV=cilium_host
  fi

  export SERVER_VETH ROUTE_DEV CNI_BRIDGE POD_MAC POD_CAP_DEV
}

# Pod IP TCP (cni0 / veth / lxc) — tcpdump BPF
pod_tcp_filter() {
  echo "tcp and port ${SERVER_PORT} and (host ${SERVER_IP} or host ${TIE_IP})"
}

# NIC: Flannel VXLAN(UDP 8472) + TCP (일부 환경)
nic_filter() {
  echo "((udp port 8472) or (tcp port ${SERVER_PORT} and (host ${SERVER_IP} or host ${TIE_IP})))"
}

# any 실시간 관측용 — VXLAN + Pod TCP
watch_filter() {
  echo "((udp port 8472) or (tcp port ${SERVER_PORT} and (host ${SERVER_IP} or host ${TIE_IP})))"
}

discover_pod_path() {
  load_env
  check_node
  export_node_if
  discover_server_veth
  local out="${1:-}"
  _discover_body() {
    echo "========== Practice 3-7 Pod ingress path =========="
    date
    echo "SERVER_IP=$SERVER_IP  TIE_IP=$TIE_IP  DS_SVC_IP=${DS_SVC_IP:-}"
    echo "NODE_IF=$NODE_IF (호스트 NIC — ens3/ens5 등)"
    echo "ROUTE_DEV=$ROUTE_DEV"
    echo "SERVER_VETH=${SERVER_VETH:-미확인}"
    echo "CILIUM_ENDPOINT_ID=${CILIUM_ENDPOINT_ID:-미설정}"
    echo "POD_CAP_DEV=${POD_CAP_DEV:-미확인} (tcpdump Pod 경로)"
    echo "CNI_BRIDGE=${CNI_BRIDGE:-없음}"
    echo "POD_MAC=${POD_MAC:-}"
    echo ""
    echo "--- ip route get SERVER_IP ---"
    ip route get "$SERVER_IP" 2>/dev/null || true
    echo ""
    echo "--- ip neigh (Pod IP) ---"
    ip neigh show "$SERVER_IP" 2>/dev/null || true
    echo ""
    echo "--- bridge fdb (Pod MAC) ---"
    [ -n "${CNI_BRIDGE:-}" ] && [ -n "${POD_MAC:-}" ] && \
      bridge fdb show br "$CNI_BRIDGE" 2>/dev/null | grep -i "$POD_MAC" || echo "(no fdb match)"
    echo ""
    echo "--- bridge link (cni0) ---"
    bridge link show master cni0 2>/dev/null || echo "(no cni0 bridge link)"
    echo ""
    echo "--- veth / lxc ---"
    ip -o link show type veth 2>/dev/null | grep -v lxc_health || ip -br link | grep -E '^(veth|lxc)' || true
    echo ""
    echo "--- flannel.1 ---"
    ip -br link show flannel.1 2>/dev/null || echo "(no flannel.1)"
    echo ""
    echo "--- cilium (endpoint / lxc) ---"
    if ip link show cilium_host &>/dev/null; then
      ip -br link show cilium_host cilium_net cilium_vxlan 2>/dev/null || true
      echo "SERVER_VETH(env)=${SERVER_VETH:-미설정} — control-plane: bash /root/practice3-pod-ingress-env.sh 후 scp"
      ip -br link | grep -E '^lxc[0-9a-f]' | grep -v lxc_health || echo "(no Pod lxc*)"
      [ -d /var/run/cilium/state ] && \
        echo "state grep: $(grep -rl -- "$SERVER_IP" /var/run/cilium/state 2>/dev/null | head -3 | tr '\n' ' ')"
    else
      echo "(no cilium_host)"
    fi
    echo ""
    show_iptables_path
  }
  if [ -n "$out" ]; then
    mkdir -p "$(dirname "$out")"
    _discover_body | tee "$out"
    echo "[OK] saved: $out"
  else
    _discover_body
  fi
}

show_iptables_path() {
  load_env
  local svc="${DS_SVC_IP:-}"
  echo "========== iptables / kube-proxy (deathstar 관련만) =========="
  echo "--- nat PREROUTING (카운터) ---"
  sudo iptables -t nat -L PREROUTING -n -v --line-numbers 2>/dev/null | head -15
  echo ""
  echo "--- nat KUBE-SERVICES (ClusterIP $svc) ---"
  sudo iptables -t nat -L KUBE-SERVICES -n -v 2>/dev/null | grep -E "(${svc}|${SERVER_IP}|${SERVER_PORT}|dpt:${SERVER_PORT})" || \
    sudo iptables -t nat -L KUBE-SERVICES -n -v 2>/dev/null | head -20
  echo ""
  echo "--- iptables-save grep (Pod IP / SVC IP) ---"
  sudo iptables-save 2>/dev/null | grep -E "${SERVER_IP}|${svc}|${TIE_IP}" | head -40 || echo "(no match)"
  echo ""
  echo "--- filter FORWARD (상위 규칙) ---"
  sudo iptables -L FORWARD -n -v --line-numbers 2>/dev/null | head -20
}

iptables_snapshot() {
  local tag="${1:-snap}"
  local dir="${2:-$SNAPSHOT_DIR}"
  mkdir -p "$dir"
  sudo iptables-save -c >"$dir/iptables-save-${tag}.txt"
  # 구 파일명 호환
  cp -f "$dir/iptables-save-${tag}.txt" "$dir/iptables-${tag}.txt"
  echo "$dir/iptables-save-${tag}.txt"
}

# 사람이 읽기 쉬운 -v 카운터 목록 (before/after 파일 비교용)
iptables_list_snapshot() {
  local tag="${1:-snap}"
  local dir="${2:-$SNAPSHOT_DIR}"
  load_env
  local out="$dir/iptables-list-${tag}.txt"
  mkdir -p "$dir"
  {
    echo "========== iptables-list-${tag} $(date) =========="
    echo "SERVER_IP=$SERVER_IP  DS_SVC_IP=${DS_SVC_IP:-}  TIE_IP=$TIE_IP"
    echo ""
    echo "=== filter FORWARD (-v --line-numbers) ==="
    sudo iptables -L FORWARD -n -v --line-numbers 2>/dev/null || true
    echo ""
    echo "=== nat PREROUTING (상위 20줄) ==="
    sudo iptables -t nat -L PREROUTING -n -v --line-numbers 2>/dev/null | head -25
    echo ""
    echo "=== nat KUBE-SERVICES (deathstar IP/SVC/port) ==="
    sudo iptables -t nat -L KUBE-SERVICES -n -v --line-numbers 2>/dev/null | \
      grep -E "${DS_SVC_IP:-}|${SERVER_IP}|${SERVER_PORT}|dpt:${SERVER_PORT}" || \
      echo "(no KUBE-SERVICES match)"
    echo ""
    echo "=== iptables-save -c (deathstar 관련 줄) ==="
    sudo iptables-save -c 2>/dev/null | grep -E "${SERVER_IP}|${DS_SVC_IP:-}|${TIE_IP}|dpt:${SERVER_PORT}" || \
      echo "(no save match)"
  } >"$out"
  echo "$out"
}

# before/after iptables-save -c · FORWARD 목록에서 pkts/bytes 증가량 계산
iptables_compare_counters() {
  local dir="${1:-}"
  load_env
  local before_save="$dir/iptables-save-before.txt"
  local after_save="$dir/iptables-save-after.txt"
  local before_list="$dir/iptables-list-before.txt"
  local after_list="$dir/iptables-list-after.txt"
  local out="$dir/04-iptables-compare.txt"

  if [ ! -f "$before_save" ] || [ ! -f "$after_save" ]; then
    echo "[ERROR] before/after 저장 파일 없음 — 먼저 iptables-before, curl, iptables-after" >&2
    echo "  need: $before_save" >&2
    echo "  and:  $after_save" >&2
    return 1
  fi

  {
    echo "========== iptables 카운터 비교 (before → after) =========="
    date
    echo "디렉터리: $dir"
    echo ""
    echo "파일:"
    echo "  before: iptables-save-before.txt, iptables-list-before.txt"
    echo "  after:  iptables-save-after.txt,  iptables-list-after.txt"
    echo ""
    echo "--- 1) iptables-save -c (deathstar 관련) pkts/bytes 증가 ---"
    echo "형식: +Δpkts/+Δbytes  before→after  규칙"
    echo ""
  } >"$out"

  awk -v sip="$SERVER_IP" -v svc="${DS_SVC_IP:-}" -v tie="$TIE_IP" -v port="$SERVER_PORT" '
    function parse_save(line,   m) {
      if (match(line, / -c ([0-9]+) ([0-9]+)$/, m)) {
        pkts = m[1] + 0; bytes = m[2] + 0
        sub(/ -c [0-9]+ [0-9]+$/, "", line)
        return 1
      }
      if (match(line, /\[([0-9]+):([0-9]+)\]/, m)) {
        pkts = m[1] + 0; bytes = m[2] + 0
        return 1
      }
      pkts = 0; bytes = 0
      return 0
    }
    function interested(line) {
      return (index(line, sip) || (svc != "" && index(line, svc)) || index(line, tie) || index(line, "dpt:" port))
    }
    FNR==NR {
      if (!interested($0)) next
      key = $0
      if (parse_save($0)) { sub(/ -c [0-9]+ [0-9]+$/, "", key) }
      b_pkts[key] = pkts; b_bytes[key] = bytes
      next
    }
    {
      if (!interested($0)) next
      key = $0
      if (parse_save($0)) { sub(/ -c [0-9]+ [0-9]+$/, "", key) }
      ap = pkts + 0; ab = bytes + 0
      bp = (key in b_pkts) ? b_pkts[key] : 0
      bb = (key in b_bytes) ? b_bytes[key] : 0
      dp = ap - bp; db = ab - bb
      if (dp != 0 || db != 0 || !(key in b_pkts))
        printf "+%d/+%d  %d→%d pkts  %d→%d bytes\n    %s\n\n", dp, db, bp, ap, bb, ab, key
    }
  ' "$before_save" "$after_save" >>"$out" 2>/dev/null || echo "(save 카운터 파싱 실패)" >>"$out"

  {
    echo ""
    echo "--- 2) filter FORWARD (-L -v) 줄별 pkts 증가 ---"
    echo "형식: +Δpkts  before→after  [num] rule..."
    echo ""
  } >>"$out"

  if [ -f "$before_list" ] && [ -f "$after_list" ]; then
    awk '
      FNR==NR {
        if ($0 ~ /^=== filter FORWARD/) { inf=1; next }
        if (inf && $0 ~ /^=== /) { inf=0; next }
        if (inf && $0 ~ /^[[:space:]]*[0-9]+[[:space:]]+[0-9]+/) {
          num=$1; pkts=$2
          $1=$2=$3=""; sub(/^[[:space:]]+/, "")
          b[num " " $0]=pkts
        }
        next
      }
      /^=== filter FORWARD/ { inf=1; next }
      inf && /^=== / { inf=0; next }
      inf && /^[[:space:]]*[0-9]+[[:space:]]+[0-9]+/ {
        num=$1; pkts=$2
        $1=$2=$3=""; sub(/^[[:space:]]+/, "")
        key=num " " $0
        bp=(key in b)?b[key]:0
        dp=pkts-bp
        if (dp>0) printf "+%d pkts (%d→%d)  [%s] %s\n", dp, bp, pkts, num, $0
      }
    ' "$before_list" "$after_list" >>"$out" 2>/dev/null || echo "(FORWARD 파싱 실패)" >>"$out"
  else
    echo "(iptables-list-before/after 없음)" >>"$out"
  fi

  {
    echo ""
    echo "--- 3) raw diff (iptables-save deathstar grep) ---"
    diff -u \
      <(grep -E "${SERVER_IP}|${DS_SVC_IP:-}|${TIE_IP}" "$before_save" 2>/dev/null | sort || true) \
      <(grep -E "${SERVER_IP}|${DS_SVC_IP:-}|${TIE_IP}" "$after_save" 2>/dev/null | sort || true) || true
    echo ""
    echo "--- 수동 확인 ---"
    echo "  less $dir/iptables-list-before.txt"
    echo "  less $dir/iptables-list-after.txt"
    echo "  diff -u $dir/iptables-list-before.txt $dir/iptables-list-after.txt | less"
  } >>"$out"

  cat "$out"
  echo ""
  echo "[OK] 비교 저장: $out"
}

iptables_before() {
  load_env
  mkdir -p "$SNAPSHOT_DIR"
  discover_pod_path "$SNAPSHOT_DIR/01-discover.txt" >/dev/null
  iptables_snapshot before "$SNAPSHOT_DIR" >/dev/null
  iptables_list_snapshot before "$SNAPSHOT_DIR" >/dev/null
  show_iptables_path | tee "$SNAPSHOT_DIR/02-iptables-before-summary.txt"
  echo ""
  echo "[OK] A-5 before 저장 ($SNAPSHOT_DIR):"
  echo "  iptables-save-before.txt   — iptables-save -c (기계 비교용)"
  echo "  iptables-list-before.txt   — FORWARD/KUBE-SERVICES -v 목록"
  echo "  02-iptables-before-summary.txt — deathstar 관련 요약"
  echo "[INFO] curl 후: bash $0 iptables-after  → 04-iptables-compare.txt"
}

iptables_after() {
  load_env
  local dir
  dir=$(_resolve_log_dir)
  mkdir -p "$dir"
  iptables_snapshot after "$dir" >/dev/null
  iptables_list_snapshot after "$dir" >/dev/null
  show_iptables_path | tee "$dir/03-iptables-after-summary.txt"
  echo ""
  if [ -f "$dir/iptables-save-before.txt" ]; then
    iptables_compare_counters "$dir"
  elif [ -f "$SNAPSHOT_DIR/iptables-save-before.txt" ]; then
    echo "[INFO] run 디렉터리에 before 없음 — snapshot에서 복사"
    cp -f "$SNAPSHOT_DIR/iptables-save-before.txt" "$dir/iptables-save-before.txt"
    cp -f "$SNAPSHOT_DIR/iptables-list-before.txt" "$dir/iptables-list-before.txt" 2>/dev/null || true
    iptables_compare_counters "$dir"
  else
    echo "[WARN] iptables-save-before.txt 없음 — A-5 iptables-before 먼저 실행" >&2
  fi
}

_pcap_to_log() {
  local pcap="$1" label="$2" bpf="${3:-}"
  local log="${pcap%.pcap}.log"
  {
    echo "=== ${label} — tcpdump -vv -r $(basename "$pcap") ==="
    echo "filter: ${bpf:- (none)}"
    echo ""
    if [ ! -s "$pcap" ]; then
      echo "(no packets — curl 타이밍·filter·interface 확인. discover: 00-discover.txt)"
    else
      sudo tcpdump -nn -vv -r "$pcap" 2>&1 || true
    fi
  } | sudo tee "$log" >/dev/null
  local count
  count=$(grep -cE '^(IP |IP6 )' "$log" 2>/dev/null || echo 0)
  echo "$count"
}

capture_ingress() {
  load_env
  check_node
  export_node_if
  discover_server_veth
  local dir secs nic_bpf pod_bpf
  nic_bpf=$(nic_filter)
  pod_bpf=$(pod_tcp_filter)
  secs="${CAPTURE_SECS:-30}"
  dir="$LOG_ROOT/run-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$dir"
  _link_last_run "$dir"

  if [ -d "$SNAPSHOT_DIR" ]; then
    cp -a "$SNAPSHOT_DIR"/. "$dir/" 2>/dev/null || true
  fi
  discover_pod_path "$dir/00-discover.txt" >/dev/null
  iptables_snapshot before "$dir" >/dev/null
  iptables_list_snapshot before "$dir" >/dev/null

  echo "=========================================="
  echo "capture-ingress — ${secs}s"
  echo "LOG : $dir"
  echo "last: $LAST_RUN -> $(readlink -f "$LAST_RUN")"
  echo "NIC : $NODE_IF  filter: $nic_bpf"
  echo "Pod : ${POD_CAP_DEV:-?} (SERVER_VETH=${SERVER_VETH:-n/a})  filter: $pod_bpf"
  echo ">>> ${secs}초 안에 control-plane에서 curl (여러 번 가능)"
  echo "=========================================="

  local pids=()
  _start_cap() {
    local ifname="$1" label="$2" bpf="$3"
    ip link show "$ifname" &>/dev/null || {
      echo "[WARN] skip $label — no interface $ifname" | tee -a "$dir/capture-warnings.txt"
      return 0
    }
    sudo tcpdump -i "$ifname" -nn -s 0 -w "$dir/${label}.pcap" $bpf 2>"$dir/${label}.meta" &
    pids+=($!)
    echo "[tcpdump] $label @ $ifname  bpf=$bpf"
  }

  _start_cap "$NODE_IF" "nic" "$nic_bpf"

  if [ -n "${POD_CAP_DEV:-}" ]; then
    _start_cap "$POD_CAP_DEV" "pod-veth" "$pod_bpf"
    if [ "${POD_CAP_DEV}" != "cilium_host" ] && ip link show cilium_host &>/dev/null; then
      _start_cap "cilium_host" "cilium-host" "$pod_bpf"
    fi
  else
    echo "[WARN] POD_CAP_DEV unknown — pod-veth via cni0/any" | tee -a "$dir/capture-warnings.txt"
    [ -n "${CNI_BRIDGE:-}" ] && _start_cap "$CNI_BRIDGE" "pod-veth" "$pod_bpf"
  fi
  # Cilium: lxc에서 0건일 때 대비 — decap 후 any 경로
  if ip link show cilium_host &>/dev/null; then
    _start_cap "any" "pod-any" "$pod_bpf"
  fi

  [ -n "${CNI_BRIDGE:-}" ] && [ "${POD_CAP_DEV:-}" != "$CNI_BRIDGE" ] && \
    _start_cap "$CNI_BRIDGE" "cni0" "$pod_bpf"
  ip link show flannel.1 &>/dev/null && _start_cap "flannel.1" "flannel" "$nic_bpf"
  ip link show cilium_vxlan &>/dev/null && _start_cap "cilium_vxlan" "cilium-vxlan" "$nic_bpf"

  sleep "$secs"
  for p in "${pids[@]:-}"; do
    sudo kill "$p" 2>/dev/null || true
  done
  wait 2>/dev/null || true

  iptables_snapshot after "$dir" >/dev/null
  iptables_list_snapshot after "$dir" >/dev/null
  iptables_compare_counters "$dir" 2>/dev/null || true

  echo ""
  echo "=== packet logs (human-readable) ==="
  while IFS=: read -r name filt; do
    [ -f "$dir/${name}.pcap" ] || continue
    count=$(_pcap_to_log "$dir/${name}.pcap" "$name" "$filt")
    echo "--- ${name}.log (${count} IP lines) ---"
    head -40 "$dir/${name}.log"
    [ "$count" -gt 40 ] && echo "... (전체: $dir/${name}.log)"
  done <<EOF
nic:${nic_bpf}
pod-veth:${pod_bpf}
pod-any:${pod_bpf}
cilium-host:${pod_bpf}
cni0:${pod_bpf}
flannel:${nic_bpf}
cilium-vxlan:${nic_bpf}
EOF

  if [ ! -f "$dir/pod-veth.log" ]; then
    echo "[ERROR] pod-veth.log 없음 — 00-discover.txt 의 POD_CAP_DEV 확인" >&2
    [ -f "$dir/cni0.log" ] && echo "[HINT] cni0.log 는 생성됨 — Flannel이면 Pod TCP는 cni0에 보일 수 있음"
  elif ! grep -qE '^(IP |IP6 )' "$dir/pod-veth.log" 2>/dev/null; then
    echo "[WARN] pod-veth.log 비어 있음 — POD_CAP_DEV=${POD_CAP_DEV:-?} (worker.env SERVER_VETH·CILIUM_ENDPOINT_ID 확인)"
    [ -f "$dir/pod-any.log" ] && grep -qE '^(IP |IP6 )' "$dir/pod-any.log" 2>/dev/null && \
      echo "[HINT] pod-any.log 에 패킷 있음 — less $dir/pod-any.log (lxc 인터페이스·SERVER_VETH 확인)"
  fi

  echo ""
  echo "[OK] artifacts (less $LAST_RUN/nic.log):"
  echo "  less $dir/04-iptables-compare.txt   # iptables pkts/bytes 증가"
  ls -la "$dir"/*.log 2>/dev/null || ls -la "$dir"
}

show_interfaces() { discover_pod_path; }

tcpdump_watch() {
  load_env
  check_node
  export_node_if
  discover_server_veth
  local bpf
  bpf=$(watch_filter)
  echo "NODE_IF=$NODE_IF  POD_CAP_DEV=${POD_CAP_DEV:-?}  SERVER_VETH=${SERVER_VETH:-n/a}"
  echo "filter: $bpf"
  echo ">>> 실시간 출력 (curl 직후 패킷 확인). 종료: Ctrl+C"
  echo "    NIC VXLAN=udp/8472, Pod 경로=tcp/${SERVER_PORT} ${TIE_IP}->${SERVER_IP}"
  # -l line-buffer, -vv 상세
  if command -v stdbuf &>/dev/null; then
    sudo stdbuf -oL tcpdump -l -nn -vv -i any $bpf
  else
    sudo tcpdump -l -nn -vv -i any $bpf
  fi
}

tcpdump_window() {
  load_env
  check_node
  CAPTURE_SECS=20 capture_ingress
}

usage() {
  cat <<USAGE
Usage: $0 <command>
  check-node          — SERVER_NODE 확인
  discover-pod-path   — A-4/5: veth·route·bridge·neigh
  show-iptables-path  — deathstar Pod IP/SVC 관련 iptables만
  iptables-before     — A-5: before 저장 (save+list+summary)
  iptables-after      — A-7: after 저장 + 04-iptables-compare.txt
  iptables-compare    — last/run 디렉터리 before/after 재비교
  capture-ingress     — A-6: NIC+pod-veth pcap→**readable .log** (${CAPTURE_SECS:-30}s)
  tcpdump-watch       — 실시간 -vv (VXLAN+Pod TCP)
  tcpdump-window      — capture-ingress 20s
  show-interfaces     — discover-pod-path 동일

로그: $LAST_RUN → 최신 run-* (capture 후). A-5 snapshot: $SNAPSHOT_DIR
USAGE
}

cmd="${1:-}"
case "$cmd" in
  check-node) check_node ;;
  discover-pod-path) discover_pod_path ;;
  show-iptables-path) load_env; show_iptables_path ;;
  show-interfaces) show_interfaces ;;
  iptables-before) iptables_before ;;
  iptables-after) iptables_after ;;
  iptables-compare) load_env; iptables_compare_counters "$(_resolve_log_dir)" ;;
  capture-ingress) capture_ingress ;;
  tcpdump-watch|tcpdump-any) tcpdump_watch ;;
  tcpdump-window) tcpdump_window ;;
  *) usage; exit 1 ;;
esac
