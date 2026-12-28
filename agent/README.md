# Step 7: Give an agent access through AgentCore Gateway

One CloudFormation stack puts the walkthrough's `hybrid_search()` function behind an agent:

```
you (CLI) ──invoke-agent-runtime──▶ AgentCore Runtime: Strands agent (Claude)
                                        │ MCP over HTTPS, SigV4 (IAM)
                                        ▼
                                   AgentCore Gateway ── tool search_products
                                        │ GATEWAY_IAM_ROLE
                                        ▼
                                   Lambda (in the Aurora VPC)
                                        ├─▶ Bedrock Runtime: Cohere Embed v4 (query vector)
                                        ├─▶ Aurora PostgreSQL: hybrid_search(...) top 50, read-only, TLS verify-full
                                        └─▶ Bedrock Runtime: Cohere Rerank 3.5 (top 50 to `limit`)
```

The Gateway is an ordinary MCP server, so any MCP client that can sign requests with AWS
credentials can call `search_products` too (see [Connect an MCP client](#connect-an-mcp-client)).

## What the stack creates

| Resource | Notes |
|---|---|
| Lambda security group + one ingress rule on the cluster's security group | 5432 from the Lambda only |
| `bedrock-runtime` interface endpoint, private DNS | Only when `CreateVpcEndpoints=true`; one AZ (the first subnet) to halve the hourly cost |
| `search_products` Lambda function and its role | `python3.13`, `arm64`, in the cluster's VPC; may sign in to the cluster only as `DbUser` (`rds-db:connect`), invoke the embedding model and, when `RerankModelId` is set, the rerank model |
| AgentCore Gateway (`AWS_IAM` inbound auth) and its Lambda target | Tool `catalog___search_products` |
| AgentCore Runtime and its role | Direct code deployment, `PYTHON_3_13`, `PlatformVersion: V1`, `PUBLIC` network mode |

Every piece is an `AWS::BedrockAgentCore::*`, `AWS::Lambda::*`, `AWS::EC2::*` or `AWS::IAM::*`
resource in [`infra/agent.yaml`](../infra/agent.yaml). The only step outside CloudFormation is packaging the two code
zips (`build.sh`), because CloudFormation does not build code.

### Why IAM inbound auth on the Gateway

The agent runs on AgentCore Runtime with an execution role, so `AWS_IAM` lets it sign Gateway
calls with that role's credentials and nothing else to manage: no Cognito user pool, client
secret or token refresh. The same SigV4 signing works for a developer's MCP client with
their own AWS credentials. Use `CUSTOM_JWT` instead when callers are not AWS principals.

## Pinned versions

| Item | Version | Where |
|---|---|---|
| Lambda runtime | `python3.13`, `arm64` | `infra/agent.yaml` |
| Lambda packages | `psycopg[binary]==3.3.4`, `boto3==1.43.51`, `botocore==1.43.51` | `lambda/requirements.lock` (hashes) |
| Agent packages | `strands-agents==1.61.1`, `bedrock-agentcore==1.24.0`, `mcp-proxy-for-aws==1.7.0` (`mcp==1.30.0`) | `runtime/requirements.lock` (hashes) |
| AgentCore Runtime | `PYTHON_3_13`, `PlatformVersion: V1` | `infra/agent.yaml` |
| Agent model | `us.anthropic.claude-sonnet-5-5` (US inference profile) | `ChatModelId` parameter |
| Embedding model | `us.cohere.embed-v4:0`, `search_query`, 1,024 dimensions | `EmbedModelId` parameter; must match the catalog vectors |
| Rerank model | `cohere.rerank-v3-5:0`, top 50 to `limit` | `RerankModelId` parameter; empty skips reranking (Cohere Rerank 3.5 is not in us-east-2) |
| Packaging | `uv 0.11.21` | `build.sh` checks it |
| Template checks | `cfn-lint==1.60.1`, `cfn-guard 3.2.1` | [Check the template](#check-the-template) |

`PlatformVersion` stays on V1 until V2 passes a test. Runtimes created without a platform version
from 12 November 2026 start on V2. `deploy.sh` checks V1 in the deployed stack and in the live
runtime's `GetAgentRuntime` response. Older SDKs (botocore 1.43.51, AWS CLI 2.35.21) drop that
field when they parse the response, so `get_runtime.py` reads it from the raw response.

## Prerequisites

- The walkthrough's Aurora PostgreSQL cluster with Steps 1 to 5 done: `products` with its BM25
  and HNSW indexes, and `hybrid_search()` created.
- At least two private subnets in the cluster's VPC.
- IAM database authentication enabled on the cluster (`--enable-iam-database-authentication`)
  and the read-only role from `sql/09_search_role.sql`. The role can read `products` and run
  `hybrid_search()`, no other walkthrough table, and it can't write. It has no password: the
  Lambda generates a 15-minute IAM authentication token for each connection, so there is no
  secret to store or rotate. The Lambda also opens every connection read-only with a 15-second
  statement timeout.
- Model access in Amazon Bedrock for the two model IDs above in your Region.
- An S3 bucket you own in the same Region for the code packages.
- AWS CLI v2, `uv 0.11.21`, `zip`, `curl`, `shasum`, `uuidgen` and permission to create IAM roles
  (`CAPABILITY_NAMED_IAM`).
- Python 3.12–3.14 with the pinned boto3 and botocore packages for `get_runtime.py`. From the
  repository root, activate the Step 6 environment with `source .venv/bin/activate`, then
  run `cd agent`. If you skipped the evaluation, first run the two environment setup commands
  in [Step 6](../README.md#step-6-measure-relevance-latency-and-throughput).

## Deploy

1. Set your values:

   ```sh
   export AWS_REGION=us-east-1 STACK_NAME=hybrid-search-agent
   export ARTIFACT_BUCKET=my-artifact-bucket
   export VPC_ID=vpc-... SUBNET_IDS=subnet-...,subnet-...
   export DB_SECURITY_GROUP_ID=sg-...
   export CLUSTER_ENDPOINT=my-cluster.cluster-xxxx.us-east-1.rds.amazonaws.com
   export DB_CLUSTER_RESOURCE_ID=$(aws rds describe-db-clusters --region "$AWS_REGION" --db-cluster-identifier my-cluster \
     --query 'DBClusters[0].DbClusterResourceId' --output text)
   ```

   `DB_USER` defaults to `search_tool`. For the preview, add
   `--endpoint-url https://rds-preview.us-east-2.amazonaws.com` to the `describe-db-clusters`
   call.

   For the Aurora PostgreSQL 19 preview in US East (Ohio), set `AWS_REGION=us-east-2` and
   `RERANK_MODEL_ID=""`: Cohere Rerank 3.5 is not available in Amazon Bedrock there, and the
   Lambda function, in a VPC without internet access, can only reach Bedrock in its own Region.

2. Package and upload the code. The Lambda verifies the cluster's TLS certificate with the
   public Amazon RDS global bundle by default; set `CA_BUNDLE=/path/to/bundle.pem` only for a
   cluster that chains to a different root.

   ```sh
   ./build.sh
   ```

3. Deploy the stack and check the platform version:

   ```sh
   ./deploy.sh
   ```

   This runs `aws cloudformation deploy` with the values above and the keys `build.sh` wrote to
   `build.env`. Set `CREATE_VPC_ENDPOINTS=false` if the VPC already has a `bedrock-runtime`
   endpoint or reaches Bedrock through a NAT gateway. The IAM token is signed locally, so the
   Lambda needs no endpoint for Amazon RDS or Secrets Manager.

## Invoke the agent from the command line

```sh
./invoke.sh "Find the ViewSonic VG2756-4K and two alternatives with USB-C charging" exchange.txt
```

`invoke.sh` reads the runtime ARN from the stack outputs and runs:

```sh
aws bedrock-agentcore invoke-agent-runtime \
  --agent-runtime-arn "$RUNTIME_ARN" --qualifier DEFAULT \
  --runtime-session-id "hybrid-search-$(uuidgen | tr '[:upper:]' '[:lower:]')" \
  --content-type application/json --accept application/json \
  --cli-binary-format raw-in-base64-out \
  --payload '{"prompt": "Find the ViewSonic VG2756-4K and two alternatives with USB-C charging"}' \
  response.json
```

The response holds the answer and every tool call with its arguments and rows, including each
product's `keyword_rank`, `semantic_rank` and, when reranking is on, `rerank_score`.
`format_exchange.py` prints them as a table.

### The tool

`search_products(query, limit=10, keyword_weight=1.0, semantic_weight=1.0)` makes three calls:
it embeds the query, calls `hybrid_search(query_text, query_embedding, 50, keyword_weight,
semantic_weight)`, and reranks those 50 candidates with Cohere Rerank 3.5, keeping the best
`limit`. With `RerankModelId` empty it calls `hybrid_search()` for `limit` results directly.
The Lambda rejects a query that is empty or longer than 500 characters, a `limit` outside 1 to
50, and weights that are not finite numbers from 0 to 5 or are both 0. The tool description
tells the model to keep equal weights by default, lean on the keyword list for exact
identifiers such as model numbers, and lean on the semantic list for descriptive needs.

## Connect an MCP client

The Gateway URL is the stack output `GatewayUrl`. Requests must be SigV4-signed for the service
`bedrock-agentcore`, and the caller needs this permission:

```json
{"Effect": "Allow", "Action": "bedrock-agentcore:InvokeGateway",
 "Resource": "arn:aws:bedrock-agentcore:us-east-1:111122223333:gateway/<GatewayId>"}
```

Clients that speak only stdio MCP connect through `mcp-proxy-for-aws`, which signs each request
with your local AWS credentials. Install it from the same hash-locked requirements as the agent:

```sh
uv venv --python 3.13 .venv-mcp
uv pip install --python .venv-mcp --require-hashes -r runtime/requirements.lock
```

Claude Code:

```sh
claude mcp add hybrid-search -- "$PWD/.venv-mcp/bin/mcp-proxy-for-aws" "$GATEWAY_URL" \
  --service bedrock-agentcore --region us-east-1
```

Kiro (`.kiro/settings/mcp.json`) or any client with an `mcpServers` file:

```json
{
  "mcpServers": {
    "hybrid-search": {
      "command": "/absolute/path/to/.venv-mcp/bin/mcp-proxy-for-aws",
      "args": ["https://<GatewayId>.gateway.bedrock-agentcore.us-east-1.amazonaws.com/mcp",
               "--service", "bedrock-agentcore", "--region", "us-east-1"],
      "env": {"AWS_PROFILE": "your-profile"}
    }
  }
}
```

To call the tool once from a terminal without an MCP host:

```sh
.venv-mcp/bin/python mcp_call.py "$GATEWAY_URL" "VG2756-4K monitor" 5 2.0 1.0
```

## Check the template

```sh
uvx --from cfn-lint==1.60.1 cfn-lint --regions us-east-1 -- ../infra/agent.yaml
cfn-guard validate --data ../infra/agent.yaml --rules guard/rules.guard
```

`guard/rules.guard` fails if the Runtime has no explicit `PlatformVersion`, the Gateway is not
`AWS_IAM`, the Lambda leaves `python3.13`/`arm64` or the VPC, an IAM statement grants `*`, or an
endpoint has private DNS off.

## Cost

The agent stack creates one Bedrock Runtime interface endpoint in one Availability Zone.
Endpoint hours and data processing incur charges. Set `CreateVpcEndpoints=false` when the VPC
already has a suitable endpoint or outbound connectivity. Account for model calls, Lambda,
AgentCore Gateway and Runtime, log retention, and S3 storage. The separate network stack and
Aurora cluster also incur charges until you remove them.

## Tear down

```sh
aws cloudformation delete-stack --region "$AWS_REGION" --stack-name "$STACK_NAME"
aws cloudformation wait stack-delete-complete --region "$AWS_REGION" --stack-name "$STACK_NAME"
```

Deleting the stack removes the ingress rule it added to the cluster's security group. The Lambda's
network interfaces can take up to about 20 minutes to release, which can delay deleting the
security group. These are not part of the stack, so remove them yourself:

- The Runtime's log group, `/aws/bedrock-agentcore/runtimes/<RuntimeId>-DEFAULT`, which
  AgentCore creates on first use.
- The code packages in `ARTIFACT_BUCKET` (`lambda/` and `runtime/` prefixes), and the bucket if
  you created it for this walkthrough.

## Files

| File | Purpose |
|---|---|
| [`../infra/agent.yaml`](../infra/agent.yaml) | The stack |
| `build.sh` | Package and upload the Lambda and agent code; writes `build.env` |
| `deploy.sh` | Deploy the stack, then check `PlatformVersion` (`./deploy.sh verify` checks only) |
| `get_runtime.py` | Read a field from the raw `GetAgentRuntime` response |
| `invoke.sh`, `format_exchange.py` | Ask the agent from the command line and print the exchange |
| `mcp_call.py` | Call `search_products` over MCP with your own credentials |
| `runtime/agent.py` | The Strands agent |
| `lambda/handler.py` | The `search_products` tool |
| `guard/rules.guard` | cfn-guard rules for the template |
