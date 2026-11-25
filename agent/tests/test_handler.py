"""Argument validation of the search_products Lambda (no AWS or database calls)."""

import importlib
import io
import json
import math
import os
import sys
from pathlib import Path

import pytest

os.environ.update({
    "AWS_REGION": "us-east-1",
    "AWS_DEFAULT_REGION": "us-east-1",
    "DB_HOST": "cluster.example.invalid",
    "DB_USER": "search_tool",
    "EMBED_MODEL_ID": "us.cohere.embed-v4:0",
})
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lambda"))
handler = importlib.import_module("handler")


def test_defaults_are_balanced():
    assert handler.validate({"query": " VG2756-4K "}) == ("VG2756-4K", 10, 1.0, 1.0)


def test_explicit_values_pass_through():
    event = {"query": "q", "limit": 50, "keyword_weight": 5, "semantic_weight": 0}
    assert handler.validate(event) == ("q", 50, 5.0, 0.0)


@pytest.mark.parametrize("query", [None, "", "   ", 7, "x" * 501])
def test_bad_query_is_rejected(query):
    with pytest.raises(ValueError, match="query"):
        handler.validate({"query": query})


@pytest.mark.parametrize("limit", [0, 51, -1, True, 2.5, "10"])
def test_bad_limit_is_rejected(limit):
    with pytest.raises(ValueError, match="limit"):
        handler.validate({"query": "q", "limit": limit})


@pytest.mark.parametrize("value", [-0.1, 5.01, math.nan, math.inf, True, "1"])
def test_bad_weight_is_rejected(value):
    for name in ("keyword_weight", "semantic_weight"):
        with pytest.raises(ValueError, match=name):
            handler.validate({"query": "q", name: value})


def test_both_weights_zero_is_rejected():
    with pytest.raises(ValueError, match="at least one"):
        handler.validate({"query": "q", "keyword_weight": 0, "semantic_weight": 0.0})


def test_query_limit_is_inclusive():
    assert handler.validate({"query": "x" * 500})[0] == "x" * 500


class FakeBedrock:
    """Stands in for bedrock-runtime: returns a fixed rerank order for the given documents."""

    def __init__(self, order: list[int]):
        self.order, self.request = order, None

    def invoke_model(self, **kwargs):
        self.request = json.loads(kwargs["body"])
        results = [{"index": i, "relevance_score": 1 - n / 10} for n, i in enumerate(self.order)]
        return {"body": io.BytesIO(json.dumps({"results": results}).encode())}


def rows(n: int) -> list[dict]:
    return [{"product_id": i, "title": f"t{i}", "keyword_rank": i, "semantic_rank": None,
             "document": f"doc {i}"} for i in range(n)]


def test_rerank_reorders_and_keeps_the_limit(monkeypatch):
    fake = FakeBedrock([3, 0, 2, 1])
    monkeypatch.setattr(handler, "bedrock", fake)
    monkeypatch.setattr(handler, "RERANK_MODEL_ID", "cohere.rerank-v3-5:0")
    out = handler.rerank("q", rows(4), 2)
    assert [r["product_id"] for r in out] == [3, 0]
    assert out[0]["rerank_score"] == 1.0 and out[0]["keyword_rank"] == 3
    assert fake.request["top_n"] == 2 and fake.request["documents"] == [f"doc {i}" for i in range(4)]


def test_credentials_are_a_fresh_iam_token_for_the_read_only_role(monkeypatch):
    calls = []

    def fake_token(**kwargs):
        calls.append(kwargs)
        return f"token-{len(calls)}"

    monkeypatch.setattr(handler.rds, "generate_db_auth_token", fake_token)
    first, second = handler.database_credentials(), handler.database_credentials()
    assert first == {"user": "search_tool", "password": "token-1"}
    assert second["password"] == "token-2"
    assert calls[0] == {"DBHostname": "cluster.example.invalid", "Port": 5432,
                        "DBUsername": "search_tool"}
