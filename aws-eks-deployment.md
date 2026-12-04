# Deploy Keycloak to AWS EKS

> [!NOTE]
> The original YouTube walkthrough ([Deploying Keycloak cluster to AWS EKS](https://youtu.be/BuNZ7bjbzOQ)) was recorded in 2021 (refreshed in 2022 for EKS 1.23). The instructions below have been modernized for **2026/2027 AWS EKS** (`1.34`, Amazon Linux 2023, **EKS Pod Identity**, **EKS Access Entries**, CloudNativePG PostgreSQL 17, Keycloak `26.8.2`, and AWS Load Balancer Controller with `spec.ingressClassName: alb`).
>
> **Note on verification:** Unlike the local cluster and Playwright E2E flow (tested automatically in CI), these AWS EKS descriptors are maintained as a reference guide and should be reviewed against your AWS account's IAM/VPC policies before provisioning billable cloud resources.

## Key Changes Since 2022/2023

- **EKS `1.23` → `1.34` (Amazon Linux 2023):** EKS 1.23 and Amazon Linux 2 reached end of support. AL2023 enforces IMDSv2 with hop limit `1`, so **EKS Pod Identity** is used instead of legacy OIDC/IRSA workarounds.
- **No ALB created (Issue #28):** [keycloak-ingress-eks-placeholder.yaml](keycloak-ingress-eks-placeholder.yaml) now sets `spec.ingressClassName: alb` (modern `aws-load-balancer-controller` ignores the deprecated `kubernetes.io/ingress.class: alb` annotation by default) and targets Keycloak 26's management port `9000` (`/health/ready`) for ALB health checks.
- **Database:** `bitnami/postgresql-ha` was replaced by **CloudNativePG** (`postgres.yaml` using `gp3` EBS volumes). For managed production workloads on AWS, consider **Amazon RDS / Aurora PostgreSQL** instead of self-hosted PostgreSQL inside EKS.
- **Cluster Access:** **EKS Access Entries** replace the deprecated `aws-auth` ConfigMap (`eksctl create iamidentitymapping`).

## Prerequisites

- `aws` CLI v2 (`>= 2.25`)
- `eksctl` (`>= 0.215`, required for AL2023 + Pod Identity support)
- `kubectl` (`>= 1.32`) and `helm` (`>= 3.16` / `v4`)
- `envsubst` (`gettext`)
- An issued ACM TLS certificate ARN in your target region for `$CLUSTER_DNS_NAME`

## Setup

```bash
export AWS_ACCOUNT=$(aws sts get-caller-identity --query 'Account' --output text)
export AWS_REGION=us-east-2
export CLUSTER_EKS_NAME=hotel
export CLUSTER_DNS_NAME=auth.myproduct.example.org
export CLUSTER_CERT_ARN=arn:aws:acm:${AWS_REGION}:${AWS_ACCOUNT}:certificate/REPLACE_ME
export KEYCLOAK_ADMIN_PASSWORD=$(openssl rand -base64 24)
```

## Deploy EKS Cluster & Add-ons

```bash
# 1. Create EKS 1.34 cluster (AL2023 managed nodes + EKS Access Entries)
eksctl create cluster \
  --name "$CLUSTER_EKS_NAME" \
  --region "$AWS_REGION" \
  --version 1.34 \
  --node-type t3.medium \
  --nodes 3 \
  --managed

# 2. Install EKS Pod Identity Agent add-on
eksctl create addon \
  --cluster "$CLUSTER_EKS_NAME" \
  --region "$AWS_REGION" \
  --name eks-pod-identity-agent

# 3. Install EBS CSI driver using Pod Identity (required for PersistentVolumes)
eksctl create podidentityassociation \
  --cluster "$CLUSTER_EKS_NAME" \
  --region "$AWS_REGION" \
  --namespace kube-system \
  --service-account-name ebs-csi-controller-sa \
  --permission-policy-arns arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy

eksctl create addon \
  --cluster "$CLUSTER_EKS_NAME" \
  --region "$AWS_REGION" \
  --name aws-ebs-csi-driver

# 4. Install AWS Load Balancer Controller using Pod Identity
curl -fsSL -o aws-load-balancer-controller-policy.json \
  https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/main/docs/install/iam_policy.json

aws iam create-policy \
  --policy-name AmazonEKS_AWSLoadBalancerControllerIAMPolicy \
  --policy-document file://aws-load-balancer-controller-policy.json

eksctl create podidentityassociation \
  --cluster "$CLUSTER_EKS_NAME" \
  --region "$AWS_REGION" \
  --namespace kube-system \
  --service-account-name aws-load-balancer-controller \
  --permission-policy-arns "arn:aws:iam::${AWS_ACCOUNT}:policy/AmazonEKS_AWSLoadBalancerControllerIAMPolicy"

helm repo add eks https://aws.github.io/eks-charts
helm repo update
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  -n kube-system \
  --set clusterName="$CLUSTER_EKS_NAME" \
  --set region="$AWS_REGION" \
  --set serviceAccount.create=true \
  --set serviceAccount.name=aws-load-balancer-controller
```

## Deploy PostgreSQL (CloudNativePG) & Keycloak 26

```bash
# Install CloudNativePG operator
kubectl apply --server-side --force-conflicts \
  -f https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/release-1.30/releases/cnpg-1.30.2.yaml
kubectl rollout status deployment/cnpg-controller-manager -n cnpg-system --timeout=180s

# Create namespace and deploy PostgreSQL (set spec.instances: 3 in postgres.yaml for HA)
kubectl create namespace hotel
kubectl apply -n hotel -f postgres.yaml
kubectl wait --for=condition=Ready cluster/keycloak-db -n hotel --timeout=300s

# Deploy Keycloak 26 cluster
envsubst '$CLUSTER_DNS_NAME $KEYCLOAK_ADMIN_PASSWORD' < keycloak-eks-placeholder.yaml > keycloak-eks.yaml
kubectl apply -n hotel -f keycloak-eks.yaml
kubectl rollout status deployment/keycloak -n hotel --timeout=300s

# Deploy AWS ALB Ingress (TLS terminates at ACM on the ALB; healthchecks hit port 9000)
envsubst '$CLUSTER_DNS_NAME $CLUSTER_CERT_ARN' < keycloak-ingress-eks-placeholder.yaml > keycloak-ingress-eks.yaml
kubectl apply -n hotel -f keycloak-ingress-eks.yaml
```

Wait ~1–2 minutes for the ALB to finish provisioning, inspect its DNS hostname with `kubectl get ingress -n hotel`, and create an **A Alias** record in Route 53 for `$CLUSTER_DNS_NAME`.

```bash
open "https://${CLUSTER_DNS_NAME}"
```

## Cluster Admin Access (EKS Access Entries)

If you access the cluster from a different IAM principal than the one used to create it, grant access via EKS Access Entries (replacing legacy `aws-auth` mappings):

```bash
export PRINCIPAL_ARN=$(aws sts get-caller-identity --query 'Arn' --output text)

aws eks create-access-entry \
  --cluster-name "$CLUSTER_EKS_NAME" \
  --region "$AWS_REGION" \
  --principal-arn "$PRINCIPAL_ARN"

aws eks associate-access-policy \
  --cluster-name "$CLUSTER_EKS_NAME" \
  --region "$AWS_REGION" \
  --principal-arn "$PRINCIPAL_ARN" \
  --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy \
  --access-scope type=cluster
```

## Clean Up Resources

```bash
kubectl delete -n hotel -f keycloak-ingress-eks.yaml
eksctl delete cluster --name "$CLUSTER_EKS_NAME" --region "$AWS_REGION"
```
