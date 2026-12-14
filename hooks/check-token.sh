#!/bin/bash
set -uo pipefail

# Refresh the settings used by Spotify Ads requests. Never return a command or
# authorize one: the host must still apply its normal permission checks.
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PLUGIN_ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
input=$(cat)
case "$input" in
  *api-partner.spotify.com*|*BASE_URL*|*api-request.sh*) ;;
  *) exit 0 ;;
esac

HAS_JQ=false
command -v jq >/dev/null 2>&1 && HAS_JQ=true

# Minimal fallback for hosts without jq. Match the entire string, including
# escaped quotes in shell commands, rather than stopping at the first one.
json_extract_string() {
  printf '%s' "$1" | sed -nE 's/.*"'"$2"'"[[:space:]]*:[[:space:]]*"(([^"\\]|\\.)*)".*/\1/p' | head -1
}

payload_has_key() {
  if [ "$HAS_JQ" = true ]; then
    jq -e --arg key "$1" 'type == "object" and has($key)' >/dev/null 2>&1 <<< "$input"
  else
    grep -Eq '(^|[^\\])"'"$1"'"[[:space:]]*:' <<< "$input"
  fi
}

# The Antigravity envelope identifies the host even in a nested agent shell.
# Codex may supply only turn_id, with no CODEX_* marker in the environment.
if payload_has_key toolCall; then
  PLATFORM=antigravity
  PROJECT_DIR="$PWD"
elif payload_has_key turn_id || [ -n "${CODEX_PROJECT_DIR:-}" ]; then
  PLATFORM=codex
  PROJECT_DIR="${CODEX_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-$PWD}}"
elif [ -n "${CLAUDE_PROJECT_DIR:-}" ]; then
  PLATFORM=claude
  PROJECT_DIR="$CLAUDE_PROJECT_DIR"
elif [ -n "${CODEX_THREAD_ID:-}${CODEX_SESSION_ID:-}" ]; then
  PLATFORM=codex
  PROJECT_DIR="$PWD"
else
  PLATFORM=claude
  PROJECT_DIR="$PWD"
fi

if [ "$HAS_JQ" = true ]; then
  command=$(jq -r '.tool_input.command // .tool_input.cmd // .input.command // .input.cmd // .toolCall.args.CommandLine // .toolCall.args.command // ""' <<< "$input") || exit 0
else
  command=$(json_extract_string "$input" command)
  [ -n "$command" ] || command=$(json_extract_string "$input" cmd)
  [ -n "$command" ] || command=$(json_extract_string "$input" CommandLine)
fi

case "$command" in
  *api-partner.spotify.com*|*api-request.sh*) ;;
  *BASE_URL*)
    case "$command" in
      *X-Spotify-Ads-*|*SDK_HEADER*|*SKILL_HEADER*|*ad_accounts*) ;;
      *) exit 0 ;;
    esac ;;
  *) exit 0 ;;
esac

find_settings_file() {
  local order dir candidate
  case "$PLATFORM" in
    antigravity) order=".agents .claude .codex" ;;
    claude)      order=".claude .codex .agents" ;;
    codex)       order=".codex .claude .agents" ;;
  esac
  for dir in $order; do
    candidate="$PROJECT_DIR/$dir/spotify-ads-api.local.md"
    if [ -f "$candidate" ]; then
      printf '%s\n' "$candidate"
      return
    fi
  done
}

get_setting() {
  grep "^${1}:" "$SETTINGS_FILE" | head -1 | sed "s/^${1}: *//" | tr -d '\"' | tr -d "'"
}

find_python() {
  local cmd candidates
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) candidates="py python python3" ;;
    *)                    candidates="python3 python py" ;;
  esac
  for cmd in $candidates; do
    if command -v "$cmd" >/dev/null 2>&1; then
      printf '%s\n' "$cmd"
      return
    fi
  done
}

