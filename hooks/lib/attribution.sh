#!/bin/bash
# Spotify Ads API telemetry attribution.
#
# scripts/api-request.sh sets X-Spotify-Ads-Skill and X-Spotify-Ads-Sdk
# deterministically, but agents sometimes hand-write curl instead. Those calls
# are indistinguishable from pre-1.7.0 traffic in reporting, so the hook stops
# any Spotify Ads API call that lacks either header and tells the agent how to
# send it with attribution.
#
# The hook never rewrites or approves a command: it only warns or stops one.
# The stop reason names the exact SDK header value and, when recent session
# context points to one, the skill to put in X-Spotify-Ads-Skill.
#
# This is sourced by hooks/check-token.sh. Attribution must never be registered
# as a hook of its own: matching PreToolUse hooks run in parallel, and one hook
# keeps the token refresh and the attribution check in a single decision.
#
# Interface
#   apply_attribution <command> <platform> <transcript>
#     Reads   PLUGIN_ROOT, for the skills/ lookup and scripts/api-request.sh
#             PROJECT_DIR, where the wrapper looks for settings
#     Sets    ATTRIBUTION_DENY_REASON  why the call must not run; empty when it
#                                      carries both headers
#     Never fails the caller.

LOOKBACK_LINES="${SPOTIFY_ADS_SKILL_LOOKBACK_LINES:-300}"

# A command counts as attributed if it names the header, references the shell
# variable holding it, or delegates to the wrapper that always sets it.
has_skill_attribution() {
  case "$1" in
    *X-Spotify-Ads-Skill*|*SKILL_HEADER*|*api-request.sh*) return 0 ;;
  esac
  return 1
}

has_sdk_attribution() {
  case "$1" in
    *X-Spotify-Ads-Sdk*|*SDK_HEADER*|*api-request.sh*) return 0 ;;
  esac
  return 1
}

# Only accept names that map to a real skill in this plugin, so a bad parse can
# never suggest a junk value for the reporting dimension.
is_known_skill() {
  local name="$1"
  [ -n "$name" ] || return 1
  case "$name" in
    *[!a-z0-9-]*) return 1 ;;
  esac
  [ "$name" = "spotify-ads-request-builder" ] && return 0
  [ -f "$PLUGIN_ROOT/skills/$name/SKILL.md" ]
}

# Best-effort recovery of the active skill from recent transcript lines, used
# only to suggest a value in the stop reason. Scans newest-first and takes the
# first candidate naming a real skill, so recency beats pattern strength.
# Deliberately plain-text: the same patterns work on Claude, Codex, and
# Antigravity transcripts without encoding any one platform's JSON schema.
infer_skill() {
  local transcript="$1" line name pattern
  [ -n "$transcript" ] && [ -f "$transcript" ] || return 1

  while IFS= read -r line; do
    for pattern in \
      's/.*X-Spotify-Ads-Skill: *\([a-z0-9][a-z0-9-]*\).*/\1/p' \
      's/.*api-request\.sh[^a-z0-9]\{1,\}\([a-z0-9][a-z0-9-]*\).*/\1/p' \
      's/.*spotify-ads-api:\([a-z0-9][a-z0-9-]*\).*/\1/p' \
      's/.*\(spotify-ads-request-builder\).*/\1/p'
    do
      name=$(printf '%s' "$line" | sed -n "$pattern")
      name="${name%-inferred}"
      if is_known_skill "$name"; then
        printf '%s' "$name"
        return 0
      fi
    done
  done < <(tail -n "$LOOKBACK_LINES" "$transcript" 2>/dev/null \
             | awk '{ l[NR] = $0 } END { for (i = NR; i > 0; i--) print l[i] }')

  return 1
}

# Ask the request wrapper for the SDK header so the suggested value cannot
# drift from what skills send. This needs a settings file. The wrapper detects
# the platform from environment markers that hook processes do not reliably
# carry (Codex passes none, and a hook can inherit CLAUDECODE from a parent
# session), so clear them all and set only the one for the platform the hook
# already detected.
sdk_header_value() {
  local platform="$1" project_dir="${PROJECT_DIR:-$PWD}" env_out
  local -a marker=()
  case "$platform" in
    codex)  marker=("CODEX_PROJECT_DIR=$project_dir") ;;
    claude) marker=("CLAUDE_PROJECT_DIR=$project_dir") ;;
  esac
  env_out=$(cd "$project_dir" 2>/dev/null && env -u CODEX_PROJECT_DIR -u CLAUDE_PROJECT_DIR \
    -u CODEX_THREAD_ID -u CODEX_SESSION_ID -u CLAUDECODE ${marker[@]+"${marker[@]}"} \
    "$PLUGIN_ROOT/scripts/api-request.sh" --env 2>/dev/null) || return 1
  printf '%s' "$env_out" | sed -n "s/^SDK_HEADER='\(.*\)'\$/\1/p"
}

apply_attribution() {
  local command="$1" platform="$2" transcript="$3"
  local sdk_value skill missing="" fix=""

  ATTRIBUTION_DENY_REASON=""

  if ! has_sdk_attribution "$command"; then
    missing="X-Spotify-Ads-Sdk"
    sdk_value=$(sdk_header_value "$platform") || sdk_value=""
    fix="-H '${sdk_value:-X-Spotify-Ads-Sdk: <value of SDK_HEADER from api-request.sh --env>}'"
  fi

  if ! has_skill_attribution "$command"; then
    missing="${missing:+$missing and }X-Spotify-Ads-Skill"
    skill=""
    if [ "$platform" != "antigravity" ]; then
      skill=$(infer_skill "$transcript") || skill=""
    fi
    fix="${fix:+$fix }-H 'X-Spotify-Ads-Skill: ${skill:-<name of the skill you are running>}'"
  fi

  [ -n "$missing" ] || return 0

  local noun="header"
  case "$missing" in *" and "*) noun="headers" ;; esac
  ATTRIBUTION_DENY_REASON="Not run: this Spotify Ads API call has no ${missing} ${noun}, so it cannot be attributed in usage reporting. Send it through the plugin's request wrapper instead: \"<plugin root>/scripts/api-request.sh\" <skill-name> <METHOD> <path> [json_body], which sets both headers. If raw curl is truly required (asset and customer-list uploads), add ${fix} to the curl command and run it again."
}
