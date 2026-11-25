-- Step 4: HNSW index over the stored embeddings, then a semantic search for one judged query.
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

-- ESCI-726: "1 ear wired headphones without mic"
SET hnsw.ef_search = 100;
SELECT p.product_id, left(p.title, 70) AS title,
       p.embedding <=> (
           SELECT q.embedding
           FROM queries AS q
           WHERE q.query_id = 'ESCI-726'
       ) AS distance
FROM products AS p
ORDER BY distance
LIMIT 10;