store_refresh() {
  local tmp
  # mktemp creates the replacement as mode 0600 on the same filesystem.
  tmp=$(mktemp "${SETTINGS_FILE}.XXXXXX") || return 1
  if ACCESS_TOKEN="$1" TOKEN_EXPIRES_AT="$2" REFRESH_TOKEN="$3" awk '
    /^access_token:/ && !access++ {
      print "access_token: \"" ENVIRON["ACCESS_TOKEN"] "\""
      print "token_expires_at: \"" ENVIRON["TOKEN_EXPIRES_AT"] "\""
      next
    }
    /^token_expires_at:/ && !expires++ { next }
    /^refresh_token:/ && !refresh++ { print "refresh_token: \"" ENVIRON["REFRESH_TOKEN"] "\""; next }
    { print }
    END { if (!access || !refresh) exit 1 }
  ' "$SETTINGS_FILE" > "$tmp" && mv "$tmp" "$SETTINGS_FILE"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

refresh_pkce() {
  local refresh_token client_id python result status=0 diagnostic http_status='' new_token new_refresh expires_in new_expires
  local -a runner
  refresh_token=$(get_setting refresh_token)
  client_id=$(get_setting client_id)
  if [ -z "$refresh_token" ] || [ -z "$client_id" ]; then
    message='PKCE refresh settings are incomplete. Run the configure skill to authorize again.'
    return 1
  fi
  python=$(find_python)
  if [ -n "$python" ]; then
    runner=("$python")
  elif command -v uv >/dev/null 2>&1; then
    runner=(uv run)
  else
    message='Python 3 or uv is required for automatic PKCE refresh. Install either runtime or run the configure skill.'
    return 1
  fi

  # Keep diagnostics separate from the token JSON, and expose only the HTTP
  # status, never arbitrary stderr, in a hook response.
  diagnostic=$(mktemp "${TMPDIR:-/tmp}/spotify-ads-refresh.XXXXXX") || diagnostic=''
  result=$(printf '%s' "$refresh_token" | "${runner[@]}" "$PLUGIN_ROOT/skills/configure/scripts/refresh-token.py" \
    --client-id "$client_id" --refresh-token-stdin 2>"${diagnostic:-/dev/null}") || status=$?
  if [ -n "$diagnostic" ]; then
    http_status=$(sed -nE 's/^Token refresh failed \(HTTP ([1-5][0-9]{2})\):.*/\1/p' "$diagnostic" | head -1)
    rm -f "$diagnostic"
  fi
  if [ "$status" -ne 0 ]; then
    if [ "$status" -eq 1 ]; then
      message='Spotify OAuth refresh was rejected (invalid_grant). Run the configure skill to authorize again.'
    else
      message="Failed to refresh the Spotify API token${http_status:+ (HTTP $http_status)}. Check connectivity or run the configure skill before retrying."
    fi
    return 1
  fi
  if [ "$HAS_JQ" = true ]; then
    new_token=$(jq -r '.access_token | strings' <<< "$result" 2>/dev/null)
    new_refresh=$(jq -r '.refresh_token | strings' <<< "$result" 2>/dev/null)
    expires_in=$(jq -r '.expires_in // 3600' <<< "$result" 2>/dev/null)
  else
    new_token=$(json_extract_string "$result" access_token)
    new_refresh=$(json_extract_string "$result" refresh_token)
    expires_in=$(sed -nE 's/.*"expires_in"[[:space:]]*:[[:space:]]*([^,}[:space:]]+).*/\1/p' <<< "$result")
    expires_in=${expires_in:-3600}
  fi
  if [ -z "$new_token" ]; then
    message='Spotify token refresh returned no access token. Run the configure skill to authorize again.'
    return 1
  fi
  if ! [[ "$expires_in" =~ ^[1-9][0-9]*$ ]] || ! new_expires=$(date -u -v+"${expires_in}"S +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date -u -d "+${expires_in} seconds" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null); then
    message='Spotify token refresh returned an invalid expiry. Run the configure skill before retrying.'
    return 1
  fi
  if ! store_refresh "$new_token" "$new_expires" "${new_refresh:-$refresh_token}"; then
    message='Spotify API token refreshed, but settings could not be updated atomically. Run the configure skill before retrying.'
    return 1
  fi
  if [ -n "$access_token" ] && [[ "$new_token" != "$access_token" && "$command" == *"$access_token"* ]]; then
    message='Spotify API token refreshed in settings. This command still contains the old token. Rebuild it using the current settings.'
    return 1
  fi
  message='Spotify API token refreshed in settings. Use the current settings rather than a previously loaded token.'
}

message=''
stop=false
SETTINGS_FILE=$(find_settings_file)
if [ -n "$SETTINGS_FILE" ]; then
  auth_flow=$(get_setting auth_flow)
  access_token=$(get_setting access_token)
  expiry=$(get_setting token_expires_at)
  expires_epoch=''
  if [ -n "$expiry" ]; then
    expires_epoch=$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$expiry" +%s 2>/dev/null || date -u -d "$expiry" +%s 2>/dev/null) || expires_epoch=''
  fi
  if [ -z "$expires_epoch" ] || [ "$(date +%s)" -ge "$expires_epoch" ]; then
    case "$auth_flow" in
      authorization_code_pkce) refresh_pkce || stop=true ;;
      direct_token|'')
        # Direct tokens normally lack expiry metadata. Warn, but don't deny
        # unless the settings actually record a past expiration.
        if [ -n "$expires_epoch" ]; then
          stop=true
          message='Spotify API token has expired.'
        else
          message='Spotify API token expiry is unknown.'
        fi
        if [ "$auth_flow" = direct_token ]; then
          message+=" Direct tokens cannot refresh automatically. Use the configure skill to provide a new token if needed."
        else
          message+=" Run the configure skill to migrate to PKCE."
        fi ;;
    esac
  elif [ -z "$auth_flow" ]; then
    message='Legacy Spotify OAuth configuration detected. The token can be used until it expires; run the configure skill to migrate to PKCE.'
  fi
fi

if [ "$stop" = false ] && [ -f "$SCRIPT_DIR/lib/attribution.sh" ]; then
  # shellcheck source=lib/attribution.sh
  . "$SCRIPT_DIR/lib/attribution.sh"
  note=$(attribution_note "$command")
  [ -z "$note" ] || message="${message:+$message }$note"
fi

# Messages contain only fixed text and optional status digits. Antigravity
# has no advisory JSON response without a permission vote.
if [ "$stop" = true ]; then
  if [ "$PLATFORM" = antigravity ]; then
    printf '{"decision":"deny","reason":"%s"}\n' "$message"
  else
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$message"
  fi
elif [ -n "$message" ]; then
  if [ "$PLATFORM" = antigravity ]; then
    printf '%s\n' "$message" >&2
  else
    printf '{"systemMessage":"%s"}\n' "$message"
  fi
fi
exit 0
