"""Call the Gateway's search_products tool directly over MCP, outside the agent.

AgentCore Gateway is an MCP server. With IAM inbound authorization every request is SigV4-signed
for the service bedrock-agentcore, here with your local AWS credentials. The caller needs
bedrock-agentcore:InvokeGateway on the Gateway ARN.

usage: python mcp_call.py <gateway-url> "<query>" [limit] [keyword_weight] [semantic_weight]
"""

import asyncio
import os
import sys

from mcp import ClientSession
from mcp_proxy_for_aws.client import aws_iam_streamablehttp_client

REGION = os.environ.get("AWS_REGION", "us-east-1")


def arguments(argv: list[str]) -> dict:
    """Build the tool arguments from the command line."""
    args: dict = {"query": argv[0]}
    for name, kind, value in zip(
        ("limit", "keyword_weight", "semantic_weight"), (int, float, float), argv[1:], strict=False
    ):
        args[name] = kind(value)
    return args


async def call(url: str, args: dict) -> int:
    async with aws_iam_streamablehttp_client(
        endpoint=url, aws_service="bedrock-agentcore", aws_region=REGION
    ) as (read, write, _), ClientSession(read, write) as session:
        await session.initialize()
        tools = (await session.list_tools()).tools
        print("tools:", ", ".join(tool.name for tool in tools))
        name = next(tool.name for tool in tools if tool.name.endswith("search_products"))
        print(f"call: {name} {args}")
        result = await session.call_tool(name, args)
        for content in result.content:
            print(getattr(content, "text", content))
        return 1 if result.isError else 0


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    return asyncio.run(call(sys.argv[1], arguments(sys.argv[2:])))


if __name__ == "__main__":
    sys.exit(main())
