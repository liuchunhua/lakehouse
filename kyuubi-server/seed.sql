-- Seed data for the Kyuubi + Spark + Iceberg layer (docs/kyuubi-spark-deploy-plan.md section 7.1).
-- Executed by `admin` over the REST API via kyuubi-server/rest_sql.py
-- (kyuubi-server/up.sh step 5; statements are split client-side and run
-- sequentially on one Bearer-authenticated session). Beeline/JDBC removed.
-- ONLY creates/overwrites the NEW analytics/finance objects below; never touches
-- existing namespaces/tables in lakehouse_catalog. Idempotent: safe to re-run
-- (CREATE ... IF NOT EXISTS + INSERT OVERWRITE with identical values).
-- Local development data only.

CREATE NAMESPACE IF NOT EXISTS polaris.analytics;
CREATE NAMESPACE IF NOT EXISTS polaris.finance;

CREATE TABLE IF NOT EXISTS polaris.analytics.customers (
  id INT, name STRING, email STRING
) USING iceberg;

INSERT OVERWRITE polaris.analytics.customers VALUES
  (1, 'Alice', 'alice@example.com'),
  (2, 'Bob', 'bob@example.com'),
  (3, 'Carol', 'carol@example.com');

CREATE TABLE IF NOT EXISTS polaris.analytics.write_probe (
  id INT, note STRING
) USING iceberg;

INSERT OVERWRITE polaris.analytics.write_probe VALUES
  (1, 'seed-one'), (2, 'seed-two');

CREATE TABLE IF NOT EXISTS polaris.finance.accounts (
  id INT, owner STRING, balance DECIMAL(10,2)
) USING iceberg;

INSERT OVERWRITE polaris.finance.accounts VALUES
  (1, 'Alice', 1000.00), (2, 'Bob', 2500.50);