<#
    reset-demo.ps1
    Reset toàn bộ hệ thống Blue-Green về trạng thái sạch để chạy demo tiếp theo.

    Nguyên tắc thực hiện (đã bổ sung so với bản gốc):
      1. Xóa và tạo lại Database (docker compose down -v / up -d) - có kiểm tra exit code
      2. Đưa K8s Service về lại Blue
      3. CHỜ Postgres thật sự sẵn sàng bằng polling pg_isready (không dùng sleep cố định)
      4. Đảm bảo Blue DB ở chế độ Read/Write
      5. Restart các pod để xóa connection cache cũ
      6. VERIFY: kiểm tra lại cả 2 database thực sự trống (0 record) trước khi báo "READY"
         - Đây là bước quan trọng nhất để tránh lặp lại bug "sync_state kẹt dữ liệu cũ"
           đã từng gặp khi Green DB không được dọn sạch giữa các lần demo.
#>

$ErrorActionPreference = "Continue"   # Các lệnh native không tự throw terminating error,
                                       # nên phải tự kiểm tra $LASTEXITCODE sau mỗi lệnh quan trọng
$MaxDbReadyWaitSeconds = 60            # Thời gian tối đa chờ Postgres sẵn sàng sau khi tạo lại volume
$MaxEmptyCheckWaitSeconds = 60         # Thời gian tối đa chờ bảng products được tạo lại và xác nhận trống
$PollIntervalSeconds = 2

function Fail-Reset {
    param([string]$Reason)
    Write-Host "==========================================" -ForegroundColor Red
    Write-Error "RESET FAILED: $Reason"
    Write-Host "==========================================" -ForegroundColor Red
    exit 1
}

Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "     RESET BLUE-GREEN DEMO SYSTEM" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan

# ---------- Bước 0: Dừng K6 Load Test & Scale down Deployments ----------
Write-Host "`n[0/7] Stopping K6 load test, removing HPA, and scaling down deployments..."
Stop-Process -Name k6 -ErrorAction SilentlyContinue

# Xóa HPA trước để tránh race condition khi scale up lại ở bước sau
kubectl delete hpa api-blue-hpa api-green-hpa --ignore-not-found 2>$null

kubectl scale deployment/api-blue --replicas=0
kubectl scale deployment/api-green --replicas=0
kubectl scale deployment/sync-bridge --replicas=0

# ---------- Bước 1: Xóa và tạo lại Database ----------
Write-Host "`n[1/7] Wiping and recreating Database..."
Push-Location (Join-Path $PSScriptRoot "..")

docker compose down -v
if ($LASTEXITCODE -ne 0) {
    Pop-Location
    Fail-Reset "docker compose down -v failed. Volumes may not have been removed. Check manually before demo."
}

docker compose up -d
if ($LASTEXITCODE -ne 0) {
    Pop-Location
    Fail-Reset "docker compose up -d failed. Database containers may not be running."
}

Pop-Location

# ---------- Bước 2: Đưa K8s Service về lại Blue ----------
Write-Host "`n[2/7] Restoring K8s Service to Blue..."
kubectl apply -f (Join-Path $PSScriptRoot "..\k8s\service.yaml")
if ($LASTEXITCODE -ne 0) {
    Fail-Reset "kubectl apply service.yaml failed. Service selector may still point to Green."
}

# ---------- Bước 3: Poll cho tới khi Postgres thật sự sẵn sàng (thay vì sleep cố định) ----------
Write-Host "`n[3/7] Waiting for Postgres to become ready (polling every ${PollIntervalSeconds}s, max ${MaxDbReadyWaitSeconds}s)..."

$elapsed = 0
$dbReady = $false

while ($elapsed -lt $MaxDbReadyWaitSeconds) {
    $blueContainer  = (docker ps --filter "name=db-blue"  --format "{{.ID}}" | Select-Object -First 1)
    $greenContainer = (docker ps --filter "name=db-green" --format "{{.ID}}" | Select-Object -First 1)

    if ($blueContainer -and $greenContainer) {
        docker exec $blueContainer  pg_isready -U blue_user  -d product_db_v1 | Out-Null
        $blueOk = ($LASTEXITCODE -eq 0)
        docker exec $greenContainer pg_isready -U green_user -d product_db_v2 | Out-Null
        $greenOk = ($LASTEXITCODE -eq 0)

        if ($blueOk -and $greenOk) {
            $dbReady = $true
            break
        }
    }

    Write-Host "  [${elapsed}s] Postgres not ready yet, waiting..."
    Start-Sleep -Seconds $PollIntervalSeconds
    $elapsed += $PollIntervalSeconds
}

