-- Step 4: HNSW index over the stored embeddings, then a semantic search for one example query.
\pset footer off
-- Size maintenance_work_mem so the whole graph fits in memory: the finished index is about
-- 4.3 GB for 553,911 x 1,024 dimensions. Give the build one worker per spare vCPU (7 on an
-- 8-vCPU writer); on db.r8g.2xlarge it takes about 100 seconds.
SET maintenance_work_mem = '8GB';
SET max_parallel_maintenance_workers = 7;
\timing on
CREATE INDEX products_embedding_hnsw ON products
    USING hnsw (embedding vector_cosine_ops)
    WITH (m = 16, ef_construction = 200);
ANALYZE products;
\timing off
RESET maintenance_work_mem;
RESET max_parallel_maintenance_workers;
SELECT pg_size_pretty(pg_relation_size('products_embedding_hnsw')) AS hnsw_size;

-- "27 inch 4K monitor USB-C 90W laptop charging", with its stored embedding
\ir 04a_example_query.sql
SET hnsw.ef_search = 100;
SELECT p.product_id, left(p.title, 70) AS title,
       p.embedding <=> (
           SELECT q.embedding
           FROM example_query AS q
       ) AS distance
FROM products AS p
ORDER BY distance
LIMIT 10;
