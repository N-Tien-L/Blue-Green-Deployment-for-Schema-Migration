# Chiến lược Deploy Blue-Green cho Migration Schema (Cơ sở dữ liệu)

## Giới thiệu: Blue-Green Deployment là gì?

Blue-Green Deployment là một chiến lược phát hành phần mềm nhằm **giảm thiểu thời gian ngừng hoạt động (zero-downtime)** và **giảm rủi ro**. Thay vì cập nhật trực tiếp lên hệ thống đang chạy, chúng ta duy trì hai môi trường độc lập:

- **Blue (Xanh dương):** Phiên bản hiện tại đang hoạt động và phục vụ người dùng.
- **Green (Xanh lá):** Phiên bản mới chứa các tính năng hoặc thay đổi schema mới.

Khi Green đã được triển khai và test kỹ, ta chỉ cần "gạt công tắc" (thay đổi cấu hình Router/Service) để chuyển toàn bộ luồng traffic từ Blue sang Green ngay lập tức. Nếu Green gặp lỗi, ta có thể lập tức "quay xe" chuyển traffic ngược lại Blue (Rollback).

## Kiến trúc và Cách hoạt động của Project

Dự án này giải quyết bài toán khó nhất của Blue-Green: **Thay đổi cấu trúc Database (Schema Migration) mà không gây downtime.**

- **Blue API v1 & DB v1:** Sử dụng schema cũ (có cột `price`). Đây là hệ thống đang chạy thật (Production).
- **Green API v2 & DB v2:** Sử dụng schema mới (tách thành `price_amount` và `currency`).
- **Sync Bridge (Worker đồng bộ):** Trái tim của hệ thống. Nó chạy ngầm và liên tục quét các bản ghi mới từ Blue DB, biến đổi logic (convert `price`) và đẩy sang Green DB. Nhờ đó, Green DB luôn theo kịp dữ liệu thực tế.
- **Cơ chế Cut-over (Chuyển giao Traffic):** Để tránh việc dữ liệu bị ghi nhầm vào Blue ngay khoảnh khắc chuyển giao, kịch bản sẽ dùng tool `cutover_helper.py` để khóa quyền GHI của Blue DB (chỉ cho ĐỌC). Ngay lập tức sau đó, Kubernetes Service (`product-api-service`) sẽ được bẻ lái selector để đẩy 100% traffic sang Green.
- **k6 & Grafana:** Bộ đôi giả lập người dùng liên tục (k6) và theo dõi biểu đồ (Grafana) để chứng minh rằng luồng request đọc dữ liệu không hề bị rớt một nhịp nào trong lúc hệ thống chuyển mình.

## Yêu cầu hệ thống

- Docker và Docker Compose
- Minikube
- `kubectl`
- k6
- **metrics-server** (cho HPA - Horizontal Pod Autoscaler)

## Khởi động nhanh với Setup Automation

Dành cho Windows PowerShell:

```powershell
# Chạy script khởi tạo toàn bộ hệ thống tự động
.\scripts\setup-all.ps1
```

Script này sẽ tự động thực hiện:
1. Khởi động Docker Compose (databases + monitoring)
2. Khởi động Minikube và enable metrics-server
3. Build Docker images (api-v1, api-v2, sync-bridge)
4. Deploy tất cả Kubernetes manifests
5. Đợi cho các pods sẵn sàng

## 1. Khởi động các Database và Giám sát (Monitoring)

```powershell
docker compose up -d
```

Các dịch vụ được cung cấp:

| Service | Port | Description |
|---------|------|-------------|
| Blue Postgres | 5432 | Schema v1 (`product_db_v1`) |
| Green Postgres | 5433 | Schema v2 (`product_db_v2`) |
| Prometheus | 9090 | Metrics collection |
| Grafana | 3000 | Dashboards |

Tài khoản đăng nhập Grafana:

- Username: `admin`
- Password: `admin`

