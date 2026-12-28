-- Step 5: fuse the BM25 and vector lists with Reciprocal Rank Fusion in one SQL function.
-- Each list contributes weight / (rrf_k + rank). Call it with the query text and its vector.
\pset footer off
-- Use pgvector once in this session first. Until its library is loaded, hnsw.ef_search is an
-- unknown setting, and PostgreSQL refuses it in the function's SET clause for a non-superuser.
SELECT '[1]'::vector AS pgvector_loaded;

CREATE OR REPLACE FUNCTION hybrid_search(
    query_text      text,
    query_embedding vector(1024),
    match_count     int    DEFAULT 10,
    keyword_weight  float8 DEFAULT 1.0,
    semantic_weight float8 DEFAULT 1.0,
    rrf_k           int    DEFAULT 60
)
RETURNS TABLE (
    product_id bigint, title text, rrf_score float8,
    keyword_rank bigint, semantic_rank bigint
)
LANGUAGE sql STABLE STRICT
SET hnsw.ef_search = 100
BEGIN ATOMIC
    -- Read 100 candidates from each index and keep the best 50 after breaking ties by
    -- product_id, so tied scores at the cutoff never depend on physical row order.
    WITH keyword_hits AS MATERIALIZED (
        SELECT p.product_id,
               p.search_text <@> to_bm25query(
                   query_text, 'products_search_bm25'
               ) AS neg_score
        FROM products AS p
        ORDER BY neg_score
        LIMIT 100
    ),
    keyword AS (
        SELECT product_id, rank
        FROM (
            SELECT h.product_id,
                   row_number() OVER (
                       ORDER BY h.neg_score, h.product_id
                   ) AS rank
            FROM keyword_hits AS h
            WHERE h.neg_score < 0
        ) AS ranked
        WHERE rank <= 50
    ),
    semantic_hits AS MATERIALIZED (
        SELECT p.product_id,
               p.embedding <=> query_embedding AS distance
        FROM products AS p
        ORDER BY distance
        LIMIT 100
    ),
    semantic AS (
        SELECT product_id, rank
        FROM (
            SELECT n.product_id,
                   row_number() OVER (
                       ORDER BY n.distance, n.product_id
                   ) AS rank
            FROM semantic_hits AS n
        ) AS ranked
        WHERE rank <= 50
    ),
    fused AS (
        SELECT coalesce(k.product_id, s.product_id) AS product_id,
               k.rank AS keyword_rank,
               s.rank AS semantic_rank,
               coalesce(keyword_weight / (rrf_k + k.rank), 0)
               + coalesce(semantic_weight / (rrf_k + s.rank), 0)
                   AS rrf_score
        FROM keyword AS k
        FULL OUTER JOIN semantic AS s USING (product_id)
    )
    SELECT f.product_id, p.title, f.rrf_score,
           f.keyword_rank, f.semantic_rank
    FROM fused AS f
    JOIN products AS p USING (product_id)
    ORDER BY f.rrf_score DESC, f.product_id
    LIMIT match_count;
END;

-- The example query through the hybrid function
SELECT h.product_id, left(h.title, 60) AS title,
       round(h.rrf_score::numeric, 5) AS rrf,
       h.keyword_rank, h.semantic_rank
FROM example_query AS q
CROSS JOIN LATERAL hybrid_search(q.query_text, q.embedding) AS h
ORDER BY h.rrf_score DESC, h.product_id;

-- Both input lists, as Figure 2 draws them: ranks come from the function itself
SELECT 'BM25' AS list, h.keyword_rank AS rank, h.product_id, left(h.title, 60) AS title
FROM example_query AS q
CROSS JOIN LATERAL hybrid_search(q.query_text, q.embedding, 100) AS h
WHERE h.keyword_rank <= 6
UNION ALL
SELECT 'Semantic', h.semantic_rank, h.product_id, left(h.title, 60)
FROM example_query AS q
CROSS JOIN LATERAL hybrid_search(q.query_text, q.embedding, 100) AS h
WHERE h.semantic_rank <= 3 OR h.product_id = 1551237
ORDER BY list, rank;

-- The charging power each listing states. Figure 3's top three, then the agent's alternatives.
SELECT product_id, left(title, 40) AS title,
       (regexp_match(search_text, '\m(\d+W)\M'))[1] AS states
FROM products
WHERE product_id IN (1535553, 1551237, 1408222, 1550613, 1529740)
ORDER BY array_position(ARRAY[1535553, 1551237, 1408222, 1550613, 1529740]::bigint[], product_id);
