# Hybrid search with BM25 and pgvector in Amazon Aurora PostgreSQL

Companion code for the AWS Database Blog post
[Hybrid search with BM25 and pgvector in Amazon Aurora PostgreSQL](https://aws.amazon.com/blogs/database/)
*[link pending]*.

Build keyword, semantic and hybrid search over 553,911 real product listings in Amazon Aurora
PostgreSQL 19 (preview), measure them on 141 judged shopping queries, and give an AI agent the
result as a tool:

| | What you build |
|---|---|
| **Keyword** | BM25 ranking with the [pg_textsearch](https://github.com/timescale/pg_textsearch) index, compared with built-in full-text search |
| **Semantic** | Cosine search with a [pgvector](https://github.com/pgvector/pgvector) HNSW index over stored Cohere Embed v4 vectors |
| **Hybrid** | `hybrid_search()`: one SQL function that fuses both lists with Reciprocal Rank Fusion, with tunable weights |
| **Reranked** | The fused top 50 reordered by Cohere Rerank 3.5 on Amazon Bedrock |
| **Measured** | Quality on 141 judged shopping queries and 200 part numbers, p50/p95 latency, and throughput at 1, 8 and 32 concurrent clients |
| **Agent-ready** | A Strands agent on Amazon Bedrock AgentCore Runtime whose `search_products` tool, behind AgentCore Gateway, embeds the query, calls `hybrid_search()` and reranks; any MCP client can use the tool too |

## Architecture

![Architecture: psql and an AgentCore agent both reach hybrid_search() in Aurora PostgreSQL; the agent calls a search_products tool through AgentCore Gateway, whose Lambda embeds the query with Cohere Embed v4 on Amazon Bedrock](docs/architecture.svg)

Rows, embeddings, both indexes and the fusion logic live in one database. There is no second
search system to load, sync or secure.

## Repository layout

```text
.
├── README.md                 You are here
├── AGENTS.md                 Instructions for coding agents (CLAUDE.md imports it)
├── docs/architecture.svg     The diagram above
├── infra/
│   ├── network.yaml          VPC, private subnets, VPC endpoints, access host
│   └── agent.yaml            Lambda tool, AgentCore Gateway and Runtime
├── sql/                      The walkthrough: run in order with psql, one file per step
│   ├── 01_extensions.sql     Step 1   Confirm the preload; create pg_textsearch and vector
│   ├── 02_load.sql           Step 2   Load the catalog, embeddings and judged queries
│   ├── 03_bm25.sql           Step 3   GIN and BM25 indexes; keyword search three ways
│   ├── 04_vector.sql         Step 4   HNSW index; semantic search
│   ├── 05_hybrid_search.sql  Step 5   hybrid_search(): BM25 + vector with RRF
│   ├── 06_evaluate.sql       Step 6   Top-50 runs for five methods; scoreboard
│   ├── 07_latency.sql        Step 6   Server-side p50/p95 latency per method
│   ├── 08_identifiers.sql    Step 6   Part-number test: 200 model numbers, searched exactly
│   ├── 09_search_role.sql    Step 7   Read-only role for the search tool (IAM sign-in)
│   └── 99_cleanup.sql                 Drop everything the walkthrough created
├── bench/                    Step 6   Concurrency with pgbench: run.sh, setup.sql, scripts
├── evaluation/               Step 6   Paired comparisons (analyze.py) and reranking (rerank.py)
├── agent/                    Step 7   Lambda tool, Strands agent, MCP client setup
└── data/                              Load files (downloaded) and their checksums
```

## Prerequisites

- An AWS account with access to the Aurora PostgreSQL 19 preview in the Amazon RDS Database
  Preview Environment, US East (Ohio).
- AWS CLI v2 and the Session Manager plugin.
- For Step 7: Amazon Bedrock model access to Cohere Embed v4 and a tool-capable Claude model,
  plus `uv` for packaging. See [agent/README.md](agent/README.md).

The access host provides psql and pgbench, so you don't need a local PostgreSQL client.

## Quickstart

### 1. Stage the repository and data in S3

The access host has no internet access, so it reads everything from an S3 bucket in your account.
From your machine, with the load files and the RDS CA bundle in `data/` (see
[data/README.md](data/README.md)):

```bash
BUCKET=<your-bucket-name>
aws s3 mb "s3://$BUCKET" --region us-east-2
curl -fsSo data/global-bundle.pem https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
aws s3 sync . "s3://$BUCKET/repo/" --exclude ".git/*"
```

### 2. Deploy the network

```bash
aws cloudformation deploy --region us-east-2 \
  --stack-name hybrid-search-network \
  --template-file infra/network.yaml \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides DataBucketName="$BUCKET" ClusterIdentifier=apg19-hybrid-search \
    AvailabilityZoneA=us-east-2a AvailabilityZoneB=us-east-2b
```

The stack creates a VPC with two private subnets and no internet gateway, VPC endpoints for
Session Manager, Secrets Manager and S3, and an access host with psql and pgbench. The host can
read only the master user secret of the cluster that `ClusterIdentifier` names. Its outputs
include `SubnetIds`, `DbSecurityGroupId`, `HostInstanceId` and `CreateDbSubnetGroupCommand`.

### 3. Create the cluster with pg_textsearch preloaded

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
authentication is for Step 6: the agent's search tool signs in with a short-lived token instead
of a password.

### 4. Connect from the access host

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

### 5. Run the walkthrough

From the repository root:

```bash
for f in sql/0[1-6]_*.sql; do psql -X -v ON_ERROR_STOP=1 -f "$f" || break; done
psql -X -v reps=3 -f sql/07_latency.sql
psql -X -v ON_ERROR_STOP=1 -f sql/08_identifiers.sql
bash bench/run.sh
```

| Script | What it prints | Time on db.r8g.2xlarge |
|---|---|---|
| `01_extensions.sql` | Engine and extension versions | Seconds |
| `02_load.sql` | Row counts and an integrity check | About 10 minutes |
| `03_bm25.sql` | Index builds and sizes; three keyword searches with plans | About 2 minutes |
| `04_vector.sql` | HNSW build time and size; a semantic search | About 2 minutes |
| `05_hybrid_search.sql` | A fused result list with each row's keyword and semantic rank | Seconds |
| `06_evaluate.sql` | The scoreboard for five methods | About 3 minutes |
| `07_latency.sql` | p50 and p95 latency per method | About 10 minutes |
| `08_identifiers.sql` | How often each method ranks a part number first | About 1 minute |
| `bench/run.sh` | Throughput and latency at 1, 8 and 32 clients | About 10 minutes |

For paired comparisons with confidence intervals, a breakdown by query type, and the effect of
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
Run `rerank.py` with `AWS_REGION` set to a Region that has the model.

### 6. Give an agent the search tool

On the access host, create the read-only role the tool signs in as. It can run
`hybrid_search()` and read `products`, no other walkthrough table, and it can't write. It has no
password:

```bash
psql -X -v ON_ERROR_STOP=1 -f sql/09_search_role.sql
```

Then, from your machine:

```bash
cd agent && ./build.sh && ./deploy.sh
./invoke.sh "Find the ViewSonic VG2756-4K and two alternatives with USB-C charging"
```

The tool is an AWS Lambda function that signs in as `search_tool` with an IAM authentication
token and makes three calls: it embeds the query with Cohere Embed
v4, calls `hybrid_search()` for 50 candidates, and reranks them with Cohere Rerank 3.5. In a Region
without the rerank model, deploy with `RERANK_MODEL_ID=""` to skip that call.

[agent/README.md](agent/README.md) lists the settings these scripts read, how to connect Claude
Code, Kiro or another MCP client to the Gateway, and how to check the template.

## Use `hybrid_search()`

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
every result came from. The function reads 100 candidates from each index and keeps the best 50
after breaking ties by `product_id`, so tied scores never depend on physical row order. HNSW
search is approximate: a rebuilt index can return slightly different neighbors.

## Results

The post reports the measured scoreboard, latency and concurrency, together with the engine and
extension versions they ran on. Every script prints its own results, so you can compare your run
with the post. *[Preview-environment numbers pending.]*

## Clean up

```bash
psql -X -f sql/99_cleanup.sql
aws cloudformation delete-stack --region us-east-2 --stack-name hybrid-search-agent
aws cloudformation wait stack-delete-complete --region us-east-2 --stack-name hybrid-search-agent
rds delete-db-instance --db-instance-identifier apg19-hybrid-search-1
rds wait db-instance-deleted --db-instance-identifier apg19-hybrid-search-1
rds delete-db-cluster --db-cluster-identifier apg19-hybrid-search --skip-final-snapshot
rds wait db-cluster-deleted --db-cluster-identifier apg19-hybrid-search
rds delete-db-subnet-group --db-subnet-group-name hybrid-search-network
rds delete-db-parameter-group --db-parameter-group-name apg19-hybrid-search
aws cloudformation delete-stack --region us-east-2 --stack-name hybrid-search-network
aws s3 rb "s3://$BUCKET" --force
```

The Database Preview Environment also deletes instances, clusters and their snapshots 60 days
after creation.

## Cost

You pay for the resources while they run. The db.r8g.2xlarge writer is the largest item,
followed by the VPC interface endpoints and the access host. The Lambda, Gateway, Runtime and
Bedrock calls are charged per use. Delete the resources when you finish.

## Security

See [CONTRIBUTING](CONTRIBUTING.md#security-issue-notifications) for more information.

## License

This library is licensed under the MIT-0 License. See the [LICENSE](LICENSE) file. The sample
data keeps the licenses and attribution in [data/README.md](data/README.md).
