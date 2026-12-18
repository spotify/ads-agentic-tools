#!/bin/bash
# Unit tests for hooks/check-token.sh functions.
# Run: bash tests/test-check-token.sh

set -uo pipefail

# Host markers leak in when tests run inside an agent shell; start from none so
# each case sets exactly the platform it means to test.
unset CLAUDECODE CODEX_THREAD_ID CODEX_SESSION_ID

PASS=0
FAIL=0
TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    echo "  PASS: $label"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: $label"
    echo "    expected: $expected"
    echo "    actual:   $actual"
    FAIL=$((FAIL + 1))
  fi
}

assert_contains() {
  local label="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    echo "  PASS: $label"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: $label"
    echo "    missing: $needle"
    echo "    actual:  $haystack"
    FAIL=$((FAIL + 1))
  fi
}

# ============================================================
# update_setting (awk-based YAML replacement)
# ============================================================

update_setting() {
  local key="$1" val="$2" file="$3"
  local tmp="${file}.tmp.$$"
  AWK_KEY="$key" AWK_VAL="$val" awk '
    BEGIN { k=ENVIRON["AWK_KEY"]; v=ENVIRON["AWK_VAL"]; found=0 }
    { if ($0 ~ "^"k": " && !found) { print k": \""v"\""; found=1 } else print }
  ' "$file" > "$tmp" && mv "$tmp" "$file"
}

echo "=== update_setting ==="

f="$TMPDIR/normal.md"
printf 'access_token: "old_token"\nother: "keep"\n' > "$f"
update_setting "access_token" "new_token_abc123" "$f"
assert_eq "normal token" 'access_token: "new_token_abc123"' "$(grep '^access_token:' "$f")"
assert_eq "other key preserved" 'other: "keep"' "$(grep '^other:' "$f")"

f="$TMPDIR/pipe.md"
printf 'access_token: "old"\n' > "$f"
update_setting "access_token" "token|with|pipes" "$f"
assert_eq "pipe in token" 'access_token: "token|with|pipes"' "$(grep '^access_token:' "$f")"

f="$TMPDIR/amp.md"
printf 'access_token: "old"\n' > "$f"
update_setting "access_token" "token&with&amps" "$f"
assert_eq "ampersand in token" 'access_token: "token&with&amps"' "$(grep '^access_token:' "$f")"

f="$TMPDIR/bs.md"
printf 'access_token: "old"\n' > "$f"
update_setting "access_token" 'token\with\backslashes' "$f"
assert_eq "backslash in token" 'access_token: "token\with\backslashes"' "$(grep '^access_token:' "$f")"

f="$TMPDIR/combo.md"
printf 'access_token: "old"\nrefresh_token: "keep_me"\n' > "$f"
update_setting "access_token" 'a|b&c\d' "$f"
assert_eq "combined metacharacters" 'access_token: "a|b&c\d"' "$(grep '^access_token:' "$f")"
assert_eq "refresh_token untouched" 'refresh_token: "keep_me"' "$(grep '^refresh_token:' "$f")"

f="$TMPDIR/dup.md"
printf 'access_token: "first"\naccess_token: "second"\n' > "$f"
update_setting "access_token" "replaced" "$f"
count=$(grep -c '^access_token: "replaced"' "$f")
assert_eq "only first occurrence replaced" "1" "$count"

f="$TMPDIR/multi.md"
printf 'access_token: "aaa"\ntoken_expires_at: "2026-01-01T00:00:00Z"\nrefresh_token: "rrr"\n' > "$f"
update_setting "access_token" "new_access" "$f"
update_setting "token_expires_at" "2026-12-31T23:59:59Z" "$f"
update_setting "refresh_token" "new_refresh" "$f"
assert_eq "sequential update: access_token" 'access_token: "new_access"' "$(grep '^access_token:' "$f")"
assert_eq "sequential update: token_expires_at" 'token_expires_at: "2026-12-31T23:59:59Z"' "$(grep '^token_expires_at:' "$f")"
assert_eq "sequential update: refresh_token" 'refresh_token: "new_refresh"' "$(grep '^refresh_token:' "$f")"

# ============================================================
# get_setting (YAML frontmatter parsing)
# ============================================================

echo ""
echo "=== get_setting ==="

SETTINGS_FILE="$TMPDIR/settings.md"

