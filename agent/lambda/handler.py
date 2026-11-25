"""search_products: the AgentCore Gateway tool behind the Step 7 agent.

Gateway invokes this function with the tool arguments as the event:
{"query": str, "limit": int = 10, "keyword_weight": float = 1.0, "semantic_weight": float = 1.0}.
Three steps, as in the architecture diagram:
  03 embed the query with Cohere Embed v4 (input_type search_query, 1,024 dimensions);
  04 call hybrid_search() in Aurora PostgreSQL, read-only with a statement timeout, for the top
     50 fused candidates (or `limit` when reranking is off);
  05 rerank those candidates with Cohere Rerank 3.5 and keep the best `limit`.
Set RERANK_MODEL_ID to an empty string to skip step 05, for Regions without the rerank model.
TLS is verify-full against the cluster hostname, using the CA bundle packaged as
rds-ca-bundle.pem. The database credentials are read from Secrets Manager at first use.
"""

import json
import math
import os

import boto3
import psycopg
from psycopg.rows import dict_row

DB_HOST = os.environ["DB_HOST"]
DB_NAME = os.environ.get("DB_NAME", "postgres")
DB_SECRET_ID = os.environ["DB_SECRET_ID"]
EMBED_MODEL_ID = os.environ["EMBED_MODEL_ID"]
RERANK_MODEL_ID = os.environ.get("RERANK_MODEL_ID", "")
RERANK_CANDIDATES = 50
RERANK_DOC_CHARS = 2000
CA_BUNDLE = os.path.join(os.path.dirname(__file__), "rds-ca-bundle.pem")
DIMENSIONS = 1024
MAX_QUERY_CHARS = 500
MAX_WEIGHT = 5.0
STATEMENT_TIMEOUT_MS = 15000
SEARCH_SQL = (
    "SELECT h.product_id, h.title, h.keyword_rank, h.semantic_rank, "
    "left(p.search_text, %s::int) AS document "
    "FROM hybrid_search(%s::text, %s::vector, %s::int, %s::float8, %s::float8) AS h "
    "JOIN products AS p USING (product_id) "
    "ORDER BY h.rrf_score DESC, h.product_id"
)

bedrock = boto3.client("bedrock-runtime")
secrets = boto3.client("secretsmanager")
_credentials: dict | None = None


def database_credentials() -> dict:
    """Return the username and password from Secrets Manager, cached for the warm container."""
    global _credentials
    if _credentials is None:
        secret = json.loads(secrets.get_secret_value(SecretId=DB_SECRET_ID)["SecretString"])
        _credentials = {"user": secret["username"], "password": secret["password"]}
    return _credentials


def embed_query(text: str) -> str:
    """Embed the search text and return it as a pgvector literal."""
    response = bedrock.invoke_model(
        modelId=EMBED_MODEL_ID,
        contentType="application/json",
        accept="application/json",
        body=json.dumps({
            "texts": [text],
            "input_type": "search_query",
            "embedding_types": ["float"],
            "output_dimension": DIMENSIONS,
        }),
    )
    embeddings = json.loads(response["body"].read())["embeddings"]
    vector = (embeddings["float"] if isinstance(embeddings, dict) else embeddings)[0]
    if len(vector) != DIMENSIONS or not all(math.isfinite(x) for x in vector):
        raise ValueError(f"expected a finite {DIMENSIONS}-dimensional embedding")
    return json.dumps(vector, allow_nan=False)


def rerank(query: str, rows: list[dict], limit: int) -> list[dict]:
    """Reorder the candidates with the rerank model and keep the best `limit`."""
    response = bedrock.invoke_model(
        modelId=RERANK_MODEL_ID,
        contentType="application/json",
        accept="application/json",
        body=json.dumps({
            "query": query,
            "documents": [row["document"] for row in rows],
            "top_n": limit,
            "api_version": 2,
        }),
    )
    results = json.loads(response["body"].read())["results"]
    return [{**rows[r["index"]], "rerank_score": round(r["relevance_score"], 4)}
            for r in results[:limit]]


def weight(event: dict, name: str) -> float:
    """Return a fusion weight: a finite number from 0 to MAX_WEIGHT, default 1."""
    value = event.get(name, 1.0)
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ValueError(f"{name} must be a number")
    if not math.isfinite(value) or not 0 <= value <= MAX_WEIGHT:
        raise ValueError(f"{name} must be finite and from 0 to {MAX_WEIGHT:g}")
    return float(value)


def validate(event: dict) -> tuple[str, int, float, float]:
    """Check the agent-supplied arguments; they are untrusted input."""
    query, limit = event.get("query"), event.get("limit", 10)
    if not isinstance(query, str) or not query.strip() or len(query) > MAX_QUERY_CHARS:
        raise ValueError(f"query must be nonempty and at most {MAX_QUERY_CHARS} characters")
    if isinstance(limit, bool) or not isinstance(limit, int) or not 1 <= limit <= 50:
        raise ValueError("limit must be an integer from 1 to 50")
    keyword, semantic = weight(event, "keyword_weight"), weight(event, "semantic_weight")
    if keyword == 0 and semantic == 0:
        raise ValueError("at least one of keyword_weight and semantic_weight must be positive")
    return query.strip(), limit, keyword, semantic


def search(query: str, limit: int, keyword: float, semantic: float) -> list[dict]:
    """Embed, run hybrid_search() read-only, rerank; return the rows with their provenance."""
    embedding = embed_query(query)
    depth = RERANK_CANDIDATES if RERANK_MODEL_ID else limit
    with psycopg.connect(
        host=DB_HOST,
        dbname=DB_NAME,
        sslmode="verify-full",
        sslrootcert=CA_BUNDLE,
        connect_timeout=10,
        application_name="hybrid-search-tool",
        options=f"-c statement_timeout={STATEMENT_TIMEOUT_MS}",
        row_factory=dict_row,
        **database_credentials(),
    ) as conn:
        conn.read_only = True
        rows = conn.execute(
            SEARCH_SQL, (RERANK_DOC_CHARS, query, embedding, depth, keyword, semantic)
        ).fetchall()
    if RERANK_MODEL_ID and rows:
        rows = rerank(query, rows, limit)
    return [{k: v for k, v in row.items() if k != "document"} for row in rows]


def handler(event: dict, context) -> dict:
    """Gateway entry point for the search_products tool."""
    query, limit, keyword, semantic = validate(event)
    rows = search(query, limit, keyword, semantic)
    return {
        "query": query,
        "keyword_weight": keyword,
        "semantic_weight": semantic,
        "reranked": bool(RERANK_MODEL_ID),
        "results": rows,
    }
