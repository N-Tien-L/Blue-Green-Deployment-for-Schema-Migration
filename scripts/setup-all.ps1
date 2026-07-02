$ErrorActionPreference = "Stop"

Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "   SETUP ENTIRE SYSTEM FROM SCRATCH" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan

Push-Location (Join-Path $PSScriptRoot "..")

Write-Host "`n[1/6] Starting Database and Monitoring (Docker Compose)..."
docker compose up -d

Write-Host "`n[2/6] Starting Minikube..."
minikube start
kubectl config current-context

Write-Host "`n[3/6] Enabling Minikube Addons..."
minikube addons enable metrics-server

Write-Host "`n[4/6] Pointing Docker to Minikube and Building Images..."
minikube docker-env | Invoke-Expression
docker build -t api-v1:latest .\api_v1
docker build -t api-v2:latest .\api_v2
if (Test-Path ".\sync_bridge\Dockerfile") {
    docker build -t sync-bridge:latest .\sync_bridge
}

Write-Host "`n[5/6] Deploying Kubernetes manifests..."
kubectl apply -f k8s/blue-deployment.yaml
kubectl apply -f k8s/green-deployment.yaml
kubectl apply -f k8s/service.yaml

# Optional manifests (may not exist yet)
$optionalManifests = @(
    "k8s/sync-bridge-deployment.yaml",
    "k8s/sync-bridge-service.yaml",
    "k8s/hpa.yaml",
    "k8s/pdb.yaml",
    "k8s/kube-state-metrics.yaml",
    "k8s/prometheus.yaml",
    "k8s/grafana.yaml"
)
foreach ($manifest in $optionalManifests) {
    if (Test-Path $manifest) {
        kubectl apply -f $manifest
    }
}

Write-Host "`n[6/6] Waiting for Pods to be ready..."
kubectl rollout status deployment/api-blue --timeout=120s
kubectl rollout status deployment/api-green --timeout=120s

Pop-Location

Write-Host "`n==========================================" -ForegroundColor Green
Write-Host " SETUP COMPLETE! NEXT STEPS:" -ForegroundColor Green
Write-Host "==========================================" -ForegroundColor Green

Write-Host "`nAccess Monitoring (Kubernetes):" -ForegroundColor Yellow
Write-Host "  Prometheus: minikube service prometheus --url" -ForegroundColor Cyan
Write-Host "  Grafana:   minikube service grafana --url" -ForegroundColor Cyan

Write-Host "`nAccess Product API (requires minikube tunnel):" -ForegroundColor Yellow
Write-Host "  minikube service product-api-service --url" -ForegroundColor Cyan

Write-Host "`nVerification commands:" -ForegroundColor Yellow
Write-Host "  kubectl get pods --show-labels | Select-String 'app'" -ForegroundColor Cyan
Write-Host "  kubectl get hpa" -ForegroundColor Cyan
Write-Host "  kubectl get pdb" -ForegroundColor Cyan
Write-Host "  kubectl get svc" -ForegroundColor Cyan
