#
# Derived image: Spark 3.5.10 (Scala 2.12 / Java 17) base + Kyuubi 1.13.0 release.
# See docs/kyuubi-spark-deploy-plan.md section 6.1 (decision D1/D2).
#
# - No JDK from the Kyuubi image is copied; Spark/Java 17 comes entirely from the
#   Spark base image. Only /opt/kyuubi (~305 MB) is copied and chowned to spark.
# - Local development only; built with `podman build --pull=never` (no new pulls).
# - Runs as the non-root `spark` user shipped by the Spark base image.
#
FROM docker.1ms.run/apache/spark:3.5.10-scala2.12-java17-ubuntu
COPY --from=docker.1ms.run/apache/kyuubi:1.13.0 /opt/kyuubi /opt/kyuubi
USER root
RUN mkdir -p /home/kyuubi && chown -R spark:spark /opt/kyuubi /home/kyuubi
USER spark
ENV HOME=/home/kyuubi \
    KYUUBI_HOME=/opt/kyuubi \
    KYUUBI_CONF_DIR=/opt/kyuubi/conf \
    KYUUBI_LOG_DIR=/opt/kyuubi/logs \
    KYUUBI_PID_DIR=/opt/kyuubi/pid \
    KYUUBI_WORK_DIR_ROOT=/opt/kyuubi/work \
    SPARK_HOME=/opt/spark \
    JAVA_HOME=/opt/java/openjdk
WORKDIR /opt/kyuubi
ENTRYPOINT ["/opt/kyuubi/bin/kyuubi", "run"]