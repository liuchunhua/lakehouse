FROM python:3.12-slim-bookworm

LABEL description="DuckDB Python + Iceberg REST Catalog (Polaris) + Lance"

# 使用阿里云 Debian 镜像源
RUN sed -i 's|deb.debian.org|mirrors.aliyun.com|g' /etc/apt/sources.list.d/debian.sources && \
    apt-get update && \
    apt-get install -y --no-install-recommends curl jq ca-certificates && \
    rm -rf /var/lib/apt/lists/*

# Python packages (pylance 使用本地编译版本) - 使用阿里云 PyPI 镜像源
COPY pylance-7.0.0-cp39-abi3-manylinux_2_35_x86_64.whl /tmp/
RUN pip install --no-cache-dir -i https://mirrors.aliyun.com/pypi/simple/ --trusted-host mirrors.aliyun.com \
    duckdb \
    lancedb \
    /tmp/pylance-7.0.0-cp39-abi3-manylinux_2_35_x86_64.whl \
    pandas \
    pyarrow \
    jupyter \
    jupyterlab && \
    rm /tmp/pylance-7.0.0-cp39-abi3-manylinux_2_35_x86_64.whl

# 预安装 DuckDB 扩展（构建时缓存到镜像）
RUN python3 -c "import duckdb; con = duckdb.connect(); con.execute('INSTALL iceberg'); con.execute('INSTALL httpfs'); con.execute('INSTALL aws');con.execute('INSTALL lance');  print('iceberg, httpfs, aws, lance extensions installed')"

# Scripts
COPY entrypoint.sh /opt/entrypoint.sh
COPY lakehouse_init.py /opt/lakehouse_init.py
RUN chmod +x /opt/entrypoint.sh /opt/lakehouse_init.py

ENV POLARIS_URI="http://polaris:8181"
ENV POLARIS_REALM="POLARIS"
ENV POLARIS_CLIENT_ID="root"
ENV POLARIS_CLIENT_SECRET="***"
ENV POLARIS_CATALOG="lakehouse_catalog"
ENV MINIO_ENDPOINT="http://minio:9000"
ENV MINIO_ACCESS_KEY="minio_root"
ENV MINIO_SECRET_KEY="minio123"
ENV MINIO_REGION="us-west-2"

EXPOSE 8888

WORKDIR /data

ENTRYPOINT ["/opt/entrypoint.sh"]
CMD ["jupyter", "lab", "--ip=0.0.0.0", "--port=8888", "--no-browser", "--allow-root"]
