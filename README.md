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
- [TLS / Certificate Management](#tls--certificate-management)
- [ArgoCD Configuration](#argocd-configuration)
- [Helm Production Values](#helm-production-values)
- [Local Development (Docker Compose)](#local-development-docker-compose)
- [Secrets Management](#secrets-management)
- [Troubleshooting](#troubleshooting)

---

## Repository Structure

```
infra-repository/
├── README.md
├── TODO.md                             # Project backlog and roadmap
├── docker/
│   └── docker-compose.yml              # Full local development stack
└── prod/
    ├── helm/
    │   └── app/
    │       ├── Chart.yaml              # Umbrella chart (pulls service charts from ECR OCI)
    │       └── values.yaml             # Production value overrides (image tags, TLS, etc.)
    └── k8s/
        ├── additional-resources/
        │   ├── clusterissuer.yaml      # cert-manager: selfsigned bootstrapper + local-ca CA + local-ca issuer
        │   ├── certificate.yaml        # cert-manager: TLS cert for Istio ingress → app-tls Secret
        │   ├── metallb/
        │   │   ├── values.yaml         # MetalLB Helm values
        │   │   └── config/
        │   │       └── address-pool.yaml  # IP range for LoadBalancer Services
        │   ├── postgres/
        │   │   └── cluster.yaml        # CloudNativePG: PostgreSQL cluster, roles and databases
        │   └── values/
        │       └── ingress-nginx.yaml  # Nginx Ingress controller Helm values
        └── gitops/
            ├── applications/
            │   ├── app.yaml            # Main ArgoCD Application (app-blue)
            │   └── postgres.yaml       # CloudNativePG operator and PostgreSQL cluster
            ├── platform/
            │   └── metallb.yaml        # MetalLB: external IPs for LoadBalancer Services
            ├── projects/
            │   └── project.yaml        # ArgoCD AppProject definition
            └── repositories/
                ├── source.yaml         # ArgoCD repo secret (GitHub infra-repository)
                ├── docker.yaml         # ArgoCD registry secret (Docker Hub)
                └── ecr.yaml            # ArgoCD registry secret (AWS ECR OCI)
```

---

## GitOps Architecture

```
  infra-repository (this repo)
  └── prod/helm/app/values.yaml  ◄── image tag bumps come here via PR
           │
           ▼
  ArgoCD (in-cluster)
  ├── Watches: github.com/hamzausmani302/infra-repository (main branch)
  ├── Path: prod/helm/app/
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
      ├── postgres (CloudNativePG Cluster, separate ArgoCD application)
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

**Database passwords:**
```bash
kubectl create namespace storage

# Same password in both namespaces: PostgreSQL reads it from "storage", the services from "default"
for service in auth catalog inference; do
  password="$(openssl rand -hex 24)"
  for namespace in storage default; do
    kubectl create secret generic "${service}-service-db" \
      --type=kubernetes.io/basic-auth \
      --from-literal=username="${service}_service" \
      --from-literal=password="$password" \
      --namespace "$namespace"
  done
  kubectl label secret "${service}-service-db" cnpg.io/reload=true --namespace storage
done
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

# Create ArgoCD repository secret for ECR OCI. The name is required, and the URL
# must not start with oci://, otherwise ArgoCD does not use the credentials.
kubectl create secret generic ecr-helm-repo \
  --from-literal=name=ecr-helm \
  --from-literal=type=helm \
  --from-literal=url=168836624397.dkr.ecr.us-east-1.amazonaws.com/helm \
  --from-literal=enableOCI=true \
  --from-literal=username=AWS \
  --from-literal=password=$(aws ecr get-login-password --region us-east-1) \
  -n argocd

kubectl label secret ecr-helm-repo \
  argocd.argoproj.io/secret-type=repository \
  -n argocd
```

### 5. Install cert-manager

cert-manager automates TLS certificate issuance and renewal. It must be installed before applying the ClusterIssuers and Certificate in the next step.

```bash
helm repo add jetstack https://charts.jetstack.io
helm repo update

helm install cert-manager jetstack/cert-manager \
  --namespace cert-manager \
  --create-namespace \
  --version v1.16.0 \
  --set crds.enabled=true

# Wait for all three cert-manager deployments to be ready
kubectl wait --for=condition=available \
  deployment/cert-manager \
  deployment/cert-manager-cainjector \
  deployment/cert-manager-webhook \
  -n cert-manager --timeout=120s
```

### 6. Apply ClusterIssuers and the Ingress Certificate

```bash
# Creates: selfsigned ClusterIssuer, local-ca Certificate, local-ca ClusterIssuer
kubectl apply -f prod/k8s/additional-resources/clusterissuer.yaml

# Creates: ingress-cert Certificate → app-tls Secret in istio-system
kubectl apply -f prod/k8s/additional-resources/certificate.yaml
```

See [TLS / Certificate Management](#tls--certificate-management) for a full explanation of the certificate chain.

### 7. Install MetalLB and PostgreSQL

Requires the database password Secrets from step 4. ArgoCD reads the cluster definition from the `main` branch, so it must be pushed first.

```bash
# Create the ArgoCD AppProject
kubectl apply -f prod/k8s/gitops/projects/project.yaml

# Only without a cloud load balancer: gives LoadBalancer Services an external IP.
# Set the range for your network first: prod/k8s/additional-resources/metallb/config/address-pool.yaml
kubectl apply -f prod/k8s/gitops/platform/metallb.yaml

# Install the CloudNativePG operator, then the cluster with one database per service
kubectl apply -f prod/k8s/gitops/applications/postgres.yaml

# Wait until all three databases show APPLIED "true", then press Ctrl+C
kubectl get database.postgresql.cnpg.io -n storage --watch
```

The `postgres` application never prunes: removing something from `cluster.yaml` does not delete it from the cluster.

### 8. Deploy the Main Application

```bash
kubectl apply -f prod/k8s/gitops/applications/app.yaml
```

After this, ArgoCD will automatically sync the cluster to match the state in this repository.

---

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
| 7 | cert-manager | `cert-manager` | `helm install` |
| 8 | ClusterIssuers + CA Certificate | `cert-manager` / cluster-scoped | `kubectl apply` |
| 9 | Ingress TLS Certificate | `istio-system` | `kubectl apply` |
| 10 | MetalLB (no cloud load balancer) | `metallb-system` | ArgoCD (`platform/metallb.yaml`) |
| 11 | CloudNativePG operator | `cnpg-system` | ArgoCD (`postgres.yaml`) |
| 12 | PostgreSQL cluster | `storage` | ArgoCD (`postgres.yaml`) |
| 13 | GenStore (umbrella chart) | `default` | ArgoCD (`app.yaml`) |

> Istio CRDs must be installed before Istiod. cert-manager must be running before applying ClusterIssuers. The ingress certificate (`app-tls` Secret) must exist in `istio-system` before the Istio gateway starts, or it will fail to bind the TLS credential.

---

## TLS / Certificate Management

GenStore uses [cert-manager](https://cert-manager.io/) to automate TLS certificate issuance and renewal. All related manifests live in [prod/k8s/additional-resources/](prod/k8s/additional-resources/).

### Certificate Chain

The setup uses a three-resource bootstrap chain defined in `clusterissuer.yaml`, followed by a leaf certificate in `certificate.yaml`:

```
[selfsigned ClusterIssuer]          ← bootstrap-only, signs nothing except the CA
        │
        ▼ signs
[local-ca Certificate]              ← self-signed CA (isCA: true), stored as local-ca-tls Secret
        │                             in the cert-manager namespace
        ▼ used by
[local-ca ClusterIssuer]            ← signs all application certificates using the CA above
        │
        ▼ signs
[ingress-cert Certificate]          ← leaf TLS cert for test-domain.com, stored as app-tls Secret
                                      in the istio-system namespace
                                              │
                                              ▼ referenced by
                                    Istio Gateway (credentialName: app-tls)
```

### `clusterissuer.yaml` — Three Resources in One File

`prod/k8s/additional-resources/clusterissuer.yaml` contains three YAML documents separated by `---`:

| Resource | Kind | Name | Namespace | Purpose |
|----------|------|------|-----------|---------|
| Step 1 | `ClusterIssuer` | `selfsigned` | cluster-scoped | Bootstraps the CA — issues nothing else |
| Step 2 | `Certificate` | `local-ca` | `cert-manager` | Self-signed CA certificate; `isCA: true`; stored in `local-ca-tls` Secret |
| Step 3 | `ClusterIssuer` | `local-ca` | cluster-scoped | Cluster-wide issuer that signs all app certs using the CA key in `local-ca-tls` |

Apply order matters — cert-manager processes them top-to-bottom when you apply the file:

```bash
kubectl apply -f prod/k8s/additional-resources/clusterissuer.yaml
```

Verify all three are ready:

```bash
kubectl get clusterissuer
# NAME          READY   AGE
# selfsigned    True    …
# local-ca      True    …

kubectl get certificate -n cert-manager
# NAME       READY   SECRET         AGE
# local-ca   True    local-ca-tls   …
```

### `certificate.yaml` — Ingress TLS Certificate

`prod/k8s/additional-resources/certificate.yaml` requests a leaf certificate for the Istio ingress gateway:

| Field | Value | Notes |
|-------|-------|-------|
| Name | `ingress-cert` | CertificateRequest name in `istio-system` |
| Secret | `app-tls` | TLS Secret consumed by the Istio Gateway |
| DNS names | `test-domain.com` | Replace with your actual domain |
| Duration | 90 days (`2160h`) | cert-manager auto-renews |
| Renew before | 15 days (`360h`) | Renewal triggered 15 days before expiry |
| Key algorithm | RSA 2048 / PKCS1 | |
| Issuer | `local-ca` ClusterIssuer | Uses the CA established above |

```bash
kubectl apply -f prod/k8s/additional-resources/certificate.yaml

# Verify the certificate was issued and the Secret was created
kubectl get certificate ingress-cert -n istio-system
# NAME           READY   SECRET    AGE
# ingress-cert   True    app-tls   …

kubectl get secret app-tls -n istio-system
```

### How the Helm Chart Consumes the Certificate

`prod/helm/app/values.yaml` wires the `app-tls` Secret into the Istio Gateway via the `credentialName` field:

```yaml
misc:
  tls:
    enabled: true
    credentialName: app-tls   # must match certificate.yaml → spec.secretName
```

Istio reads this Secret from the `istio-system` namespace and presents it for TLS termination on all configured domains.

### Trusting the Local CA (Browser / OS)

Because `local-ca` is self-signed, browsers will show a security warning until you install the CA certificate as a trusted root. Export it once and install it:

```bash
# Export the CA certificate from the cluster
kubectl get secret local-ca-tls -n cert-manager \
  -o jsonpath='{.data.tls\.crt}' | base64 -d > local-ca.crt
```

**macOS:**
```bash
sudo security add-trusted-cert -d -r trustRoot \
  -k /Library/Keychains/System.keychain local-ca.crt
```

**Linux (Ubuntu / Debian):**
```bash
sudo cp local-ca.crt /usr/local/share/ca-certificates/local-ca.crt
sudo update-ca-certificates
```

**Windows (PowerShell — run as Administrator):**
```powershell
Import-Certificate -FilePath local-ca.crt -CertStoreLocation Cert:\LocalMachine\Root
```

After trusting the CA, any certificate signed by `local-ca` (including future ones) will show a green padlock in your browser without additional steps.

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
    path: prod/helm/app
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

Production configuration lives in `prod/helm/app/values.yaml`. Image tags are bumped here to trigger rolling updates via ArgoCD + Argo Rollouts.

### Updating an Image Tag (standard release process)

1. Bump the image tag in `prod/helm/app/values.yaml`:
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
| PostgreSQL | localhost:5432 |

See [app-repository](../app-repository/) for service-specific development instructions.

---

## Secrets Management

### Principles

- **Never commit secrets to Git.** Treat any credential in this repository as compromised.
- All secrets are created out-of-band via `kubectl create secret` or a secrets manager.
- Secret names are referenced in Helm values (e.g., `global.imagePullSecrets: [dockerhub-secret]`).

### Required Secrets Summary

| Secret Name | Namespace | Type | Created by | Purpose |
|-------------|-----------|------|-----------|---------|
| `dockerhub-secret` | `default` | `kubernetes.io/dockerconfigjson` | Manual (`kubectl`) | Pull images from Docker Hub |
| `auth-service-db`, `catalog-service-db`, `inference-service-db` | `storage` and `default` | `kubernetes.io/basic-auth` | Manual (`kubectl`) | Each service's database user and password |
| `github-repo` | `argocd` | Opaque (ArgoCD repo) | Manual (`kubectl`) | ArgoCD access to infra-repository |
| `ecr-helm-repo` | `argocd` | Opaque (ArgoCD repo) | Manual (`kubectl`) | ArgoCD pull of Helm charts from ECR |
| `local-ca-tls` | `cert-manager` | `kubernetes.io/tls` | cert-manager (automatic) | CA key pair used by the `local-ca` ClusterIssuer to sign leaf certificates |
| `app-tls` | `istio-system` | `kubernetes.io/tls` | cert-manager (automatic) | TLS certificate for the Istio ingress gateway; referenced by `credentialName: app-tls` |

> `local-ca-tls` and `app-tls` are created and renewed automatically by cert-manager. Do not create or edit them manually.

### Rotation

If any credential is exposed:
1. Immediately revoke the token in the provider (GitHub, Docker Hub, AWS IAM)
2. Generate a new token
3. Update the Kubernetes secret: `kubectl create secret ... --dry-run=client -o yaml | kubectl apply -f -`
4. Restart any pods that mount the secret if required

For a database password, do step 3 in both the `storage` and `default` namespaces. The one in `storage` also changes it in PostgreSQL. Restart the service afterwards: `kubectl argo rollouts restart auth-service -n default`.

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

### Certificate Not Being Issued

If `kubectl get certificate ingress-cert -n istio-system` shows `READY: False`, work through the chain:

```bash
# 1. Check the Certificate status and events
kubectl describe certificate ingress-cert -n istio-system

# 2. Check the CertificateRequest (created automatically by cert-manager)
kubectl get certificaterequest -n istio-system
kubectl describe certificaterequest -n istio-system <request-name>

# 3. Verify the ClusterIssuers are ready
kubectl get clusterissuer
kubectl describe clusterissuer local-ca

# 4. Check cert-manager controller logs
kubectl logs -n cert-manager -l app=cert-manager --tail=80
```

**Common causes:**

| Symptom | Cause | Fix |
|---------|-------|-----|
| `local-ca` ClusterIssuer `READY: False` | `local-ca-tls` Secret missing | Re-apply `clusterissuer.yaml`; the `local-ca` Certificate must be issued first |
| `selfsigned` ClusterIssuer missing | Applied only `certificate.yaml` | Apply `clusterissuer.yaml` first |
| `app-tls` Secret not in `istio-system` | `certificate.yaml` not applied | `kubectl apply -f prod/k8s/additional-resources/certificate.yaml` |
| Certificate issued but Istio not using it | `credentialName` mismatch | Ensure `values.yaml` has `credentialName: app-tls` and the Secret exists in `istio-system` |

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

- [ ] Istio mTLS enforcement (PeerAuthentication + DestinationRule)
- [ ] Prometheus + Grafana observability stack
- [ ] Kiali service topology dashboard
- [ ] HPA configuration based on load test results
- [ ] EKS production cluster deployment (AWS)
