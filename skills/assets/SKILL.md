---
name: assets
description: Upload, list, and manage Spotify Ads API creative assets — audio, video, and images for ad campaigns.
argument-hint: "upload <file_path> | list [audio|video|image] | get <asset_id>"
allowed-tools: ["Read", "Bash(\"${CLAUDE_PLUGIN_ROOT}/scripts/api-request.sh\" *)", "Bash(\"${CLAUDE_PLUGIN_ROOT}/scripts/openapi-op.sh\" *)", "Bash(\"${CLAUDE_PLUGIN_ROOT}/scripts/fetch-openapi-schema.sh\" *)", "Bash(curl *)", "Bash(jq *)", "Bash(date *)", "Bash(mktemp *)", "Bash(stat *)", "Bash(wc *)", "Bash(head *)", "Bash(tail *)", "Bash(sort *)", "Bash(uniq *)", "Bash(cut *)", "Bash(tr *)", "Bash(grep *)", "Bash(echo *)", "Bash(printf *)", "Bash(cat *)", "Bash(split *)", "Bash(basename *)", "Bash(dirname *)", "Bash(file *)", "AskUserQuestion"]
---

# Spotify Ads API — Asset Management

Upload, list, and retrieve creative assets (audio, video, images) for use in ads.

## Setup

Plugin root: `${CLAUDE_PLUGIN_ROOT}`. If that still reads as a `${...}` variable rather than an absolute path (Codex and Antigravity do not fill it in), the plugin root is the directory two levels above this SKILL.md. Wherever these instructions or the reference files write `<plugin-root>`, use that absolute path.

Send every Ads API request as one direct command. Do not define a shell function or alias for it, and do not put the path in a variable:

```bash
"<plugin-root>/scripts/api-request.sh" assets GET "ad_accounts/{ad_account_id}/campaigns?limit=50"
```

In the examples, `api <METHOD> <path> [json_body]` is shorthand for that command: replace `api` with `"<plugin-root>/scripts/api-request.sh" assets`.

Before the first Ads API v3 call, read and follow `<plugin-root>/skills/api-reference/references/live-openapi.md`.

Before sending any output to a human user, read and follow `<plugin-root>/skills/api-reference/references/language-standards.md`.

To retrieve settings values (TOKEN, AD_ACCOUNT_ID, AUTO_EXECUTE, BASE_URL, SDK_HEADER, SKILL_HEADER, PLUGIN_VERSION) for use outside API calls, run `api --env`. The output is eval-safe, so `eval $(api --env)` assigns them all.

## Parsing Arguments

The argument format is: `<operation> [arg]`
- `upload <file_path>` — Upload a new asset
- `list [audio|video|image]` — List assets, optionally filtered by type
- `get <asset_id>` — Get details of a specific asset
- If no argument, ask which operation.

---

## Operations

### `upload <file_path>`

Two-step process following the API's required flow.

#### Step 1: Detect asset type from file extension

| Extensions | Asset Type |
|------------|------------|
| `.mp3`, `.wav`, `.ogg` | AUDIO |
| `.mp4`, `.mov` | VIDEO |
| `.png`, `.jpg`, `.jpeg` | IMAGE |

If the extension doesn't match any of these, ask the user to specify the asset type.

#### Step 2: Prompt for name

Use AskUserQuestion to ask for the asset name (2-120 characters). Default to the filename without extension.

#### Step 3: Create asset metadata

```bash
api POST "ad_accounts/{ad_account_id}/assets" \
  '{"asset_type":"AUDIO","name":"my-creative"}'
```

Extract `id` from the response.

#### Step 4: Upload the file

> File uploads use raw curl (not the `api` wrapper) because they use multipart form data. Run `eval $(api --env)` before upload calls: it sets `TOKEN`, `AD_ACCOUNT_ID`, `BASE_URL`, `SDK_HEADER`, and `SKILL_HEADER` (already scoped to this skill). Keep `-H "$SDK_HEADER"` and `-H "$SKILL_HEADER"` on every upload call so the request stays attributable in reporting.

First, check the file size:

```bash
FILE_SIZE=$(stat -f%z "/path/to/file" 2>/dev/null || stat --printf="%s" "/path/to/file" 2>/dev/null || wc -c < "/path/to/file")
```

**If file is <= 20MB** — Simple upload:

