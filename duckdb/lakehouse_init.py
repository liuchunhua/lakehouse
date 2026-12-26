#!/usr/bin/env python3
"""
DuckDB Lakehouse 启动脚本
支持两种 Iceberg 使用模式：
1. 基础模式：iceberg_scan() 直接扫描表文件
2. REST Catalog 模式：ATTACH 连接 Polaris

参考：
- https://duckdb.org/docs/lts/core_extensions/iceberg/overview
- https://duckdb.org/docs/lts/core_extensions/iceberg/iceberg_rest_catalogs
- https://duckdb.org/docs/lts/core_extensions/lance
"""

import os
import duckdb


def get_env(name: str, default: str = None) -> str:
    return os.environ.get(name, default)


def create_connection():
    """创建 DuckDB 连接"""
    con = duckdb.connect()
    
    # 加载扩展
    con.execute("LOAD iceberg")
    con.execute("LOAD httpfs")
    con.execute("LOAD aws")
    
    # 尝试加载 Lance
    try:
        con.execute("LOAD lance")
        print("✅ Lance 扩展已加载")
    except Exception:
        print("ℹ️ Lance 扩展不可用")
    
    return con


def setup_storage_secrets(con):
    """配置存储层 Secrets（S3/MinIO）"""
    minio_endpoint = get_env("MINIO_ENDPOINT", "http://minio:9000")
    minio_access_key = get_env("MINIO_ACCESS_KEY", "minio_root")
    minio_secret_key = get_env("MINIO_SECRET_KEY", "minio123")
    minio_region = get_env("MINIO_REGION", "us-west-2")
    
    # S3 Secret（用于 iceberg_scan 和 httpfs）
    con.execute(f"""
        CREATE OR REPLACE SECRET minio_s3_secret (
            TYPE S3,
            KEY_ID '{minio_access_key}',
            SECRET '{minio_secret_key}',
            REGION '{minio_region}',
            ENDPOINT '{minio_endpoint.replace('http://', '')}',
            USE_SSL false,
            URL_STYLE 'path'
        )
    """)
    print(f"✅ MinIO S3 Secret: {minio_endpoint}")
    
    # Lance S3 Secret（用于 s3:// 路径）
    try:
        minio_bucket = get_env("MINIO_BUCKET", "lakehouse-bucket")
        con.execute(f"""
            CREATE OR REPLACE SECRET lance_s3_secret (
                TYPE lance,
                PROVIDER credential_chain,
                SCOPE 's3://{minio_bucket}/'
            )
        """)
        print(f"✅ Lance S3 Secret: s3://{minio_bucket}/")
    except Exception:
        pass
    
    return minio_endpoint


def setup_iceberg_catalog(con):
    """配置 Polaris Iceberg REST Catalog（可选）"""
    polaris_uri = get_env("POLARIS_URI")
    if not polaris_uri:
        print("ℹ️ POLARIS_URI 未设置，跳过 REST Catalog 配置")
        return None
    
    client_id = get_env("POLARIS_CLIENT_ID", "root")
    client_secret = get_env("POLARIS_CLIENT_SECRET", "s3cr3t")
    catalog_name = get_env("POLARIS_CATALOG", "lakehouse_catalog")
    
    # Polaris REST Catalog Secret
    con.execute(f"""
        CREATE OR REPLACE SECRET polaris_secret (
            TYPE iceberg,
            CLIENT_ID '{client_id}',
            CLIENT_SECRET '{client_secret}'
        )
    """)
    
    # ATTACH Polaris
    con.execute(f"""
        ATTACH '{catalog_name}' AS {catalog_name} (
            TYPE iceberg,
            ENDPOINT '{polaris_uri}',
            SECRET polaris_secret
        )
    """)
    print(f"✅ Iceberg REST Catalog: {catalog_name} @ {polaris_uri}")
    
    return catalog_name


def show_usage_examples(con, catalog_name):
    """显示使用示例"""
    print("\n" + "="*70)
    print("📖 使用示例")
    print("="*70)
    
    print("\n🔹 基础模式（直接扫描 Iceberg 表文件）:")
    print("""
    -- 扫描本地 Iceberg 表
    SELECT * FROM iceberg_scan('/data/warehouse/db/table');
    
    -- 扫描 S3 Iceberg 表
    SELECT * FROM iceberg_scan('s3://bucket/path/table');
    
    -- 时间旅行
    SELECT * FROM iceberg_scan('/data/table', 
        snapshot_from_timestamp => TIMESTAMP '2026-06-12 12:00:00');
    
    -- 查看元数据
    SELECT * FROM iceberg_metadata('/data/table');
    SELECT * FROM iceberg_snapshots('/data/table');
    """)
    
    if catalog_name:
        print(f"\n🔹 REST Catalog 模式（{catalog_name}）:")
        print(f"""
    -- 列出所有表
    SHOW ALL TABLES;
    
    -- 查询表
    SELECT * FROM {catalog_name}.schema_name.table_name;
    
    -- 创建 schema
    CREATE SCHEMA {catalog_name}.my_schema;
    
    -- 创建表
    CREATE TABLE {catalog_name}.my_schema.my_table (
        id INTEGER, name VARCHAR, value DOUBLE
    );
    
    -- 插入数据
    INSERT INTO {catalog_name}.my_schema.my_table VALUES (1, 'test', 3.14);
    
    -- 时间旅行
    SELECT * FROM {catalog_name}.my_schema.my_table 
        AT (TIMESTAMP => TIMESTAMP '2026-06-12 12:00:00');
        """)
    
    print("\n🔹 Lance 数据集:")
    print("""
    -- 查询 Lance（本地）
    SELECT * FROM '/data/dataset.lance';
    
    -- 查询 Lance（S3）
    SELECT * FROM 's3://bucket/path/dataset.lance';
    
    -- 写入 Lance
    COPY (SELECT 1 AS id, 'test' AS name) 
        TO '/data/output.lance' (FORMAT lance, MODE 'overwrite');
    
    -- ATTACH Lance 目录
    ATTACH '/data/lance' AS lance_ns (TYPE lance);
    CREATE TABLE lance_ns.main.my_table AS SELECT ...;
    
    -- 向量搜索
    SELECT id, _distance FROM lance_vector_search(
        '/data/vectors.lance', 'embedding', 
        [0.1, 0.2, 0.3]::FLOAT[3], k=10
    ) ORDER BY _distance;
    
    -- 全文搜索
    SELECT id, _score FROM lance_fts(
        '/data/docs.lance', 'text', 'keyword', k=10
    ) ORDER BY _score DESC;
    """)
    
    print("="*70 + "\n")


def main():
    print("🦆 DuckDB Lakehouse 启动中...")
    print(f"   DuckDB: {duckdb.__version__}")
    
    # 创建连接
    con = create_connection()
    
    # 配置存储层
    setup_storage_secrets(con)
    
    # 配置 Iceberg Catalog（可选）
    catalog_name = setup_iceberg_catalog(con)
    
    # 显示使用示例
    show_usage_examples(con, catalog_name)
    
    # 启动交互式 Python
    import code
    code.interact(
        banner="\n🦆 DuckDB Lakehouse 交互式环境 (Ctrl+D 退出)\n",
        local={
            'con': con,
            'duckdb': duckdb,
            'catalog': catalog_name,
        }
    )


if __name__ == "__main__":
    main()
