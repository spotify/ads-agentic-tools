# Example: Pulling an Aggregate Report

These examples use the shared request wrapper, which loads settings and injects authentication and attribution headers. `api` below is shorthand for `"<plugin-root>/scripts/api-request.sh" api-reference`: run that full command each time, with `<plugin-root>` replaced by the plugin root given in the api-reference SKILL.md, and do not define it as a shell function.

This example shows how to pull aggregated campaign performance metrics.

## Get Lifetime Ad Set Metrics

**Important:** The `fields` parameter must use **repeated parameter names** (`fields=X&fields=Y`), NOT comma-separated values. The parameter is called `fields`, NOT `report_fields`.

```bash
api GET "ad_accounts/{ad_account_id}/aggregate_reports?\
entity_type=AD_SET&\
fields=IMPRESSIONS&fields=SPEND&fields=CLICKS&fields=REACH&fields=FREQUENCY&fields=COMPLETES&\
granularity=LIFETIME&\
limit=50"
```

**Expected Response (200):**
```json
{
  "continuation_token": null,
  "report_start": "2025-01-01T00:00:00Z",
  "report_end": "2025-03-31T23:59:59Z",
  "granularity": "LIFETIME",
  "rows": [
    {
      "entity_type": "AD_SET",
      "entity_id": "a1b2c3d4-e5f6-7890-abcd-ef1234567890",
      "entity_name": "Summer Sale - Audio US 18-34",
      "entity_status": "ACTIVE",
      "start_time": "2025-01-01T00:00:00Z",
      "end_time": "2025-03-31T23:59:59Z",
      "stats": [
        { "field_type": "IMPRESSIONS", "field_value": 15234.0 },
        { "field_type": "SPEND", "field_value": 4500000.0 },
        { "field_type": "CLICKS", "field_value": 312.0 },
        { "field_type": "REACH", "field_value": 12100.0 },
        { "field_type": "FREQUENCY", "field_value": 1.26 },
        { "field_type": "COMPLETES", "field_value": 8450.0 }
      ]
    }
  ],
  "warnings": []
}
```

**Key notes on field values:**
- `field_value` is a **float** (e.g., `15234.0`, `0.0`), NOT a string.
- `SPEND` from `aggregate_reports` is already in account currency. Do not divide by 1,000,000.
- Rows with zero impressions are common — filter them out for cleaner output.

## Get Daily Campaign Metrics with Date Range

When using `DAY` granularity, the date range must be within 90 days and both dates must use UTC midnight timestamps. Do not send date ranges with `LIFETIME`.
When using `HOUR` granularity, the date range must be within the last 2 weeks.

```bash
api GET "ad_accounts/{ad_account_id}/aggregate_reports?\
entity_type=CAMPAIGN&\
fields=IMPRESSIONS&fields=SPEND&fields=CLICKS&fields=REACH&\
report_start=2025-01-01T00:00:00Z&\
report_end=2025-01-31T00:00:00Z&\
granularity=DAY&\
limit=50"
```

## Paginating Large Reports

If `continuation_token` is non-null, there are more results. Pass it as a query parameter:

```bash
api GET "ad_accounts/{ad_account_id}/aggregate_reports?\
entity_type=CAMPAIGN&\
fields=IMPRESSIONS&fields=SPEND&\
granularity=LIFETIME&\
continuation_token=eyJsYXN0...&\
limit=50"
```

## Valid Fields for Aggregate Reports

These are the valid values for the `fields` parameter on aggregate/insight report endpoints:

`IMPRESSIONS`, `SPEND`, `CLICKS`, `REACH`, `FREQUENCY`, `LISTENERS`, `NEW_LISTENERS`,
`STREAMS`, `COMPLETES`, `COMPLETION_RATE`, `STARTS`, `FIRST_QUARTILES`, `MIDPOINTS`,
`THIRD_QUARTILES`, `VIDEO_VIEWS`, `CTR`, `OFF_SPOTIFY_IMPRESSIONS`

**Do NOT use async report metric names** like `AD_COMPLETES`, `CPM`, `IMPRESSIONS_ON_SPOTIFY` — those are only for the async CSV report endpoint.

## Creating an Async CSV Report

For large datasets, use async reports. Note: async reports use **different metric names** than aggregate reports.

```bash
api POST "ad_accounts/{ad_account_id}/async_reports" \
  '{
    "name": "january_2025_report",
    "granularity": "DAY",
    "dimensions": ["CAMPAIGN_NAME", "AD_SET_NAME", "AD_NAME"],
    "metrics": ["IMPRESSIONS_ON_SPOTIFY", "SPEND", "CLICKS", "REACH", "FREQUENCY"],
    "report_start": "2025-01-01T00:00:00Z",
    "report_end": "2025-01-31T00:00:00Z",
    "statuses": ["ACTIVE", "COMPLETED"]
  }'
```

Then check status with the returned report ID:

```bash
api GET "ad_accounts/{ad_account_id}/async_reports/$REPORT_ID"
```
