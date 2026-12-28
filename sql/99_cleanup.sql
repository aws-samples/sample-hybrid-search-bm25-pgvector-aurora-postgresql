-- Remove everything the walkthrough created in this database.
-- Remove pg_textsearch from shared_preload_libraries only if no other database needs it.
DROP FUNCTION IF EXISTS hybrid_search(text, vector, int, float8, float8, int);
DROP TABLE IF EXISTS identifier_runs, identifier_relevant, identifier_queries;
DROP TABLE IF EXISTS bench_queries, latency, runs, judgments, queries, products;
DROP TABLE IF EXISTS example_query;
DROP TABLE IF EXISTS stage_product, stage_judgment, stage_embedding;
DROP EXTENSION IF EXISTS pg_textsearch;
DROP EXTENSION IF EXISTS vector;
-- The search tool's role (sql/09), after the objects it was granted are gone
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'search_tool') THEN
        REVOKE ALL ON SCHEMA public FROM search_tool;
        DROP ROLE search_tool;
    END IF;
END
$$;
