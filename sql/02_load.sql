-- Step 2: load the sample catalog, its stored embeddings and the judged queries.
-- Run from the repository root after placing the load files in data/ (see data/README.md).
\pset footer off
\timing on
DROP FUNCTION IF EXISTS hybrid_search(text, vector, int, float8, float8, int);
DROP TABLE IF EXISTS identifier_runs, identifier_relevant, identifier_queries;
DROP TABLE IF EXISTS bench_queries, latency, runs, judgments, queries, products;
DROP TABLE IF EXISTS example_query;
DROP TABLE IF EXISTS stage_product, stage_judgment, stage_embedding;

-- Staging tables, one per load file
CREATE TABLE stage_product (
    product_id bigint PRIMARY KEY,
    parent_asin text UNIQUE NOT NULL,
    source_department text NOT NULL,
    title text NOT NULL,
    categories text[] NOT NULL,
    original jsonb NOT NULL
);

CREATE TABLE stage_judgment (
    query_id text NOT NULL,
    query_text text NOT NULL,
    category_key text,
    parent_asin text NOT NULL,
    esci_label text NOT NULL,
    source_product_id bigint NOT NULL
);

-- Catalog vectors keyed by parent ASIN, query vectors keyed by query ID (ESCI-<n>)
CREATE TABLE stage_embedding (
    key text PRIMARY KEY,
    embedding vector(1024) NOT NULL
);

\copy stage_product FROM 'data/stage_product.copy'
\copy stage_judgment FROM 'data/stage_judgment.copy'
\copy stage_embedding FROM 'data/stage_embedding.bin' WITH (FORMAT binary)

-- The three tables the walkthrough searches
CREATE TABLE products (
    product_id bigint PRIMARY KEY,
    parent_asin text UNIQUE NOT NULL,
    brand_name text,
    category_path text,
    title text NOT NULL,
    search_text text NOT NULL,
    embedding vector(1024) NOT NULL,
    search_document tsvector GENERATED ALWAYS AS (
        to_tsvector('english', search_text)
    ) STORED
);

CREATE TABLE queries (
    query_id text PRIMARY KEY,
    query_text text NOT NULL,
    embedding vector(1024) NOT NULL
);

-- Local grade encoding: 3 exact, 2 substitute, 1 complement, 0 irrelevant.
CREATE TABLE judgments (
    query_id text NOT NULL REFERENCES queries,
    product_id bigint NOT NULL REFERENCES products,
    grade smallint NOT NULL CHECK (grade BETWEEN 0 AND 3),
    PRIMARY KEY (query_id, product_id)
);

-- search_text: title, then identifiers (ASIN, brand, model) and categories, then features and
-- details, then the description.
INSERT INTO products (product_id, parent_asin, brand_name, category_path, title, search_text,
                      embedding)
SELECT s.product_id, s.parent_asin,
       nullif(btrim(s.original->'details'->>'Brand'), ''),
       array_to_string(s.categories, ' > '),
       s.title,
       concat_ws(' ',
           s.title,
           concat_ws(' ', s.parent_asin, s.original->'details'->>'Brand',
               coalesce(s.original->'details'->>'Model Name',
                        s.original->'details'->>'Item model number'),
               array_to_string(s.categories, ' ')),
           concat_ws(' ',
               (SELECT string_agg(value, ' ' ORDER BY ordinal)
                FROM jsonb_array_elements_text(s.original->'features')
                     WITH ORDINALITY AS f(value, ordinal)),
               s.original->'details'),
           coalesce((SELECT string_agg(value, E'\n' ORDER BY ordinal)
                     FROM jsonb_array_elements_text(s.original->'description')
                          WITH ORDINALITY AS d(value, ordinal)), '')),
       e.embedding
FROM stage_product AS s
JOIN stage_embedding AS e ON e.key = s.parent_asin;

INSERT INTO queries (query_id, query_text, embedding)
SELECT j.query_id, j.query_text, e.embedding
FROM (SELECT DISTINCT query_id, query_text FROM stage_judgment) AS j
JOIN stage_embedding AS e ON e.key = j.query_id;

INSERT INTO judgments
SELECT j.query_id, p.product_id,
       CASE j.esci_label WHEN 'E' THEN 3 WHEN 'S' THEN 2 WHEN 'C' THEN 1 ELSE 0 END
FROM stage_judgment AS j
JOIN products AS p ON p.parent_asin = j.parent_asin;
\timing off

SELECT (SELECT count(*) FROM products)  AS products,
       (SELECT count(*) FROM queries)   AS queries,
       (SELECT count(*) FROM judgments) AS judgments;

-- Integrity: every judgment resolves by ASIN to the product ID in the source files.
SELECT count(*) AS staged_judgments,
       count(p.product_id) AS resolved,
       count(*) FILTER (WHERE p.product_id = j.source_product_id) AS id_matches_source
FROM stage_judgment AS j LEFT JOIN products AS p USING (parent_asin);
