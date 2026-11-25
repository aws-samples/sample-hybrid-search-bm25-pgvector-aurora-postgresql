#!/usr/bin/env bash
# Deploy infra/agent.yaml with the packages from build.sh, then check that the Runtime is on the
# expected AgentCore platform version, both in the deployed stack and in the live runtime.
#
# usage: source my-env.sh && ./deploy.sh      deploy, then verify
#        ./deploy.sh verify                   only the platform check
#
# Required environment (see agent/README.md):
#   STACK_NAME VPC_ID SUBNET_IDS (comma-separated) DB_SECURITY_GROUP_ID CLUSTER_ENDPOINT
#   DB_SECRET_ARN; optional DB_NAME (postgres), CREATE_VPC_ENDPOINTS (true, bedrock-runtime),
#   CREATE_SECRETSMANAGER_ENDPOINT (true; false with network.yaml), RESOURCE_PREFIX,
#   RERANK_MODEL_ID (cohere.rerank-v3-5:0; set it empty to skip reranking)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REGION="${AWS_REGION:-us-east-1}"
STACK="${STACK_NAME:?set STACK_NAME}"
EXPECTED_PLATFORM=V1
AWS=(aws --region "$REGION")

verify() {
  local runtime_id from_stack from_api
  runtime_id=$("${AWS[@]}" cloudformation describe-stacks --stack-name "$STACK" \
    --query "Stacks[0].Outputs[?OutputKey=='RuntimeId'].OutputValue" --output text)
  from_stack=$("${AWS[@]}" cloudformation describe-stacks --stack-name "$STACK" \
    --query "Stacks[0].Parameters[?ParameterKey=='RuntimePlatformVersion'].ParameterValue" \
    --output text)
  from_api=$(python3 -I "$HERE/get_runtime.py" "$runtime_id" platformVersion)
  echo "runtime $runtime_id: stack PlatformVersion=$from_stack," \
    "get-agent-runtime platformVersion=$from_api"
  if [ "$from_stack" != "$EXPECTED_PLATFORM" ] || [ "$from_api" != "$EXPECTED_PLATFORM" ]; then
    echo "deploy: runtime $runtime_id is not on $EXPECTED_PLATFORM" >&2
    exit 1
  fi
}

if [ "${1:-}" = verify ]; then
  verify
  exit 0
fi

# shellcheck source=/dev/null
source "$HERE/build.env"
"${AWS[@]}" cloudformation deploy --stack-name "$STACK" \
  --template-file "$HERE/../infra/agent.yaml" --capabilities CAPABILITY_NAMED_IAM \
  --no-fail-on-empty-changeset \
  --tags project=hybrid-search \
  --parameter-overrides \
    VpcId="${VPC_ID:?}" SubnetIds="${SUBNET_IDS:?}" \
    DbSecurityGroupId="${DB_SECURITY_GROUP_ID:?}" ClusterEndpoint="${CLUSTER_ENDPOINT:?}" \
    DbSecretArn="${DB_SECRET_ARN:?}" DbName="${DB_NAME:-postgres}" \
    CreateVpcEndpoints="${CREATE_VPC_ENDPOINTS:-true}" \
    CreateSecretsManagerEndpoint="${CREATE_SECRETSMANAGER_ENDPOINT:-true}" \
    ResourcePrefix="${RESOURCE_PREFIX:-hybrid-search}" \
    ArtifactBucket="$ARTIFACT_BUCKET" LambdaCodeKey="$LAMBDA_CODE_KEY" \
    RuntimeCodeKey="$RUNTIME_CODE_KEY" RuntimePlatformVersion="$EXPECTED_PLATFORM" \
    RerankModelId="${RERANK_MODEL_ID-cohere.rerank-v3-5:0}"
"${AWS[@]}" cloudformation describe-stacks --stack-name "$STACK" \
  --query 'Stacks[0].Outputs[].[OutputKey,OutputValue]' --output table
verify
