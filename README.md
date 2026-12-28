# Hybrid search with BM25 and pgvector in Aurora PostgreSQL

[![License: MIT-0](https://img.shields.io/badge/License-MIT--0-blue.svg)](LICENSE)

Build keyword, semantic and hybrid search over 553,911 product listings in Amazon Aurora
PostgreSQL 19, measure each method, and give an AI agent the result as a tool. This is the
companion code for the AWS Database Blog post *Hybrid search with BM25 and pgvector in Aurora
PostgreSQL*.

> [!IMPORTANT]
> Aurora PostgreSQL 19 is in preview. Run this sample in the Amazon RDS Database Preview
> Environment, for testing only. It creates resources that cost money, so
> [clean up](#clean-up) when you finish.

**Contents:** [Features](#features) · [Architecture](#architecture) ·
[Prerequisites](#prerequisites) · [Walkthrough](#walkthrough) · [Results](#results) ·
[Using `hybrid_search()`](#using-hybrid_search) · [Repository layout](#repository-layout) ·
[Clean up](#clean-up) · [Cost](#cost) · [Security](#security)

## Features

| | What you build |
|---|---|
| **Keyword search** | BM25 ranking with the [pg_textsearch](https://github.com/timescale/pg_textsearch) index, compared with built-in full-text search |
| **Semantic search** | Cosine search with a [pgvector](https://github.com/pgvector/pgvector) HNSW index over stored Cohere Embed v4 vectors |
| **Hybrid search** | `hybrid_search()`, one SQL function that fuses both lists with Reciprocal Rank Fusion (RRF) and adjustable weights |
| **Reranking** | Optional reordering of the fused top 50 with Cohere Rerank 3.5 on Amazon Bedrock |
| **Evaluation** | Quality on 141 judged shopping queries and 200 part numbers, latency, and throughput at 1, 8 and 32 clients |
| **Agent tool** | A Strands agent on Amazon Bedrock AgentCore Runtime that calls `search_products` through AgentCore Gateway. Other MCP clients can use the same tool |

## Architecture

![Two paths reach hybrid_search() in Aurora PostgreSQL 19. Direct SQL goes through Session Manager and an EC2 host. Agents go through AgentCore Gateway and an AWS Lambda function, which embeds the query with Cohere Embed v4 on Amazon Bedrock. The host, Lambda and Aurora are inside one VPC.](docs/architecture.svg)

- **Direct SQL.** You run psql on a private EC2 host through Session Manager. Query embeddings are
  stored in the sample data, so these searches call no model.
- **Agent access.** (01) The agent or an MCP client calls the Gateway. (02) The Gateway invokes a
  Lambda function, which (03) embeds the query, (04) calls `hybrid_search()`, and (05) optionally
  reranks the results.

Listings, embeddings, both indexes and the fusion logic live in one database, so there is no
separate search system to load or keep in sync.

## Prerequisites

- An AWS account with access to the Amazon RDS Database Preview Environment in US East (Ohio).
- The sample data files. See [data/README.md](data/README.md).
- AWS CLI v2 and the Session Manager plugin.
- For Step 7: Amazon Bedrock access to Cohere Embed v4 and Claude, `uv 0.11.21`, `zip`,
  and permission to create IAM roles. See [agent/README.md](agent/README.md).

The access host provides psql and pgbench, so you don't need a local PostgreSQL client.

## Walkthrough

Complete [Before you start](#before-you-start), then follow Steps 1 to 7. They match the steps in the
blog post, and each script's number matches the order you run it in. To check a specific number
from the post, see [Reproduce the post](docs/reproduce.md).

### Before you start

**A. Stage the files in Amazon S3.** The access host has no internet access, so it reads everything from an S3 bucket in your account.
From your machine, with the load files and the RDS CA bundle in `data/` (see
[data/README.md](data/README.md)):

```bash
BUCKET=<your-bucket-name>
aws s3 mb "s3://$BUCKET" --region us-east-2
curl -fsSo data/global-bundle.pem https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
# Start from a clean checkout. Upload only the walkthrough files to a dedicated bucket.
aws s3 sync sql/ "s3://$BUCKET/repo/sql/"
aws s3 sync bench/ "s3://$BUCKET/repo/bench/" --exclude "results/*"
aws s3 sync data/ "s3://$BUCKET/repo/data/" --exclude "*" --include "*.copy" \
  --include "stage_embedding.bin" --include "global-bundle.pem" --include "MANIFEST.json"
```

**B. Deploy the network.**

```bash
aws cloudformation deploy --region us-east-2 \
  --stack-name hybrid-search-network \
  --template-file infra/network.yaml \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides DataBucketName="$BUCKET" DatabaseEnvironment=preview \
    ClusterIdentifier=apg19-hybrid-search AvailabilityZoneA=us-east-2a AvailabilityZoneB=us-east-2b
```

Preview clusters name their managed secret differently from standard ones, and
`DatabaseEnvironment` tells the host policy which to allow. Use `standard` for a cluster outside
the preview environment.

The stack creates a VPC with two private subnets and no internet gateway, VPC endpoints for
Session Manager, Secrets Manager and S3, and an access host with psql and pgbench. The host can
read only the master user secret of the cluster that `ClusterIdentifier` names. Its outputs
include `SubnetIds`, `DbSecurityGroupId`, `HostInstanceId` and `CreateDbSubnetGroupCommand`.

### Step 1: Create the cluster with pg_textsearch preloaded

CloudFormation can't create resources in the Database Preview Environment, so create the cluster
with the AWS CLI. pg_textsearch loads at server start through `shared_preload_libraries`, a
static parameter, so put it in a custom DB parameter group and attach that group when you create
the writer. The instance then starts with the library loaded, and no reboot is needed.

```bash
rds() {  # the RDS API of the Database Preview Environment, US East (Ohio)
  aws rds --region us-east-2 \
    --endpoint-url https://rds-preview.us-east-2.amazonaws.com "$@"
}

# A custom DB parameter group: keep the family's default libraries and append pg_textsearch
rds create-db-parameter-group \
  --db-parameter-group-name apg19-hybrid-search \
  --db-parameter-group-family aurora-postgresql19 \
  --description "Aurora PostgreSQL 19 with pg_textsearch preloaded"
LIBS=$(rds describe-engine-default-parameters --db-parameter-group-family aurora-postgresql19 \
  --query "EngineDefaults.Parameters[?ParameterName=='shared_preload_libraries'].ParameterValue" \
  --output text)
echo "$LIBS"    # pg_stat_statements on the 19.0 preview
PRELOAD="ParameterName=shared_preload_libraries,ParameterValue='$LIBS,pg_textsearch'"
rds modify-db-parameter-group --db-parameter-group-name apg19-hybrid-search \
  --parameters "$PRELOAD,ApplyMethod=pending-reboot"

# The cluster, in the network stack's private subnets. First run the stack's
# CreateDbSubnetGroupCommand output; it creates a subnet group named hybrid-search-network.
rds create-db-cluster --db-cluster-identifier apg19-hybrid-search \
  --engine aurora-postgresql --engine-version 19.0 \
  --master-username postgres --manage-master-user-password \
  --enable-iam-database-authentication \
  --db-subnet-group-name hybrid-search-network \
  --vpc-security-group-ids <DbSecurityGroupId> \
  --storage-encrypted

# A writer that starts with the parameter group
rds create-db-instance --db-instance-identifier apg19-hybrid-search-1 \
  --db-cluster-identifier apg19-hybrid-search \
  --engine aurora-postgresql --db-instance-class db.r8g.2xlarge \
  --db-parameter-group-name apg19-hybrid-search --no-publicly-accessible \
  --no-auto-minor-version-upgrade
rds wait db-instance-available --db-instance-identifier apg19-hybrid-search-1
```

If `echo "$LIBS"` prints `None` or nothing, set `ParameterValue=pg_textsearch` instead. To add
pg_textsearch to an existing cluster, attach the parameter group with `modify-db-instance
--db-parameter-group-name`, then reboot each instance that serves search. IAM database
authentication is for Step 7: the agent's search tool signs in with a short-lived token instead
of a password.

Connect to the access host:

```bash
aws ssm start-session --region us-east-2 --target <HostInstanceId>
```

On the host, copy the repository and data from the bucket, then point psql at the cluster. The
password stays in the RDS-managed secret:

```bash
aws s3 sync "s3://<your-bucket-name>/repo/" ~/hybrid-search && cd ~/hybrid-search
jq -r '.ca_bundle | "\(.sha256)  data/global-bundle.pem"' data/MANIFEST.json | sha256sum -c -
export PGHOST=<cluster endpoint> PGUSER=postgres PGDATABASE=postgres
export PGSSLMODE=verify-full PGSSLROOTCERT="$PWD/data/global-bundle.pem"
export PGPASSWORD="$(aws secretsmanager get-secret-value --region us-east-2 \
  --secret-id <MasterUserSecret ARN> --query SecretString --output text | jq -r .password)"
```

Then create the extensions. Run this and every later `psql` command on the access host, from
`~/hybrid-search`:

```bash
psql -X -v ON_ERROR_STOP=1 -f sql/01_extensions.sql
```

You should see `pg_textsearch` in `shared_preload_libraries`, and both extensions listed with their
versions.

### Step 2: Load the product catalog

> [!WARNING]
> This script drops and recreates the walkthrough tables. Use a dedicated test database.

```bash
psql -X -v ON_ERROR_STOP=1 -f sql/02_load.sql
```

You should see 553,911 products, 141 queries and 539 judgments. The load takes about 4 minutes.

### Step 3: Keyword search with BM25

```bash
psql -X -v ON_ERROR_STOP=1 -f sql/03_bm25.sql
```

The script builds the GIN and BM25 indexes in about 2 minutes, then compares three kinds of keyword
search. BM25 ranks the ViewSonic VG2756-4K first.

### Step 4: Semantic search with pgvector

```bash
psql -X -v ON_ERROR_STOP=1 -f sql/04_vector.sql
```

The script builds the HNSW index in about 2 minutes. It then loads the example search from
`sql/04a_example_query.sql` and prints the 10 nearest products.

### Step 5: Hybrid search in one SQL function

```bash
psql -X -v ON_ERROR_STOP=1 -f sql/05_hybrid_search.sql
```

You should see the ViewSonic VG2756-4K first, followed by the two ranked lists that Figure 2 draws.

### Step 6: Measure quality, identifiers, and latency

```bash
psql -X -v ON_ERROR_STOP=1 -f sql/06_evaluate.sql           # quality, about 3 minutes
psql -X -v ON_ERROR_STOP=1 -v reps=3 -f sql/07_latency.sql  # latency, about 10 minutes
psql -X -v ON_ERROR_STOP=1 -f sql/08_identifiers.sql        # part numbers, seconds
bash bench/run.sh                                           # throughput, about 9 minutes
```

**Confidence intervals and reranking.** For paired comparisons with confidence intervals, a breakdown by query type, and the effect of
reranking (which calls Cohere Rerank 3.5 on Amazon Bedrock), run Python on your own machine. The
access host has no internet access, so forward a local port to the cluster through it first:

```bash
aws ssm start-session --region us-east-2 --target <HostInstanceId> \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters "host=<cluster endpoint>,portNumber=5432,localPortNumber=15432"
# in another terminal: keep the real hostname for TLS and send TCP to the tunnel
export PGHOST=<cluster endpoint> PGHOSTADDR=127.0.0.1 PGPORT=15432 PGUSER=postgres
export PGSSLMODE=verify-full PGSSLROOTCERT="$PWD/data/global-bundle.pem" PGPASSWORD=<from the secret>
```

With Python 3.12, 3.13 or 3.14:

```bash
python3 -m venv .venv && .venv/bin/pip install --require-hashes -r evaluation/requirements.txt
.venv/bin/python evaluation/analyze.py
AWS_REGION=us-east-1 .venv/bin/python evaluation/rerank.py
```

Cohere Rerank 3.5 is not available in Amazon Bedrock in US East (Ohio), the preview's Region.
Run `rerank.py` with `AWS_REGION` set to a Region that has the model. Add `--example-only` to print
just the reranking example from the blog post.

### Step 7: Give an agent the search tool through AgentCore Gateway

On the access host, create the read-only role the tool signs in as. It can run
`hybrid_search()` and read `products`, no other walkthrough table, and it can't write. It has no
password:

```bash
psql -X -v ON_ERROR_STOP=1 -f sql/09_search_role.sql
```

On your machine, follow the [agent deployment instructions](agent/README.md#deploy) to set
the network and cluster variables. Use the preview endpoint to look up the cluster resource ID.
From the repository root, set the Ohio Region and disable reranking before you build.

```bash
export AWS_REGION=us-east-2 STACK_NAME=hybrid-search-agent RERANK_MODEL_ID=""
export ARTIFACT_BUCKET="$BUCKET"
cd agent && ./build.sh && ./deploy.sh
./invoke.sh "Find the ViewSonic VG2756-4K and two alternatives with USB-C charging"
```

The tool is an AWS Lambda function that signs in as `search_tool` with an IAM authentication
token. In Ohio it embeds the query with Cohere Embed v4 and calls `hybrid_search()` for the
requested number of results. In a Region that supports Cohere Rerank 3.5, you can configure
the tool to retrieve 50 candidates and rerank them before returning the requested results.

[agent/README.md](agent/README.md) lists the settings these scripts read, how to connect Claude
Code, Kiro or another MCP client to the Gateway, and how to check the template.

## Results

Measured on 27 December 2026 with Aurora PostgreSQL 19.0.2 (preview), pg_textsearch 1.4.0 and
pgvector 0.8.6 on a db.r8g.2xlarge writer. [Reproduce the post](docs/reproduce.md) shows which script
prints each number and how closely yours should match.

**Shopping queries.** 141 queries, 140 of them scored. Condensed nDCG@10 uses only products that
have a relevance judgment. Latency is server-side for a top-10 search, 423 samples per method, and
excludes network time and embedding.

| Method | Condensed nDCG@10 | Exact matches in top 10 | p50 (ms) | p95 (ms) |
|---|---:|---:|---:|---:|
| Full-text, match any word (OR) | 0.037 | 1 | 520.7 | 3,819.3 |
| Full-text, match all words (AND) | 0.293 | 31 | 4.1 | 111.6 |
| BM25 (pg_textsearch) | 0.295 | 25 | 1.2 | 4.6 |
| Semantic (pgvector HNSW) | 0.392 | 45 | 1.5 | 2.4 |
| Hybrid, equal weights | 0.374 | 42 | 20.5 | 28.2 |

**Part numbers.** 200 model numbers, searched exactly.

| Method | Ranked first | In top 10 | MRR@10 |
|---|---:|---:|---:|
| Full-text, match all words (AND) | 96.5% | 99.0% | 0.975 |
| BM25 (pg_textsearch) | 95.0% | 99.5% | 0.965 |
| Semantic (pgvector HNSW) | 7.5% | 12.0% | 0.093 |
| Hybrid, equal weights | 43.0% | 98.0% | 0.682 |
| Hybrid, keyword weight 2 | 88.5% | 98.5% | 0.917 |
| Hybrid, then Cohere Rerank 3.5 | 96.0% | 99.0% | 0.970 |

Semantic search did best on descriptive shopping queries and worst on part numbers. Hybrid search
handles both, and its weights let you favor one side. BM25 and matching all words were
statistically tied on the shopping queries.

To compare throughput with the blog post, set `HostInstanceType=c7g.2xlarge` when you deploy the
network. The template defaults to a smaller t4g.small host.

## Using `hybrid_search()`

```sql
SELECT product_id, title, keyword_rank, semantic_rank
FROM hybrid_search(
    query_text      => 'VG2756-4K monitor with USB-C charging',
    query_embedding => :'query_vector'::vector,  -- Cohere Embed v4, input_type search_query
    match_count     => 10,                       -- 1 to 50
    keyword_weight  => 1.0,                      -- raise for exact identifiers
    semantic_weight => 1.0,                      -- raise for descriptive requests
    rrf_k           => 60);
```

Each list contributes `weight / (rrf_k + rank)`. `keyword_rank` and `semantic_rank` show where
every result came from. The function reads up to 100 candidates from each index and keeps up to 50
after ordering ties by `product_id`. Ties across the 100-candidate boundary can change which
products qualify. Rebuilding the approximate HNSW index can also change the results.

## Repository layout

| Path | Step | What it contains |
|---|:---:|---|
| `data/` | – | Load files that you download, with their checksums and attribution |
| `infra/network.yaml` | – | VPC, private subnets, VPC endpoints and access host |
| `sql/01_extensions.sql` | 1 | Checks the preload and creates both extensions |
| `sql/02_load.sql` | 2 | Loads the catalog, embeddings and judged queries |
| `sql/03_bm25.sql` | 3 | GIN and BM25 indexes, and keyword search three ways |
| `sql/04_vector.sql` | 4 | HNSW index and semantic search |
| `sql/04a_example_query.sql` | 4 | The example search and its embedding, loaded by `04_vector.sql` |
| `sql/05_hybrid_search.sql` | 5 | `hybrid_search()`, which fuses both lists with RRF |
| `sql/06_evaluate.sql` | 6 | Quality of five methods on 141 judged queries |
| `sql/07_latency.sql` | 6 | Server-side p50 and p95 latency |
| `sql/08_identifiers.sql` | 6 | Search quality on 200 part numbers |
| `bench/` | 6 | Throughput with pgbench at 1, 8 and 32 clients |
| `evaluation/` | 6 | Confidence intervals (`analyze.py`) and reranking (`rerank.py`) |
| `sql/09_search_role.sql` | 7 | Read-only role for the search tool |
| `infra/agent.yaml` | 7 | Lambda tool, AgentCore Gateway and Runtime |
| `agent/` | 7 | Lambda and agent code, deployment scripts and MCP client setup |
| `sql/99_cleanup.sql` | – | Drops everything the walkthrough created in the database |
| `docs/` | – | Architecture diagram, and where each number in the post comes from |

## Clean up

Only remove resources that you created for this walkthrough. The SQL script drops the
walkthrough objects and both extensions. The cluster command skips the final snapshot,
and the bucket command deletes everything in the dedicated bucket.

On the access host, run this from the walkthrough root in the test database.

```bash
psql -X -v ON_ERROR_STOP=1 -f sql/99_cleanup.sql
```

On your machine, use the preview `rds` function and the dedicated `BUCKET` from setup.
Skip the first two commands if you skipped the agent.

```bash
aws cloudformation delete-stack --region us-east-2 --stack-name hybrid-search-agent
aws cloudformation wait stack-delete-complete --region us-east-2 --stack-name hybrid-search-agent
rds delete-db-instance --db-instance-identifier apg19-hybrid-search-1
rds wait db-instance-deleted --db-instance-identifier apg19-hybrid-search-1
rds delete-db-cluster --db-cluster-identifier apg19-hybrid-search --skip-final-snapshot
rds wait db-cluster-deleted --db-cluster-identifier apg19-hybrid-search
rds delete-db-subnet-group --db-subnet-group-name hybrid-search-network
rds delete-db-parameter-group --db-parameter-group-name apg19-hybrid-search
aws cloudformation delete-stack --region us-east-2 --stack-name hybrid-search-network
aws cloudformation wait stack-delete-complete --region us-east-2 --stack-name hybrid-search-network
aws s3 rb "s3://${BUCKET:?set the dedicated walkthrough bucket}" --region us-east-2 --force
```

The Database Preview Environment also deletes instances, clusters and their snapshots 60 days
after creation.

## Cost

You pay for the resources while they run. The db.r8g.2xlarge writer is the largest item, followed
by the VPC interface endpoints and the access host. Lambda, AgentCore and Amazon Bedrock are charged
per use.

## Security

- The cluster, the access host and the Lambda function run in private subnets. The network stack
  has no internet gateway, and the host accepts no inbound connections.
- The host can read only the master user secret of the cluster you name.
- The search tool signs in over TLS with a short-lived IAM token, as a role that can read `products`
  and run `hybrid_search()` but can't write.
- AgentCore Gateway accepts only requests signed with AWS Signature Version 4.

This is sample code. Review it against your own security requirements before using any of it in
production. To report a security issue, see
[CONTRIBUTING](CONTRIBUTING.md#security-issue-notifications).

## Contributing

See [CONTRIBUTING](CONTRIBUTING.md) for how to report issues and send pull requests.

## License

This library is licensed under the MIT-0 License. See the [LICENSE](LICENSE) file. The sample data
keeps the licenses and attribution in [data/README.md](data/README.md).
