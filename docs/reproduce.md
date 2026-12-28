# Reproduce the post

Use the [walkthrough](../README.md#walkthrough) to reproduce the measurements. The tables
below map the blog's claims to the scripts that print the values or their inputs.

**How closely should it match?**

- **Exact.** Expect the same result on the same versions and data. If a tie crosses a
  candidate cutoff, the products selected from that tie can differ.
- **Close.** HNSW is approximate. Index builds can change order and membership, including
  which 50 products reach the reranker. Compare products by ID and record your own ranks.
- **Varies.** The result depends on your hardware, load or network, or on a language model.

Reference environment: Aurora PostgreSQL 19.0.2 (preview), pg_textsearch 1.4.0, pgvector 0.8.6, a
db.r8g.2xlarge writer and a c7g.2xlarge client in the same Availability Zone, 28 December
2026 (UTC). Steps 4–6 use the stored query vector. Live embeddings can differ slightly.
The agent also chooses its own queries and weights.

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
| 5.2 | Figure 2, USB-C hub 1 → 10 and Dell U2723QE fourth at 0.02675 | `sql/05_hybrid_search.sql` | BM25 list: exact. Others: close |
| 5.3 | Listings that state 90W or 65W charging | `sql/05_hybrid_search.sql` | Exact |

## Step 6: Relevance, part numbers, latency and throughput

| # | In the post | Run | Match |
|---|---|---|---|
| 6.1 | 302 judged products, 141 queries, one without a positive label | `sql/06_evaluate.sql` | Exact |
| 6.2 | nDCG and exact-match counts by method | `sql/06_evaluate.sql` | Keyword methods: exact. Semantic and hybrid: close |
| 6.2a | Matching all words returns nothing for 7 of the 140 scored queries | `evaluation/analyze.py` | Exact. The script lists 8 of all 141, including the query left out of scoring |
| 6.3 | p50 and p95 latency by method | `sql/07_latency.sql` | Varies |
| 6.4 | Part-number table | `sql/08_identifiers.sql` | Keyword methods: exact. Semantic and hybrid: close |
| 6.5 | E523163: semantic search returns a laptop battery first and misses the Elo touchmonitor | `sql/08_identifiers.sql` | Close. Exact search returns the battery first and the Elo 489th |
| 6.6 | Throughput at 1, 8 and 32 clients | `bench/run.sh` | Varies. Use a c7g.2xlarge client to compare |
| 6.7 | Confidence intervals, wins and losses, and 124 descriptive queries | `evaluation/analyze.py` | BM25 against full-text: exact. Others: close |
| 6.8 | Effect of reranking on both query sets | `evaluation/rerank.py` | Close |
| 6.9 | Figure 3, Dell U2720QM 31 → 1 and USB-C hub 10 → 26 | `evaluation/rerank.py --example-only` | Close. The top 50 can change |
| 6.10 | Exact semantic ranks, fused ranks, the Dell quote and 90W mentions | `sql/08a_exact_check.sql` | Exact cosine scan, with the same BM25 input as Step 5 |

For Figure 3 alone, use the Step 6 environment and tunnel on your machine. Run the command
while the database password is still set in the second terminal.

```bash
AWS_REGION=us-east-1 .venv/bin/python evaluation/rerank.py --example-only
```

This uses the first 2,000 characters of each listing and makes one model call outside the
scored evaluation. Compare the product IDs, fused ranks and reranked ranks. Round scores
directly from the printed precision to three decimals. The LG (1524214) and renewed Dell
(1532763) both round to 0.760 in the reference run. Their scores were 0.7604555 and 0.7598145.

For an independent check after the Step 6 benchmarks, run this on the access host.

```bash
psql -X -v ON_ERROR_STOP=1 -f sql/08a_exact_check.sql
```

This read-only control computes cosine distances for all products before sorting. It uses
the same keyword list, equal weights and RRF constant of 60. It does not call the reranker.
In the reference run the ViewSonic ranked 3rd and 12th, then first after fusion. The Dell
U2720QM ranked 31st after fusion. For E523163 the battery ranked first and the Elo ranked
489th by cosine distance. The final query checks the top three listings for 90W and the LG
in fourth place for the same claim.

## Step 7: Agent

| # | In the post | Run | Match |
|---|---|---|---|
| 7.1 | The search tool's role can't update products | `sql/09_search_role.sql` | Exact |
| 7.2 | The agent's tool calls, weights and answer, and Figure 4 | `agent/invoke.sh` | Varies. The model chooses the queries, weights and wording |

The Ohio tool returns product IDs, titles and ranks. Compare its response with the charging
details from Step 5. The agent cannot see the omitted descriptions. Figure 4 shows an
abridged replay, so compare the tool inputs and results before comparing the wording.
