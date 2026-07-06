<#
    cold-start-demo.ps1
    Khởi động hệ thống Demo từ trạng thái máy vừa mở (cold boot).

    Vấn đề giải quyết:
      - Sau khi shutdown/restart máy, Minikube bị dừng, Docker Compose containers bị dừng
        nhưng VOLUMES VẪN CÒN dữ liệu cũ từ lần demo trước.
      - Nếu chỉ chạy setup-all.ps1 → docker compose up -d sẽ dùng lại volume cũ → dữ liệu bẩn.
      - Nếu chỉ chạy reset-demo.ps1 → kubectl scale sẽ fail vì Minikube chưa start.

    Script này kết hợp cả hai: Khởi động hạ tầng + Dọn sạch dữ liệu.
    Chạy xong script này → chạy k6 → chạy switch-to-green.ps1 là demo ngay được.

    Thứ tự thực hiện:
      1. Kiểm tra Docker Desktop đang chạy
      2. Khởi động Minikube (nếu chưa chạy)
      3. Trỏ Docker CLI vào Minikube và kiểm tra images
      4. Xóa sạch Database cũ (docker compose down -v) và tạo mới
      5. Chờ Postgres sẵn sàng (polling)
      6. TRUNCATE dữ liệu (phòng bug Docker Windows volume cache)
      7. Đảm bảo Blue DB ở chế độ Read/Write
      8. Deploy/restart tất cả K8s resources
      9. Chờ tất cả pods ready
      10. Xác nhận Service đang trỏ về Blue
#>

$ErrorActionPreference = "Continue"

$MaxDbReadyWaitSeconds  = 60
$PollIntervalSeconds    = 2

function Fail-ColdStart {
    param([string]$Reason)
    Write-Host "`n==========================================" -ForegroundColor Red
    Write-Error "COLD START FAILED: $Reason"
    Write-Host "==========================================" -ForegroundColor Red
    exit 1
}

Write-Host "==========================================" -ForegroundColor Magenta
Write-Host "   COLD START - DEMO FROM SCRATCH" -ForegroundColor Magenta
Write-Host "==========================================" -ForegroundColor Magenta
Write-Host "  Script nay dam bao he thong sach 100%" -ForegroundColor DarkGray
Write-Host "  sau khi may vua mo lai." -ForegroundColor DarkGray

Push-Location (Join-Path $PSScriptRoot "..")

# ---------- Buoc 1: Kiem tra Docker Desktop ----------
Write-Host "`n[1/8] Checking Docker Desktop..." -ForegroundColor Cyan
docker info 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
    Fail-ColdStart "Docker Desktop is NOT running. Please start Docker Desktop and wait until it's ready, then re-run this script."
}
Write-Host "=> Docker Desktop is running."

# ---------- Buoc 2: Khoi dong Minikube ----------
Write-Host "`n[2/8] Starting Minikube..." -ForegroundColor Cyan

# Kiem tra Minikube da chay chua
$minikubeStatus = (minikube status --format="{{.Host}}" 2>$null)
if ($minikubeStatus -eq "Running") {
    Write-Host "=> Minikube is already running."
} else {
    Write-Host "  Minikube is not running. Starting..."
    minikube start
    if ($LASTEXITCODE -ne 0) {
        Fail-ColdStart "minikube start failed. Check Hyper-V / Docker driver."
    }
    # Bat metrics-server (can cho HPA)
    minikube addons enable metrics-server 2>$null
    Write-Host "=> Minikube started successfully."
}

kubectl config current-context

# ---------- Buoc 3: Tro Docker vao Minikube va kiem tra Images ----------
Write-Host "`n[3/8] Pointing Docker CLI to Minikube and checking images..." -ForegroundColor Cyan
minikube docker-env | Invoke-Expression

# Kiem tra xem images da ton tai trong Minikube chua
$hasApiV1     = (docker images -q api-v1:latest 2>$null)
$hasApiV2     = (docker images -q api-v2:latest 2>$null)
$hasSyncBridge = (docker images -q sync-bridge:latest 2>$null)

$needRebuild = (-not $hasApiV1) -or (-not $hasApiV2) -or (-not $hasSyncBridge)

if ($needRebuild) {
    Write-Host "  Some images are missing. Rebuilding all images..."
    docker build -t api-v1:latest .\api_v1
    if ($LASTEXITCODE -ne 0) { Fail-ColdStart "Failed to build api-v1 image." }

    docker build -t api-v2:latest .\api_v2
    if ($LASTEXITCODE -ne 0) { Fail-ColdStart "Failed to build api-v2 image." }

    docker build -t sync-bridge:latest .\sync_bridge
    if ($LASTEXITCODE -ne 0) { Fail-ColdStart "Failed to build sync-bridge image." }

    Write-Host "=> All images built successfully."
} else {
    Write-Host "=> All images already exist in Minikube. Skipping build."
}

# ---------- Buoc 4: Xoa sach Database cu va tao moi ----------
Write-Host "`n[4/8] Wiping old Database volumes and recreating fresh..." -ForegroundColor Cyan

# Dung k6 neu dang chay (tranh ghi du lieu trong luc reset)
Stop-Process -Name k6 -ErrorAction SilentlyContinue

docker compose down -v
if ($LASTEXITCODE -ne 0) {
    Fail-ColdStart "docker compose down -v failed. Old volumes may not have been removed."
}