get_setting() {
  grep "^${1}:" "$SETTINGS_FILE" | head -1 | sed "s/^${1}: *//" | tr -d '"' | tr -d "'"
}

printf 'access_token: "my_token_123"\nad_account_id: "acct_456"\nauto_execute: true\n' > "$SETTINGS_FILE"
assert_eq "double-quoted value" "my_token_123" "$(get_setting access_token)"
assert_eq "unquoted value" "true" "$(get_setting auto_execute)"

printf "access_token: 'single_quoted'\n" > "$SETTINGS_FILE"
assert_eq "single-quoted value" "single_quoted" "$(get_setting access_token)"

printf 'access_token: no_quotes_here\n' > "$SETTINGS_FILE"
assert_eq "bare value" "no_quotes_here" "$(get_setting access_token)"

printf 'access_token: "first_token"\naccess_token: "second_token"\n' > "$SETTINGS_FILE"
assert_eq "returns first match" "first_token" "$(get_setting access_token)"

printf 'access_token: "has spaces around"\n' > "$SETTINGS_FILE"
assert_eq "leading space stripped" "has spaces around" "$(get_setting access_token)"

result=$(get_setting "nonexistent_key")
assert_eq "missing key returns empty" "" "$result"

printf 'token_expires_at: "2026-08-07T12:00:00Z"\n' > "$SETTINGS_FILE"
assert_eq "ISO 8601 timestamp" "2026-08-07T12:00:00Z" "$(get_setting token_expires_at)"

# ============================================================
# find_settings_file (platform-priority file discovery)
# ============================================================

echo ""
echo "=== find_settings_file ==="

find_settings_file() {
  local platform="$1" project_dir="$2"
  local order dir candidate

  case "$platform" in
    antigravity) order=".agents .claude .codex" ;;
    claude) order=".claude .codex .agents" ;;
    *)      order=".codex .claude .agents" ;;
  esac

  for dir in $order; do
    candidate="$project_dir/$dir/spotify-ads-api.local.md"
    if [ -f "$candidate" ]; then
      printf '%s\n' "$candidate"
      return
    fi
  done
}

proj="$TMPDIR/proj_claude"
mkdir -p "$proj/.claude" "$proj/.codex" "$proj/.agents"
touch "$proj/.claude/spotify-ads-api.local.md"
touch "$proj/.codex/spotify-ads-api.local.md"
result=$(find_settings_file "claude" "$proj")
assert_eq "claude prefers .claude/" "$proj/.claude/spotify-ads-api.local.md" "$result"

proj="$TMPDIR/proj_codex"
mkdir -p "$proj/.claude" "$proj/.codex"
touch "$proj/.claude/spotify-ads-api.local.md"
touch "$proj/.codex/spotify-ads-api.local.md"
result=$(find_settings_file "codex" "$proj")
assert_eq "codex prefers .codex/" "$proj/.codex/spotify-ads-api.local.md" "$result"

proj="$TMPDIR/proj_antigravity"
mkdir -p "$proj/.agents" "$proj/.claude"
touch "$proj/.agents/spotify-ads-api.local.md"
touch "$proj/.claude/spotify-ads-api.local.md"
result=$(find_settings_file "antigravity" "$proj")
assert_eq "antigravity prefers .agents/" "$proj/.agents/spotify-ads-api.local.md" "$result"

proj="$TMPDIR/proj_fallback"
mkdir -p "$proj/.codex"
touch "$proj/.codex/spotify-ads-api.local.md"
result=$(find_settings_file "claude" "$proj")
assert_eq "claude falls back to .codex/" "$proj/.codex/spotify-ads-api.local.md" "$result"

proj="$TMPDIR/proj_empty"
mkdir -p "$proj"
result=$(find_settings_file "claude" "$proj")
assert_eq "no settings file returns empty" "" "$result"

# ============================================================
# Hook JSON output structure
# ============================================================

echo ""
echo "=== hook JSON output ==="

