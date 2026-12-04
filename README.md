# keycloak-kubernetes

This tutorial shows how to deploy an HA **Keycloak 26** cluster on Kubernetes together with an end-to-end cloud-native OIDC/JWT demo stack:

- **PostgreSQL 17 HA** managed by [CloudNativePG](https://cloudnative-pg.io/) (`cnpg`)
- **Keycloak 26.8** clustered via `jdbc-ping` with isolated management probes on port `9000`
- **Kubernetes Gateway API** (`Gateway` + `HTTPRoute`) powered by [Envoy Gateway](https://gateway.envoyproxy.io/)
- **React 19 + Vite SPA** authenticating via OIDC Authorization Code + PKCE (`S256`) in [lukaszbudnik/hotel-spa](https://github.com/lukaszbudnik/hotel-spa)
- **HAProxy JWT Auth Gateway** enforcing `RS256` signatures and Keycloak realm roles via [lukaszbudnik/haproxy-auth-gateway](https://github.com/lukaszbudnik/haproxy-auth-gateway)
- **Mock backend microservices** (`camarero`, `cocinera`, `doncella`) via [lukaszbudnik/yosoy](https://github.com/lukaszbudnik/yosoy)
- **Playwright E2E browser tests** in [`e2e/`](e2e/) verifying real OIDC login, SSO reload persistence, role-based `200`/`403` enforcement, and logout

Original YouTube walkthroughs and background reading (see the **2026 updates** section below for why several 2021–2023 patterns have intentionally changed):

- [Deploying Keycloak cluster to Kubernetes](https://www.youtube.com/watch?v=g8LVIr8KKSA&list=PLPZal7ksxNs0mgScrJxrggEayV-TPZ9sA&index=1)
- [Keycloak - Distributed apps end-to-end demo](https://www.youtube.com/watch?v=J42sR1t7Vt0&list=PLPZal7ksxNs0mgScrJxrggEayV-TPZ9sA&index=8)
- [Building cloud native apps: Identity and Access Management](https://dev.to/lukaszbudnik/building-cloud-native-apps-identity-and-access-management-1e5m)

---

## What Changed Since the 2021–2023 YouTube Videos (2026 Edition)

This repository was intentionally modernized with breaking changes relative to the 2021–2023 videos because several patterns from that era are now **retired, broken, or insecure**:

| 2021–2023 Pattern | Why It Is No Longer Valid or Secure in 2026 | 2026 Replacement |
| --- | --- | --- |
| `auth.localtest.me` / `api.localtest.me` | Relies on a third-party public DNS server returning `127.0.0.1`, which modern corporate Wi-Fi, home routers, Pi-hole, and NextDNS drop as **DNS Rebinding Protection** attacks. | Native **RFC 6761 `*.localhost`** (`auth.localhost`, `api.localhost`) — resolves locally on macOS/Linux/Windows and browsers with zero external DNS dependency and guarantees a W3C Secure Context. |
| Public SPA on `lukaszbudnik.github.io/hotel-spa` | Modern Chrome **Local Network Access (LNA)** blocks public internet origins from calling `127.0.0.1` loopback services, third-party cookie blocking breaks cross-site `check-sso` iframes, and whitelisting an external domain in local Keycloak `redirectUris` weakens OIDC security. | Retired GitHub Pages deployment. Run [hotel-spa](https://github.com/lukaszbudnik/hotel-spa) locally (`http://localhost:5173`) using Vite 8, React 19, and `keycloak-js` 26 with PKCE `S256` enforced on both client and realm. |
| `kubernetes/ingress-nginx` | Officially **retired and archived read-only in March 2026** with no further security patches. | **Kubernetes Gateway API** (`Gateway` + `HTTPRoute`) backed by CNCF **Envoy Gateway**. |
| `bitnami/postgresql-ha` Helm chart | Broadcom removed free versioned `docker.io/bitnami/*` container images in Aug/Sep 2025 (`bitnamilegacy` snapshots receive no security fixes). | **CloudNativePG (`cnpg`)** operator with official multi-arch PostgreSQL 17 images (`instances: 1` locally, `instances: 3` in production HA). |
| Keycloak `20.0.2` (`KC_PROXY=edge`, `KEYCLOAK_ADMIN`, port `8443` probes, `--cache-stack=kubernetes`, `kubectl exec kc.sh import`) | `KC_PROXY` was **removed** in Keycloak 26; `KEYCLOAK_ADMIN*` was superseded by one-time `KC_BOOTSTRAP_ADMIN_*`; observability endpoints moved to isolated **management port `9000`**; `jdbc-ping` replaced `--cache-stack=kubernetes` as the default HA stack; `kubectl exec kc.sh import` crashed on port bind. | **Keycloak `26.8.2`** with `KC_PROXY_HEADERS=xforwarded`, `KC_HTTP_ENABLED=true`, `KC_BOOTSTRAP_ADMIN_*`, port `9000` health probes, `jdbc-ping` clustering, and declarative idempotent `--import-realm`. |
| SAN-less `openssl` certs (`-subj "/CN=..."`) | Modern browsers, Node, and Go reject X.509 certificates without a `subjectAltName` (`ERR_CERT_COMMON_NAME_INVALID`). | `openssl` with `-addext "subjectAltName=DNS:..."` (plus automatic `mkcert` support when installed for zero browser warnings). |
| Create React App (`react-scripts`) in `hotel-spa` | Officially sunset by the React team with 30+ unpatchable Dependabot vulnerabilities. | Vite 8 + Vitest + React 19 + `keycloak-js` 26 (`0` `npm audit` vulnerabilities). |

---

## Architecture

```mermaid
flowchart LR
    SPA["hotel-spa (React 19 + keycloak-js 26 at http://localhost:5173)"]
    GW["Envoy Gateway (Gateway API TLS: auth.localhost & api.localhost)"]
    KC1["Keycloak 26.8.2 Pod 1 (:8080, mgmt :9000, JGroups :7600)"]
    KC2["Keycloak 26.8.2 Pod 2 (:8080, mgmt :9000, JGroups :7600)"]
    PG[("CloudNativePG PostgreSQL 17")]
    HAP["haproxy-auth-gateway (Lua RS256 + realm_access.roles)"]
    Y1["camarero (yosoy 3.1.0)"]
    Y2["cocinera (yosoy 3.1.0)"]
    Y3["doncella (yosoy 3.1.0)"]

    SPA -- "1. OIDC Auth Code + PKCE S256" --> GW
    SPA -- "2. Bearer JWT API Request" --> GW
    GW -- "auth.localhost" --> KC1
    GW -- "auth.localhost" --> KC2
    KC1 <-->|"jdbc-ping TCP :7600"| KC2
    KC1 --> PG
    KC2 --> PG
    GW -- "api.localhost" --> HAP
    HAP -->|"role: camarero"| Y1
    HAP -->|"role: cocinera"| Y2
    HAP -->|"role: doncella"| Y3
```

---

## Deploy Keycloak Cluster & Demo Apps Locally

### Prerequisites

- `minikube` (or `kind`), `kubectl`, `helm`, `openssl`
- Optional (recommended for interactive browser testing with trusted green HTTPS): `brew install mkcert && mkcert -install`
- Node.js `22+` (to run `hotel-spa` and the Playwright E2E suite)

### Option A: One-Command Full Deployment (Keycloak + Demo Stack)

```bash
# Start minikube
minikube start

# Deploy Envoy Gateway, CloudNativePG, PostgreSQL 17, Keycloak 26 (2 replicas),
# hotel realm, yosoy mock backends, and haproxy-auth-gateway
./deploy-local-cluster.sh --with-demo
```

Expose the Envoy Gateway `LoadBalancer` service on `localhost:443` in a separate terminal:

```bash
minikube tunnel
```

Keycloak is now available at `https://auth.localhost` (bootstrap admin credentials: `admin` / `admin`), and the protected API gateway is available at `https://api.localhost`.

> [!TIP]
> If you did not install `mkcert`, `deploy-local-cluster.sh` generates self-signed SAN certificates with `openssl`. Before signing in interactively in Chrome/Safari, visit `https://auth.localhost` and `https://api.localhost` once and accept the self-signed certificates (or install `mkcert`, run `mkcert -install`, delete `*.crt *.key`, and re-run `./deploy-local-cluster.sh --with-demo`). Automated Playwright tests accept self-signed certificates automatically.

### Option B: Step-by-Step Deployment

```bash
# 1. Start minikube and install Envoy Gateway + CloudNativePG
minikube start

helm upgrade --install eg oci://docker.io/envoyproxy/gateway-helm \
  --version v1.10.0 -n envoy-gateway-system --create-namespace
kubectl rollout status deployment/envoy-gateway -n envoy-gateway-system --timeout=180s

kubectl apply --server-side --force-conflicts \
  -f https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/release-1.30/releases/cnpg-1.30.2.yaml
kubectl rollout status deployment/cnpg-controller-manager -n cnpg-system --timeout=180s

# 2. Create namespace and SAN-enabled TLS secrets (or use mkcert)
kubectl create namespace hotel

openssl req -x509 -sha256 -nodes -days 365 -newkey rsa:2048 \
  -keyout auth.localhost.key -out auth.localhost.crt \
  -subj "/CN=auth.localhost/O=hotel" -addext "subjectAltName=DNS:auth.localhost"
kubectl create secret tls auth-tls-secret -n hotel \
  --key auth.localhost.key --cert auth.localhost.crt

openssl req -x509 -sha256 -nodes -days 365 -newkey rsa:2048 \
  -keyout api.localhost.key -out api.localhost.crt \
  -subj "/CN=api.localhost/O=hotel" -addext "subjectAltName=DNS:api.localhost"
kubectl create secret tls api-tls-secret -n hotel \
  --key api.localhost.key --cert api.localhost.crt

# 3. Deploy PostgreSQL 17 cluster (set instances: 3 in postgres.yaml for production HA)
kubectl apply -n hotel -f postgres.yaml
kubectl wait --for=condition=Ready cluster/keycloak-db -n hotel --timeout=300s

# 4. Mount hotel_realm.json for declarative idempotent import and deploy Keycloak 26
kubectl create configmap keycloak-realm-import -n hotel \
  --from-file=hotel_realm.json=demo/keycloak/hotel_realm.json
kubectl apply -n hotel -f keycloak.yaml
kubectl apply -n hotel -f keycloak-gateway.yaml
kubectl rollout status deployment/keycloak -n hotel --timeout=300s

# 5. Deploy mock backend microservices (yosoy) and haproxy-auth-gateway
kubectl apply -n hotel -f demo/apps/hotel.yaml
kubectl create configmap haproxy-auth-gateway-iss-cert -n hotel \
  --from-file=demo/haproxy-auth-gateway/config/hotel.pem
kubectl create configmap haproxy-auth-gateway-haproxy-cfg -n hotel \
  --from-file=demo/haproxy-auth-gateway/config/haproxy.cfg
kubectl apply -n hotel -f demo/haproxy-auth-gateway/gateway.yaml
kubectl apply -n hotel -f demo/haproxy-auth-gateway/gateway-route.yaml
```

### Preconfigured `hotel` Realm Users & ACLs

The imported [`demo/keycloak/hotel_realm.json`](demo/keycloak/hotel_realm.json) creates the `hotel` realm, public OIDC client `react` (with PKCE `S256` enforced and `http://localhost:5173/*` redirect URI), and two test users:

- `julio` / `julio` — role: `camarero` (`200` on `/camarero`, `403` on `/cocinera` and `/doncella`)
- `angela` / `angela` — roles: `camarero`, `doncella`, `cocinera` (`200` on all three endpoints)

---

## Run `hotel-spa` Locally

Clone [lukaszbudnik/hotel-spa](https://github.com/lukaszbudnik/hotel-spa) and start the Vite dev server:

```bash
git clone https://github.com/lukaszbudnik/hotel-spa.git
cd hotel-spa
npm install
npm run dev
```

Open `http://localhost:5173`, sign in as `julio` or `angela`, and call the `camarero`, `cocinera`, and `doncella` microservices.

---

## Run Playwright End-to-End Browser Tests

With `minikube tunnel` exposing `localhost:443` and `hotel-spa` running on `http://localhost:5173`:

```bash
cd e2e
npm install
npx playwright install chromium
npm test
```

The Playwright suite ([`e2e/tests/hotel-e2e.spec.js`](e2e/tests/hotel-e2e.spec.js)) verifies:
1. Keycloak OIDC discovery on `https://auth.localhost` and unauthenticated `403` denial on `https://api.localhost/camarero`
2. Real browser OIDC Authorization Code + PKCE login as `julio`, SSO session persistence across `page.reload()`, `200` JSON response from `camarero` (`yosoy` pod hostname), `403` denials on `cocinera` & `doncella`, and RP-Initiated Logout
3. Full login as `angela` and `200` responses from all three protected backend services

---

## Deploy Keycloak Cluster to AWS EKS

See the modernized AWS EKS reference guide: [Deploy Keycloak cluster to AWS EKS](aws-eks-deployment.md).
