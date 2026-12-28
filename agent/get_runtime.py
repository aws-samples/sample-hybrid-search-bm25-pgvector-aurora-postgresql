"""Print one field of the raw GetAgentRuntime response.

botocore 1.43.51 and AWS CLI 2.35.21 do not model platformVersion, so they drop it from the
parsed response. This sends the same SigV4-signed GET and reads the field from the raw JSON.

usage: python3 get_runtime.py <agent-runtime-id> [field]   (field defaults to platformVersion)
"""

import http.client
import json
import os
import sys
from urllib.parse import quote

import boto3
from botocore.auth import SigV4Auth
from botocore.awsrequest import AWSRequest

REGION = os.environ.get("AWS_REGION", "us-east-1")


def get_agent_runtime(runtime_id: str) -> dict:
    host = f"bedrock-agentcore-control.{REGION}.amazonaws.com"
    path = f"/runtimes/{quote(runtime_id, safe='')}/"
    request = AWSRequest(method="GET", url=f"https://{host}{path}")
    credentials = boto3.Session().get_credentials().get_frozen_credentials()
    SigV4Auth(credentials, "bedrock-agentcore", REGION).add_auth(request)
    connection = http.client.HTTPSConnection(host, timeout=30)
    try:
        connection.request("GET", path, headers=dict(request.headers))
        response = connection.getresponse()
        body = response.read()
    finally:
        connection.close()
    if response.status != 200:
        sys.exit(f"GetAgentRuntime returned HTTP {response.status}: {body.decode()[:300]}")
    return json.loads(body)


def main() -> int:
    if len(sys.argv) not in (2, 3):
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    field = sys.argv[2] if len(sys.argv) == 3 else "platformVersion"
    body = get_agent_runtime(sys.argv[1])
    if field not in body:
        print(f"GetAgentRuntime has no {field!r}; fields: {sorted(body)}", file=sys.stderr)
        return 1
    print(body[field])
    return 0


if __name__ == "__main__":
    sys.exit(main())
