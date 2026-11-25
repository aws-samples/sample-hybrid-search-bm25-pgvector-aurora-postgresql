-- Step 1: confirm pg_textsearch is preloaded, then create both extensions.
-- pg_textsearch needs shared_preload_libraries (see the Step 1 CLI in README.md);
-- pgvector does not.
\pset footer off
SHOW shared_preload_libraries;
SELECT version(), aurora_version();

CREATE EXTENSION IF NOT EXISTS pg_textsearch;
CREATE EXTENSION IF NOT EXISTS vector;

SELECT extname, extversion
FROM pg_extension
WHERE extname IN ('pg_textsearch', 'vector')
ORDER BY extname;
