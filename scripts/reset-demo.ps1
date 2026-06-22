$ErrorActionPreference = "Continue"

Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "   🔄 RESET BLUE-GREEN DEMO SYSTEM" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan

Write-Host "`n[1/4] Wiping and recreating Database..."
Push-Location (Join-Path $PSScriptRoot "..")
docker compose down -v
docker compose up -d
Pop-Location

Write-Host "`n[2/4] Restoring K8s Service to Blue..."
kubectl apply -f (Join-Path $PSScriptRoot "..\k8s\service.yaml")

Write-Host "`n[3/4] Waiting for DB to start (10s)..."
Start-Sleep -Seconds 10

Write-Host "`n[4/4] Ensuring Blue DB is Read/Write..."
python (Join-Path $PSScriptRoot "..\cutover_helper.py") --unlock

Write-Host "`nRestarting Pods to clear cached connections..."
kubectl rollout restart deployment/api-blue
kubectl rollout restart deployment/api-green

kubectl rollout status deployment/api-blue --timeout=90s
kubectl rollout status deployment/api-green --timeout=90s

Write-Host "`n==========================================" -ForegroundColor Green
Write-Host " ✅ RESET SUCCESSFUL! SYSTEM READY" -ForegroundColor Green
Write-Host "==========================================" -ForegroundColor Green
Write-Host "👉 Important notes before running the demo:" -ForegroundColor Yellow
Write-Host "1. Restart the Python worker (Ctrl+C then 'python worker.py') since the old DB was deleted."
Write-Host "2. Start K6 in its terminal."
