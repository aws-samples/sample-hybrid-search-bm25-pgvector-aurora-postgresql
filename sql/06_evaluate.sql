-- Step 6: store each method's top 50 candidates for the 141 judged queries, then score them.
-- Methods: fts_match_any (built-in full-text, match any word), fts_match_all (built-in,
-- match all words), bm25 (pg_textsearch), vector (pgvector HNSW), hybrid_rrf (Step 5).
\pset footer off
DROP TABLE IF EXISTS runs;
CREATE TABLE runs (
    method text NOT NULL,
    query_id text NOT NULL REFERENCES queries,
    rank bigint NOT NULL CHECK (rank > 0),
    product_id bigint NOT NULL REFERENCES products,
    PRIMARY KEY (method, query_id, rank),
    UNIQUE (method, query_id, product_id)
);

\timing on
-- BM25: keep only rows that match at least one query term (negative score). Read 100
-- candidates and keep the best 50 after breaking ties by product_id, as hybrid_search() does.
INSERT INTO runs (method, query_id, rank, product_id)
SELECT 'bm25', q.query_id, r.rank, r.product_id
FROM queries AS q
CROSS JOIN LATERAL (
    SELECT h.product_id,
           row_number() OVER (ORDER BY h.neg_score, h.product_id) AS rank
    FROM (
        SELECT p.product_id,
               p.search_text <@> to_bm25query(q.query_text, 'products_search_bm25') AS neg_score
        FROM products AS p
        ORDER BY neg_score
        LIMIT 100
    ) AS h
    WHERE h.neg_score < 0
) AS r
WHERE r.rank <= 50;

-- Built-in full-text, match any word (OR), ranked by ts_rank_cd as in Step 3
INSERT INTO runs (method, query_id, rank, product_id)
SELECT 'fts_match_any', q.query_id,
       row_number() OVER (PARTITION BY q.query_id ORDER BY r.score DESC, r.product_id),
       r.product_id
FROM queries AS q
CROSS JOIN LATERAL (
    SELECT string_agg(quote_literal(term), ' | ')::tsquery AS tsq
    FROM unnest(tsvector_to_array(to_tsvector('english', q.query_text))) AS terms(term)
) AS t
CROSS JOIN LATERAL (
    SELECT p.product_id, ts_rank_cd(p.search_document, t.tsq) AS score
    FROM products AS p
    WHERE p.search_document @@ t.tsq
    ORDER BY score DESC, p.product_id
    LIMIT 50
) AS r;

-- Built-in full-text, match all words (AND) with websearch_to_tsquery
INSERT INTO runs (method, query_id, rank, product_id)
SELECT 'fts_match_all', q.query_id,
       row_number() OVER (PARTITION BY q.query_id ORDER BY r.score DESC, r.product_id),
       r.product_id
FROM queries AS q
CROSS JOIN LATERAL (
    SELECT p.product_id,
           ts_rank_cd(p.search_document, websearch_to_tsquery('english', q.query_text), 32)
               AS score
    FROM products AS p
    WHERE p.search_document @@ websearch_to_tsquery('english', q.query_text)
    ORDER BY score DESC, p.product_id
    LIMIT 50
) AS r;

-- Semantic: HNSW cosine distance, with the same 100-read, 50-keep cutoff
SET hnsw.ef_search = 100;
INSERT INTO runs (method, query_id, rank, product_id)
SELECT 'vector', q.query_id, r.rank, r.product_id
FROM queries AS q
CROSS JOIN LATERAL (
    SELECT h.product_id,
           row_number() OVER (ORDER BY h.distance, h.product_id) AS rank
    FROM (
        SELECT p.product_id, p.embedding <=> q.embedding AS distance
        FROM products AS p
        ORDER BY distance
        LIMIT 100
    ) AS h
) AS r
WHERE r.rank <= 50;

-- Hybrid: the Step 5 function, 50 fused results
INSERT INTO runs (method, query_id, rank, product_id)
SELECT 'hybrid_rrf', q.query_id,
       row_number() OVER (PARTITION BY q.query_id ORDER BY h.rrf_score DESC, h.product_id),
       h.product_id
FROM queries AS q
CROSS JOIN LATERAL hybrid_search(q.query_text, q.embedding, 50) AS h;
\timing off

-- What there is to score: judged products, queries, and queries with no positive label
SELECT count(DISTINCT product_id) AS judged_products,
       count(DISTINCT query_id) AS judged_queries,
       count(DISTINCT query_id) - count(DISTINCT query_id) FILTER (WHERE grade > 0)
           AS queries_without_a_positive
FROM judgments;

-- Scoreboard. Condensed nDCG@10 keeps only judged products, in each method's order, and scores
-- the first 10 with ESCI gains: exact 1.0, substitute 0.1, complement 0.01, irrelevant 0.
-- Unjudged products are unknown, not irrelevant. Queries with no positive gain are excluded.
WITH gains AS (
    SELECT query_id, product_id,
           CASE grade WHEN 3 THEN 1.0 WHEN 2 THEN 0.1 WHEN 1 THEN 0.01 ELSE 0 END AS gain
    FROM judgments
),
ideal AS (
    SELECT query_id, sum(gain / log(2::numeric, pos + 1)) AS idcg
    FROM (SELECT query_id, gain,
                 row_number() OVER (PARTITION BY query_id ORDER BY gain DESC) AS pos
          FROM gains) AS s
    WHERE pos <= 10
    GROUP BY query_id
    HAVING sum(gain) > 0
),
judged_order AS (
    SELECT r.method, r.query_id, g.gain,
           row_number() OVER (PARTITION BY r.method, r.query_id ORDER BY r.rank) AS pos
    FROM runs AS r JOIN gains AS g USING (query_id, product_id)
),
dcg AS (
    SELECT m.method, i.query_id,
           coalesce(sum(j.gain / log(2::numeric, j.pos + 1)), 0) AS dcg
    FROM (SELECT DISTINCT method FROM runs) AS m
    CROSS JOIN ideal AS i
    LEFT JOIN judged_order AS j
           ON j.method = m.method AND j.query_id = i.query_id AND j.pos <= 10
    GROUP BY m.method, i.query_id
),
exact AS (
    SELECT r.method,
           count(*) FILTER (WHERE g.gain = 1.0 AND r.rank <= 10) AS exact_in_top10,
           count(*) FILTER (WHERE g.gain = 1.0) AS exact_in_top50
    FROM runs AS r JOIN gains AS g USING (query_id, product_id)
    GROUP BY r.method
)
SELECT d.method,
       round(avg(d.dcg / i.idcg), 3) AS condensed_ndcg_at_10,
       e.exact_in_top10, e.exact_in_top50,
       (SELECT count(DISTINCT query_id) FROM runs AS r WHERE r.method = d.method)
           AS queries_with_results,
       count(*) AS scored_queries
FROM dcg AS d
JOIN ideal AS i USING (query_id)
LEFT JOIN exact AS e USING (method)
GROUP BY d.method, e.exact_in_top10, e.exact_in_top50
ORDER BY condensed_ndcg_at_10 DESC;
