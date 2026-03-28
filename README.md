# GenStore Infra REPO


## Setup 
```bash
kubectl create namespace argocd
kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
```


# Docker Hub Access
Create secret for pulling images
```bash
kubectl create secret docker-registry docker-secret `
  --docker-server=https://index.docker.io/v1/ `
  --docker-username=hamzausmani021 `
  --docker-password=dckr_pat_QAjn82-QETIVzNupT0LS_4kdEW8 `
  --docker-email=hamzausmani021@gmail.com
```


# Istalling gateway API CRDS

```bash
kubectl apply -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.3.0/standard-install.yaml
```

# Installing Argo Rollout
```bash
kubectl apply -n argo-rollouts -f https://github.com/argoproj/argo-rollouts/releases/latest/download/install.yaml
```



# Getting access to ECR

```bash

```