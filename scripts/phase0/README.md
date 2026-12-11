# Phase 0 prerequisite checks

Two things must be known before any mapper code is written. Both need credentials that the
assistant does not have, so you run them.

## 1. Dynatrace ingest and historical spans (`dt_ingest_test.py`)

Answers: does the tenant accept OTLP/protobuf with my token, and **how old can a span be**?
Dynatrace does not document a maximum span age, and this bridge exports reconstructed
historical spans, so it has to be tested.

```bash
python3 -m venv .venv && . .venv/bin/activate
pip install opentelemetry-sdk opentelemetry-exporter-otlp-proto-http

export DT_ENV_URL=https://<env-id>.live.dynatrace.com   # .live., not .apps.
read -s DT_API_TOKEN && export DT_API_TOKEN              # paste token; not echoed or stored
python scripts/phase0/dt_ingest_test.py
```

Token scope: `openTelemetryTrace.ingest` for a classic `dt0c01.*` token (Access Tokens app >
Generate new token), or `openpipeline:traces:ingest` for a platform `dt0s16.*` token. The script
picks `Api-Token` or `Bearer` from the prefix. A `dtctl` OAuth login does **not** carry an ingest
scope, so it cannot be used for this test.

It sends five spans dated now, 2 days, 7 days, 30 days and 90 days ago, then prints **five narrow
DQL queries**, one per span, each covering a one-hour window around that span. Keep them narrow:
`fetch spans` bills by bytes scanned, and a single 100-day window can scan a very large amount.
Wait about a minute, then run each (Notebooks, or `dtctl query '<dql>'`).

| Rows returned | Meaning |
|---|---|
| a row for each of the 5 | Old spans are stored. File import can use original timestamps. |
| `now` and `2d` only (or similar) | There is an age cutoff. Record where it falls. File import keeps `--shift-to-now`. |
| none | Ingest itself is failing. Check the HTTP result lines and the token scope first. |

HTTP 200 only means "received and will be processed", so a missing row with an `accepted`
line is a real finding, not a script error.

## 2. App Insights inspection (`appinsights_inspect.kql`)

Run the queries one at a time in Application Insights > Logs. They are read-only and do not
project message text. Query 4 is the important one: it lists every agent name, its ID, and the
channels it appears on.

Also confirm the resource is **workspace-based**. A classic resource cannot be queried by the
bridge's resource-context call.

```bash
az resource show --ids <app-insights-resource-id> \
  --query "properties.{ingestionMode:IngestionMode, workspace:WorkspaceResourceId}" -o json
```

`workspace` must be non-empty. `ingestionMode` should be `LogAnalytics`.

## What to bring back

- The `dt_ingest_test.py` output, plus how many of the five rows the DQL query returned.
- Results of queries 4, 5, 6 and 8 (names and counts only).
- The `az resource show` output.
