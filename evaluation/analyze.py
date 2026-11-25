"""Paired comparison of the scoreboard runs: per-query condensed nDCG@10, bootstrap CIs, segments.

Reads `runs`, `judgments`, `queries` and `stage_judgment` from the PG* environment, after
sql/06_evaluate.sql. Scoring matches its scoreboard: condensed nDCG@10 over judged products only,
with ESCI gains E1/S0.1/C0.01.

Query types follow the post's table: an identifier query contains a model-number-like token
(letters and digits, 4+ characters) and at most two words; a mixed query contains one and three
or more words; a descriptive query contains none.
"""

import math
import random
import re
import statistics as st

import psycopg

GAINS = {3: 1.0, 2: 0.1, 1: 0.01, 0: 0.0}
IDENTIFIER = re.compile(r"\b(?=\w*\d)(?=\w*[a-z])\w{4,}\b")
KEYWORD_PAIRS = [("bm25", "fts_match_any"), ("bm25", "fts_match_all")]
VECTOR_PAIRS = [("vector", "bm25"), ("hybrid_rrf", "vector"), ("hybrid_rrf", "bm25"),
                ("hybrid_rrf", "fts_match_all")]


def load(conn: psycopg.Connection):
    labels, runs = {}, {}
    text = dict(conn.execute("SELECT query_id, query_text FROM queries"))
    for query, product, grade in conn.execute("SELECT query_id, product_id, grade FROM judgments"):
        labels.setdefault(query, {})[product] = GAINS[grade]
    for method, query, product in conn.execute(
            "SELECT method, query_id, product_id FROM runs ORDER BY method, query_id, rank"):
        runs.setdefault(method, {}).setdefault(query, []).append(product)
    category = dict(conn.execute("SELECT DISTINCT query_id, category_key FROM stage_judgment"))
    return labels, text, runs, category


def condensed(labels: dict, order: list) -> float:
    judged = [labels[p] for p in order if p in labels][:10]
    ideal = sorted(labels.values(), reverse=True)[:10]
    best = sum(g / math.log2(i + 2) for i, g in enumerate(ideal))
    return sum(g / math.log2(i + 2) for i, g in enumerate(judged)) / best


def query_type(text: str) -> str:
    if not IDENTIFIER.search(text.lower()):
        return "descriptive"
    return "identifier" if len(text.split()) <= 2 else "mixed"


def compare(name: str, a: str, b: str, queries: list, labels: dict, runs: dict) -> None:
    if not queries:
        return
    d = [condensed(labels[q], runs[a].get(q, [])) - condensed(labels[q], runs[b].get(q, []))
         for q in queries]
    rng = random.Random(11)
    boot = sorted(st.fmean(rng.choices(d, k=len(d))) for _ in range(10000))
    print(f"{name:26s} n={len(d):3d} {a} vs {b}: diff {st.fmean(d):+.3f} "
          f"95% CI [{boot[250]:+.3f}, {boot[9750]:+.3f}] wins/losses/ties "
          f"{sum(x > 0 for x in d)}/{sum(x < 0 for x in d)}/{sum(x == 0 for x in d)}")


def mean_ndcg(method: str, queries: list, labels: dict, runs: dict) -> float:
    return st.fmean(condensed(labels[q], runs[method].get(q, [])) for q in queries)


def keyword_section(scored, labels, text, runs, category) -> None:
    for a, b in KEYWORD_PAIRS:
        compare("all scored queries", a, b, scored, labels, runs)
    longq = [q for q in scored if len(text[q].split()) >= 4]
    compare("queries of 4+ words", "bm25", "fts_match_all", longq, labels, runs)
    compare("queries of <=3 words", "bm25", "fts_match_all",
            [q for q in scored if q not in longq], labels, runs)
    for cat in ("headphones", "monitor"):
        compare(f"category {cat}", "bm25", "fts_match_all",
                [q for q in scored if category.get(q) == cat], labels, runs)
    empty = [q for q in text if not runs["fts_match_all"].get(q)]
    print(f"match all words returns nothing for {len(empty)} of {len(text)} queries: "
          + ", ".join(sorted(text[q] for q in empty)))


def vector_section(scored, labels, text, runs) -> None:
    for a, b in VECTOR_PAIRS:
        compare("all scored queries", a, b, scored, labels, runs)
    types = {kind: [q for q in scored if query_type(text[q]) == kind]
             for kind in ("identifier", "mixed", "descriptive")}
    methods = [m for m in ("fts_match_all", "bm25", "vector", "hybrid_rrf") if m in runs]
    print(f"{'query type':12s} {'n':>4s} " + " ".join(f"{m:>15s}" for m in methods))
    for kind, queries in types.items():
        if queries:
            print(f"{kind:12s} {len(queries):4d} " + " ".join(
                f"{mean_ndcg(m, queries, labels, runs):15.3f}" for m in methods))
    for kind, queries in types.items():
        compare(f"{kind} queries", "hybrid_rrf", "bm25", queries, labels, runs)
        compare(f"{kind} queries", "hybrid_rrf", "vector", queries, labels, runs)
    for kind in ("identifier", "mixed"):
        print(f"{kind} queries: " + "; ".join(sorted(text[q] for q in types[kind])))


def main() -> None:
    with psycopg.connect() as conn:
        labels, text, runs, category = load(conn)
    scored = [q for q in labels if sum(labels[q].values()) > 0]
    for method in sorted(runs):
        print(f"{method:16s} condensed nDCG@10 {mean_ndcg(method, scored, labels, runs):.3f}")
    keyword_section(scored, labels, text, runs, category)
    if "vector" in runs and "hybrid_rrf" in runs:
        vector_section(scored, labels, text, runs)


if __name__ == "__main__":
    main()
