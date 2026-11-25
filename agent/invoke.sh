#!/usr/bin/env bash
# Ask the deployed agent one question from the command line and print the exchange: each tool
# call with its arguments and returned rows, then the answer. The raw JSON response is kept.
#
# usage: STACK_NAME=hybrid-search-agent ./invoke.sh "Find the ViewSonic VG2756-4K ..." [out.txt]
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REGION="${AWS_REGION:-us-east-1}"
STACK="${STACK_NAME:?set STACK_NAME}"
PROMPT="${1:?usage: ./invoke.sh \"<prompt>\" [out.txt]}"
OUT="${2:-/dev/stdout}"
RAW="${OUT%.txt}.json"
[ "$OUT" = /dev/stdout ] && RAW="$(mktemp "${TMPDIR:-/tmp}/hybrid-search-invoke.XXXXXX")"

runtime_arn=$(aws cloudformation describe-stacks --region "$REGION" --stack-name "$STACK" \
  --query "Stacks[0].Outputs[?OutputKey=='RuntimeArn'].OutputValue" --output text)
# Runtime session IDs must be at least 33 characters.
session="hybrid-search-$(uuidgen | tr '[:upper:]' '[:lower:]')"
payload=$(python3 -I -c 'import json, sys; print(json.dumps({"prompt": sys.argv[1]}))' "$PROMPT")

aws bedrock-agentcore invoke-agent-runtime --region "$REGION" \
  --agent-runtime-arn "$runtime_arn" --qualifier DEFAULT \
  --runtime-session-id "$session" \
  --content-type application/json --accept application/json \
  --cli-binary-format raw-in-base64-out --payload "$payload" \
  "$RAW" > /dev/null
python3 -I "$HERE/format_exchange.py" "$PROMPT" "$RAW" > "$OUT"
