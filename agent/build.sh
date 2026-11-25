#!/usr/bin/env bash
# Package the search_products Lambda and the AgentCore Runtime agent, then upload both to S3.
#
# CloudFormation cannot build code, so this is the one step outside the template. Each package
# is installed from its hash-locked requirements for Linux arm64 and Python 3.13, zipped, and
# uploaded under a content-hash key. The keys are written to build.env for deploy.sh.
#
# usage: ARTIFACT_BUCKET=my-bucket ./build.sh
#        ARTIFACT_BUCKET=my-bucket CA_BUNDLE=/path/to/ca.pem ./build.sh
#
# CA_BUNDLE is the certificate bundle the Lambda uses to verify the cluster's TLS certificate.
# It defaults to the public Amazon RDS global bundle, which covers Aurora clusters in AWS
# commercial Regions. Pass a different bundle only for a cluster that chains to another root.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REGION="${AWS_REGION:-us-east-1}"
BUCKET="${ARTIFACT_BUCKET:?set ARTIFACT_BUCKET to an S3 bucket in $REGION that you own}"
PY=3.13
UV_VERSION=0.11.21
RDS_GLOBAL_BUNDLE_URL=https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
WORK=$(mktemp -d "${TMPDIR:-/tmp}/hybrid-search-build.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

if [ "$(uv --version | cut -d' ' -f2)" != "$UV_VERSION" ]; then
  echo "build: needs uv $UV_VERSION (found $(uv --version)); see https://docs.astral.sh/uv/" >&2
  exit 1
fi

ca_bundle() {
  if [ -n "${CA_BUNDLE:-}" ]; then
    cp "$CA_BUNDLE" "$WORK/rds-ca-bundle.pem"
  else
    curl -fsS --max-time 30 --proto '=https' -o "$WORK/rds-ca-bundle.pem" "$RDS_GLOBAL_BUNDLE_URL"
  fi
  grep -q "BEGIN CERTIFICATE" "$WORK/rds-ca-bundle.pem" \
    || { echo "build: the CA bundle holds no certificates" >&2; exit 1; }
  echo "CA bundle: ${CA_BUNDLE:-$RDS_GLOBAL_BUNDLE_URL}" \
    "sha256 $(shasum -a 256 "$WORK/rds-ca-bundle.pem" | cut -c1-16)" >&2
}

package() {  # package <name> <python-platform> <files...>; prints the zip path
  local name=$1 platform=$2
  shift 2
  uv pip install --quiet --target "$WORK/$name" --python-version "$PY" \
    --python-platform "$platform" --only-binary :all: --require-hashes \
    -r "$HERE/$name/requirements.lock"
  cp "$@" "$WORK/$name/"
  find "$WORK/$name" -name '__pycache__' -prune -exec rm -rf {} +
  # Fixed timestamps and sorted entries: the same sources give the same zip and S3 key.
  find "$WORK/$name" -exec touch -h -t 202601010000 {} +
  (cd "$WORK/$name" && find . -type f | LC_ALL=C sort | zip -q -X -@ "$WORK/$name.zip")
  echo "$WORK/$name.zip"
}

upload() {  # upload <zip> <prefix>; prints the S3 key
  local key
  key="$2/$(shasum -a 256 "$1" | cut -c1-16).zip"
  aws s3 cp --quiet --region "$REGION" "$1" "s3://$BUCKET/$key"
  echo "$key"
}

ca_bundle
# Lambda python3.13 runs on Amazon Linux 2023 (glibc 2.34); psycopg-binary ships manylinux_2_28.
lambda_zip=$(package lambda aarch64-manylinux_2_28 "$HERE/lambda/handler.py" \
  "$WORK/rds-ca-bundle.pem")
runtime_zip=$(package runtime aarch64-manylinux2014 "$HERE/runtime/agent.py")
lambda_key=$(upload "$lambda_zip" lambda)
runtime_key=$(upload "$runtime_zip" runtime)
cat > "$HERE/build.env" <<EOF
ARTIFACT_BUCKET=$BUCKET
LAMBDA_CODE_KEY=$lambda_key
RUNTIME_CODE_KEY=$runtime_key
EOF
echo "lambda:  s3://$BUCKET/$lambda_key ($(du -h "$lambda_zip" | cut -f1))"
echo "runtime: s3://$BUCKET/$runtime_key ($(du -h "$runtime_zip" | cut -f1))"
echo "wrote $HERE/build.env"
