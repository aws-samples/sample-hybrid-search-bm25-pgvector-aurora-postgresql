-- Step 7 prerequisite: a read-only database role for the agent's search tool.
-- The Lambda function signs in as search_tool with a short-lived IAM authentication token
-- (the cluster needs --enable-iam-database-authentication), so no password exists for this
-- role. It can run hybrid_search() and read products, no other walkthrough table, and it
-- can't write. Run after sql/05, and again after any re-run of sql/02, which drops the objects
-- these grants refer to.
\pset footer off
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'search_tool') THEN
        CREATE ROLE search_tool LOGIN;
    END IF;
END
$$;
GRANT rds_iam TO search_tool;
GRANT USAGE ON SCHEMA public TO search_tool;
GRANT SELECT ON products TO search_tool;
GRANT EXECUTE ON FUNCTION hybrid_search(text, vector, int, float8, float8, int)
    TO search_tool;

SELECT r.rolname, r.rolcanlogin,
       pg_has_role('search_tool', 'rds_iam', 'member') AS iam_auth,
       has_table_privilege('search_tool', 'products', 'SELECT') AS reads_products,
       has_table_privilege('search_tool', 'products', 'INSERT') AS writes_products,
       has_function_privilege('search_tool',
           'hybrid_search(text, vector, int, float8, float8, int)', 'EXECUTE') AS runs_search
FROM pg_roles AS r
WHERE r.rolname = 'search_tool';

-- Prove it: sign in as the role inside a transaction, read a row, and attempt a write
BEGIN;
GRANT search_tool TO CURRENT_USER WITH SET TRUE;
SET LOCAL ROLE search_tool;
SELECT count(*) AS readable_rows FROM (SELECT 1 FROM products LIMIT 1) AS one_row;
DO $$
BEGIN
    UPDATE products SET title = title WHERE product_id = 1551237;
    RAISE EXCEPTION 'search_tool can write to products; check its grants';
EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'UPDATE denied, as expected: %', SQLERRM;
END
$$;
ROLLBACK;
