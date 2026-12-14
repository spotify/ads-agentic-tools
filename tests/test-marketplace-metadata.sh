#!/bin/bash
# Regression checks for the platform-specific marketplace manifests.
# Run: bash tests/test-marketplace-metadata.sh

set -uo pipefail

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

python3 -B - "$REPO_ROOT" <<'PY'
import json
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
sys.path.insert(0, str(root / "scripts"))
from openapi_tool import load_yaml

def load(relative_path):
    with (root / relative_path).open(encoding="utf-8") as handle:
        return json.load(handle)

codex_marketplace = load(".agents/plugins/marketplace.json")
claude_marketplace = load(".claude-plugin/marketplace.json")
codex_manifest = load(".codex-plugin/plugin.json")
claude_manifest = load(".claude-plugin/plugin.json")
antigravity_manifest = load("plugin.json")

manifests = [codex_manifest, claude_manifest, antigravity_manifest]
marketplaces = [codex_marketplace, claude_marketplace]

expected_name = "spotify-ads-api"
expected_repository = "https://github.com/spotify/ads-agentic-tools.git"

assert all(manifest["name"] == expected_name for manifest in manifests)
assert all(marketplace["name"] == expected_name for marketplace in marketplaces)
assert all(marketplace["plugins"][0]["name"] == expected_name for marketplace in marketplaces)
assert len({manifest["version"] for manifest in manifests}) == 1

codex_source = codex_marketplace["plugins"][0]["source"]
assert codex_source == {"source": "url", "url": expected_repository}

claude_source = claude_marketplace["plugins"][0]["source"]
assert claude_source == "./"

assert codex_marketplace["plugins"][0]["policy"] == {
    "installation": "AVAILABLE",
    "authentication": "ON_INSTALL",
}
assert "interface" not in claude_marketplace
assert "policy" not in claude_marketplace["plugins"][0]

# Claude's UI treats a root settings.json as upload metadata and requires
# settings.json.agent to be a string. Platform tool permissions belong in the
# skill and agent frontmatter, so the legacy object-valued file must stay absent.
assert not (root / "settings.json").exists()

# All three clients can install the Git tree directly, not just a release ZIP.
assert not (root / "evals").exists(), "Do not distribute the contributor eval suite"

for skill in sorted((root / "skills").glob("*/SKILL.md")):
    lines = skill.read_text(encoding="utf-8").splitlines()
    assert lines[0] == "---", f"{skill}: missing frontmatter"
    frontmatter = load_yaml("\n".join(lines[1:lines.index("---", 1)]))
    allowed = frontmatter.get("allowed-tools", [])
    if isinstance(allowed, str):
        # Scalar tool lists may contain scoped rules such as Bash(git diff:*).
        allowed = re.findall(r"[^\s,(]+(?:\([^)]*\))?", allowed)
    assert "Bash" not in allowed, f"{skill}: allowed-tools must not grant bare Bash"

claude_hook = load(claude_manifest["hooks"])["hooks"]["PreToolUse"][0]
assert claude_hook["matcher"] == "Bash"
assert claude_hook["hooks"][0]["command"] == 'bash "${CLAUDE_PLUGIN_ROOT}/hooks/check-token.sh"', (
    "Claude's Bash hook must run check-token.sh from CLAUDE_PLUGIN_ROOT"
)

print("Marketplace metadata checks passed")
PY
