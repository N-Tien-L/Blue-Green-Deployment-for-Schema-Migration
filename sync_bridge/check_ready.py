#!/usr/bin/env python3
"""Readiness probe script cho sync-bridge."""
import asyncio
import asyncpg
import sys


async def check_db_connection():
    try:
        conn = await asyncpg.connect(
            host='host.minikube.internal',
            port=5432,
            user='blue_user',
            password='blue_password',
            database='product_db_v1',
            timeout=5
        )
        await conn.fetchval('SELECT 1')
        await conn.close()
        return True
    except Exception as e:
        print(f"DB check failed: {e}", file=sys.stderr)
        return False


if __name__ == "__main__":
    result = asyncio.run(check_db_connection())
    sys.exit(0 if result else 1)
