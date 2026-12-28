# AGENTS.md

Guidance for coding agents (and people) working in this repository. It is the single source of
instructions; `CLAUDE.md` only imports it.

## What this is

The companion code for the AWS Database Blog post *Hybrid search with BM25 and pgvector in
Amazon Aurora PostgreSQL*. Readers run it on Aurora PostgreSQL 19 (preview) to build BM25 search
(pg_textsearch), semantic search (pgvector HNSW) and a hybrid of both with Reciprocal Rank
Fusion, measure them, and expose the hybrid search to an agent through AgentCore Gateway.

## Layout and run order

- `sql/01_*.sql` to `sql/08_*.sql`: the walkthrough, one file per step of the post, run in
  order with psql from the repository root. `sql/09_search_role.sql` creates the read-only role
  the agent's search tool signs in as (Step 7). `sql/04a_example_query.sql` holds the example search for
  Steps 4 and 5, and `sql/04_vector.sql` loads it. `sql/99_cleanup.sql` removes everything.
- `bench/`: pgbench concurrency runs (`bench/run.sh`), after `sql/06`.
- `evaluation/analyze.py`: paired comparisons over the `runs` table that `sql/06` writes.
- `evaluation/rerank.py`: reranks with Cohere Rerank 3.5 on Amazon Bedrock and scores the effect.
- `infra/`: CloudFormation for the network (`network.yaml`) and the agent stack (`agent.yaml`).
- `agent/`: the Lambda tool behind AgentCore Gateway and the Strands agent.
- `data/`: load files are downloaded, never committed; only `README.md` and `MANIFEST.json`.

## Invariants

- **The post quotes these files.** SQL shown in the post must match `sql/` exactly. Change a
  query here and in the post together, then re-run the affected steps and refresh the outputs.
- **Every number in the post has a script.** `docs/reproduce.md` maps each one to the command that
  prints it. Add a row when you add a claim, and don't publish a number that no script prints.
- **psql only for the walkthrough.** Steps 1-6 use psql, pgbench and the AWS CLI. Python is
  limited to `evaluation/` and `agent/`.
- **Deterministic cutoffs.** Every top-k list reads 100 candidates and keeps 50 after breaking
  ties by `product_id`. BM25 scores tie often in this catalog (duplicate listings), and a plain
  `LIMIT 50` makes results depend on physical row order.
- **Method keys** are `fts_match_any`, `fts_match_all`, `bm25`, `vector` and `hybrid_rrf`.
  In prose, the built-in modes are "match any word (OR)" and "match all words (AND)".
- **Scoring** is condensed nDCG@10 over judged products with ESCI gains 1.0/0.1/0.01/0.
  Unjudged products are unknown, not irrelevant.

## Versions

Pin everything that ships, and record what actually ran next to every result: `SELECT
version(), aurora_version()`, extension versions from `pg_extension`, instance class.

| Component | Version |
|---|---|
| Aurora PostgreSQL | 19.0 (preview; `aurora_version()` 19.0.2), parameter group family `aurora-postgresql19` |
| pg_textsearch | 1.4.0 |
| pgvector | 0.8.6 |
| Embedding model | Cohere Embed v4, `us.cohere.embed-v4:0`, 1,024 dimensions |
| Rerank model | Cohere Rerank 3.5, `cohere.rerank-v3-5:0` (not in us-east-2; optional there) |
| Agent model | `us.anthropic.claude-sonnet-5-5` (`ChatModelId` in `infra/agent.yaml`) |
| Python | 3.13 for the Lambda function and the Runtime; 3.12 to 3.14 for `evaluation/` |
| Python dependencies | Hash-pinned: `evaluation/requirements.txt`, `agent/lambda/requirements.lock`, `agent/runtime/requirements.lock`; install with `--require-hashes` |
| boto3 | 1.43.51 in `evaluation/` and the Lambda; 1.44.11 in the Runtime, because bedrock-agentcore 1.24.0 requires boto3>=1.43.72 |
| Client host | Amazon Linux 2023 2023.12.20261120.0 arm64 (AMI per Region in `infra/network.yaml`), postgresql18 18.7 |

No preview, release-candidate or `latest` versions of tools or packages, and no unpinned
installs. Regenerate pinned files with the command recorded in their header (uv 0.11.21, as
`agent/build.sh` checks). One named exception: strands-agents brings in OpenTelemetry contrib
packages, which exist only as 0.NNbN pre-releases. The Runtime lock holds them at the exact
version its stable `opentelemetry-sdk` pins, and `agent/tests/test_pins.py` fails on anything
else, on a missing hash or on any other pre-release.

## Safety

- `sql/02_load.sql` and `sql/99_cleanup.sql` drop tables. Confirm the target database before
  running either.
- Never commit load files, secrets, account IDs, internal URLs or local paths. Connection details
  come from the standard `PG*` environment variables; the master password comes from the
  RDS-managed secret, and the Lambda function signs in as `search_tool` with an IAM token.
- Keep databases private. Reach them through Session Manager on the access host; never make a
  cluster publicly accessible to get around a network control.

## Validation

Before proposing a change:

- `shellcheck bench/run.sh` (and any other shell script)
- `uvx --from cfn-lint==1.60.1 cfn-lint --regions us-east-1 us-east-2 -- infra/*.yaml`
- `python3 -m py_compile evaluation/*.py agent/*.py agent/lambda/*.py agent/runtime/*.py`
- `cd agent && uv run --no-project --with pytest==8.4.2 --with 'psycopg[binary]==3.3.4' --with boto3==1.43.51 pytest -q tests`
- Re-run the SQL steps you touched on a test cluster and compare the outputs with the post
