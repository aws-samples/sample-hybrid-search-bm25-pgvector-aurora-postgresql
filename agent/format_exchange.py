"""Render an invoke-agent-runtime response as a readable exchange.

usage: python3 format_exchange.py "<prompt>" response.json
"""

import json
import sys
import textwrap


def rows_table(rows: list[dict]) -> list[str]:
    lines = [" product_id | keyword_rank | semantic_rank | title",
             "------------+--------------+---------------+" + "-" * 62]
    for row in rows:
        keyword = "" if row.get("keyword_rank") is None else row["keyword_rank"]
        semantic = "" if row.get("semantic_rank") is None else row["semantic_rank"]
        lines.append(f" {row['product_id']:>10} | {keyword!s:>12} | {semantic!s:>13} |"
                     f" {row['title'][:60]}")
    return lines


def render_call(number: int, call: dict) -> list[str]:
    lines = [f"Tool call {number}: {call.get('tool')}",
             f"  arguments: {json.dumps(call.get('input'), ensure_ascii=False)}",
             f"  status: {call.get('status')}"]
    for payload in call.get("result", []):
        if isinstance(payload, dict) and "results" in payload:
            lines += ["  " + line for line in rows_table(payload["results"])]
        else:
            lines.append("  " + str(payload)[:500])
    return lines


def main() -> int:
    prompt, path = sys.argv[1], sys.argv[2]
    with open(path, encoding="utf-8") as handle:
        response = json.load(handle)
    lines = [f"Prompt: {prompt}", ""]
    for number, call in enumerate(response.get("tool_calls", []), start=1):
        lines += render_call(number, call) + [""]
    lines.append("Answer:")
    for paragraph in response.get("answer", "").splitlines():
        lines += textwrap.wrap(paragraph, 100) or [""]
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main())