Dashboard đã được cấu hình tự động trong thư mục `Blue Green Demo`.

## 2. Khởi động Minikube và Build các API Image

```powershell
minikube start
kubectl config current-context
```

Đảm bảo context hiện tại của kubectl đang là `minikube`.

Dành cho PowerShell:

```powershell
minikube docker-env | Invoke-Expression
docker build -t api-v1:latest .\api_v1
docker build -t api-v2:latest .\api_v2
docker build -t sync-bridge:latest .\sync_bridge
```

Dành cho bash (Linux/macOS hoặc Git Bash trên Windows):

```bash
eval $(minikube docker-env)
docker build -t api-v1:latest ./api_v1
docker build -t api-v2:latest ./api_v2
docker build -t sync-bridge:latest ./sync_bridge
```

## 3. Deploy Blue, Green, Sync Bridge và Monitoring lên Kubernetes

```powershell
# Deploy main components
kubectl apply -f k8s/blue-deployment.yaml
kubectl apply -f k8s/green-deployment.yaml
kubectl apply -f k8s/service.yaml

# Deploy sync bridge
kubectl apply -f k8s/sync-bridge-deployment.yaml
kubectl apply -f k8s/sync-bridge-service.yaml

# Deploy High Availability components
kubectl apply -f k8s/hpa.yaml
kubectl apply -f k8s/pdb.yaml

# Deploy monitoring stack
kubectl apply -f k8s/prometheus.yaml
kubectl apply -f k8s/kube-state-metrics.yaml

# Enable metrics-server for HPA
minikube addons enable metrics-server

# Verify deployments
kubectl rollout status deployment/api-blue
kubectl rollout status deployment/api-green
kubectl rollout status deployment/sync-bridge
kubectl get pods --show-labels
kubectl get hpa
kubectl get pdb
```

Ban đầu, Service sẽ điều tuyến đến hệ thống Blue:

```yaml
selector:
  app: product-api
  track: blue
```

## High Availability (HA)

### Horizontal Pod Autoscaler (HPA)

Hệ thống tự động scale số lượng pods dựa trên resource usage:

- **Min Replicas**: 1 pod
- **Max Replicas**: 5 pods
- **CPU Target**: 70% utilization
- **Memory Target**: 80% utilization

### Pod Disruption Budget (PDB)

Đảm bảo luôn có ít nhất 1 pod sẵn sàng trong quá trình maintenance:

- `api-blue-pdb`: minAvailable: 1
- `api-green-pdb`: minAvailable: 1

## 4. Expose Service cho các công cụ Demo

Chạy lệnh sau và giữ cho terminal này luôn hoạt động (Yêu cầu quyền Admin trên Windows):

```powershell
minikube tunnel
```

Lệnh này giúp máy host, k6, Prometheus và Grafana có một URL ổn định qua LoadBalancer (mặc định trỏ về `127.0.0.1` trên localhost):

```text
http://127.0.0.1
```

Prometheus thu thập metrics của API qua `host.docker.internal:80` bằng chính đường dẫn LoadBalancer này.

Kiểm tra kết nối:

```powershell
curl.exe http://127.0.0.1/health
curl.exe http://127.0.0.1/products
curl.exe http://127.0.0.1/metrics  # Prometheus metrics
```

## 5. Worker đồng bộ dữ liệu (Sync Bridge)

Sync Bridge chạy trong Kubernetes với containerized image. Để theo dõi logs:

```powershell
# Xem logs của sync bridge
kubectl logs -l app=sync-bridge -f

# Kiểm tra trạng thái
kubectl get pods -l app=sync-bridge
kubectl describe pod -l app=sync-bridge
```

Hoặc chạy trực tiếp trên host (nếu cần):

```powershell
cd sync_bridge
pip install -r requirements.txt
python worker.py
```

Worker này sẽ liên tục đồng bộ các bản ghi mới từ Blue sang Green bằng cấu trúc schema mới.

