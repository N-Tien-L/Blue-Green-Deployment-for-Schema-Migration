<#
    switch-to-blue.ps1
    Rollback: Green -> Blue

    Nguyên tắc thực hiện:
      1. Xác nhận Blue deployment vẫn đang chạy tốt (rollout status)
      2. Mở khóa Blue DB (read/write) TRƯỚC khi chuyển traffic về,
         để tránh trường hợp traffic đến nơi nhưng DB vẫn đang read-only
      3. Chuyển traffic về Blue
      4. Xác nhận lại selector đã thật sự đổi về "blue"
#>

# Các lệnh native (kubectl/python) không tự throw terminating error,
# nên ta phải tự kiểm tra $LASTEXITCODE sau mỗi lệnh quan trọng
$ErrorActionPreference = "Continue"

# ---------- Bước 1: Xác nhận Blue deployment vẫn sẵn sàng ----------
Write-Host "Verifying Blue deployment status..."
kubectl rollout status deployment/api-blue --timeout=90s
if ($LASTEXITCODE -ne 0) {
    Write-Error "Blue deployment is NOT ready (rollout status failed). Aborting rollback."
    exit 1
}

# ---------- Bước 2: Mở khóa Blue DB TRƯỚC khi nhận traffic ----------
Write-Host "Unlocking Blue DB (Read/Write)..."
python (Join-Path $PSScriptRoot "..\cutover_helper.py") --unlock
if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to unlock Blue DB. Aborting rollback (NOT routing traffic to Blue to avoid writes hitting a read-only DB)."
    exit 1
}

# ---------- Bước 3: Chuyển traffic về Blue ----------
Write-Host "Routing traffic back to BLUE..."
kubectl patch svc product-api-service -p '{\"spec\":{\"selector\":{\"track\":\"blue\"}}}'
if ($LASTEXITCODE -ne 0) {
    Write-Error "kubectl patch failed. Traffic may still be on Green. Manual check required: kubectl get svc product-api-service -o yaml"
    exit 1
}

# ---------- Bước 4: Xác nhận lại selector đã thật sự thay đổi ----------
Start-Sleep -Seconds 1
$currentTrack = kubectl get svc product-api-service -o jsonpath="{.spec.selector.track}"
if ($currentTrack -ne "blue") {
    Write-Error "Patch command finished but selector is still '$currentTrack', not 'blue'. Manual check required immediately."
    exit 1
}

Write-Host "Done. Traffic successfully routed back to BLUE. Service status:"
kubectl get service product-api-service -o wide
kubectl get endpoints product-api-service