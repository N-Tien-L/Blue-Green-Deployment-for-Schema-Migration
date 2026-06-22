import asyncio
import os
import argparse
from sqlalchemy.ext.asyncio import create_async_engine
from sqlalchemy import text

# Lấy URL của Database Blue
BLUE_DB_URL = os.getenv("BLUE_DB_URL", "postgresql+asyncpg://blue_user:blue_password@localhost:5432/product_db_v1")

async def set_read_only_mode(is_readonly: bool):
    # Sử dụng isolation_level="AUTOCOMMIT" vì các lệnh ALTER không chạy được trong transaction block
    # Kết nối vào database 'postgres' để có thể sửa đổi cấu hình của 'product_db_v1' mà không bị dính read-only
    ADMIN_DB_URL = BLUE_DB_URL.replace("/product_db_v1", "/postgres")
    engine = create_async_engine(ADMIN_DB_URL, isolation_level="AUTOCOMMIT")
    
    try:
        async with engine.connect() as conn:
            if is_readonly:
                print("[Lock] Locking Blue DB (Read-Only)...")
                # 1. Đặt thuộc tính read_only cho database
                await conn.execute(text("ALTER DATABASE product_db_v1 SET default_transaction_read_only = 'on';"))
                
                # 2. Ngắt các kết nối hiện tại (trừ kết nối của script này) để ép API_V1 kết nối lại và nhận cấu hình mới
                await conn.execute(text("""
                    SELECT pg_terminate_backend(pid) 
                    FROM pg_stat_activity 
                    WHERE datname = 'product_db_v1' AND pid <> pg_backend_pid();
                """))
                
                print("[OK] Write locked. Blue DB is read-only. API_V1 will throw errors on POST.")
            else:
                print("[Unlock] Unlocking Blue DB (Read/Write)...")
                # 1. Tắt thuộc tính read_only cho kết nối hiện tại và toàn database
                await conn.execute(text("SET transaction_read_only = 'off';"))
                await conn.execute(text("ALTER DATABASE product_db_v1 SET default_transaction_read_only = 'off';"))
                
                # 2. Ngắt kết nối để nhận cấu hình mới
                await conn.execute(text("""
                    SELECT pg_terminate_backend(pid) 
                    FROM pg_stat_activity 
                    WHERE datname = 'product_db_v1' AND pid <> pg_backend_pid();
                """))
                print("[OK] Write unlocked. Blue DB can accept writes again.")
    except Exception as e:
        print(f"[ERROR] Error occurred: {e}")
    finally:
        await engine.dispose()

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Script hỗ trợ quá trình Cut-Over (Chuyển đổi Blue-Green)")
    parser.add_argument("--lock", action="store_true", help="Khóa Blue DB (Chuyển sang Read-Only)")
    parser.add_argument("--unlock", action="store_true", help="Mở khóa Blue DB (Cho phép ghi trở lại)")
    args = parser.parse_args()

    if args.lock and args.unlock:
        print("⚠️ Please select either --lock OR --unlock")
    elif args.lock:
        asyncio.run(set_read_only_mode(True))
    elif args.unlock:
        asyncio.run(set_read_only_mode(False))
    else:
        print("⚠️ Please provide --lock or --unlock. Example: python cutover_helper.py --lock")