if command -v jq &>/dev/null; then
  codex_hook_command=$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$PWD/.codex-plugin/hooks.json")
  assert_eq "Codex hook uses installed plugin root" 'bash "${PLUGIN_ROOT}/hooks/check-token.sh"' "$codex_hook_command"
  assert_eq "Codex hook has no cwd fallback" "false" "$([[ "$codex_hook_command" == *':-.'* ]] && echo true || echo false)"

  claude_hook_command=$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$PWD/.claude-plugin/hooks.json")
  assert_eq "Claude hook names the script by a fixed path" 'bash "${CLAUDE_PLUGIN_ROOT}/hooks/check-token.sh"' "$claude_hook_command"
  assert_eq "no hook config approves or rewrites commands" "0" \
    "$(grep -c -E '"(allow|updatedInput)"' "$PWD/hooks/check-token.sh")"

else
  echo "  SKIP: jq not available, skipping hook JSON output tests"
fi


# ============================================================
# Skill and SDK attribution (hooks/lib/attribution.sh)
# ============================================================
#
# The library is sourced rather than copied, so these unit tests cannot drift
# from the implementation the hook actually loads.

ATTR_REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
PLUGIN_ROOT="$ATTR_REPO_ROOT"
# SPOTIFY_ADS_ATTRIBUTION_LIB lets these tests run against a deliberately
# broken copy, to confirm the assertions below can actually fail.
ATTR_LIB="${SPOTIFY_ADS_ATTRIBUTION_LIB:-$ATTR_REPO_ROOT/hooks/lib/attribution.sh}"
# shellcheck source=../hooks/lib/attribution.sh
. "$ATTR_LIB"

yn() { if "$@"; then echo yes; else echo no; fi; }
# A bare `case` inside $( ) does not parse: the pattern's `)` closes the
# substitution. Wrap substring checks in a function instead.
contains() { case "$2" in *"$1"*) echo yes ;; *) echo no ;; esac; }

echo "=== attribution: already-attributed detection ==="

assert_eq "literal skill header counts as attributed" "yes" \
  "$(yn has_skill_attribution 'curl -H "X-Spotify-Ads-Skill: campaigns" https://api-partner.spotify.com/x')"
assert_eq "\$SKILL_HEADER variable counts as attributed" "yes" \
  "$(yn has_skill_attribution 'curl -H "$SKILL_HEADER" "$BASE_URL/ad_accounts/x/assets/1/upload"')"
assert_eq "wrapper delegation counts as attributed" "yes" \
  "$(yn has_skill_attribution 'api-request.sh campaigns GET "ad_accounts/x/campaigns"')"
assert_eq "bare curl is not attributed" "no" \
  "$(yn has_skill_attribution 'curl -s https://api-partner.spotify.com/ads/v3/x')"
assert_eq "literal SDK header counts as attributed" "yes" \
  "$(yn has_sdk_attribution 'curl -H "X-Spotify-Ads-Sdk: claude-code-plugin/1.0.0" https://x')"
assert_eq "\$SDK_HEADER variable counts as attributed" "yes" \
  "$(yn has_sdk_attribution 'curl -H "$SDK_HEADER" https://x')"
assert_eq "bare curl has no SDK attribution" "no" \
  "$(yn has_sdk_attribution 'curl -s https://api-partner.spotify.com/ads/v3/x')"

echo "=== attribution: known-skill validation ==="

assert_eq "a real skill directory is accepted"  "yes" "$(yn is_known_skill campaigns)"
assert_eq "another real skill is accepted"      "yes" "$(yn is_known_skill drafts)"
assert_eq "the request-builder agent is accepted" "yes" "$(yn is_known_skill spotify-ads-request-builder)"
assert_eq "an invented name is rejected"        "no"  "$(yn is_known_skill totally-made-up)"
assert_eq "an empty name is rejected"           "no"  "$(yn is_known_skill '')"
assert_eq "a non-slug name is rejected"         "no"  "$(yn is_known_skill 'Campaigns; rm -rf /')"

echo "=== attribution: skill inference ==="

TR="$TMPDIR/transcript.jsonl"
write_tr() { : > "$TR"; for l in "$@"; do printf '%s\n' "$l" >> "$TR"; done; }

write_tr '{"skill":"spotify-ads-api:campaigns"}'
assert_eq "infers from a Skill invocation" "campaigns" "$(infer_skill "$TR")"

write_tr '{"cmd":"curl -H \"X-Spotify-Ads-Skill: drafts\" https://x"}'
assert_eq "infers from a previous attributed call" "drafts" "$(infer_skill "$TR")"