### Sync Bridge Features

- **High-water mark cursor**: Theo dõi last synced ID trong `sync_state` table
- **Gap fill mechanism**: Tự động phát hiện và điền các bản ghi bị miss
- **ID continuity**: Green sử dụng cùng primary key với Blue
- **Heartbeat file**: Hỗ trợ Kubernetes liveness probe

## 6. Chạy k6 để kiểm thử tải (Traffic)

Mở một terminal khác và chạy:

```powershell
k6 run .\load-tests\k6-blue-green.js
```

Cấu hình tùy chọn:

```powershell
$env:BASE_URL="http://127.0.0.1"
$env:VUS="50"
$env:DURATION="5m"
k6 run .\load-tests\k6-blue-green.js
```

Kịch bản test sẽ liên tục kiểm tra `/health`, thêm sản phẩm mới theo schema đang hoạt động, và lấy danh sách sản phẩm. Trong khi chuyển đổi, k6 sẽ in ra target đang hoạt động, ví dụ `blue/v1` hoặc `green/v2`.

## 7. Theo dõi Grafana

Mở <http://localhost:3000> và điều hướng đến:

```text
Dashboards -> Blue Green Demo -> Product API Blue Green Demo
```

Các biểu đồ hữu ích cho việc demo:

| Panel | Description | Metric |
|-------|-------------|--------|
| Active Target Track | Visual indicator BLUE/GREEN | `product_api_info{track="..."}` |
| Active Schema Version | Visual indicator V1/V2 | `product_api_info{version="..."}` |
| Request Rate | Tần suất yêu cầu | `sum by(track) (rate(http_request_duration_seconds_count[1m]))` |
| Latency P95 | Độ trễ ở phân vị 95 | `histogram_quantile(0.95, ...)` |
| Server Error Rate | Tỷ lệ lỗi máy chủ | `sum(rate(api_transactions_total{status="fail"}[1m]))` |

## 8. Kịch bản 1: Cập nhật phiên bản mới (Blue -> Green) Zero-Downtime

Dành cho PowerShell:

```powershell
.\scripts\current-track.ps1
.\scripts\switch-to-green.ps1
.\scripts\current-track.ps1
curl.exe http://127.0.0.1/health
```

Dành cho Bash:

```bash
./scripts/current-track.sh
./scripts/switch-to-green.sh
./scripts/current-track.sh
curl http://127.0.0.1/health
```

### Các bước cutover tự động:

1. **Verify Green**: Đảm bảo Green deployment sẵn sàng
2. **Lock Blue DB**: cutover_helper.py --lock (chỉ đọc)
3. **Final Sync**: Chờ sync-bridge đồng bộ hết dữ liệu
4. **Data Validation**: So sánh COUNT(*) và MAX(id) giữa Blue và Green
5. **Auto Rollback**: Nếu data không khớp sau timeout, tự động unlock Blue
6. **Switch Traffic**: Patch selector sang track=green

Kết quả mong đợi:

- k6 vẫn tiếp tục gửi yêu cầu thành công, không bị gián đoạn.
- Grafana hiển thị biểu đồ traffic liên tục.
- API `/health` thay đổi từ `version: v1`, `track: blue` thành `version: v2`, `track: green`.
- Schema phản hồi của sản phẩm thay đổi từ `price` sang `price_amount` và `currency`.

## 9. Kịch bản 2: Rollback (Quay lui) về Blue nếu Green gặp sự cố

Trường hợp sau khi chuyển sang Green (v2), ta phát hiện có lỗi nghiêm trọng (ví dụ: performance giảm, bug logic...). Ta cần lập tức điều hướng traffic quay về bản Blue (v1) ổn định.

