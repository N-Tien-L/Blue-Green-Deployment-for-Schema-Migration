from contextlib import asynccontextmanager
from fastapi import FastAPI, HTTPException, Depends
from pydantic import BaseModel
from sqlalchemy.ext.asyncio import create_async_engine, AsyncSession
from sqlalchemy.orm import declarative_base, sessionmaker
from sqlalchemy import Column, Integer, String, text
from prometheus_fastapi_instrumentator import Instrumentator
from prometheus_client import Gauge, Counter
import os
import asyncio
from sqlalchemy.exc import OperationalError

DATABASE_URL = os.getenv("DATABASE_URL", "postgresql+asyncpg://green_user:green_password@localhost:5433/product_db_v2")
APP_VERSION = "v2"
DEPLOYMENT_TRACK = os.getenv("DEPLOYMENT_TRACK", "green")
APP_INFO = Gauge(
    "product_api_info",
    "Thông tin deployment của Product API",
    ["version", "track", "schema"],
)
APP_INFO.labels(version=APP_VERSION, track=DEPLOYMENT_TRACK, schema="v2").set(1)

TX_COUNTER = Counter(
    "api_transactions_total",
    "Total logical transactions handled by the API",
    ["operation", "status"],
)

engine = create_async_engine(DATABASE_URL, echo=True, pool_pre_ping=True)
SessionLocal = sessionmaker(autocommit=False, autoflush=False, bind=engine, class_=AsyncSession)
Base = declarative_base()

class ProductV2(Base):
    __tablename__ = "products"
    id = Column(Integer, primary_key=True, index=True) # ID ánh xạ từ V1
    name = Column(String, index=True, nullable=False)
    price_amount = Column(Integer, nullable=False)
    currency = Column(String, default="USD", nullable=False)

class ProductCreate(BaseModel):
    name: str
    price_amount: int
    currency: str = "USD"

class ProductResponse(BaseModel):
    id: int
    name: str
    price_amount: int
    currency: str

    class Config:
        from_attributes = True

async def sync_product_id_sequence(conn):
    await conn.execute(text("""
        SELECT setval(
            pg_get_serial_sequence('products', 'id'),
            COALESCE((SELECT MAX(id) FROM products), 1),
            (SELECT MAX(id) FROM products) IS NOT NULL
        )
    """))

@asynccontextmanager
async def lifespan(app: FastAPI):
    # Cấu hình - Cơ chế thử lại (retry) khi mất kết nối DB
    while True:
        try:
            async with engine.begin() as conn:
                await conn.run_sync(Base.metadata.create_all)
                await sync_product_id_sequence(conn)
            print("Cơ sở dữ liệu đã kết nối và khởi tạo thành công.")
            break
        except Exception as e:
            print(f"Kết nối cơ sở dữ liệu thất bại: {e}. Đang thử lại sau 5 giây...")
            await asyncio.sleep(5)
    yield
    # Dọn dẹp tài nguyên (Teardown)
    await engine.dispose()

app = FastAPI(lifespan=lifespan, title="Danh mục sản phẩm V2 (Green)")
Instrumentator().instrument(app).expose(app, endpoint="/metrics", include_in_schema=False)

async def get_db():
    async with SessionLocal() as session:
        try:
            yield session
        except OperationalError:
            raise HTTPException(status_code=503, detail="Kết nối cơ sở dữ liệu thất bại")

@app.get("/health")
async def health(db: AsyncSession = Depends(get_db)):
    try:
        await db.execute(text("SELECT 1"))
    except Exception as exc:
        raise HTTPException(status_code=503, detail=f"Kết nối cơ sở dữ liệu thất bại: {exc}") from exc

    return {
        "status": "ok",
        "version": APP_VERSION,
        "track": DEPLOYMENT_TRACK,
        "schema": "v2",
        "database": "connected",
    }

@app.post("/products", response_model=ProductResponse)
async def create_product(product: ProductCreate, db: AsyncSession = Depends(get_db)):
    try:
        db_product = ProductV2(name=product.name, price_amount=product.price_amount, currency=product.currency)
        db.add(db_product)
        await db.commit()
        await db.refresh(db_product)
        TX_COUNTER.labels(operation="create_product", status="success").inc()
        return db_product
    except Exception:
        TX_COUNTER.labels(operation="create_product", status="fail").inc()
        raise

@app.get("/products", response_model=list[ProductResponse])
async def read_products(db: AsyncSession = Depends(get_db)):
    try:
        from sqlalchemy import select
        result = await db.execute(select(ProductV2))
        TX_COUNTER.labels(operation="read_products", status="success").inc()
        return result.scalars().all()
    except Exception:
        TX_COUNTER.labels(operation="read_products", status="fail").inc()
        raise
