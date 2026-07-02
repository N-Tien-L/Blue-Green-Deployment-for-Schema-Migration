# Architecture Overview

## System Components

```
+-------------------------------------------------------------------------------+
|                              HOST MACHINE                                     |
|                                                                               |
|  +------------+                                                               |
|  | k6 Tests   |                                                               |
|  | 50+ VUs    |                                                               |
|  +-----+------+                                                               |
|        |                                                                      |
|        | http://127.0.0.1 (minikube tunnel)                                   |
|        v                                                                       |
+-------------------------------------------------------------------------------+
|                              MINIKUBE CLUSTER                                  |
|                                                                               |
|  +-------------------------------------------------------------------------+  |
|  |                          PRODUCT-API-SERVICE (LoadBalancer :80)           |  |
|  |                          selector: app=product-api, track={blue|green}   |  |
|  +------------------------------+------------------------------------------+  |
|                                  |                                           |
|                  +---------------+----------------+                          |
|                  |                                |                          |
|           +------v-------+                +-------v-------+                  |
|           |  api-blue   |                |  api-green    |                  |
|           |  (v1, 2+ pods)              |  (v2, 2+ pods)                  |
|           |  Schema v1   |                |  Schema v2    |                  |
|           |  :8000       |                |  :8000        |                  |
|           +------+-------+                +-------+-------+                  |
|                  |                                |                          |
|                  |         Blue -> Green          |                          |
|                  +----------------+---------------+                          |
|                                 |                                           |
|                          +------v-------+                                    |
|                          | sync-bridge  |                                    |
|                          | (1 pod)     |                                    |
|                          | :8001/metrics|                                   |
|                          +-------------+                                    |
|  +-------------------------------------------------------------------------+  |
|  |                          MONITORING STACK                               |  |
|  |                                                                         |  |
|  |  +------------------+   +----------------------+   +----------------+   |  |
|  |  | Prometheus       |   | kube-state-metrics  |   | Grafana        |   |  |
|  |  | (:9090)          |   | (:8080, NodePort    |   | (:3000)         |   |  |
|  |  |                  |   |   30080)            |   |                |   |  |
|  |  +------------------+   +----------------------+   +----------------+   |  |
|  |                                                                         |  |
|  |  +------------------+   +----------------------+                       |  |
|  |  | HorizontalPod    |   | PodDisruptionBudget  |                       |  |
|  |  | Autoscaler (HPA) |   | (PDB): min 1 pod     |                       |  |
|  |  | 1-5 replicas     |   | per track available |                       |  |
|  |  +------------------+   +----------------------+                       |  |
|  +-------------------------------------------------------------------------+  |
|                                  |                                           |
|                                  | host.minikube.internal                    |
|                                  v                                           |
+-------------------------------------------------------------------------------+
|                              DOCKER COMPOSE                                    |
|                                                                               |
|  +------------------+                     +------------------+                |
|  |   db-blue        |                     |   db-green       |                |
|  | (PostgreSQL :5432)                     | (PostgreSQL :5433)                |
|  | product_db_v1    |                     | product_db_v2    |                |
|  +------------------+                     +------------------+                |
|  Schema v1: {id, name, price}              Schema v2: {id, name,               |
|                                                  price_amount, currency}     |
+-------------------------------------------------------------------------------+
```

## Data Flow

```mermaid
flowchart LR
    A[Client] -->|HTTP| B[LoadBalancer]
    B -->|Route| C{Track?}
    C -->|Blue| D[api-blue v1]
    C -->|Green| E[api-green v2]

    D -->|Write| F[(db-blue)]
    E -->|Write| G[(db-green)]

    F -->|1s poll| H[sync-bridge]
    H -->|Transform| G

    D -->|Metrics :80/metrics| I[Prometheus]
    E -->|Metrics :80/metrics| I
    H -->|Metrics :8001| I
    I -->|Visualize| J[Grafana]
```

## Monitoring Stack Architecture

```mermaid
flowchart TB
    subgraph K8sCluster["Kubernetes Cluster"]
        subgraph Monitoring["Monitoring Namespace"]
            P[Prometheus<br/>:9090] -->|scrape| KSM[kube-state-metrics<br/>:8080]
            P -->|scrape| HB[api-blue<br/>:8000/metrics]
            P -->|scrape| HG[api-green<br/>:8000/metrics]
            P -->|scrape| SB[sync-bridge<br/>:8001/metrics]
        end
        G[Grafana<br/>:3000] -->|query| P
    end
    Host[Host Machine] -->|minikube tunnel| P
```

## High Availability

### Horizontal Pod Autoscaler (HPA)

```mermaid
flowchart LR
    subgraph HPA["HorizontalPodAutoscaler"]
        CPU[CPU Usage] -->|70%| Threshold
        Memory[Memory Usage] -->|80%| Threshold
        Threshold -->|scale| Deployments
    end
    subgraph Deployments
        Blue[api-blue<br/>1-5 pods]
        Green[api-green<br/>1-5 pods]
    end
```

- **CPU Target**: 70% utilization
- **Memory Target**: 80% utilization
- **Min Replicas**: 1
- **Max Replicas**: 5

