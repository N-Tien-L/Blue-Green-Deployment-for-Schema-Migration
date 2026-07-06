<#
    switch-to-green.ps1
    Cutover: Blue -> Green (Blue-Green Deployment cho Schema Migration)

    Nguyên tắc thực hiện:
      1. Xác nhận Green deployment đã sẵn sàng (rollout status)
      2. Khóa Blue DB (chuyển sang read-only) để tạo một "điểm cắt" (cutover point) rõ ràng
      3. CHỜ theo kiểu polling cho tới khi Sync Worker đồng bộ xong (không dùng sleep cố định)
      4. So sánh COUNT(*) và MAX(id) giữa Blue và Green
      5. Nếu dữ liệu KHÔNG khớp -> HỦY cutover, tự động mở khóa lại Blue (rollback), không route traffic
      6. Chỉ chuyển traffic sang Green khi đã xác nhận dữ liệu khớp hoàn toàn
      7. Sau khi patch, kiểm tra lại Service để chắc chắn traffic thật sự đã đổi sang Green
#>

# Các lệnh native (kubectl/docker/python) không tự throw terminating error,
# nên ta phải tự kiểm tra $LASTEXITCODE sau mỗi lệnh quan trọng
$ErrorActionPreference = "Continue"

$MaxSyncWaitSeconds  = 60   # Thời gian tối đa chờ đồng bộ trước khi bỏ cuộc
$PollIntervalSeconds = 1    # Khoảng cách giữa mỗi lần kiểm tra đồng bộ

function Abort-Cutover {
    param([string]$Reason)
    Write-Error "CUTOVER ABORTED: $Reason"
    Write-Host "Rolling back: unlocking Blue DB (Read/Write)..."
    python (Join-Path $PSScriptRoot "..\cutover_helper.py") --unlock
    exit 1
}

# ---------- Bước 1: Xác nhận Green deployment đã sẵn sàng ----------
Write-Host "Verifying Green deployment status..."
kubectl rollout status deployment/api-green --timeout=90s
if ($LASTEXITCODE -ne 0) {
    Write-Error "Green deployment is NOT ready (rollout status failed). Aborting cutover."
    exit 1
}

# ---------- Bước 2: Khóa Blue DB (Read-Only) - PHẢI KHÓA TRƯỚC KHI CAPTURE STATE ----------
Write-Host "Locking Blue DB (Read-Only)..."
python (Join-Path $PSScriptRoot "..\cutover_helper.py") --lock
if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to lock Blue DB. Aborting cutover (nothing to roll back yet)."
    exit 1
}
Write-Host "[OK] Write locked. Blue DB is read-only. API_V1 will throw errors on POST."

# ---------- Bước 3: Xác định container Blue / Green ----------
$blueContainer  = (docker ps --filter "name=db-blue"  --format "{{.ID}}" | Select-Object -First 1)
$greenContainer = (docker ps --filter "name=db-green" --format "{{.ID}}" | Select-Object -First 1)

if (-not ($blueContainer -and $greenContainer)) {
    Abort-Cutover "Could not locate db-blue or db-green Docker containers (check Docker context / Minikube docker-env)."
}

# ---------- Bước 4: Capture baseline SAU KHI đã lock - Blue không còn thay đổi ----------
# NOTE: Blue phải bị LOCK trước khi capture state để tránh race condition với k6 đang chạy
$blueCountAtLock = ((docker exec -i $blueContainer psql -U blue_user -d product_db_v1 -t -c "SELECT COUNT(*) FROM products;") -join "`n").Trim()
$blueMaxIdAtLock = ((docker exec -i $blueContainer psql -U blue_user -d product_db_v1 -t -c "SELECT COALESCE(MAX(id), 0) FROM products;") -join "`n").Trim()
Write-Host "  [LOCK SNAPSHOT] Blue count=$blueCountAtLock, max_id=$blueMaxIdAtLock"

# Xóa orphan records trên Green (dư data từ demo trước hoặc data xen kẽ)
$greenExtraCount = ((docker exec -i $greenContainer psql -U green_user -d product_db_v2 -t -c "SELECT COUNT(*) FROM products WHERE id > $blueMaxIdAtLock;") -join "`n").Trim()

if ([int]$greenExtraCount -gt 0) {
    Write-Host "  [CLEANUP] Green DB has $greenExtraCount orphan records (id > $blueMaxIdAtLock). Removing..."
    docker exec -i $greenContainer psql -U green_user -d product_db_v2 -c "DELETE FROM products WHERE id > $blueMaxIdAtLock;"
    Write-Host "  [CLEANUP] Done. Orphan records removed."
}