```bash
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
  -H "$SDK_HEADER" \
  -H "$SKILL_HEADER" \
  -F "media=@/path/to/file" \
  -F "asset_type=AUDIO" \
  "$BASE_URL/ad_accounts/$AD_ACCOUNT_ID/assets/$ASSET_ID/upload"
```

**If file is > 20MB** — Chunked upload:

1. Start the chunked upload session:
```bash
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
  -H "$SDK_HEADER" \
  -H "$SKILL_HEADER" \
  -H "Content-Type: application/json" \
  "$BASE_URL/ad_accounts/$AD_ACCOUNT_ID/assets/$ASSET_ID/chunked_upload/start"
```
Extract `upload_session_id` and `max_chunk_size_mb` from the response.

2. Split the file into chunks:
```bash
CHUNK_DIR=$(mktemp -d)
split -b ${MAX_CHUNK_SIZE_MB}m /path/to/file "$CHUNK_DIR/chunk_"
```

3. Upload each chunk (numbered starting from 1):
```bash
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
  -H "$SDK_HEADER" \
  -H "$SKILL_HEADER" \
  -F "media=@$CHUNK_DIR/chunk_aa" \
  -F "upload_section=1" \
  "$BASE_URL/ad_accounts/$AD_ACCOUNT_ID/assets/$ASSET_ID/chunked_upload/transfer"
```

4. Complete the chunked upload:
```bash
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
  -H "$SDK_HEADER" \
  -H "$SKILL_HEADER" \
  -H "Content-Type: application/json" \
  -d '{"upload_session_id":"<session_id>","number_of_sections":<total_chunks>}' \
  "$BASE_URL/ad_accounts/$AD_ACCOUNT_ID/assets/$ASSET_ID/chunked_upload/complete"
```

5. Clean up temp chunks:
```bash
rm -rf "$CHUNK_DIR"
```

#### Step 5: Poll for processing status

After upload, poll `GET /assets/{id}` until status changes from `PROCESSING` to `READY` or `REJECTED`. Poll every 3 seconds, max 60 seconds.

```bash
api GET "ad_accounts/{ad_account_id}/assets/$ASSET_ID"
```

Check the `status` field in the response. If still `PROCESSING`, wait 3 seconds and retry.

#### Step 6: Display result

Show the final asset details:
- **Asset ID** — the UUID
- **Name** — the asset name
- **Type** — AUDIO, VIDEO, or IMAGE
- **Status** — READY, PROCESSING, or REJECTED
- **URL** — if available (when status is READY)
- **Duration** — for audio/video assets
- **Dimensions** — for image/video assets
- **Aspect ratio** — for video/image assets

If the asset was REJECTED, explain that the file may not meet format requirements and suggest checking the supported formats section below.

---

### `list [audio|video|image]`

List assets in the account, optionally filtered by type.

```bash
api GET "ad_accounts/{ad_account_id}/assets?asset_types=AUDIO&limit=50&sort_direction=DESC"
```

If no type filter is provided, omit the `asset_types` parameter to list all assets.

Format as table:

| ID | Name | Type | Status | Duration/Dimensions | Created |
|----|------|------|--------|---------------------|---------|

- For audio assets: show duration
- For video assets: show duration and dimensions
- For image assets: show dimensions
- Filter out archived assets unless the user specifically asks for them

If `continuation_token` is present in the response, note that more assets exist.

---

### `get <asset_id>`

Get full details of a specific asset.

```bash
api GET "ad_accounts/{ad_account_id}/assets/$ASSET_ID"
```

Display all fields in readable format:
- For **audio**: show name, type, status, duration, URL
- For **video**: show name, type, status, duration, aspect ratio, dimensions, has_audio, URL
- For **image**: show name, type, status, dimensions, aspect ratio, URL

---

## Supported Formats

| Type | Formats | Recommendations |
|------|---------|-----------------|
| Audio | MP3, WAV, OGG | 128kbps+, 44.1kHz+ sample rate |
| Video | MP4, MOV | Aspect ratios: 16:9, 1.91:1, 1:1, 9:16 |
| Image | PNG, JPEG | — |

- **Max file size (simple upload):** 20MB
- **Asset naming:** 2-120 characters

## Execution Behavior

- If `auto_execute` is `true`, execute each API call directly.
- If `auto_execute` is `false`, present the curl command and ask for confirmation before executing.
- Display responses in readable format.
- On error, show the error message from the response body.