> **Lưu ý trong Kịch bản 2:**
> - Kịch bản chuyển traffic về Blue (`switch-to-blue.ps1`) tự động gọi `cutover_helper.py --unlock` để mở khóa Database Blue, giúp Blue nhận yêu cầu GHI trở lại bình thường.
> - File script `k6-blue-green.js` tự động nhận diện version qua endpoint `/health` và đổi lại payload request theo schema v1 khi traffic quay về Blue. **Bạn không cần phải sửa code k6**.

Chạy lệnh sau trên terminal để Demo Rollback:

```powershell
# Bạn có thể đang chạy k6 sẵn từ kịch bản trước, nếu tắt rồi hãy chạy lại:
k6 run -e VUS=50 -e DURATION=5m .\load-tests\k6-blue-green.js
```

Sau đó ở một terminal khác, thực hiện lệnh chuyển hướng:

```powershell
.\scripts\switch-to-blue.ps1
curl.exe http://127.0.0.1/health
```

Kết quả mong đợi:
- K6 sẽ báo log đổi traffic target về `blue/v1`.
- Các yêu cầu GET/POST sẽ tiếp tục thành công bằng schema v1.
- K6 không bị lỗi tạo sản phẩm, do Database Blue đã được mở khóa tự động từ Read-Only sang Read/Write.

## 10. Reset Demo

Để reset hệ thống về trạng thái sạch và chạy demo tiếp:

```powershell
.\scripts\reset-demo.ps1
```

Script này thực hiện:
1. Xoá và tạo lại databases (docker compose down -v / up -d)
2. Khôi phục K8s Service về Blue
3. Đợi Postgres sẵn sàng (sử dụng pg_isready polling)
4. Unlock Blue DB (Read/Write)
5. Restart tất cả pods để clear cached connections
6. Verify deployments thành công

## Prometheus Metrics

API cung cấp các metrics tại `/metrics` endpoint:

| Metric | Type | Description |
|--------|------|-------------|
| `product_api_info{version,track,schema}` | Gauge | Static API info |
| `api_transactions_total{operation,status}` | Counter | Request count |
| `http_request_duration_seconds_bucket{track,method,endpoint,status}` | Histogram | Request latency |

Scrape từ:
- API Blue/Green: `:80/metrics` (qua LoadBalancer)
- Sync Bridge: `:8001/metrics` (qua headless service)

## Monitoring Stack

```mermaid
flowchart TB
    subgraph K8s["Kubernetes Cluster"]
        P[Prometheus<br/>:9090]
        KSM[kube-state-metrics<br/>:8080]
        HB[api-blue<br/>:8000/metrics]
        HG[api-green<br/>:8000/metrics]
        SB[sync-bridge<br/>:8001/metrics]
    end
    G[Grafana<br/>:3000]
    
    P -->|scrape| KSM
    P -->|scrape| HB
    P -->|scrape| HG
    P -->|scrape| SB
    G -->|query| P
```

Scrape targets:
- `product-api`: Active API (LoadBalancer)
- `product-api-all`: Both tracks (headless services)
- `sync-bridge`: Sync worker metrics
- `kube-state-metrics`: K8s cluster state

## Checklist khi Demo

- Lệnh `docker compose ps` hiển thị Postgres, Prometheus và Grafana đang chạy bình thường.
- Lệnh `kubectl get pods -l app=product-api` hiển thị cả Pod Blue và Green ở trạng thái sẵn sàng (ready).
- Lệnh `kubectl get hpa` hiển thị HPA đang hoạt động.
- Lệnh `kubectl get pdb` hiển thị PDBs đã được áp dụng.
- API `curl http://127.0.0.1/health` hoạt động ổn định trước và sau khi chuyển đổi.
- API `curl http://127.0.0.1/metrics` trả về Prometheus metrics.
- Kịch bản k6 chạy liên tục trong suốt quá trình chuyển đổi traffic.
- Grafana hiển thị đầy đủ metrics của các request.
- File `scripts/switch-to-green.*` chuyển thành công selector của service sang Green.
- File `scripts/switch-to-blue.*` chuyển thành công selector của service quay lại Blue.
