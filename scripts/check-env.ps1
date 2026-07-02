Write-Host "
=== KIEM TRA TRANG THAI HE THONG TRUOC KHI DEMO ===" -ForegroundColor Yellow

# 1. Kiem tra so luong Record (Phai bang 0)
Write-Host "
[1] Kiem tra du lieu (Phai la 0 cho ca hai):" -ForegroundColor Cyan
$blueCount = (docker exec -i (docker ps -q -f name=db-blue) psql -U blue_user -d product_db_v1 -t -c "SELECT COUNT(*) FROM products;" 2>$null) -join ""
$greenCount = (docker exec -i (docker ps -q -f name=db-green) psql -U green_user -d product_db_v2 -t -c "SELECT COUNT(*) FROM products;" 2>$null) -join ""

$bVal = if ([string]::IsNullOrWhiteSpace($blueCount)) { "0" } else { $blueCount.Trim() }
$gVal = if ([string]::IsNullOrWhiteSpace($greenCount)) { "0" } else { $greenCount.Trim() }

Write-Host " - Blue DB count :$bVal"
Write-Host " - Green DB count:$gVal"
if ($bVal -ne "0" -or $gVal -ne "0") {
    Write-Host " [x] LOI: Du lieu chua duoc xoa sach! Hay chay lai reset-demo.ps1 hoac xoa volume thu cong." -ForegroundColor Red
} else { Write-Host " [v] Du lieu sach se." -ForegroundColor Green }

# 2. Kiem tra trang thai Khoa cua Blue (Phai la off)
Write-Host "
[2] Kiem tra trang thai Ghi cua Blue DB (Phai la off):" -ForegroundColor Cyan
$readOnly = (docker exec -i (docker ps -q -f name=db-blue) psql -U blue_user -d product_db_v1 -t -c "SHOW default_transaction_read_only;" 2>$null) -join ""
$readOnlyVal = if ([string]::IsNullOrWhiteSpace($readOnly)) { "unknown" } else { $readOnly.Trim() }
Write-Host " - default_transaction_read_only:$readOnlyVal"
if ($readOnlyVal -ne "off") {
    Write-Host " [x] LOI: Blue DB dang bi khoa Read-Only." -ForegroundColor Red
} else { Write-Host " [v] Blue DB cho phep ghi binh thuong." -ForegroundColor Green }

# 3. Kiem tra luong Traffic cua Service (Phai la blue)
Write-Host "
[3] Kiem tra luong Traffic (Phai la blue):" -ForegroundColor Cyan
$track = kubectl get svc product-api-service -o jsonpath='{.spec.selector.track}'
Write-Host " - Traffic dang tro vao: $track"
if ($track -ne "blue") {
    Write-Host " [x] LOI: Service dang tro sai huong." -ForegroundColor Red
} else { Write-Host " [v] Traffic da duoc dieu huong dung ve Blue." -ForegroundColor Green }

# 4. Kiem tra API Health Check
Write-Host "
[4] Kiem tra API Health Check (Phien ban phai la v1):" -ForegroundColor Cyan
try {
    $health = Invoke-RestMethod -Uri "http://127.0.0.1/health" -Method Get
    Write-Host " - Phan hoi tu API: version=$($health.version), track=$($health.track)"
    if ($health.version -ne "v1") {
        Write-Host " [x] LOI: API dang tra ve phien ban sai." -ForegroundColor Red
    } else { Write-Host " [v] API dang hoat dong chuan o v1." -ForegroundColor Green }
} catch {
    Write-Host " [x] LOI: Khong the goi duoc API (Kiem tra lai minikube tunnel)." -ForegroundColor Red
}
Write-Host "
=================================================" -ForegroundColor Yellow