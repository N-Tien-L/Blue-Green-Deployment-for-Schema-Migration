$ErrorActionPreference = "Stop"

Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "   🚀 SETUP ENTIRE SYSTEM FROM SCRATCH" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan

Push-Location (Join-Path $PSScriptRoot "..")

Write-Host "`n[1/4] Starting Database and Monitoring (Docker Compose)..."
docker compose up -d

Write-Host "`n[2/4] Starting Minikube..."
minikube start
kubectl config current-context

Write-Host "`n[3/4] Pointing Docker to Minikube and Building Images..."
minikube docker-env | Invoke-Expression
docker build -t api-v1:latest .\api_v1
docker build -t api-v2:latest .\api_v2

Write-Host "`n[4/4] Deploying to Kubernetes..."
kubectl apply -f k8s/blue-deployment.yaml
kubectl apply -f k8s/green-deployment.yaml
kubectl apply -f k8s/service.yaml

Write-Host "`nWaiting for Pods to be ready..."
kubectl rollout status deployment/api-blue --timeout=120s
kubectl rollout status deployment/api-green --timeout=120s

Pop-Location

Write-Host "`n==========================================" -ForegroundColor Green
Write-Host " 🎉 SETUP COMPLETE! NEXT STEPS:" -ForegroundColor Green
Write-Host "==========================================" -ForegroundColor Green
Write-Host "The base system is running. Please open new Terminals for background services:" -ForegroundColor Yellow

Write-Host "`nTerminal 1 (Keep Minikube Tunnel running - Requires Admin):"
Write-Host "  minikube tunnel" -ForegroundColor Cyan

Write-Host "`nTerminal 2 (Run Sync Worker):"
Write-Host "  cd sync_bridge" -ForegroundColor Cyan
Write-Host "  python worker.py" -ForegroundColor Cyan

Write-Host "`nTerminal 3 (Run K6 Load Test when ready):"
Write-Host "  k6 run -e VUS=50 .\load-tests\k6-blue-green.js" -ForegroundColor Cyan
