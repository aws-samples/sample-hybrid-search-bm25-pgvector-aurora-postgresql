"""Step 6, reranking: Cohere Rerank 3.5 on Amazon Bedrock over the top 50 candidates.

Reranks two candidate lists for each evaluation query: the top 50 from hybrid_search() and the
top 50 from the HNSW index. Each document is the listing's first 2,000 characters of search_text.
Run after sql/06_evaluate.sql and sql/08_identifiers.sql, with the PG* environment set and AWS
credentials for a Region where `cohere.rerank-v3-5:0` is available (AWS_REGION, default
us-east-1).

Reranking reorders a fixed candidate set, which condensed nDCG barely sees, so this script
scores each method's own top 10 with unjudged products counted as not relevant: nDCG@10 and
exact products in the top 10, with paired bootstrap 95% confidence intervals. For the part
numbers it reports how often a listing with the model number ranks first and in the top 10.

For Figure 3, also rerank the top 50 hybrid results for the single row in example_query
(loaded by sql/04_vector.sql). Print each product's fused rank, reranked rank and relevance
score at model precision. This example never enters evaluation tables, scores or latency samples.

usage: python3 evaluation/rerank.py
       python3 evaluation/rerank.py --example-only  # after sql/05_hybrid_search.sql
"""

import argparse
import json
import math
import os
import random
import statistics as st
import time
from concurrent.futures import ThreadPoolExecutor

import boto3
import psycopg
from botocore.config import Config

MODEL_ID = "cohere.rerank-v3-5:0"
CANDIDATES = 50
DOC_CHARS = 2000
GAINS = {3: 1.0, 2: 0.1, 1: 0.01, 0: 0.0}
HYBRID = "SELECT product_id FROM hybrid_search(%s, %s::vector, %s)"
VECTOR = ("SELECT product_id FROM (SELECT product_id, embedding <=> %s::vector AS d "
          "FROM products ORDER BY d LIMIT 100) AS h ORDER BY d, product_id LIMIT %s")
PAIRS = [("hybrid_rrf_rerank", "vector"), ("hybrid_rrf_rerank", "hybrid_rrf"),
         ("hybrid_rrf_rerank", "vector_rerank"), ("vector_rerank", "vector"),
         ("hybrid_rrf_rerank", "bm25")]

bedrock = boto3.client("bedrock-runtime", region_name=os.environ.get("AWS_REGION", "us-east-1"),
                       config=Config(retries={"max_attempts": 10, "mode": "adaptive"}))


def rerank_scored(query: str, ids: list[int],
                  docs: dict[int, str]) -> tuple[list[tuple[int, float]], float]:
    """Map the model's zero-based document indices back to product IDs in relevance order."""
    body = {"query": query, "documents": [docs[i] for i in ids], "top_n": len(ids),
            "api_version": 2}
    start = time.perf_counter()
    response = bedrock.invoke_model(modelId=MODEL_ID, body=json.dumps(body),
                                    contentType="application/json", accept="application/json")
    elapsed = (time.perf_counter() - start) * 1000
    results = json.loads(response["body"].read())["results"]
    return [(ids[r["index"]], r["relevance_score"]) for r in results], elapsed


def rerank(query: str, ids: list[int], docs: dict[int, str]) -> tuple[list[int], float]:
    """Return the ids in reranked order and the call's latency in milliseconds."""
    scored, elapsed = rerank_scored(query, ids, docs)
    return [pid for pid, _ in scored], elapsed


def monitor_example(conn: psycopg.Connection) -> None:
    """Print Figure 3 independently of the shopping and part-number evaluations."""
    examples = conn.execute("SELECT query_text, embedding::text FROM example_query").fetchall()
    if len(examples) != 1:
        raise ValueError("Expected one example_query row. Run sql/04a_example_query.sql first.")
    query, embedding = examples[0]
    rows = conn.execute(
        "SELECT h.product_id, h.title, left(p.search_text, %s) "
        "FROM hybrid_search(%s, %s::vector, %s) AS h JOIN products AS p USING (product_id) "
        "ORDER BY h.rrf_score DESC, h.product_id",
        (DOC_CHARS, query, embedding, CANDIDATES),
    ).fetchall()
    if not rows:
        raise ValueError("No hybrid candidates for the example query.")
    ids = [pid for pid, _, _ in rows]
    docs = {pid: text for pid, _, text in rows}
    scored, _ = rerank_scored(query, ids, docs)
    print(f"Figure 3 — {query}")
    print("product_id  fused_rank  reranked_rank       score  title")
    by_id = {pid: (rank, title) for rank, (pid, title, _) in enumerate(rows, 1)}
    for rank, (pid, score) in enumerate(scored, 1):
        fused, title = by_id[pid]
        print(f"{pid:10d}  {fused:10d}  {rank:13d}  {score!s:>10}  {title}")