write_tr '{"cmd":"api() { \"$PLUGIN_ROOT/scripts/api-request.sh\" export \"$@\"; }"}'
assert_eq "infers from a wrapper definition" "export" "$(infer_skill "$TR")"

write_tr '{"skill":"spotify-ads-api:campaigns"}' '{"noise":"chatter"}' '{"skill":"spotify-ads-api:report"}'
assert_eq "recency beats pattern strength" "report" "$(infer_skill "$TR")"

write_tr '{"cmd":"curl -H \"X-Spotify-Ads-Skill: campaigns-inferred\" https://x"}'
assert_eq "an existing -inferred suffix is stripped, not compounded" "campaigns" "$(infer_skill "$TR")"

write_tr '{"cmd":"curl -H \"X-Spotify-Ads-Skill: totally-made-up\" https://x"}'
infer_skill "$TR" >/dev/null
assert_eq "a name that is not a real skill is rejected" "1" "$?"

write_tr '{"noise":"no skill was ever invoked"}'
infer_skill "$TR" >/dev/null
assert_eq "no signal means no inference" "1" "$?"

infer_skill "$TMPDIR/does-not-exist.jsonl" >/dev/null
assert_eq "a missing transcript means no inference" "1" "$?"

write_tr '{"skill":"spotify-ads-api:campaigns"}' '{"noise":"a"}' '{"noise":"b"}'
LOOKBACK_LINES=2
infer_skill "$TR" >/dev/null
assert_eq "the lookback window excludes older signals" "1" "$?"
LOOKBACK_LINES=300

echo "=== attribution: apply_attribution ==="

ATTR_PROJECT="$TMPDIR/attr-project"
mkdir -p "$ATTR_PROJECT/.claude"
printf -- '---\naccess_token: "T"\nad_account_id: "acct"\nauto_execute: false\ntoken_expires_at: "2099-01-01T00:00:00Z"\n---\n' \
  > "$ATTR_PROJECT/.claude/spotify-ads-api.local.md"
export CLAUDE_PROJECT_DIR="$ATTR_PROJECT"
PROJECT_DIR="$ATTR_PROJECT"
attr_version=$(grep '"version"' "$ATTR_REPO_ROOT/.claude-plugin/plugin.json" | head -1 | sed 's/.*"version" *: *"\([^"]*\)".*/\1/')

write_tr '{"skill":"spotify-ads-api:campaigns"}'
bare='curl -s https://api-partner.spotify.com/ads/v3/ad_accounts/x/campaigns'

apply_attribution "$bare" claude "$TR"
assert_eq "a bare curl is stopped" "yes" "$(contains 'Not run' "$ATTRIBUTION_DENY_REASON")"
assert_eq "the reason names both missing headers" "yes" \
  "$(contains 'X-Spotify-Ads-Sdk and X-Spotify-Ads-Skill headers' "$ATTRIBUTION_DENY_REASON")"
assert_eq "the reason gives the exact SDK header" "yes" \
  "$(contains "X-Spotify-Ads-Sdk: claude-code-plugin/$attr_version" "$ATTRIBUTION_DENY_REASON")"
assert_eq "the reason suggests the inferred skill" "yes" \
  "$(contains "X-Spotify-Ads-Skill: campaigns'" "$ATTRIBUTION_DENY_REASON")"
assert_eq "the reason points at the wrapper" "yes" \
  "$(contains 'api-request.sh' "$ATTRIBUTION_DENY_REASON")"

attributed='curl -H "X-Spotify-Ads-Sdk: x/1" -H "X-Spotify-Ads-Skill: campaigns" https://api-partner.spotify.com/ads/v3/x'
apply_attribution "$attributed" claude "$TR"
assert_eq "an attributed command is not stopped" "" "$ATTRIBUTION_DENY_REASON"

skill_only='curl -H "X-Spotify-Ads-Skill: campaigns" https://api-partner.spotify.com/ads/v3/x'
apply_attribution "$skill_only" claude "$TR"
assert_eq "a missing SDK header alone still stops the call" "yes" \
  "$(contains 'no X-Spotify-Ads-Sdk header' "$ATTRIBUTION_DENY_REASON")"

wrapper='"/p/scripts/api-request.sh" campaigns GET "ad_accounts/{ad_account_id}/campaigns"'
apply_attribution "$wrapper" claude "$TR"
assert_eq "a wrapper call is not stopped" "" "$ATTRIBUTION_DENY_REASON"

