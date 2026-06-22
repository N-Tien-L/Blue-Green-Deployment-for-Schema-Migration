import asyncio
import os
import logging
from sqlalchemy.ext.asyncio import create_async_engine, AsyncSession
from sqlalchemy.orm import declarative_base, sessionmaker
from sqlalchemy import Column, Integer, String, select, text

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger("sync_bridge")

BLUE_DB_URL = os.getenv("BLUE_DB_URL", "postgresql+asyncpg://blue_user:blue_password@localhost:5432/product_db_v1")
GREEN_DB_URL = os.getenv("GREEN_DB_URL", "postgresql+asyncpg://green_user:green_password@localhost:5433/product_db_v2")

blue_engine = create_async_engine(BLUE_DB_URL, pool_pre_ping=True)
BlueSessionLocal = sessionmaker(bind=blue_engine, class_=AsyncSession)

green_engine = create_async_engine(GREEN_DB_URL, pool_pre_ping=True)
GreenSessionLocal = sessionmaker(bind=green_engine, class_=AsyncSession)

BaseBlue = declarative_base()
BaseGreen = declarative_base()

class ProductV1(BaseBlue):
    __tablename__ = "products"
    id = Column(Integer, primary_key=True)
    name = Column(String)
    price = Column(Integer)

class ProductV2(BaseGreen):
    __tablename__ = "products"
    id = Column(Integer, primary_key=True)
    name = Column(String)
    price_amount = Column(Integer)
    currency = Column(String)

class SyncState(BaseGreen):
    __tablename__ = "sync_state"
    id = Column(Integer, primary_key=True)
    last_synced_product_id = Column(Integer, default=0)

async def init_db(engine, base):
    async with engine.begin() as conn:
        await conn.run_sync(base.metadata.create_all)

async def get_last_synced_id(green_session: AsyncSession) -> int:
    result = await green_session.execute(select(SyncState).where(SyncState.id == 1))
    state = result.scalar_one_or_none()
    if state:
        return state.last_synced_product_id
    else:
        new_state = SyncState(id=1, last_synced_product_id=0)
        green_session.add(new_state)
        await green_session.commit()
        return 0

async def update_last_synced_id(green_session: AsyncSession, last_id: int):
    result = await green_session.execute(select(SyncState).where(SyncState.id == 1))
    state = result.scalar_one()
    state.last_synced_product_id = last_id
    await green_session.commit()

async def sync_green_product_id_sequence(green_session: AsyncSession):
    await green_session.execute(text("""
        SELECT setval(
            pg_get_serial_sequence('products', 'id'),
            COALESCE((SELECT MAX(id) FROM products), 1),
            (SELECT MAX(id) FROM products) IS NOT NULL
        )
    """))

async def sync_data():
    # Chờ cho cả 2 database sẵn sàng hoạt động
    max_retries = 10
    for i in range(max_retries):
        try:
            await init_db(blue_engine, BaseBlue)
            await init_db(green_engine, BaseGreen)
            logger.info("Các cơ sở dữ liệu đã được khởi tạo.")
            break
        except Exception as e:
            if i == max_retries - 1:
                logger.error(f"Lỗi nghiêm trọng: Không thể khởi tạo cơ sở dữ liệu sau {max_retries} lần thử. {e}")
                raise e
            logger.warning(f"Đang chờ các cơ sở dữ liệu sẵn sàng (lần thử {i+1}/{max_retries})... {e}")
            await asyncio.sleep(5)

    while True:
        try:
            async with BlueSessionLocal() as blue_session:
                async with GreenSessionLocal() as green_session:
                    last_id = await get_last_synced_id(green_session)
                    
                    # Lấy các bản ghi mới từ database Blue
                    result = await blue_session.execute(
                        select(ProductV1).where(ProductV1.id > last_id).order_by(ProductV1.id)
                    )
                    new_products = result.scalars().all()
                    
                    if new_products:
                        max_id = last_id
                        for prod in new_products:
                            # Ánh xạ từ schema V1 sang schema V2
                            green_prod = ProductV2(
                                id=prod.id,
                                name=prod.name,
                                price_amount=prod.price,
                                currency="USD"
                            )
                            await green_session.merge(green_prod)
                            max_id = max(max_id, prod.id)
                        
                        await green_session.flush()
                        await sync_green_product_id_sequence(green_session)
                        await update_last_synced_id(green_session, max_id)
                        logger.info(f"Đã đồng bộ {len(new_products)} sản phẩm đến ID {max_id}")
                    
        except Exception as e:
            logger.error(f"Lỗi đồng bộ: {e}")
            
        await asyncio.sleep(1)

if __name__ == "__main__":
    try:
        asyncio.run(sync_data())
    except KeyboardInterrupt:
        logger.info("Sync bridge đã dừng.")