def rerank_lists(conn: psycopg.Connection, rows: list[tuple]) -> tuple[dict, list[float]]:
    """rows: (key, query_text, embedding as text). Returns reranked lists and call latencies."""
    conn.execute("SET hnsw.ef_search = 100")
    lists = {}
    for key, text, emb in rows:
        hybrid = conn.execute(HYBRID, (text, emb, CANDIDATES))
        lists[(key, "hybrid")] = (text, [r[0] for r in hybrid])
        lists[(key, "vector")] = (text, [r[0] for r in conn.execute(VECTOR, (emb, CANDIDATES))])
    ids = list({i for _, cand in lists.values() for i in cand})
    docs = dict(conn.execute("SELECT product_id, left(search_text, %s) FROM products "
                             "WHERE product_id = ANY(%s)", (DOC_CHARS, ids)))
    with ThreadPoolExecutor(max_workers=4) as pool:
        done = list(pool.map(lambda job: rerank(job[0], job[1], docs), lists.values()))
    return ({k: order for k, (order, _) in zip(lists, done)}, [ms for _, ms in done])


def ndcg_at_10(labels: dict, order: list[int]) -> float:
    ideal = sorted((GAINS[g] for g in labels.values()), reverse=True)[:10]
    best = sum(g / math.log2(i + 2) for i, g in enumerate(ideal))
    return sum(GAINS[labels[p]] / math.log2(i + 2)
               for i, p in enumerate(order[:10]) if p in labels) / best


def boot(diffs: list[float]) -> str:
    rng = random.Random(11)
    b = sorted(st.fmean(rng.choices(diffs, k=len(diffs))) for _ in range(10000))
    return (f"{st.fmean(diffs):+.4f} [{b[250]:+.4f}, {b[9750]:+.4f}] "
            f"w/l/t {sum(x > 0 for x in diffs)}/{sum(x < 0 for x in diffs)}/"
            f"{sum(x == 0 for x in diffs)}")


def shopping(conn: psycopg.Connection) -> list[float]:
    rows = conn.execute("SELECT query_id, query_text, embedding::text FROM queries").fetchall()
    ranked, ms = rerank_lists(conn, rows)
    conn.execute("DELETE FROM runs WHERE method IN ('hybrid_rrf_rerank', 'vector_rerank')")
    with conn.cursor() as cur:
        for (key, kind), order in ranked.items():
            method = "hybrid_rrf_rerank" if kind == "hybrid" else "vector_rerank"
            cur.executemany("INSERT INTO runs VALUES (%s, %s, %s, %s)",
                            [(method, key, rank, pid) for rank, pid in enumerate(order, 1)])
    conn.commit()
    labels, runs = {}, {}
    for q, p, g in conn.execute("SELECT query_id, product_id, grade FROM judgments"):
        labels.setdefault(q, {})[p] = g
    for m, q, p in conn.execute("SELECT method, query_id, product_id FROM runs "
                                "WHERE rank <= 10 ORDER BY method, query_id, rank"):
        runs.setdefault(m, {}).setdefault(q, []).append(p)
    scored = [q for q in labels if any(GAINS[g] > 0 for g in labels[q].values())]
    ndcg = {m: [ndcg_at_10(labels[q], runs[m].get(q, [])) for q in scored] for m in runs}
    exact = {m: [sum(labels[q].get(p) == 3 for p in runs[m].get(q, [])) for q in scored]
             for m in runs}
    print(f"Shopping queries ({len(scored)} scored): nDCG@10 and exact in top 10, "
          "unjudged products counted as not relevant")
    for m in sorted(runs, key=lambda m: -st.fmean(ndcg[m])):
        print(f"  {m:20s} {st.fmean(ndcg[m]):.3f} {sum(exact[m]):4d}")
    for a, b in PAIRS:
        print(f"  {a} vs {b}: nDCG@10 {boot([x - y for x, y in zip(ndcg[a], ndcg[b])])}; "
              f"exact {boot([x - y for x, y in zip(exact[a], exact[b])])}")
    return ms


def part_numbers(conn: psycopg.Connection) -> list[float]:
    rows = conn.execute("SELECT n, query_text, embedding::text FROM identifier_queries").fetchall()
    relevant = {}
    for n, pid in conn.execute("SELECT n, product_id FROM identifier_relevant"):
        relevant.setdefault(n, set()).add(pid)
    ranked, ms = rerank_lists(conn, rows)
    print("Part numbers (200): ranked first, in top 10, MRR@10")
    for kind in ("hybrid", "vector"):
        firsts = []
        for n, *_ in rows:
            hits = [r for r, pid in enumerate(ranked[(n, kind)][:10], 1) if pid in relevant[n]]
            firsts.append(hits[0] if hits else None)
        print(f"  {kind + ' + rerank':20s} {100 * sum(f == 1 for f in firsts) / len(firsts):5.1f}% "
              f"{100 * sum(f is not None for f in firsts) / len(firsts):5.1f}% "
              f"{st.fmean(1 / f if f else 0 for f in firsts):.3f}")
    return ms


def main() -> None:
    parser = argparse.ArgumentParser(description="Evaluate reranking and reproduce Figure 3.")
    parser.add_argument("--example-only", action="store_true",
                        help="Run just the monitor example without writing evaluation results.")
    args = parser.parse_args()
    with psycopg.connect() as conn:
        monitor_example(conn)
        if args.example_only:
            return
        ms = sorted(shopping(conn) + part_numbers(conn))
    print(f"Rerank calls ({len(ms)} of {CANDIDATES} documents): p50 {ms[len(ms) // 2]:.0f} ms, "
          f"p95 {ms[int(len(ms) * 0.95)]:.0f} ms (client-side)")


if __name__ == "__main__":
    main()
