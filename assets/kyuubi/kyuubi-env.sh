#!/usr/bin/env bash
# Kyuubi Server environment (docs/kyuubi-spark-deploy-plan.md section 6.4).
# Local development only.
export JAVA_HOME=/opt/java/openjdk
export SPARK_HOME=/opt/spark
# Kyuubi Server JVM; Spark driver heap is controlled separately by spark.driver.memory.
export KYUUBI_JAVA_OPTS="-Xmx512m -XX:MaxMetaspaceSize=256m -XX:+UseG1GC -XX:+ExitOnOutOfMemoryError"