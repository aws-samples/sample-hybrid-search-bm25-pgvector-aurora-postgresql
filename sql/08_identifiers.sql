-- Step 6, part numbers: a known-item test. 200 model numbers sampled from the catalog's
-- "Item model number" field (letters and digits, no spaces, 5 to 20 characters), each searched
-- exactly. A result counts when its listing carries that model number, so duplicate listings
-- count. Query vectors are Cohere Embed v4 (search_query, 1,024 dimensions). Run after sql/05.
\pset footer off
DROP TABLE IF EXISTS identifier_runs, identifier_relevant, identifier_queries;

CREATE TABLE identifier_queries (
    n int PRIMARY KEY,
    target_product_id bigint NOT NULL REFERENCES products,
    query_text text NOT NULL,
    embedding vector(1024) NOT NULL
);
\copy identifier_queries FROM 'data/identifier_queries.copy'

CREATE TABLE identifier_relevant AS
SELECT q.n, s.product_id
FROM identifier_queries AS q
JOIN stage_product AS s
  ON lower(s.original->'details'->>'Item model number') = lower(q.query_text);

CREATE TABLE identifier_runs (method text, n int, rank int, product_id bigint);

INSERT INTO identifier_runs
SELECT 'fts_match_all', q.n,
       row_number() OVER (PARTITION BY q.n ORDER BY r.score DESC, r.product_id), r.product_id
FROM identifier_queries AS q
CROSS JOIN LATERAL (
    SELECT p.product_id,
           ts_rank_cd(p.search_document, websearch_to_tsquery('english', q.query_text), 32)
               AS score
    FROM products AS p
    WHERE p.search_document @@ websearch_to_tsquery('english', q.query_text)
    ORDER BY score DESC, p.product_id
    LIMIT 10
) AS r;

INSERT INTO identifier_runs
SELECT 'bm25', q.n, r.rank, r.product_id
FROM identifier_queries AS q
CROSS JOIN LATERAL (
    SELECT h.product_id, row_number() OVER (ORDER BY h.neg_score, h.product_id) AS rank
    FROM (SELECT p.product_id,
                 p.search_text <@> to_bm25query(q.query_text, 'products_search_bm25') AS neg_score
          FROM products AS p ORDER BY neg_score LIMIT 100) AS h
    WHERE h.neg_score < 0
) AS r
WHERE r.rank <= 10;

SET hnsw.ef_search = 100;
INSERT INTO identifier_runs
SELECT 'vector', q.n, r.rank, r.product_id
FROM identifier_queries AS q
CROSS JOIN LATERAL (
    SELECT h.product_id, row_number() OVER (ORDER BY h.distance, h.product_id) AS rank
    FROM (SELECT p.product_id, p.embedding <=> q.embedding AS distance
          FROM products AS p ORDER BY distance LIMIT 100) AS h
) AS r
WHERE r.rank <= 10;

INSERT INTO identifier_runs
SELECT 'hybrid_rrf', q.n,
       row_number() OVER (PARTITION BY q.n ORDER BY h.rrf_score DESC, h.product_id), h.product_id
FROM identifier_queries AS q
CROSS JOIN LATERAL hybrid_search(q.query_text, q.embedding, 10) AS h;

-- One fixed, illustrative setting: keyword weight 2, semantic weight 1. Not tuned.
INSERT INTO identifier_runs
SELECT 'hybrid_rrf_keyword_2x', q.n,
       row_number() OVER (PARTITION BY q.n ORDER BY h.rrf_score DESC, h.product_id), h.product_id
FROM identifier_queries AS q
CROSS JOIN LATERAL hybrid_search(q.query_text, q.embedding, 10, 2.0, 1.0) AS h;

WITH first_hit AS (
    SELECT m.method, q.n,
           (SELECT min(r.rank) FROM identifier_runs AS r
            JOIN identifier_relevant AS v ON v.n = r.n AND v.product_id = r.product_id
            WHERE r.method = m.method AND r.n = q.n) AS rank
    FROM (SELECT DISTINCT method FROM identifier_runs) AS m
    CROSS JOIN identifier_queries AS q
)
SELECT method,
       round(100.0 * count(*) FILTER (WHERE rank = 1) / count(*), 1) AS ranked_first_pct,
       round(100.0 * count(*) FILTER (WHERE rank <= 10) / count(*), 1) AS in_top_10_pct,
       round(avg(coalesce(1.0 / rank, 0)), 3) AS mrr_at_10
FROM first_hit
GROUP BY method
ORDER BY ranked_first_pct DESC, mrr_at_10 DESC;

-- One part number up close: the first result per method, and where the right listing ranks
SELECT r.method,
       max(left(p.title, 60)) FILTER (WHERE r.rank = 1) AS first_result,
       min(r.rank) FILTER (WHERE v.product_id IS NOT NULL) AS right_listing_rank
FROM identifier_queries AS q
JOIN identifier_runs AS r USING (n)
JOIN products AS p USING (product_id)
LEFT JOIN identifier_relevant AS v ON v.n = r.n AND v.product_id = r.product_id
WHERE q.query_text = 'E523163'
GROUP BY r.method
ORDER BY r.method;
