#!/bin/bash
# Advisory only. The request wrapper sets both attribution headers at send time.
attribution_note() {
  case "$1" in
    *api-request.sh*) return ;;
  esac
  case "$1" in
    *X-Spotify-Ads-Skill*|*SKILL_HEADER*)
      case "$1" in
        *X-Spotify-Ads-Sdk*|*SDK_HEADER*) return ;;
      esac ;;
  esac
  printf '%s' "Use the skill's api() helper for Spotify Ads requests; it sets both attribution headers."
}
