-- Step 6, latency: server-side p50 and p95 per method over the 141 judged queries.
-- Each method returns its top 10, as an application would request them. Every query runs
-- once as a warm-up, then :reps timed rounds; methods are interleaved within each round so
-- no method gets a warmer cache than another. Timings include planning and execution inside
-- the server and exclude network round trips.
-- usage: psql -v reps=5 -f sql/07_latency.sql    (reps defaults to 3)
\pset footer off
\if :{?reps}
\else
\set reps 3
\endif
SELECT set_config('blog.reps', :'reps', false);
SET hnsw.ef_search = 100;

DROP TABLE IF EXISTS latency;
CREATE TABLE latency (
    method text NOT NULL,
    query_id text NOT NULL REFERENCES queries,
    round int NOT NULL,
    ms float8 NOT NULL
);

DO $$
DECLARE
    methods CONSTANT text[] := ARRAY[
        'fts_match_any', 'fts_match_all', 'bm25', 'vector', 'hybrid_rrf'];
    statements CONSTANT text[] := ARRAY[
        $sql$WITH query AS (
                 SELECT string_agg(quote_literal(term), ' | ')::tsquery AS tsq
                 FROM unnest(tsvector_to_array(to_tsvector('english', $1))) AS terms(term))
             SELECT p.product_id FROM products AS p CROSS JOIN query AS q
             WHERE p.search_document @@ q.tsq
             ORDER BY ts_rank_cd(p.search_document, q.tsq) DESC, p.product_id
             LIMIT 10$sql$,
        $sql$SELECT product_id FROM products
             WHERE search_document @@ websearch_to_tsquery('english', $1)
             ORDER BY ts_rank_cd(search_document, websearch_to_tsquery('english', $1), 32) DESC,
                      product_id
             LIMIT 10$sql$,
        $sql$SELECT product_id FROM products
             ORDER BY search_text <@> to_bm25query($1, 'products_search_bm25')
             LIMIT 10$sql$,
        $sql$SELECT product_id FROM products ORDER BY embedding <=> $2 LIMIT 10$sql$,
        $sql$SELECT product_id FROM hybrid_search($1, $2, 10)$sql$];
    reps CONSTANT int := current_setting('blog.reps')::int;
    q record;
    started timestamptz;
BEGIN
    FOR round IN 0..reps LOOP
        FOR q IN SELECT query_id, query_text, embedding FROM queries ORDER BY query_id LOOP
            FOR m IN 1..array_length(methods, 1) LOOP
                started := clock_timestamp();
                EXECUTE statements[m] USING q.query_text, q.embedding;
                IF round > 0 THEN
                    INSERT INTO latency VALUES (methods[m], q.query_id, round,
                        extract(epoch FROM clock_timestamp() - started) * 1000);
                END IF;
            END LOOP;
        END LOOP;
    END LOOP;
END
$$;

SELECT method,
       count(*) AS samples,
       round(percentile_cont(0.5) WITHIN GROUP (ORDER BY ms)::numeric, 1) AS p50_ms,
       round(percentile_cont(0.95) WITHIN GROUP (ORDER BY ms)::numeric, 1) AS p95_ms,
       round(max(ms)::numeric, 1) AS max_ms
FROM latency
GROUP BY method
ORDER BY p50_ms;

SELECT aurora_version(),
       (SELECT extversion FROM pg_extension WHERE extname = 'pg_textsearch') AS pg_textsearch,
       (SELECT extversion FROM pg_extension WHERE extname = 'vector') AS vector,
       current_setting('hnsw.ef_search') AS ef_search,
       current_setting('blog.reps') AS timed_rounds;
