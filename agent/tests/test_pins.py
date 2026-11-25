"""Version pins: exact, hash-locked, stable, and consistent where they should match."""

import re
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
LOCKS = {
    "lambda": REPO / "agent" / "lambda" / "requirements.lock",
    "runtime": REPO / "agent" / "runtime" / "requirements.lock",
    "evaluation": REPO / "evaluation" / "requirements.txt",
}
PIN = re.compile(r"^([A-Za-z0-9._-]+)(\[[^\]]+\])?==([^ ;]+)( ; [^\\]+)? \\$")
PRERELEASE = re.compile(r"(a|b|rc|dev)\d+")

# OpenTelemetry Python contrib publishes only 0.NNbN versions. They are allowed only at the
# exact version that the stable opentelemetry-sdk in the same lock pins (strands-agents pulls
# them in). Exit: contrib ships a stable release, or strands-agents drops the dependency.
OTEL_CONTRIB = {
    "opentelemetry-instrumentation",
    "opentelemetry-instrumentation-threading",
    "opentelemetry-semantic-conventions",
}
OTEL_SDK_TO_CONTRIB = {"1.45.2": "0.66b2"}

# The runtime differs on purpose: bedrock-agentcore 1.24.0 requires boto3>=1.43.72.
BOTO3 = {"lambda": "1.43.51", "evaluation": "1.43.51", "runtime": "1.44.11"}


def read_pins(path: Path) -> dict[str, str]:
    """Return {package: version} for every requirement in a uv-generated lock file."""
    pins, lines = {}, path.read_text().splitlines()
    for number, line in enumerate(lines):
        if not line or line.startswith((" ", "#")):
            continue
        match = PIN.match(line)
        assert match, f"{path.name}:{number + 1} is not an exact pin: {line!r}"
        assert lines[number + 1].lstrip().startswith("--hash=sha256:"), (
            f"{path.name}:{number + 1} {match.group(1)} has no hash"
        )
        pins[match.group(1).lower()] = match.group(3)
    return pins


@pytest.mark.parametrize("name", sorted(LOCKS))
def test_every_requirement_is_exact_and_hashed(name):
    assert read_pins(LOCKS[name]), f"{LOCKS[name]} lists no packages"


@pytest.mark.parametrize("name", sorted(LOCKS))
def test_no_prerelease_except_the_named_opentelemetry_family(name):
    pins = read_pins(LOCKS[name])
    for package, version in pins.items():
        if not PRERELEASE.search(version):
            continue
        assert package in OTEL_CONTRIB, f"{name}: pre-release {package}=={version}"
        sdk = pins.get("opentelemetry-sdk")
        assert OTEL_SDK_TO_CONTRIB.get(sdk) == version, (
            f"{name}: {package}=={version} does not match opentelemetry-sdk=={sdk}"
        )


@pytest.mark.parametrize("name", sorted(LOCKS))
def test_boto3_and_botocore_match_the_recorded_versions(name):
    pins = read_pins(LOCKS[name])
    assert pins["boto3"] == BOTO3[name]
    assert pins["botocore"] == BOTO3[name]


def test_agents_md_test_command_uses_the_lambda_pins():
    agents = (REPO / "AGENTS.md").read_text()
    pins = read_pins(LOCKS["lambda"])
    assert f"--with boto3=={pins['boto3']}" in agents
    assert f"--with 'psycopg[binary]=={pins['psycopg']}'" in agents
