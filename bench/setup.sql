-- Step 6, concurrency: numbers each judged query so a pgbench client can pick one at random.
-- Run bench/run.sh from a client inside the cluster's VPC; it calls this file first.
DROP TABLE IF EXISTS bench_queries;
CREATE TABLE bench_queries AS
SELECT row_number() OVER (ORDER BY query_id) AS n, query_text, embedding
FROM queries;
ALTER TABLE bench_queries ADD PRIMARY KEY (n);
ANALYZE bench_queries;
SELECT count(*) AS bench_queries FROM bench_queries;
