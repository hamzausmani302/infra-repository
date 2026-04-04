# GenStore — Infrastructure Repository

![ArgoCD](https://img.shields.io/badge/GitOps-ArgoCD-EF7B4D?logo=argo)
![Kubernetes](https://img.shields.io/badge/platform-Kubernetes-326CE5?logo=kubernetes)
![Istio](https://img.shields.io/badge/mesh-Istio%201.24.x-466BB0?logo=istio)
![Helm](https://img.shields.io/badge/Helm-3-0F1689?logo=helm)
![Argo Rollouts](https://img.shields.io/badge/delivery-Argo%20Rollouts-orange)
![Gateway API](https://img.shields.io/badge/gateway-Gateway%20API%20v1.3-blue)

This repository is the single source of truth for GenStore's production infrastructure. It drives all Kubernetes deployments via ArgoCD GitOps, manages the Helm umbrella chart that composes all services, and contains the raw Kubernetes manifests used as a fallback reference.

> Changes merged to `main` are automatically detected by ArgoCD and applied to the cluster. No `kubectl apply` should ever be run manually against production.

---

## Table of Contents

- [Repository Structure](#repository-structure)
- [GitOps Architecture](#gitops-architecture)
- [Cluster Bootstrap (First-Time Setup)](#cluster-bootstrap-first-time-setup)
- [Component Installation Order](#component-installation-order)
- [ArgoCD Configuration](#argocd-configuration)
- [Helm Production Values](#helm-production-values)
- [Local Development (Docker Compose)](#local-development-docker-compose)
- [Secrets Management](#secrets-management)
- [Troubleshooting](#troubleshooting)

---

## Repository Structure

```
infra-repository/
├── docker/
│   └── docker-compose.yml          # Full local development stack
│
├── helm/
│   └── prod/
│       ├── Chart.yaml              # Production umbrella chart (pulls from ECR OCI)
│       └── values.yaml             # Production-specific value overrides
│
├── k8s/
│   ├── gitops/
│   │   ├── apps/
│   │   │   ├── applications/
│   │   │   │   └── app.yaml        # Main ArgoCD Application (app-blue)
│   │   │   └── startup/
│   │   │       └── prod/
│   │   │           ├── app-of-app-roots/
│   │   │           │   └── app-of-app-istio.yaml  # App-of-Apps root for Istio
│   │   │           └── istio/
│   │   │               ├── istiod.yaml             # Istio control plane (ArgoCD App)
│   │   │               ├── istio-crds.yaml         # Istio CRDs (ArgoCD App)
│   │   │               └── istiod-ingress.yaml     # Istio ingress gateway (ArgoCD App)
│   │   ├── projects/
│   │   │   └── project.yaml        # ArgoCD AppProject definition
│   │   └── repositories/
│   │       ├── source.yaml         # GitHub repo secret (infra-repository)
│   │       ├── docker.yaml         # Docker Hub registry secret
│   │       └── ecr.yaml            # AWS ECR registry secret
│   │
│   ├── manifests/                  # Raw K8s manifests (reference / fallback)
│   │   ├── auth-service/
│   │   ├── catalog-service/
│   │   ├── frontend-service/
│   │   ├── inference-service/
│   │   └── rabbitmq/
│   │
│   └── values/
│       └── ingress-nginx.yaml      # Nginx Ingress controller values
│
└── TODO.md                         # Project backlog and roadmap
```

---

## GitOps Architecture

```
  infra-repository (this repo)
  └── helm/prod/values.yaml  ◄── image tag bumps come here via PR
           │
           ▼
  ArgoCD (in-cluster)
  ├── Watches: github.com/hamzausmani302/infra-repository (main branch)
  ├── Path: helm/prod/
  └── On change: reconciles cluster state
           │
           ▼
  Argo Rollouts (in-cluster)
  ├── Blue-Green: spins up preview, waits for promotion
  └── Canary: shifts traffic gradually per steps in chart values
           │
           ▼
  Kubernetes Cluster
  └── Namespace: default
      ├── auth-service (Deployment + Rollout + stable/preview Services)
      ├── catalog-service (Deployment + Rollout + stable/preview Services)
      ├── frontend-service (Deployment + Rollout + ConfigMap)
      ├── inference-service (Deployment + Rollout)
      └── rabbitmq (Deployment + Service)
```

### App-of-Apps Pattern

Istio and its dependencies are managed as a separate ArgoCD Application tree:

```
  app-of-app-istio (root)
  ├── istio-crds          → Istio CRD installation
  ├── istiod              → Istio control plane (chart: istiod v1.24.3)
  └── istiod-ingress      → Istio ingress gateway
```

This keeps platform-level components (service mesh) decoupled from application-level components.

---

## Cluster Bootstrap (First-Time Setup)

Follow these steps in order when provisioning a new cluster. All steps use `kubectl` and standard manifests — no manual Helm releases.

### 1. Install ArgoCD

```bash
kubectl create namespace argocd

kubectl apply -n argocd \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml

# Wait for ArgoCD to be ready
kubectl wait --for=condition=available deployment/argocd-server \
  -n argocd --timeout=120s
```

### 2. Install Argo Rollouts

```bash
kubectl create namespace argo-rollouts

kubectl apply -n argo-rollouts \
  -f https://github.com/argoproj/argo-rollouts/releases/latest/download/install.yaml
```

### 3. Install Gateway API CRDs (if using `trafficMode: gatewayapi`)

```bash
kubectl apply \
  -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.3.0/standard-install.yaml
```

### 4. Create Required Secrets

> **Do not commit secrets to this repository.** Create them out-of-band using the commands below.

**Docker Hub image pull secret:**
```bash
kubectl create secret docker-registry dockerhub-secret \
  --docker-server=https://index.docker.io/v1/ \
  --docker-username=<DOCKER_HUB_USERNAME> \
  --docker-password=<DOCKER_HUB_TOKEN> \
  --docker-email=<EMAIL> \
  --namespace default
```

**ArgoCD repository access (GitHub):**

Apply `k8s/gitops/repositories/source.yaml` after replacing the `password` field with a valid GitHub PAT that has `repo` scope. The file should never contain a real token; use a secret injection tool or create the secret manually:

```bash
kubectl create secret generic github-repo \
  --from-literal=type=git \
  --from-literal=url=https://github.com/hamzausmani302/infra-repository \
  --from-literal=username=hamzausmani302 \
  --from-literal=password=<GITHUB_PAT> \
  --from-literal=project=gen-project \
  -n argocd

kubectl label secret github-repo \
  argocd.argoproj.io/secret-type=repository \
  -n argocd
```

**AWS ECR access (for Helm chart pull):**
```bash
# Authenticate Helm to ECR (refresh every 12 hours — token is temporary)
aws ecr get-login-password --region us-east-1 \
  | helm registry login \
      --username AWS \
      --password-stdin \
      168836624397.dkr.ecr.us-east-1.amazonaws.com

# Create ArgoCD repository secret for ECR OCI
kubectl create secret generic ecr-helm-repo \
  --from-literal=type=helm \
  --from-literal=url=oci://168836624397.dkr.ecr.us-east-1.amazonaws.com/helm \
  --from-literal=enableOCI=true \
  --from-literal=username=AWS \
  --from-literal=password=$(aws ecr get-login-password --region us-east-1) \
  -n argocd

kubectl label secret ecr-helm-repo \
  argocd.argoproj.io/secret-type=repository \
  -n argocd
```

### 5. Apply ArgoCD Project and Applications

```bash
# Create the ArgoCD AppProject
kubectl apply -f k8s/gitops/projects/project.yaml

# Bootstrap Istio (App-of-Apps)
kubectl apply -f k8s/gitops/apps/startup/prod/app-of-app-roots/app-of-app-istio.yaml

# Deploy the main application
kubectl apply -f k8s/gitops/apps/applications/app.yaml
```

After this, ArgoCD will automatically sync the cluster to match the state in this repository.

---

## Cert Manager Setup
1. Install Cert manager using helm chart

## Component Installation Order

Some components have hard dependencies. Bootstrap in this sequence:

| Order | Component | Namespace | Method |
|-------|-----------|-----------|--------|
| 1 | ArgoCD | `argocd` | `kubectl apply` |
| 2 | Argo Rollouts | `argo-rollouts` | `kubectl apply` |
| 3 | Gateway API CRDs | cluster-scoped | `kubectl apply` |
| 4 | Istio CRDs | `istio-system` | ArgoCD (App-of-Apps) |
| 5 | Istiod (control plane) | `istio-system` | ArgoCD (App-of-Apps) |
| 6 | Istio Ingress Gateway | `istio-system` | ArgoCD (App-of-Apps) |
| 7 | GenStore (umbrella chart) | `default` | ArgoCD (`app.yaml`) |

> Istio CRDs must be installed before Istiod. The App-of-Apps ordering in ArgoCD handles this via sync waves if configured.

---

## ArgoCD Configuration

### AppProject (`k8s/gitops/projects/project.yaml`)

```yaml
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: gen-project
  namespace: argocd
spec:
  sourceRepos:
    - '*'
  destinations:
    - namespace: '*'
      server: https://kubernetes.default.svc
  clusterResourceWhitelist:
    - group: '*'
      kind: '*'
```

### Main Application (`k8s/gitops/apps/applications/app.yaml`)

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: app-blue
  namespace: argocd
spec:
  project: gen-project
  source:
    repoURL: https://github.com/hamzausmani302/infra-repository
    targetRevision: main
    path: helm/prod
  destination:
    server: https://kubernetes.default.svc
    namespace: default
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - ServerSideApply=true
      - PruneLast=true
      - PrunePropagationPolicy=foreground
```

**Key sync behaviors:**
- `prune: true` — removes Kubernetes resources no longer present in Git
- `selfHeal: true` — reverts any manual `kubectl` changes made directly to the cluster
- `ServerSideApply=true` — required for Argo Rollouts CRDs that have large annotations

---

## Helm Production Values

Production configuration lives in `helm/prod/values.yaml`. Image tags are bumped here to trigger rolling updates via ArgoCD + Argo Rollouts.

### Updating an Image Tag (standard release process)

1. Bump the image tag in `helm/prod/values.yaml`:
   ```yaml
   auth-service:
     image:
       tag: "1.1.4"   # was 1.1.3
   ```
2. Open a pull request against `main`
3. After review and merge, ArgoCD detects the change within ~3 minutes (default poll interval)
4. Argo Rollouts begins the configured strategy (Blue-Green or Canary)

### Promoting a Rollout

**Blue-Green — promote after validating the preview:**
```bash
kubectl argo rollouts promote auth-service -n default
```

**Canary — unpause a manual gate:**
```bash
kubectl argo rollouts promote catalog-service -n default
```

**Check rollout status:**
```bash
kubectl argo rollouts get rollout auth-service -n default --watch
```

---

## Local Development (Docker Compose)

For local development without Kubernetes, the full stack runs via Docker Compose.

```bash
cd docker/
docker compose up -d
```

| Service | URL |
|---------|-----|
| Frontend | http://localhost:8080 |
| Auth Service | http://localhost:8081 |
| Catalog Service | http://localhost:8000 |
| RabbitMQ Management | http://localhost:15672 |

See [app-repository](../app-repository/) for service-specific development instructions.

---

## Secrets Management

### Principles

- **Never commit secrets to Git.** Treat any credential in this repository as compromised.
- All secrets are created out-of-band via `kubectl create secret` or a secrets manager.
- Secret names are referenced in Helm values (e.g., `global.imagePullSecrets: [dockerhub-secret]`).

### Required Secrets Summary

| Secret Name | Namespace | Type | Purpose |
|-------------|-----------|------|---------|
| `dockerhub-secret` | `default` | `kubernetes.io/dockerconfigjson` | Pull images from Docker Hub |
| `github-repo` | `argocd` | Opaque (ArgoCD repo) | ArgoCD access to infra-repository |
| `ecr-helm-repo` | `argocd` | Opaque (ArgoCD repo) | ArgoCD pull of Helm charts from ECR |

### Rotation

If any credential is exposed:
1. Immediately revoke the token in the provider (GitHub, Docker Hub, AWS IAM)
2. Generate a new token
3. Update the Kubernetes secret: `kubectl create secret ... --dry-run=client -o yaml | kubectl apply -f -`
4. Restart any pods that mount the secret if required

---

## Troubleshooting

### ArgoCD Application Stuck in Sync

```bash
# Force a manual sync
argocd app sync app-blue --force

# Or from kubectl
kubectl annotate application app-blue -n argocd \
  argocd.argoproj.io/refresh=hard
```

### Rollout Not Progressing

```bash
# Check rollout events
kubectl describe rollout auth-service -n default

# Check Argo Rollouts controller logs
kubectl logs -n argo-rollouts -l app.kubernetes.io/name=argo-rollouts --tail=50
```

### ECR Token Expired (Helm pull fails)

ECR tokens expire after 12 hours. Refresh the ArgoCD repository secret:
```bash
NEW_TOKEN=$(aws ecr get-login-password --region us-east-1)

kubectl patch secret ecr-helm-repo -n argocd \
  --type='json' \
  -p="[{\"op\": \"replace\", \"path\": \"/data/password\", \"value\": \"$(echo -n $NEW_TOKEN | base64 -w 0)\"}]"
```

### Istio Sidecar Not Injecting

Ensure the namespace has the injection label:
```bash
kubectl label namespace default istio-injection=enabled
```

Then restart the affected pods:
```bash
kubectl rollout restart deployment auth-service -n default
```

---

## Roadmap

See [TODO.md](./TODO.md) for the full backlog. Key upcoming items:

- [ ] TLS certificates with cert-manager and Let's Encrypt
- [ ] Istio mTLS enforcement (PeerAuthentication + DestinationRule)
- [ ] Prometheus + Grafana observability stack
- [ ] Kiali service topology dashboard
- [ ] HPA configuration based on load test results
- [ ] EKS production cluster deployment (AWS)
