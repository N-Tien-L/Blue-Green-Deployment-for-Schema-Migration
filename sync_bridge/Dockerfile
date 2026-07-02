# ============================================================
# Stage 1: Builder — compile Python dependencies
# ============================================================
FROM python:3.11-slim AS builder

WORKDIR /build

RUN apt-get update && apt-get install -y --no-install-recommends \
    gcc \
    libpq5 \
    && rm -rf /var/lib/apt/lists/*

# Cài packages vào /install directory
COPY requirements.txt .
RUN pip install --no-cache-dir --prefix=/install -r requirements.txt


# ============================================================
# Stage 2: Runtime — slim production image
# ============================================================
FROM python:3.11-slim

WORKDIR /app

# Chỉ cần libpq5 runtime, không cần gcc
RUN apt-get update && apt-get install -y --no-install-recommends \
    libpq5 \
    && rm -rf /var/lib/apt/lists/* \
    && apt-get clean

# Copy pre-built packages từ builder stage
COPY --from=builder /install /usr/local

# Tạo non-root user
RUN useradd --create-home --shell /bin/bash appuser && \
    chown -R appuser:appuser /app
USER appuser

# Copy application code
COPY --chown=appuser:appuser worker.py .
COPY --chown=appuser:appuser check_ready.py .

EXPOSE 8001

CMD ["python", "worker.py"]
