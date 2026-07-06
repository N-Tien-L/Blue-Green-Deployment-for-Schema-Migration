$ErrorActionPreference = "Continue"

Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "   CLEANING UP BLUE-GREEN DEMO SYSTEM" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan

# 1. Dừng k6 load test nếu đang chạy
Write-Host "`n[1/3] Stopping K6 load test if running..."
Stop-Process -Name k6 -ErrorAction SilentlyContinue

# 2. Xóa các tài nguyên Kubernetes
Write-Host "`n[2/3] Deleting Kubernetes resources..."
Push-Location (Join-Path $PSScriptRoot "..")

# Xóa toàn bộ tài nguyên định nghĩa trong thư mục k8s
kubectl delete -f k8s/ --ignore-not-found

# Xóa HPA dư thừa (nếu có)
kubectl delete hpa api-hpa --ignore-not-found

# 3. Dừng và xóa database cùng volume trong Docker Compose
Write-Host "`n[3/3] Wiping Database and Monitoring (Docker Compose)..."
docker compose down -v

Pop-Location

Write-Host "`n==========================================" -ForegroundColor Green
Write-Host "   CLEANUP SUCCESSFUL! SYSTEM IS CLEAN" -ForegroundColor Green
Write-Host "==========================================" -ForegroundColor Green
