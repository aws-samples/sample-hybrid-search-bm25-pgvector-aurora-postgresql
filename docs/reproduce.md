# Reproduce the post

Every number in the blog post comes from a script in this repository. Use this page to find which one
and how closely your result should match. Run the [walkthrough](../README.md#walkthrough) first.

**How closely should it match?**

- **Exact.** The same data and versions give the same result.
- **Close.** The result uses the HNSW index, which is approximate. Each index build can differ, so the
  leading results should hold, while lower ranks can move by a few places and averages can change
  slightly.
- **Varies.** The result depends on your hardware, load or network, or on a language model.

Reference environment: Aurora PostgreSQL 19.0.2 (preview), pg_textsearch 1.4.0, pgvector 0.8.6, a
db.r8g.2xlarge writer and a c7g.2xlarge client.

## Step 1: Create the cluster

| # | In the post | Run | Match |
|---|---|---|---|
| 1.1 | Engine and extension versions | `sql/01_extensions.sql` | Exact on the same preview release |

## Step 2: Load the catalog

| # | In the post | Run | Match |
|---|---|---|---|
| 2.1 | 553,911 products and 539 judgments | `sql/02_load.sql` | Exact |

## Step 3: Keyword search

| # | In the post | Run | Match |
|---|---|---|---|
| 3.1 | "VG2756-4K monitor" matches 55,422 listings, and a Sony TV ranks first | `sql/03_bm25.sql` | Exact |
| 3.2 | The Sony listing repeats "4K" 107 times | `sql/03_bm25.sql` | Exact |
| 3.3 | BM25 ranks the ViewSonic first, with a score of 54.7132 | `sql/03_bm25.sql` | Exact |
| 3.4 | For the MacBook Pro question, matching all words finds nothing, and matching any word ranks a charger first | `sql/03_bm25.sql` | Exact |

## Step 4: Semantic search

| # | In the post | Run | Match |
|---|---|---|---|
| 4.1 | The HNSW index is 4,325 MB | `sql/04_vector.sql` | Close |
| 4.2 | The Dell P2721Q, Dell U2720Q and INNOCN lead, and a 1440p display is fourth | `sql/04_vector.sql` | Close. Exact search gives the same first four |

## Step 5: Hybrid search

| # | In the post | Run | Match |
|---|---|---|---|
| 5.1 | The ViewSonic is 3rd and 12th, and first after fusion with 0.02976 | `sql/05_hybrid_search.sql` | Close. Exact search gives the same ranks and score |
| 5.2 | The ranked lists in Figure 2 | `sql/05_hybrid_search.sql` | BM25 list: exact. Others: close |
| 5.3 | Listings that state 90W or 65W charging | `sql/05_hybrid_search.sql` | Exact |

## Step 6: Quality, part numbers and latency

| # | In the post | Run | Match |
|---|---|---|---|
| 6.1 | 302 judged products, 141 queries, one without a positive label | `sql/06_evaluate.sql` | Exact |
| 6.2 | nDCG and exact-match counts by method | `sql/06_evaluate.sql` | Keyword methods: exact. Semantic and hybrid: close |
| 6.3 | p50 and p95 latency by method | `sql/07_latency.sql` | Varies |
| 6.4 | Part-number table | `sql/08_identifiers.sql` | Keyword methods: exact. Semantic and hybrid: close |
| 6.5 | E523163: semantic search returns a laptop battery first and misses the Elo touchmonitor | `sql/08_identifiers.sql` | Close. Exact search returns the battery first and the Elo 489th |
| 6.6 | Throughput at 1, 8 and 32 clients | `bench/run.sh` | Varies. Use a c7g.2xlarge client to compare |
| 6.7 | Confidence intervals, wins and losses, and 124 descriptive queries | `evaluation/analyze.py` | BM25 against full-text: exact. Others: close |
| 6.8 | Effect of reranking on both query sets | `evaluation/rerank.py` | Close |
| 6.9 | Figure 3, where the Dell U2720QM moves from 30th to first | `evaluation/rerank.py --example-only` | Close. Exact search puts it 31st before reranking |

## Step 7: Agent

| # | In the post | Run | Match |
|---|---|---|---|
| 7.1 | The search tool's role can't update products | `sql/09_search_role.sql` | Exact |
| 7.2 | The agent's tool calls, weights and answer, and Figure 4 | `agent/invoke.sh` | Varies. The model chooses the queries, weights and wording |
