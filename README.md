# Hybrid search with BM25 and pgvector in Aurora PostgreSQL

[![Aurora PostgreSQL 19 preview](https://img.shields.io/badge/Aurora_PostgreSQL-19_preview-4169E1?logo=postgresql&logoColor=white)](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/Aurora.AuroraPostgreSQL.html)
[![pg_textsearch 1.4.0](https://img.shields.io/badge/pg__textsearch-1.4.0_BM25-FF6B00)](https://github.com/timescale/pg_textsearch)
[![pgvector 0.8.6](https://img.shields.io/badge/pgvector-0.8.6_HNSW-4169E1?logo=postgresql&logoColor=white)](https://github.com/pgvector/pgvector)
[![Python 3.12 to 3.14](https://img.shields.io/badge/Python-3.12_to_3.14-3776AB?logo=python&logoColor=white)](https://www.python.org/)
[![License: MIT-0](https://img.shields.io/badge/License-MIT--0-blue)](LICENSE)

[![Amazon Bedrock](https://img.shields.io/badge/Amazon_Bedrock-01A88D)](https://aws.amazon.com/bedrock/)
[![Amazon Bedrock AgentCore](https://img.shields.io/badge/AgentCore-Runtime_and_Gateway-01A88D)](https://aws.amazon.com/bedrock/agentcore/)
[![Strands Agents](https://img.shields.io/badge/Strands_Agents-SDK-5B5B5B)](https://strandsagents.com/)
[![Model Context Protocol](https://img.shields.io/badge/MCP-tool-000000?logo=modelcontextprotocol&logoColor=white)](https://modelcontextprotocol.io/)
[![Cohere Embed v4 and Rerank 3.5](https://img.shields.io/badge/Cohere-Embed_v4_and_Rerank_3.5-39594D)](https://docs.aws.amazon.com/bedrock/latest/userguide/model-parameters-embed-v4.html)
[![AWS Lambda](https://img.shields.io/badge/AWS_Lambda-ED7100)](https://aws.amazon.com/lambda/)
[![AWS CloudFormation](https://img.shields.io/badge/AWS_CloudFormation-E7157B)](https://aws.amazon.com/cloudformation/)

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
- 4 GB of free disk space for the sample data files. See [data/README.md](data/README.md).
- AWS CLI v2, the Session Manager plugin, Bash, curl, gzip, jq, uuidgen and shasum.
- For Step 6 analysis and Step 7 deployment, Python 3.12–3.14 with pip and venv. Reranking
  needs access to Cohere Rerank 3.5 in US East (N. Virginia).
- For Step 7: Amazon Bedrock access to Cohere Embed v4 and Claude, `uv 0.11.21`, `zip`,
  and permission to create IAM roles. See [agent/README.md](agent/README.md).

The access host provides psql and pgbench, so you don't need a local PostgreSQL client.

## Walkthrough

Complete [Before you start](#before-you-start), then follow Steps 1 to 7. They follow the
blog post section by section, and each script's number matches the order you run it in. To check a specific number
from the post, see [Reproduce the post](docs/reproduce.md).

### Before you start

**A. Stage the files in Amazon S3.** The first block downloads the [data files](data/README.md),
about 1.9 GB, and checks them against the manifest. The private access host reads the walkthrough
files from a dedicated S3 bucket.

Use a clean checkout and a test environment. If any of the stack or database names below are
already in use, stop before deploying. Start Bash in the repository root and keep that terminal
open through cleanup. The first block enables exit on error for setup.

```bash
set -eo pipefail
export AWS_REGION=us-east-2 AWS_PAGER=""
bash download.sh https://github.com/aws-samples/sample-hybrid-search-bm25-pgvector-aurora-postgresql/releases/download/data-v1
curl -fsSo data/global-bundle.pem https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
jq -er '.ca_bundle | "\(.sha256)  data/global-bundle.pem"' data/MANIFEST.json | shasum -a 256 -c -
BUCKET="hybrid-search-$(uuidgen | tr '[:upper:]' '[:lower:]')"
aws s3 mb "s3://$BUCKET" --region us-east-2
aws s3 sync sql/ "s3://$BUCKET/repo/sql/" --exclude "*" --include "*.sql"
aws s3 sync bench/ "s3://$BUCKET/repo/bench/" --exclude "*" \
  --include "*.pgbench" --include "run.sh" --include "setup.sql"
for file in stage_product.copy stage_judgment.copy stage_embedding.bin identifier_queries.copy global-bundle.pem MANIFEST.json; do
  aws s3 cp "data/$file" "s3://$BUCKET/repo/data/$file"
done
```

**B. Deploy the network.** For the throughput comparison, append `HostInstanceType=c7g.2xlarge`
to the parameter overrides. The default t4g.small costs less and can limit throughput.

```bash
aws cloudformation deploy --region us-east-2 \
  --stack-name hybrid-search-network \
  --template-file infra/network.yaml \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides DataBucketName="$BUCKET" DatabaseEnvironment=preview \
    ClusterIdentifier=apg19-hybrid-search AvailabilityZoneA=us-east-2a AvailabilityZoneB=us-east-2b

network_value() {
  aws cloudformation describe-stacks --region us-east-2 --stack-name hybrid-search-network \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
}
HOST_ID=$(network_value HostInstanceId)
DB_SECURITY_GROUP_ID=$(network_value DbSecurityGroupId)
SUBNET_IDS=$(network_value SubnetIds)
VPC_ID=$(network_value VpcId)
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
case "$LIBS" in
  None|"") LIBS=pg_textsearch ;;
  *) LIBS="$LIBS,pg_textsearch" ;;
esac
PRELOAD="ParameterName=shared_preload_libraries,ParameterValue='$LIBS'"
rds modify-db-parameter-group --db-parameter-group-name apg19-hybrid-search \
  --parameters "$PRELOAD,ApplyMethod=pending-reboot"

# The subnet group and cluster in the network stack's private subnets
IFS=, read -r subnet_a subnet_b <<< "$SUBNET_IDS"
rds create-db-subnet-group --db-subnet-group-name hybrid-search-network \
  --db-subnet-group-description "Private subnets for the hybrid search walkthrough" \
  --subnet-ids "$subnet_a" "$subnet_b"
rds create-db-cluster --db-cluster-identifier apg19-hybrid-search \
  --engine aurora-postgresql --engine-version 19.0 \
  --master-username postgres --manage-master-user-password \
  --enable-iam-database-authentication \
  --db-subnet-group-name hybrid-search-network \
  --vpc-security-group-ids "$DB_SECURITY_GROUP_ID" \
  --storage-encrypted

# A writer that starts with the parameter group
rds create-db-instance --db-instance-identifier apg19-hybrid-search-1 \
  --db-cluster-identifier apg19-hybrid-search \
  --engine aurora-postgresql --db-instance-class db.r8g.2xlarge \
  --db-parameter-group-name apg19-hybrid-search --no-publicly-accessible \
  --no-auto-minor-version-upgrade
rds wait db-instance-available --db-instance-identifier apg19-hybrid-search-1
cluster_value() {
  rds describe-db-clusters --db-cluster-identifier apg19-hybrid-search \
    --query "DBClusters[0].$1" --output text
}
CLUSTER_ENDPOINT=$(cluster_value Endpoint)
SECRET_ARN=$(cluster_value MasterUserSecret.SecretArn)
DB_CLUSTER_RESOURCE_ID=$(cluster_value DbClusterResourceId)
```

To add pg_textsearch to an existing cluster, attach the parameter group with `modify-db-instance
--db-parameter-group-name`, then reboot each instance that serves search. IAM database
authentication is for Step 7: the agent's search tool signs in with a short-lived token instead
of a password.

Print the three settings for the access host, then start a Session Manager shell. The printed
values identify the bucket, cluster and secret. They contain no password.

```bash
printf 'BUCKET=%q\nPGHOST=%q\nSECRET_ARN=%q\n' "$BUCKET" "$CLUSTER_ENDPOINT" "$SECRET_ARN"
set +e  # Keep this terminal open when a Session Manager connection ends.
aws ssm start-session --region us-east-2 --target "$HOST_ID"
```

On the host, run `exec bash`, paste the three assignment lines, then run the following commands.
Verify the files again before using the RDS-managed password. Use this shell for the SQL steps. If the
session expires, reconnect and repeat this block, including the assignments.

```bash
set -eo pipefail
export AWS_REGION=us-east-2 AWS_PAGER=""
aws s3 sync "s3://${BUCKET:?}/repo/" ~/hybrid-search
cd ~/hybrid-search
jq -er '.files[], .ca_bundle | "\(.sha256)  data/\(.name)"' data/MANIFEST.json | sha256sum -c -
export PGHOST PGUSER=postgres PGDATABASE=postgres
export PGSSLMODE=verify-full PGSSLROOTCERT="$PWD/data/global-bundle.pem"
PGPASSWORD=$(aws secretsmanager get-secret-value --region us-east-2 \
  --secret-id "${SECRET_ARN:?}" --query SecretString --output text | jq -er .password)
export PGPASSWORD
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

### Step 6: Measure relevance, latency, and throughput

```bash
psql -X -v ON_ERROR_STOP=1 -f sql/06_evaluate.sql           # quality, about 3 minutes
psql -X -v ON_ERROR_STOP=1 -v reps=3 -f sql/07_latency.sql  # latency, about 10 minutes
psql -X -v ON_ERROR_STOP=1 -f sql/08_identifiers.sql        # part numbers, seconds
bash bench/run.sh                                           # throughput, about 9 minutes
```

Scripts 06 and 08 may warn that the BM25 IDF cache holds 64 terms. The additional terms are
not cached. Both scripts completed with this warning on the reference run.

For an optional exact cosine search and a check of the charging claims, run
`psql -X -v ON_ERROR_STOP=1 -f sql/08a_exact_check.sql` after the benchmarks. It scans the
catalog twice. See [Reproduce the post](docs/reproduce.md) for the expected ranks.

**Confidence intervals and reranking.** For paired comparisons with confidence intervals, a breakdown by query type, and the effect of
reranking (which calls Cohere Rerank 3.5 on Amazon Bedrock), run Python on your own machine. The
access host has no internet access. Run `exit` on the host to return to your original terminal.
Open a second local Bash terminal in the repository root. Run the first command below in the original
terminal, paste the two printed assignments into the second, and start the tunnel in the original.

```bash
printf 'PGHOST=%q\nSECRET_ARN=%q\n' "$CLUSTER_ENDPOINT" "$SECRET_ARN"
aws ssm start-session --region us-east-2 --target "$HOST_ID" \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters "host=$CLUSTER_ENDPOINT,portNumber=5432,localPortNumber=15432"
```

In the second terminal, keep the real hostname for TLS and send TCP to the tunnel. The full
rerank run sends catalog text to Bedrock and incurs model charges. For just the monitor query,
append `--example-only` to the rerank command.

```bash
set -eo pipefail
python3 -m venv .venv
.venv/bin/pip install --require-hashes -r evaluation/requirements.txt
export PGHOST PGHOSTADDR=127.0.0.1 PGPORT=15432 PGUSER=postgres PGDATABASE=postgres
export PGSSLMODE=verify-full PGSSLROOTCERT="$PWD/data/global-bundle.pem"
PGPASSWORD=$(aws secretsmanager get-secret-value --region us-east-2 \
  --secret-id "${SECRET_ARN:?}" --query SecretString --output text | jq -er .password)
export PGPASSWORD
.venv/bin/python evaluation/analyze.py
AWS_REGION=us-east-1 .venv/bin/python evaluation/rerank.py
unset PGPASSWORD
```

Cohere Rerank 3.5 is not available in Amazon Bedrock in US East (Ohio), the preview's Region.
When the evaluation finishes, stop the tunnel with Ctrl+C in the original terminal.

### Step 7: Give an agent access through AgentCore Gateway

Reconnect to the access host as in Step 1, including the shell settings. Create the tool's
read-only role. It can run `hybrid_search()` and read `products`. It has no password and cannot
write to the walkthrough tables.

```bash
psql -X -v ON_ERROR_STOP=1 -f sql/09_search_role.sql
```

Exit the host shell. In the original local terminal, use the variables from Step 1, the verified
CA bundle and the same dedicated bucket. Run from the repository root. The Ohio deployment
skips reranking. The deployment check needs boto3. Activate the virtual environment from
Step 6 here, even if you created it in another terminal. If you skipped the evaluation, run
the Step 6 `venv` and `pip install` commands first.

```bash
source .venv/bin/activate
export AWS_REGION=us-east-2 STACK_NAME=hybrid-search-agent RERANK_MODEL_ID=""
export ARTIFACT_BUCKET="${BUCKET:?}" CA_BUNDLE="$PWD/data/global-bundle.pem"
export VPC_ID SUBNET_IDS DB_SECURITY_GROUP_ID CLUSTER_ENDPOINT DB_CLUSTER_RESOURCE_ID
cd agent && ./build.sh && ./deploy.sh && \
  ./invoke.sh "Find the ViewSonic VG2756-4K and two alternatives with USB-C charging"
```

The tool is an AWS Lambda function that signs in as `search_tool` with an IAM authentication
token. In Ohio it embeds the query with Cohere Embed v4 and calls `hybrid_search()` for the
requested number of results. In a Region that supports Cohere Rerank 3.5, you can configure
the tool to retrieve 50 candidates and rerank them before returning the requested results.

[agent/README.md](agent/README.md) lists the settings these scripts read, how to connect Claude
Code, Kiro or another MCP client to the Gateway, and how to check the template.

## Results

Measured on 28 December 2026 (UTC) with Aurora PostgreSQL 19.0.2 (preview), pg_textsearch 1.4.0 and
pgvector 0.8.6 on a db.r8g.2xlarge writer. [Reproduce the post](docs/reproduce.md) shows which script
prints each number and how closely yours should match.

**Shopping queries.** 141 queries, 140 of them scored. Condensed nDCG@10 uses only products that
have a relevance judgment. Latency is server-side for a top-10 search, 423 samples per method, and
excludes network time and embedding.

| Method | Condensed nDCG@10 | Exact matches in top 10 | p50 (ms) | p95 (ms) |
|---|---:|---:|---:|---:|
| Full-text, match any word (OR) | 0.037 | 1 | 513.7 | 3,817.2 |
| Full-text, match all words (AND) | 0.293 | 31 | 4.1 | 111.2 |
| BM25 (pg_textsearch) | 0.295 | 25 | 1.2 | 4.6 |
| Semantic (pgvector HNSW) | 0.392 | 45 | 1.5 | 2.2 |
| Hybrid, equal weights | 0.374 | 42 | 20.3 | 28.0 |

**Part numbers.** 200 model numbers, searched exactly.

| Method | Ranked first | In top 10 | MRR@10 |
|---|---:|---:|---:|
| Full-text, match all words (AND) | 96.5% | 99.0% | 0.975 |
| BM25 (pg_textsearch) | 95.0% | 99.5% | 0.965 |
| Semantic (pgvector HNSW) | 8.5% | 12.5% | 0.099 |
| Hybrid, equal weights | 45.5% | 97.0% | 0.695 |
| Hybrid, keyword weight 2 | 88.0% | 98.5% | 0.919 |
| Hybrid, then Cohere Rerank 3.5 | 96.0% | 99.0% | 0.970 |

Semantic search did best on descriptive shopping queries and worst on part numbers. Hybrid search
handles both, and its weights let you favor one side. BM25 and matching all words were
close on the shopping queries. The paired 95% confidence interval for their difference
in condensed nDCG@10 included zero. BM25 beat matching any word on 55 queries, lost on three
and tied on 82. It found 25 exact matches in the top 10, compared with one for matching any word.

To compare throughput with the blog post, set `HostInstanceType=c7g.2xlarge` when you deploy the
network. The template defaults to a smaller t4g.small host. In 60-second tests with 1, 8 and
32 clients, hybrid search averaged 47, 369 and 295 searches per second. At 8 and 32 clients,
average latency was 22 and 108 ms.

## Using `hybrid_search()`

Run this in psql after Step 5. For your own searches, supply the new text and its corresponding
Cohere Embed v4 `search_query` vector together.

```sql
SELECT h.product_id, h.title, h.keyword_rank, h.semantic_rank
FROM example_query AS q
CROSS JOIN LATERAL hybrid_search(
    query_text      => q.query_text,
    query_embedding => q.embedding,
    match_count     => 10,
    keyword_weight  => 1.0,
    semantic_weight => 1.0,
    rrf_k           => 60) AS h
ORDER BY h.rrf_score DESC, h.product_id;
```

Each list contributes `weight / (rrf_k + rank)`. `keyword_rank` and `semantic_rank` show where
every result came from. The function reads up to 100 candidates from each index and keeps up to 50
per list after ordering ties by `product_id`. Ties across the 100-candidate boundary can change which
products qualify. Rebuilding the approximate HNSW index can also change the results.

## Repository layout

| Path | Step | What it contains |
|---|:---:|---|
| `download.sh` | – | Fetch and verify the four files or verify existing copies |
| `data/` | – | Load files, checksums and attribution |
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
| `sql/08a_exact_check.sql` | 6 | Optional exact cosine ranks and charging checks |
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

Reconnect to the access host as in Step 1. Run this from the walkthrough root in the test database.

```bash
psql -X -v ON_ERROR_STOP=1 --single-transaction -f sql/99_cleanup.sql
```

Exit the host shell. In the original terminal, use the preview `rds` function and the dedicated
`BUCKET` from setup. If you deployed the agent, record the stack's `RuntimeId` output before
deleting it. Follow [agent cleanup](agent/README.md#tear-down) for the runtime log group
that can remain after stack deletion. Skip the two agent stack commands if you skipped Step 7.
Wait for each operation to succeed before continuing.

```bash
aws cloudformation delete-stack --region us-east-2 --stack-name hybrid-search-agent
aws cloudformation wait stack-delete-complete --region us-east-2 --stack-name hybrid-search-agent
rds delete-db-instance --db-instance-identifier apg19-hybrid-search-1 --skip-final-snapshot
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

This is sample code, for non-production usage. Work with your security and legal teams to meet your
organizational security, regulatory and compliance requirements before deployment. To report a
security issue, see [CONTRIBUTING](CONTRIBUTING.md#security-issue-notifications).

## Contributing

See [CONTRIBUTING](CONTRIBUTING.md) for how to report issues and send pull requests.

## License

This library is licensed under the MIT-0 License. See the [LICENSE](LICENSE) file. The sample data
keeps the licenses and attribution in [data/README.md](data/README.md).
