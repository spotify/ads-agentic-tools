#!/bin/bash
# Checks the permission rules the Claude plugin directory enforces on skills:
# no plain Bash in allowed-tools, and commands written so scoped rules match.
# Run: bash tests/test-skill-permissions.sh
set -uo pipefail

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
fail=0

for f in "$REPO_ROOT"/skills/*/SKILL.md; do
  rel="${f#"$REPO_ROOT"/}"
  line=$(grep -m1 '^allowed-tools:' "$f" || true)
  if [ -n "$line" ]; then
    # Plain "Bash" pre-approves every command; only scoped Bash(...) rules are allowed.
    if printf '%s' "$line" | grep -qE '"Bash"|[[:space:],]Bash[[:space:],]|Bash$'; then
      echo "FAIL: $rel lists plain Bash in allowed-tools"; fail=1
    fi
    if printf '%s' "$line" | grep -q 'Bash(' && ! printf '%s' "$line" | grep -qF 'Bash(\"${CLAUDE_PLUGIN_ROOT}/scripts/api-request.sh\" *)'; then
      echo "FAIL: $rel scopes Bash but does not allow the request wrapper"; fail=1
    fi
    for risky in 'Bash(eval' 'Bash(rm' 'Bash(bash' 'Bash(sh ' 'Bash(python3 *)' 'Bash(sed' 'Bash(awk'; do
      if printf '%s' "$line" | grep -qF "$risky"; then
        echo "FAIL: $rel pre-approves $risky, which can run or delete anything"; fail=1
      fi
    done
  fi
  # Claude Code refuses function definitions and nested ${A:-${B}} expansions
  # under scoped rules, so skills must call scripts directly.
  if grep -qE 'api\(\) \{|PLUGIN_ROOT="\$\{' "$f"; then
    echo "FAIL: $rel defines api() or PLUGIN_ROOT instead of calling the script directly"; fail=1
  fi
done

for f in "$REPO_ROOT"/agents/*.md "$REPO_ROOT"/skills/*/references/*.md "$REPO_ROOT"/skills/*/examples/*.md; do
  [ -f "$f" ] || continue
  if grep -qE 'api\(\) \{|PLUGIN_ROOT="\$\{' "$f"; then
    echo "FAIL: ${f#"$REPO_ROOT"/} defines api() or PLUGIN_ROOT"; fail=1
  fi
done

if [ "$fail" -eq 0 ]; then
  echo "PASS: skill permissions"
fi
exit "$fail"
