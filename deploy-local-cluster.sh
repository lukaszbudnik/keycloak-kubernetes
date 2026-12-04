#!/usr/bin/env bash
set -euo pipefail

# Set namespace to suit your requirements
namespace="${NAMESPACE:-hotel}"
with_demo=false

for arg in "$@"; do
  case "$arg" in
    --with-demo)
      with_demo=true
      ;;
    -h|--help)
      echo "Usage: $0 [--with-demo]"
      echo "  --with-demo  Also import the hotel realm and deploy yosoy + haproxy-auth-gateway"
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 1
      ;;
  esac
done

CNPG_VERSION="1.30.2"
ENVOY_GATEWAY_VERSION="v1.10.0"

create_tls_secret() {
  local secret_name="$1"
  local host="$2"
  local key_file="${host}.key"
  local crt_file="${host}.crt"

  if [ ! -f "$key_file" ] || [ ! -f "$crt_file" ]; then
    if command -v mkcert >/dev/null 2>&1; then
      echo "Generating locally trusted TLS cert for ${host} using mkcert..."
      mkcert -key-file "$key_file" -cert-file "$crt_file" "$host"
    else
      echo "Generating self-signed SAN TLS cert for ${host} using openssl..."
      openssl req -x509 -sha256 -nodes -days 365 -newkey rsa:2048 \
        -keyout "$key_file" -out "$crt_file" \
        -subj "/CN=${host}/O=hotel" \
        -addext "subjectAltName=DNS:${host}"
    fi
  fi

  kubectl create secret tls "$secret_name" \
    -n "$namespace" \
    --key "$key_file" \
    --cert "$crt_file" \
    --dry-run=client -o yaml | kubectl apply -f -
}

echo "==> Installing Envoy Gateway (${ENVOY_GATEWAY_VERSION})..."
helm upgrade --install eg oci://docker.io/envoyproxy/gateway-helm \
  --version "${ENVOY_GATEWAY_VERSION}" \
  -n envoy-gateway-system --create-namespace
kubectl rollout status deployment/envoy-gateway -n envoy-gateway-system --timeout=180s

echo "==> Installing CloudNativePG operator (${CNPG_VERSION})..."
kubectl apply --server-side --force-conflicts \
  -f "https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/release-1.30/releases/cnpg-${CNPG_VERSION}.yaml"
kubectl rollout status deployment/cnpg-controller-manager -n cnpg-system --timeout=180s

echo "==> Creating namespace '${namespace}' and TLS secrets..."
kubectl create namespace "$namespace" --dry-run=client -o yaml | kubectl apply -f -
create_tls_secret "auth-tls-secret" "auth.localhost"
create_tls_secret "api-tls-secret" "api.localhost"

echo "==> Deploying PostgreSQL cluster via CloudNativePG..."
kubectl apply -n "$namespace" -f postgres.yaml
kubectl wait --for=condition=Ready cluster/keycloak-db -n "$namespace" --timeout=300s

if [ "$with_demo" = true ]; then
  echo "==> Creating hotel realm import ConfigMap..."
  kubectl create configmap keycloak-realm-import \
    -n "$namespace" \
    --from-file=hotel_realm.json=demo/keycloak/hotel_realm.json \
    --dry-run=client -o yaml | kubectl apply -f -
fi

echo "==> Deploying Keycloak cluster and Gateway API route..."
kubectl apply -n "$namespace" -f keycloak.yaml
kubectl apply -n "$namespace" -f keycloak-gateway.yaml
kubectl rollout status deployment/keycloak -n "$namespace" --timeout=300s

if [ "$with_demo" = true ]; then
  echo "==> Deploying mock backend services (yosoy)..."
  kubectl apply -n "$namespace" -f demo/apps/hotel.yaml

  echo "==> Deploying haproxy-auth-gateway and API Gateway route..."
  kubectl create configmap haproxy-auth-gateway-iss-cert \
    -n "$namespace" \
    --from-file=demo/haproxy-auth-gateway/config/hotel.pem \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl create configmap haproxy-auth-gateway-haproxy-cfg \
    -n "$namespace" \
    --from-file=demo/haproxy-auth-gateway/config/haproxy.cfg \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl apply -n "$namespace" -f demo/haproxy-auth-gateway/gateway.yaml
  kubectl apply -n "$namespace" -f demo/haproxy-auth-gateway/gateway-route.yaml

  for deploy in camarero cocinera doncella gateway; do
    kubectl rollout status "deployment/${deploy}" -n "$namespace" --timeout=180s
  done
fi

echo "==> Waiting for Gateway '${namespace}/hotel-gateway' to be Accepted and Envoy proxy ready..."
kubectl wait --for=condition=Accepted gateway/hotel-gateway -n "$namespace" --timeout=180s
for _ in $(seq 1 30); do
  if kubectl get deployment -n envoy-gateway-system -l "gateway.envoyproxy.io/owning-gateway-name=hotel-gateway,gateway.envoyproxy.io/owning-gateway-namespace=${namespace}" --no-headers 2>/dev/null | grep -q .; then
    break
  fi
  sleep 2
done
kubectl rollout status deployment -n envoy-gateway-system \
  -l "gateway.envoyproxy.io/owning-gateway-name=hotel-gateway,gateway.envoyproxy.io/owning-gateway-namespace=${namespace}" \
  --timeout=180s

kubectl get cluster,deployment,service,gateway,httproute,pods -n "$namespace"