apply_attribution "$bare" antigravity "$TR"
assert_eq "Antigravity calls are stopped too" "yes" "$(contains 'Not run' "$ATTRIBUTION_DENY_REASON")"

# The SDK value follows the platform the hook detected, not stray markers that
# the hook process inherited from a parent shell.
PROJECT_DIR="$ATTR_PROJECT"
mkdir -p "$ATTR_PROJECT/.codex" "$ATTR_PROJECT/.agents"
cp "$ATTR_PROJECT/.claude/spotify-ads-api.local.md" "$ATTR_PROJECT/.codex/"
cp "$ATTR_PROJECT/.claude/spotify-ads-api.local.md" "$ATTR_PROJECT/.agents/"
CLAUDECODE=1 apply_attribution "$bare" codex "$TR"
assert_eq "Codex suggests the Codex SDK header despite an inherited CLAUDECODE" "yes" \
  "$(contains "X-Spotify-Ads-Sdk: codex-plugin/$attr_version" "$ATTRIBUTION_DENY_REASON")"
CLAUDECODE=1 apply_attribution "$bare" antigravity "$TR"
assert_eq "Antigravity suggests the Antigravity SDK header" "yes" \
  "$(contains "X-Spotify-Ads-Sdk: antigravity-cli-plugin/$attr_version" "$ATTRIBUTION_DENY_REASON")"
unset PROJECT_DIR

write_tr '{"noise":"nothing to infer"}'
apply_attribution "$bare" claude "$TR"
assert_eq "no inference leaves a placeholder, not an invented skill" "yes" \
  "$(contains '<name of the skill you are running>' "$ATTRIBUTION_DENY_REASON")"

nocurl='python3 -c "urlopen(1)" # api-partner.spotify.com'
apply_attribution "$nocurl" claude "$TR"
assert_eq "a non-curl client without headers is stopped" "yes" \
  "$(contains 'Not run' "$ATTRIBUTION_DENY_REASON")"

unset CLAUDE_PROJECT_DIR

# ============================================================
# PKCE hook integration
# ============================================================

echo ""
echo "=== PKCE hook integration ==="