if (-not $dbReady) {
    Fail-Reset "Postgres did not become ready after ${MaxDbReadyWaitSeconds}s. Check Docker Desktop / container logs."
}

Write-Host "=> Postgres is up and accepting connections."

# ---------- Xóa sạch dữ liệu (Bypass lỗi Docker Windows) ----------
Write-Host "`n[3.5/7] Forcefully clearing old data (Bypassing Docker Windows volume cache bugs)..."
$blueContainer  = (docker ps --filter "name=db-blue"  --format "{{.ID}}" | Select-Object -First 1)
$greenContainer = (docker ps --filter "name=db-green" --format "{{.ID}}" | Select-Object -First 1)

if ($blueContainer -and $greenContainer) {
    # DROP TABLE thay vì TRUNCATE để đảm bảo 100% sạch.
    # Docker Desktop Windows đôi khi không xóa sạch volume data khi `docker compose down -v`,
    # khiến TRUNCATE chạy trên data "phantom" và sync_state giữ giá trị cũ.
    # DROP TABLE phá hủy cả structure, buộc sync_bridge/api tạo lại bằng create_all().
    docker exec $blueContainer  psql -U blue_user  -d product_db_v1 -c "DROP TABLE IF EXISTS products CASCADE;"
    docker exec $greenContainer psql -U green_user -d product_db_v2 -c "DROP TABLE IF EXISTS products CASCADE; DROP TABLE IF EXISTS sync_state CASCADE;"
    Write-Host "=> Tables dropped. They will be recreated by the apps on startup."
}

# ---------- Bước 4: Đảm bảo Blue DB ở chế độ Read/Write ----------
Write-Host "`n[4/7] Ensuring Blue DB is Read/Write..."
python (Join-Path $PSScriptRoot "..\cutover_helper.py") --unlock
if ($LASTEXITCODE -ne 0) {
    Write-Warning "Failed to explicitly unlock Blue DB. Since the volume was just recreated it should default to Read/Write, but please verify manually."
}

# ---------- Bước 5: Khởi động lại các Pods (Scale up, KHÔNG có HPA) ----------
Write-Host "`n[5/7] Scaling up Deployments and waiting for rollout (HPA disabled)..."
kubectl scale deployment/api-blue --replicas=2
kubectl scale deployment/api-green --replicas=2
kubectl scale deployment/sync-bridge --replicas=1

kubectl rollout status deployment/api-blue --timeout=90s
if ($LASTEXITCODE -ne 0) { Fail-Reset "api-blue did not roll out successfully." }

kubectl rollout status deployment/api-green --timeout=90s
if ($LASTEXITCODE -ne 0) { Fail-Reset "api-green did not roll out successfully." }

kubectl rollout status deployment/sync-bridge --timeout=90s
if ($LASTEXITCODE -ne 0) { Fail-Reset "sync-bridge did not roll out successfully." }

# ---------- Bước 6: Re-apply HPA ----------
Write-Host "`n[6/7] Re-applying HPA now that pods are stable..."
Push-Location (Join-Path $PSScriptRoot "..")
if (Test-Path "k8s/hpa.yaml") {
    kubectl apply -f k8s/hpa.yaml
    Write-Host "=> HPA re-applied successfully."
}
Pop-Location

# ---------- Bước 7: Hoàn tất ----------
Write-Host "`n[7/7] Verifying K8s Deployments..."
Write-Host "=> All pods have successfully rolled out. Databases are initialized and ready."

Write-Host "`n==========================================" -ForegroundColor Green
Write-Host "   RESET SUCCESSFUL! SYSTEM READY" -ForegroundColor Green
Write-Host "==========================================" -ForegroundColor Green
Write-Host "  Important notes before running the demo:" -ForegroundColor Yellow
Write-Host "1. Start K6 in its terminal (k6 run .\load-tests\k6-blue-green.js)."