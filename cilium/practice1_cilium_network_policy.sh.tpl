#!/bin/bash
set -euxo pipefail
exec > >(tee -a /var/log/user-data-control-plane.log) 2>&1

echo "=========================================="
echo "[INFO] Cilium Star Wars Demo practice (part 1): $(date)"
echo "=========================================="

export KUBECONFIG=/root/.kube/config
mkdir -p /root/manifests

CILIUM_VERSION="${cilium_version}"
CILIUM_FALLBACK_TAG="v1.19.4"
DEMO_REL="examples/minikube/http-sw-app.yaml"
DEMO_URL="https://raw.githubusercontent.com/cilium/cilium/v$${CILIUM_VERSION}/$${DEMO_REL}"
FALLBACK_URL="https://raw.githubusercontent.com/cilium/cilium/$${CILIUM_FALLBACK_TAG}/$${DEMO_REL}"
DEMO_YAML="/root/manifests/starwars/starwars-http-sw-app.yaml"

echo "[INFO] Downloading Star Wars Demo app (Cilium v$${CILIUM_VERSION})"
if curl -fsSL "$DEMO_URL" -o "$DEMO_YAML"; then
  echo "[INFO] Using $DEMO_URL"
else
  echo "[WARN] $DEMO_URL not found — falling back to $FALLBACK_URL"
  curl -fsSL "$FALLBACK_URL" -o "$DEMO_YAML"
fi
echo "$${CILIUM_VERSION}" > /root/.cilium-demo-version

cat <<'EOF' > /root/policy-starwars-l3-l4.yaml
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
EOF

cat <<'EOF' > /root/policy-starwars-l7.yaml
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
EOF

touch /root/cilium-practice1-ready
echo "[INFO] Practice 1 (Star Wars Demo) assets ready — follow README.md Practice 1 (CLI)"
ls -l /root/setup-starwars-demo.sh /root/cleanup-starwars-demo.sh \
  /root/policy-starwars-l3-l4.yaml /root/policy-starwars-l7.yaml "$DEMO_YAML"
