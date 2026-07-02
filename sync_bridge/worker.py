import asyncio
import os
import logging
from datetime import datetime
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

async def fill_gaps(blue_session: AsyncSession, green_session: AsyncSession):
    """
    Tìm và sync các record bị thiếu (gaps) trong Green DB.
    Xảy ra khi Blue có transaction chưa commit tại thời điểm sync batch trước,
    dẫn đến record bị bỏ qua vĩnh viễn vì last_synced_id đã vượt qua.
    """
    last_id = await get_last_synced_id(green_session)
    
    # Lấy tất cả ID từ Blue và Green (đến last_id), rồi so sánh để tìm gaps
    blue_ids_result = await blue_session.execute(
        text("SELECT id FROM products WHERE id <= :last_id ORDER BY id"),
        {"last_id": last_id}
    )
    blue_ids = set(row[0] for row in blue_ids_result.fetchall())
    
    green_ids_result = await green_session.execute(
        text("SELECT id FROM products WHERE id <= :last_id ORDER BY id"),
        {"last_id": last_id}
    )
    green_ids = set(row[0] for row in green_ids_result.fetchall())
    
    missing_ids = blue_ids - green_ids
    
    if not missing_ids:
        return 0
    
    logger.info(f"[GAP FILL] Phát hiện {len(missing_ids)} record(s) bị thiếu trong Green. Đang sync lại...")
    
    # Lấy tất cả các record bị thiếu từ Blue DB trong 1 query duy nhất bằng toán tử IN
    result = await blue_session.execute(
        select(ProductV1).where(ProductV1.id.in_(list(missing_ids)))
    )
    missing_products = result.scalars().all()
    
    for prod in missing_products:
        green_prod = ProductV2(
            id=prod.id,
            name=prod.name,
            price_amount=prod.price,
            currency="USD"
        )
        await green_session.merge(green_prod)
    
    await green_session.flush()
    await green_session.commit()
    logger.info(f"[GAP FILL] Đã sync thành công {len(missing_ids)} record(s) bị thiếu.")
    return len(missing_ids)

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

    total_synced_records = 0
    gap_fill_interval = 0  # Đếm số vòng lặp để chạy gap fill định kỳ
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
                        total_synced_records += len(new_products)
                        logger.info(f"[SYNC STATS] Batch thành công: {len(new_products)} record(s) | Tổng số record đã sync: {total_synced_records} | ID cao nhất: {max_id}")
                    else:
                        # Không có record mới -> kiểm tra gaps
                        # Chạy gap fill mỗi 5 vòng idle (0.5s) để tránh query quá nhiều
                        gap_fill_interval += 1
                        if gap_fill_interval >= 5:
                            gap_fill_interval = 0
                            filled = await fill_gaps(blue_session, green_session)
                            if filled > 0:
                                total_synced_records += filled
                    
        except Exception as e:
            logger.error(f"Lỗi đồng bộ: {e}")
        
        # Ghi heartbeat file de liveness probe kiem tra
        # Dat truoc asyncio.sleep(1) de dam bao file duoc update lien tuc
        heartbeat_path = os.getenv("SYNC_HEARTBEAT_FILE", "/tmp/sync_heartbeat")
        try:
            with open(heartbeat_path, "w") as f:
                f.write(f"last_sync={datetime.now().isoformat()}\n")
        except Exception as e:
            logger.warning(f"Khong the ghi heartbeat file: {e}")
        
        await asyncio.sleep(0.1)

if __name__ == "__main__":
    try:
        asyncio.run(sync_data())
    except KeyboardInterrupt:
        logger.info("Sync bridge đã dừng.")
