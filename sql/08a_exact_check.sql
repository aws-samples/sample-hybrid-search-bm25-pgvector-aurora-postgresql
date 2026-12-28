-- Optional after Step 6. Count every product when ranking by cosine distance.
-- Materialize distances before sorting so the nearest-neighbor cutoff cannot use HNSW.
-- This is a read-only control for rank comparisons. Exclude it from latency tests.
\set ON_ERROR_STOP on
BEGIN READ ONLY;

-- For the monitor query, keep the same BM25 list and use exact semantic ranks.
-- The two top-50 lists contain at most 100 distinct products.
WITH distances AS MATERIALIZED (
    SELECT p.product_id, p.embedding <=> q.embedding AS distance
    FROM products AS p CROSS JOIN example_query AS q
),
semantic AS (
    SELECT product_id, distance,
           row_number() OVER (ORDER BY distance, product_id) AS semantic_rank
    FROM distances
    ORDER BY distance, product_id
    LIMIT 50
),
keyword AS (
    SELECT h.product_id, h.keyword_rank
    FROM example_query AS q
    CROSS JOIN LATERAL hybrid_search(q.query_text, q.embedding, 100) AS h
    WHERE h.keyword_rank IS NOT NULL
),
fused AS (
    SELECT product_id, keyword_rank, semantic_rank, distance,
           coalesce(1.0::float8 / (60 + keyword_rank), 0)
         + coalesce(1.0::float8 / (60 + semantic_rank), 0) AS score
    FROM keyword FULL JOIN semantic USING (product_id)
),
ranked AS (
    SELECT *, row_number() OVER (ORDER BY score DESC, product_id) AS fused_rank
    FROM fused
)
SELECT product_id, left(p.title, 50) AS title, keyword_rank, semantic_rank,
       round(distance::numeric, 4) AS cosine_distance, fused_rank,
       round(score::numeric, 5) AS rrf
FROM ranked JOIN products AS p USING (product_id)
WHERE semantic_rank <= 4 OR product_id IN (1551237, 1535553, 1284683)
ORDER BY fused_rank;

-- Where does the target fall if we search the whole catalog for E523163?
WITH distances AS MATERIALIZED (
    SELECT p.product_id, q.target_product_id, p.embedding <=> q.embedding AS distance
    FROM products AS p CROSS JOIN identifier_queries AS q
    WHERE q.query_text = 'E523163'
),
ranked AS (
    SELECT product_id, target_product_id,
           row_number() OVER (ORDER BY distance, product_id) AS semantic_rank
    FROM distances
)
SELECT product_id, left(p.title, 65) AS title, semantic_rank
FROM ranked JOIN products AS p USING (product_id)
WHERE semantic_rank = 1 OR product_id = target_product_id
ORDER BY semantic_rank;

-- Check the power claims separately from the order returned by the reranker.
SELECT product_id, left(title, 42) AS title,
       search_text ~* '\m90[[:space:]]*W\M' AS mentions_90w,
       strpos(search_text, 'Single cable USB-C delivers up to 90W of power') > 0 AS dell_quote
FROM products
WHERE product_id IN (1535553, 1551237, 1408222, 1524214)
ORDER BY array_position(ARRAY[1535553, 1551237, 1408222, 1524214]::bigint[], product_id);

COMMIT;