# ---------- Bước 5: Poll cho tới khi dữ liệu hội tụ ----------
Write-Host "Waiting for Sync Worker to converge (polling every ${PollIntervalSeconds}s, max ${MaxSyncWaitSeconds}s)..."

$elapsed   = 0
$isSynced  = $false
$blueCount = $null; $greenCount = $null; $blueMax = $null; $greenMax = $null

while ($elapsed -lt $MaxSyncWaitSeconds) {
    # So sánh count với điều kiện id <= blueMaxIdAtLock để handle gaps trong Blue
    $blueCount  = ((docker exec -i $blueContainer  psql -U blue_user  -d product_db_v1 -t -c "SELECT COUNT(*) FROM products WHERE id <= $blueMaxIdAtLock;") -join "`n").Trim()
    $greenCount = ((docker exec -i $greenContainer psql -U green_user -d product_db_v2 -t -c "SELECT COUNT(*) FROM products WHERE id <= $blueMaxIdAtLock;") -join "`n").Trim()
    $blueMax    = ((docker exec -i $blueContainer  psql -U blue_user  -d product_db_v1 -t -c "SELECT COALESCE(MAX(id), 0) FROM products;") -join "`n").Trim()
    $greenMax   = ((docker exec -i $greenContainer psql -U green_user -d product_db_v2 -t -c "SELECT COALESCE(MAX(id), 0) FROM products;") -join "`n").Trim()

    # Verify Blue không thay đổi (nếu thay đổi = lock không hoạt động!)
    if ($blueMax -ne $blueMaxIdAtLock) {
        Write-Host "  [WARNING] Blue DB max_id changed from $blueMaxIdAtLock to $blueMax. Aborting for safety."
        Abort-Cutover "Blue DB state changed during cutover. Lock may not be working correctly."
    }

    if ($blueCount -eq $greenCount) {
        $isSynced = $true
        break
    }

    Write-Host "  [${elapsed}s] Blue(count=$blueCount, max=$blueMax) vs Green(count=$greenCount, max=$greenMax) -> not matched yet, waiting..."
    Start-Sleep -Seconds $PollIntervalSeconds
    $elapsed += $PollIntervalSeconds
}

Write-Host "========================================="
Write-Host "DATABASE COMPARISON BEFORE CUTOVER:"
Write-Host "----------------------------------------"
Write-Host "Blue DB  -> COUNT(*): $blueCount (id <= $blueMaxIdAtLock) | MAX(id): $blueMax"
Write-Host "Green DB -> COUNT(*): $greenCount (id <= $blueMaxIdAtLock) | MAX(id): $greenMax"
Write-Host "========================================="

# ---------- Bước 5: Nếu không khớp sau khi hết thời gian chờ -> HỦY, không route ----------
if (-not $isSynced) {
    Abort-Cutover "Data did NOT converge after ${MaxSyncWaitSeconds}s (Blue: $blueCount, Green: $greenCount for id <= $blueMaxIdAtLock). Sync Worker may be failing."
}

Write-Host "=> Data is FULLY SYNCED! Proceeding to route traffic to Green."

# ---------- Bước 6: Chuyển traffic sang Green (chỉ khi đã xác nhận khớp) ----------
Write-Host "Routing traffic to GREEN..."
kubectl patch svc product-api-service -p '{\"spec\":{\"selector\":{\"track\":\"green\"}}}'
if ($LASTEXITCODE -ne 0) {
    Abort-Cutover "kubectl patch failed. Traffic is STILL on Blue (unaffected)."
}

# ---------- Bước 7: Xác nhận lại selector đã thật sự thay đổi ----------
Start-Sleep -Seconds 1
$currentTrack = kubectl get svc product-api-service -o jsonpath="{.spec.selector.track}"
if ($currentTrack -ne "green") {
    Abort-Cutover "Patch command finished but selector is still '$currentTrack', not 'green'. Manual check required immediately."
}

Write-Host "Done. Traffic successfully routed to GREEN. Service status:"
kubectl get service product-api-service -o wide
kubectl get endpoints product-api-service

Write-Host ""
Write-Host "NOTE: Blue DB is currently LOCKED (read-only)."
Write-Host "Run switch-to-blue.ps1 if you need to roll back to Blue."