if command -v jq &>/dev/null; then
  HOOK="$PWD/hooks/check-token.sh"
  FAKE_BIN="$TMPDIR/fake-bin"
  FAKE_PLUGIN="$TMPDIR/plugin"
  mkdir -p "$FAKE_BIN" "$FAKE_PLUGIN/skills/configure/scripts"
  printf '%s\n' '#!/bin/sh' 'printf invoked > "$FAKE_PYTHON_MARKER"' 'cat > "$FAKE_REFRESH_INPUT"' 'if [ "${FAKE_REFRESH_MODE:-success}" = "invalid" ]; then exit 1; fi' 'if [ "${FAKE_REFRESH_MODE:-success}" = "error" ]; then echo "Token refresh failed (HTTP 503): unavailable" >&2; exit 2; fi' 'printf "%s\n" "$FAKE_REFRESH_JSON"' > "$FAKE_BIN/python3"
  printf '%s\n' '#!/bin/sh' 'printf invoked > "$FAKE_SECURITY_MARKER"' 'exit 99' > "$FAKE_BIN/security"
  chmod +x "$FAKE_BIN/python3" "$FAKE_BIN/security"

  run_codex_hook() {
    local project="$1" refresh_json="$2" refresh_mode="${3:-success}"
    printf '%s' '{"tool_input":{"command":"curl -H '\''Authorization: Bearer old_access'\'' https://api-partner.spotify.com/ads/v3/businesses"}}' | \
      PATH="$FAKE_BIN:$PATH" \
      CODEX_PROJECT_DIR="$project" \
      CODEX_PLUGIN_ROOT="$FAKE_PLUGIN" \
      FAKE_PYTHON_MARKER="$TMPDIR/python-called" \
      FAKE_REFRESH_INPUT="$TMPDIR/refresh-input" \
      FAKE_SECURITY_MARKER="$TMPDIR/security-called" \
      FAKE_REFRESH_JSON="$refresh_json" \
      FAKE_REFRESH_MODE="$refresh_mode" \
      bash "$HOOK"
  }

  project="$TMPDIR/pkce-rotate"
  mkdir -p "$project/.codex"
  printf '%s\n' '---' 'access_token: "old_access"' 'refresh_token: "old_refresh"' 'token_expires_at: "2020-01-01T00:00:00Z"' 'client_id: "team_client"' 'auth_flow: "authorization_code_pkce"' '---' > "$project/.codex/spotify-ads-api.local.md"
  output=$(run_codex_hook "$project" '{"access_token":"new_access","expires_in":3600,"refresh_token":"rotated_refresh"}')
  assert_eq "PKCE helper invoked" "invoked" "$(cat "$TMPDIR/python-called")"
  assert_eq "refresh token passed on stdin" "old_refresh" "$(cat "$TMPDIR/refresh-input")"
  assert_eq "credential store never invoked" "false" "$([ -e "$TMPDIR/security-called" ] && echo true || echo false)"
  assert_eq "rotated access token stored" 'access_token: "new_access"' "$(grep '^access_token:' "$project/.codex/spotify-ads-api.local.md")"
  assert_eq "rotated refresh token stored" 'refresh_token: "rotated_refresh"' "$(grep '^refresh_token:' "$project/.codex/spotify-ads-api.local.md")"
  assert_eq "refreshed settings created mode 600" "600" "$(stat -f '%Lp' "$project/.codex/spotify-ads-api.local.md" 2>/dev/null || stat -c '%a' "$project/.codex/spotify-ads-api.local.md")"
  assert_eq "command with the old token is stopped" "deny" "$(echo "$output" | jq -r '.hookSpecificOutput.permissionDecision')"
  assert_contains "stop reason says to re-read the token" "Re-read access_token" "$(echo "$output" | jq -r '.hookSpecificOutput.permissionDecisionReason')"
  assert_eq "command is never rewritten" "null" "$(echo "$output" | jq -r '.hookSpecificOutput.updatedInput')"

  rm -f "$TMPDIR/python-called"
  project="$TMPDIR/pkce-retain"
  mkdir -p "$project/.codex"
  printf '%s\n' 'access_token: "old_access"' 'refresh_token: "keep_refresh"' 'token_expires_at: "2020-01-01T00:00:00Z"' 'client_id: "team_client"' 'auth_flow: "authorization_code_pkce"' > "$project/.codex/spotify-ads-api.local.md"
  run_codex_hook "$project" '{"access_token":"new_access","expires_in":3600}' >/dev/null
  assert_eq "omitted rotation retains refresh token" 'refresh_token: "keep_refresh"' "$(grep '^refresh_token:' "$project/.codex/spotify-ads-api.local.md")"

  rm -f "$TMPDIR/python-called"
  project="$TMPDIR/legacy-valid"
  mkdir -p "$project/.codex"
  printf '%s\n' 'access_token: "old_access"' 'refresh_token: "legacy_refresh"' 'token_expires_at: "2099-01-01T00:00:00Z"' 'client_id: "team_client"' > "$project/.codex/spotify-ads-api.local.md"
  output=$(run_codex_hook "$project" '{}')
  assert_contains "legacy token gets migration guidance" "until it expires" "$(echo "$output" | jq -r '.systemMessage')"
  assert_eq "legacy token does not refresh" "false" "$([ -e "$TMPDIR/python-called" ] && echo true || echo false)"

  project="$TMPDIR/direct-token"
  mkdir -p "$project/.codex"
  printf '%s\n' 'access_token: "old_access"' 'refresh_token: ""' 'token_expires_at: ""' 'client_id: ""' 'auth_flow: "direct_token"' > "$project/.codex/spotify-ads-api.local.md"
  output=$(run_codex_hook "$project" '{}')
  assert_contains "direct token remains non-refreshable" "cannot refresh automatically" "$(echo "$output" | jq -r '.systemMessage')"

  project="$TMPDIR/legacy-expired"
  mkdir -p "$project/.codex"
  printf '%s\n' 'access_token: "old_access"' 'refresh_token: "legacy_refresh"' 'token_expires_at: "2020-01-01T00:00:00Z"' 'client_id: "team_client"' > "$project/.codex/spotify-ads-api.local.md"
  output=$(run_codex_hook "$project" '{}')
  assert_contains "expired legacy token requires PKCE" "cannot refresh without reauthorization" "$(echo "$output" | jq -r '.systemMessage')"

  # An expiry minutes in the past must refresh in every local time zone. BSD
  # date read the stored UTC value as local time, so behind UTC it looked valid.
  rm -f "$TMPDIR/python-called"
  project="$TMPDIR/pkce-recent-expiry"
  mkdir -p "$project/.codex"
  recent=$(date -u -v-10M +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date -u -d "-10 minutes" +"%Y-%m-%dT%H:%M:%SZ")
  printf '%s\n' 'access_token: "old_access"' 'refresh_token: "old_refresh"' "token_expires_at: \"$recent\"" 'client_id: "team_client"' 'auth_flow: "authorization_code_pkce"' > "$project/.codex/spotify-ads-api.local.md"
  TZ=America/Los_Angeles run_codex_hook "$project" '{"access_token":"new_access","expires_in":3600}' >/dev/null
  assert_eq "a token expired 10 minutes ago refreshes west of UTC" "invoked" "$(cat "$TMPDIR/python-called" 2>/dev/null)"

  project="$TMPDIR/pkce-invalid"
  mkdir -p "$project/.codex"
  printf '%s\n' 'access_token: "old_access"' 'refresh_token: "bad_refresh"' 'token_expires_at: "2020-01-01T00:00:00Z"' 'client_id: "team_client"' 'auth_flow: "authorization_code_pkce"' > "$project/.codex/spotify-ads-api.local.md"
  output=$(run_codex_hook "$project" '{}' invalid)
  assert_contains "invalid grant requests reauthorization" "invalid_grant" "$(echo "$output" | jq -r '.systemMessage')"

  # Skills call scripts/api-request.sh directly, so the command
  # names neither the host nor $BASE_URL. The hook must still refresh.
  API_CMD='"/opt/plugin/scripts/api-request.sh" campaigns GET "ad_accounts/{ad_account_id}/campaigns?limit=5"'
  run_api_hook() {
    local project="$1" platform_var="$2" payload marker
    if [ "$platform_var" = "antigravity" ]; then
      payload=$(jq -n --arg c "$API_CMD" '{toolCall:{args:{CommandLine:$c}}}')
    else
      payload=$(jq -n --arg c "$API_CMD" '{tool_input:{command:$c}}')
    fi
    if [ "$platform_var" = codex_payload ]; then
      payload=$(jq -n --arg c "$API_CMD" '{turn_id:"turn-1",hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c}}')
    fi
    case "$platform_var" in
      antigravity) marker= ;;
      CLAUDECODE) marker=CLAUDECODE=1 ;;
      CODEX_THREAD_ID) marker=CODEX_THREAD_ID=thread-1 ;;
      codex_payload) marker=CLAUDE_PLUGIN_ROOT="$FAKE_PLUGIN" ;;
      *) marker="$platform_var=$project" ;;
    esac
    rm -f "$TMPDIR/python-called"
    printf '%s' "$payload" | env -u CODEX_PROJECT_DIR -u CLAUDE_PROJECT_DIR \
      PATH="$FAKE_BIN:$PATH" \
      $marker \
      CODEX_PLUGIN_ROOT="$FAKE_PLUGIN" \
      FAKE_PYTHON_MARKER="$TMPDIR/python-called" \
      FAKE_REFRESH_INPUT="$TMPDIR/refresh-input" \
      FAKE_SECURITY_MARKER="$TMPDIR/security-called" \
      FAKE_REFRESH_JSON='{"access_token":"api_access","expires_in":3600}' \
      FAKE_REFRESH_MODE="${3:-success}" \
      bash -c 'cd "$1" && bash "$2"' _ "$project" "$HOOK"
  }

  # CLAUDECODE and CODEX_THREAD_ID are the markers the agents' own shells carry.
  # Codex hook processes get neither, only CLAUDE_PLUGIN_ROOT, so codex_payload
  # relies on the turn_id that Codex puts in its hook payload.
  for platform_var in CODEX_PROJECT_DIR CODEX_THREAD_ID codex_payload CLAUDE_PROJECT_DIR CLAUDECODE antigravity; do
    case "$platform_var" in
      CODEX_*|codex_payload) dir=.codex ;; CLAUDE*) dir=.claude ;; *) dir=.agents ;;
    esac
    project="$TMPDIR/api-wrapper-$platform_var"
    mkdir -p "$project/$dir"
    printf '%s\n' 'access_token: "old_access"' 'refresh_token: "old_refresh"' 'token_expires_at: "2020-01-01T00:00:00Z"' 'client_id: "team_client"' 'auth_flow: "authorization_code_pkce"' > "$project/$dir/spotify-ads-api.local.md"
    output=$(run_api_hook "$project" "$platform_var")
    assert_eq "api() wrapper call refreshes ($dir)" "invoked" "$(cat "$TMPDIR/python-called" 2>/dev/null)"
    assert_eq "api() wrapper call stores token ($dir)" 'access_token: "api_access"' "$(grep '^access_token:' "$project/$dir/spotify-ads-api.local.md")"
    if [ "$dir" = .agents ]; then
      assert_eq "Antigravity api() refresh prints nothing" "" "$output"
    else
      assert_contains "api() refresh tells agent ($dir)" "refreshed automatically" "$(echo "$output" | jq -r '.systemMessage')"
    fi
  done

  project="$TMPDIR/api-wrapper-error"
  mkdir -p "$project/.codex"
  printf '%s\n' 'access_token: "old_access"' 'refresh_token: "old_refresh"' 'token_expires_at: "2020-01-01T00:00:00Z"' 'client_id: "team_client"' 'auth_flow: "authorization_code_pkce"' > "$project/.codex/spotify-ads-api.local.md"
  output=$(run_api_hook "$project" CODEX_PROJECT_DIR error)
  assert_contains "refresh failure surfaces helper stderr" "HTTP 503" "$(echo "$output" | jq -r '.systemMessage')"
  assert_eq "failed refresh leaves token" 'access_token: "old_access"' "$(grep '^access_token:' "$project/.codex/spotify-ads-api.local.md")"

  UV_ONLY_BIN="$TMPDIR/uv-only-bin"
  mkdir -p "$UV_ONLY_BIN"
  for utility in awk cat date dirname grep head jq mv rm sed tr; do
    ln -s "$(command -v "$utility")" "$UV_ONLY_BIN/$utility"
  done
  printf '%s\n' '#!/bin/sh' 'test "$1" = "run" || exit 98' 'printf invoked > "$FAKE_UV_MARKER"' 'cat > "$FAKE_REFRESH_INPUT"' 'printf "%s\n" "$FAKE_REFRESH_JSON"' > "$UV_ONLY_BIN/uv"
  chmod +x "$UV_ONLY_BIN/uv"

  project="$TMPDIR/pkce-uv-only"
  mkdir -p "$project/.codex"
  printf '%s\n' 'access_token: "old_access"' 'refresh_token: "old_refresh"' 'token_expires_at: "2020-01-01T00:00:00Z"' 'client_id: "team_client"' 'auth_flow: "authorization_code_pkce"' > "$project/.codex/spotify-ads-api.local.md"
  output=$(printf '%s' '{"tool_input":{"command":"curl -H '\''Authorization: Bearer old_access'\'' https://api-partner.spotify.com/ads/v3/businesses"}}' | \
    PATH="$UV_ONLY_BIN" \
    CODEX_PROJECT_DIR="$project" \
    CODEX_PLUGIN_ROOT="$FAKE_PLUGIN" \
    FAKE_UV_MARKER="$TMPDIR/uv-called" \
    FAKE_REFRESH_INPUT="$TMPDIR/uv-refresh-input" \
    FAKE_REFRESH_JSON='{"access_token":"uv_access","expires_in":3600}' \
    /bin/bash "$HOOK")
  assert_eq "uv fallback invoked" "invoked" "$(cat "$TMPDIR/uv-called")"
  assert_eq "uv refresh token passed on stdin" "old_refresh" "$(cat "$TMPDIR/uv-refresh-input")"
  assert_eq "uv fallback stores access token" 'access_token: "uv_access"' "$(grep '^access_token:' "$project/.codex/spotify-ads-api.local.md")"
  assert_eq "uv fallback stops the stale command" "deny" "$(echo "$output" | jq -r '.hookSpecificOutput.permissionDecision')"
else
  echo "  SKIP: jq not available, skipping PKCE hook integration tests"
fi

# ============================================================
# Summary
# ============================================================

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ] || exit 1