docker compose up -d
if ($LASTEXITCODE -ne 0) {
    Fail-ColdStart "docker compose up -d failed. Database containers may not be running."
}

# ---------- Buoc 5: Cho Postgres san sang ----------
Write-Host "`n[5/8] Waiting for Postgres to become ready (polling every ${PollIntervalSeconds}s, max ${MaxDbReadyWaitSeconds}s)..." -ForegroundColor Cyan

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
    Fail-ColdStart "Postgres did not become ready after ${MaxDbReadyWaitSeconds}s. Check Docker Desktop."
}

Write-Host "=> Postgres is up and accepting connections."

# ---------- Buoc 5.5: DROP TABLE de chong bug Docker Windows volume cache ----------
Write-Host "`n[5.5/8] Forcefully clearing old data (Docker Windows volume cache safety net)..." -ForegroundColor Cyan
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

# ---------- Buoc 6: Dam bao Blue DB o che do Read/Write ----------
Write-Host "`n[6/8] Ensuring Blue DB is Read/Write..." -ForegroundColor Cyan
python (Join-Path $PSScriptRoot "..\cutover_helper.py") --unlock
if ($LASTEXITCODE -ne 0) {
    Write-Warning "Failed to explicitly unlock Blue DB. Since volumes were just recreated, it should default to Read/Write."
}

# ---------- Buoc 7: Deploy tat ca K8s resources ----------
Write-Host "`n[7/9] Deploying all Kubernetes resources..." -ForegroundColor Cyan

# Xoa HPA truoc de tranh race condition: HPA thay doi replica count
# trong khi rollout dang chay → rollout khong bao gio hoan thanh.
Write-Host "  Removing HPA to prevent race condition during rollout..."
kubectl delete hpa api-blue-hpa api-green-hpa --ignore-not-found 2>$null

# Apply service truoc (dam bao selector = blue)
kubectl apply -f k8s/service.yaml
if ($LASTEXITCODE -ne 0) { Fail-ColdStart "Failed to apply service.yaml" }

# Apply tat ca cac manifest NGOAI TRU hpa.yaml (se apply sau khi pods ready)
$manifests = @(
    "k8s/blue-deployment.yaml",
    "k8s/green-deployment.yaml",
    "k8s/sync-bridge-deployment.yaml",
    "k8s/sync-bridge-service.yaml",
    "k8s/pdb.yaml",
    "k8s/kube-state-metrics.yaml",
    "k8s/prometheus.yaml",
    "k8s/grafana.yaml"
)
foreach ($manifest in $manifests) {
    if (Test-Path $manifest) {
        kubectl apply -f $manifest
    }
}

# Restart tat ca deployments de xoa connection cache cu
kubectl rollout restart deployment/api-blue
kubectl rollout restart deployment/api-green
kubectl rollout restart deployment/sync-bridge

# ---------- Buoc 8: Cho tat ca pods ready (KHONG co HPA can thiep) ----------
Write-Host "`n[8/9] Waiting for all pods to be ready (HPA disabled)..." -ForegroundColor Cyan
kubectl rollout status deployment/api-blue --timeout=120s
if ($LASTEXITCODE -ne 0) { Fail-ColdStart "api-blue did not roll out successfully." }

kubectl rollout status deployment/api-green --timeout=120s
if ($LASTEXITCODE -ne 0) { Fail-ColdStart "api-green did not roll out successfully." }

kubectl rollout status deployment/sync-bridge --timeout=120s
if ($LASTEXITCODE -ne 0) { Fail-ColdStart "sync-bridge did not roll out successfully." }

# ---------- Buoc 9: Re-apply HPA sau khi pods da on dinh ----------
Write-Host "`n[9/9] Re-applying HPA now that pods are stable..." -ForegroundColor Cyan
if (Test-Path "k8s/hpa.yaml") {
    kubectl apply -f k8s/hpa.yaml
    Write-Host "=> HPA re-applied successfully."
}

# ---------- Xac nhan trang thai cuoi cung ----------
$currentTrack = kubectl get svc product-api-service -o jsonpath="{.spec.selector.track}"
Write-Host "`n=> Service selector: track=$currentTrack"

Pop-Location

Write-Host "`n==========================================" -ForegroundColor Green
Write-Host "   COLD START SUCCESSFUL! SYSTEM READY" -ForegroundColor Green
Write-Host "==========================================" -ForegroundColor Green
Write-Host ""
Write-Host "  DEMO CHECKLIST:" -ForegroundColor Yellow
Write-Host "  1. Mo terminal rieng va chay:" -ForegroundColor White
Write-Host "       minikube tunnel" -ForegroundColor Cyan
Write-Host "  2. Mo terminal rieng va chay:" -ForegroundColor White
Write-Host "       k6 run .\load-tests\k6-blue-green.js" -ForegroundColor Cyan
Write-Host "  3. Khi san sang cutover, chay:" -ForegroundColor White
Write-Host "       .\scripts\switch-to-green.ps1" -ForegroundColor Cyan
Write-Host ""
Write-Host "  LUU Y:" -ForegroundColor Red
Write-Host "  - Neu muon demo lai tu dau: chay .\scripts\reset-demo.ps1" -ForegroundColor White
Write-Host "  - KHONG chay switch-to-blue.ps1 roi switch-to-green.ps1 lien tiep" -ForegroundColor White
Write-Host "    ma khong reset-demo.ps1 o giua!" -ForegroundColor White
