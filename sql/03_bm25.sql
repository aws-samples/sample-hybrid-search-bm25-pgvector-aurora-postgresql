-- Step 3: GIN and BM25 indexes over the same text, then the same searches three ways:
-- built-in full-text search (match any word, match all words) and BM25.
\pset footer off
\timing on
CREATE INDEX products_fts_gin ON products USING gin (search_document);

CREATE INDEX products_search_bm25 ON products
    USING bm25 (search_text)
    WITH (text_config = 'english', k1 = 1.2, b = 0.75);

ANALYZE products;
ANALYZE queries;
ANALYZE judgments;
SELECT relname AS index_name, pg_size_pretty(pg_relation_size(oid)) AS size
FROM pg_class WHERE relname IN ('products_fts_gin', 'products_search_bm25') ORDER BY 1;
SELECT pg_size_pretty(pg_table_size('products')) AS table_size;
\timing off

-- A model number and a generic term
-- The built-in baseline (plan, then rows)
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
WITH query AS (
    SELECT string_agg(quote_literal(term), ' | ')::tsquery AS tsq
    FROM unnest(tsvector_to_array(
        to_tsvector('english', 'VG2756-4K monitor')
    )) AS terms(term)
)
SELECT p.product_id, p.title,
       ts_rank_cd(p.search_document, q.tsq) AS score
FROM products AS p
CROSS JOIN query AS q
WHERE p.search_document @@ q.tsq
ORDER BY score DESC, p.product_id
LIMIT 10;

WITH query AS (
    SELECT string_agg(quote_literal(term), ' | ')::tsquery AS tsq
    FROM unnest(tsvector_to_array(
        to_tsvector('english', 'VG2756-4K monitor')
    )) AS terms(term)
)
SELECT p.product_id, left(p.title, 70) AS title,
       round(ts_rank_cd(p.search_document, q.tsq)::numeric, 4) AS score
FROM products AS p
CROSS JOIN query AS q
WHERE p.search_document @@ q.tsq
ORDER BY ts_rank_cd(p.search_document, q.tsq) DESC, p.product_id
LIMIT 10;

-- Why the Sony TV leads: ts_rank_cd rewards repetition, and this listing repeats one term
SELECT left(title, 40) AS title,
       regexp_count(search_text, '\m4K\M', 1, 'i') AS times_4k
FROM products
WHERE product_id = 1115480;

-- Rows the baseline had to rank
WITH query AS (
    SELECT string_agg(quote_literal(term), ' | ')::tsquery AS tsq
    FROM unnest(tsvector_to_array(to_tsvector('english', 'VG2756-4K monitor'))) AS terms(term)
)
SELECT count(*) AS matching_rows FROM products, query WHERE search_document @@ tsq;

-- The same search with BM25
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT product_id, title
FROM products
ORDER BY search_text <@> to_bm25query(
    'VG2756-4K monitor', 'products_search_bm25'
)
LIMIT 10;

SELECT product_id, left(title, 70) AS title,
       round((-neg_score)::numeric, 4) AS bm25_score
FROM (
    SELECT product_id, title,
           search_text <@> to_bm25query(
               'VG2756-4K monitor', 'products_search_bm25'
           ) AS neg_score
    FROM products
    ORDER BY neg_score
    LIMIT 10
) AS hits
WHERE neg_score < 0
ORDER BY neg_score, product_id;

-- The same monitor, asked as a question
\set q 'is the VG2756-4K monitor good for a MacBook Pro'

-- How many products each built-in search mode matches
WITH query AS (
    SELECT websearch_to_tsquery('english', :'q') AS match_all,
           string_agg(quote_literal(term), ' | ')::tsquery AS match_any
    FROM unnest(tsvector_to_array(to_tsvector('english', :'q'))) AS terms(term)
)
SELECT count(*) FILTER (WHERE p.search_document @@ q.match_all) AS match_all_words,
       count(*) FILTER (WHERE p.search_document @@ q.match_any) AS match_any_word
FROM products AS p CROSS JOIN query AS q;

\timing on
-- Match any word, ranked by ts_rank_cd (the Step 3 baseline)
WITH query AS (
    SELECT string_agg(quote_literal(term), ' | ')::tsquery AS tsq
    FROM unnest(tsvector_to_array(to_tsvector('english', :'q'))) AS terms(term)
)
SELECT p.product_id, left(p.title, 64) AS title
FROM products AS p CROSS JOIN query AS q
WHERE p.search_document @@ q.tsq
ORDER BY ts_rank_cd(p.search_document, q.tsq) DESC, p.product_id
LIMIT 3;

-- BM25
SELECT product_id, left(title, 64) AS title
FROM products
ORDER BY search_text <@> to_bm25query(:'q', 'products_search_bm25')
LIMIT 3;