### Pod Disruption Budget (PDB)

- Ensures at least **1 pod** per track is always available during voluntary disruptions
- Protects both `api-blue` and `api-green` deployments

## Component Responsibilities

| Component | Purpose | Technology |
|-----------|---------|------------|
| `api-blue` | Serves schema v1, accepts writes | FastAPI + SQLAlchemy + Prometheus metrics |
| `api-green` | Serves schema v2, read-only during sync | FastAPI + SQLAlchemy + Prometheus metrics |
| `db-blue` | Source database with latest writes | PostgreSQL 15 |
| `db-green` | Target database with migrated schema | PostgreSQL 15 |
| `sync-bridge` | One-way data sync with schema transform | Python + asyncio |
| `product-api-service` | Routes traffic to active track | Kubernetes Service (LoadBalancer) |
| `Prometheus` | Metrics collection and storage | Prometheus v2.52.0 |
| `Grafana` | Metrics visualization | Grafana |
| `kube-state-metrics` | Cluster-level object states | kube-state-metrics v2.13.0 |

## Schema Migration Path

```
Blue (v1)                          Green (v2)
+---------+                        +------------------+
| id      | ---- sync ---->        | id               |
| name    |                        | name             |
| price   | -- transform -->       | price_amount     |
+---------+                        | currency         |
                                   +------------------+
```

### Sync Bridge Details

```mermaid
flowchart LR
    subgraph BlueDB["db-blue (v1)"]
        P1[products table]
        S1[sync_state table<br/>last_synced_id]
    end
    subgraph Bridge["sync-bridge"]
        Poll[Poll every 1s]
        Gap[Gap Fill Check<br/>every 5 idle cycles]
        Transform[Transform<br/>price -> price_amount]
        Heartbeat[Heartbeat File<br/>/tmp/sync_heartbeat]
    end
    subgraph GreenDB["db-green (v2)"]
        P2[products table<br/>id + sequence]
    end
    Poll -->|new records| Transform
    Transform -->|INSERT| P2
    P1 -->|track cursor| S1
    S1 -->|gap detection| Gap
    Gap -->|fill missing| Transform
    Bridge -->|write| Heartbeat
```

**Key Features:**
- **High-water mark cursor**: Tracks last synced ID in `sync_state` table
- **Gap fill mechanism**: Catches missed records during uncommitted transactions
- **ID continuity**: Green uses same primary keys as Blue via sequence sync
- **Heartbeat file**: Supports Kubernetes liveness probe

## Switchover Flow

```mermaid
sequenceDiagram
    participant Client
    participant K8s as Kubernetes
    participant Service as product-api-service
    participant Blue as api-blue
    participant Green as api-green
    participant Bridge as sync-bridge
    participant BlueDB as db-blue
    participant GreenDB as db-green

    Note over Blue: Blue accepts writes, Green syncs

    Blue->>BlueDB: Write product

    Bridge->>BlueDB: Poll new records
    Bridge->>GreenDB: Transform & sync

    Note over Blue: Cutover begins

    Blue->>BlueDB: LOCK writes (cutover_helper.py)
    Bridge->>BlueDB: Final sync
    Bridge->>GreenDB: Catch up

    K8s->>Service: Patch selector to track=green

    Note over Green: Green now active

    Client->>Service: HTTP requests
    Service->>Green: Route traffic
```

### Step-by-Step Cutover

1. **Before Switch**: Blue accepts writes, Green syncs continuously
2. **Lock Blue**: `cutover_helper.py --lock` makes Blue read-only
3. **Final Sync**: Wait for sync-bridge to catch up
4. **Verify**: Compare record counts and max ID between Blue and Green
5. **Switch**: Update K8s Service selector to `track=green`
6. **Traffic**: All new requests go to Green (v2)
7. **Rollback**: Switch selector back to `track=blue` if needed (auto-unlocks Blue DB)

## Prometheus Metrics

### API Metrics

| Metric | Type | Labels | Description |
|--------|------|--------|-------------|
| `product_api_info` | Gauge | version, track, schema | Static API info |
| `api_transactions_total` | Counter | operation, status | Request count by type and result |
| `http_request_duration_seconds` | Histogram | track, method, endpoint, status | Request latency |

### Sync Bridge Metrics

| Metric | Type | Description |
|--------|------|-------------|
| `sync_records_total` | Counter | Total records synced |
| `sync_lag_seconds` | Gauge | Time since last sync |
| `sync_errors_total` | Counter | Sync failure count |

## Grafana Dashboard Panels

1. **Active Target Track**: Visual indicator (BLUE/GREEN) based on `product_api_info{track="..."}`
2. **Active Schema Version**: Visual indicator (V1/V2) based on `product_api_info{version="..."}`
3. **Request Rate**: `sum by(track) (rate(http_request_duration_seconds_count[1m]))`
4. **Latency P95**: `histogram_quantile(0.95, rate(http_request_duration_seconds_bucket[1m]))`
5. **Server Error Rate**: `sum(rate(api_transactions_total{status="fail"}[1m]))`
