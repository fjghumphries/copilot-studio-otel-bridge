# Copilot Studio bridge: source and configuration reference

Reads Microsoft Copilot Studio telemetry from Azure Application Insights, rebuilds it as hierarchical OpenTelemetry traces and exports them to Dynatrace (OpenTelemetry `gen_ai.*` conventions), Arize AX (OpenInference) and/or any OTLP endpoint. For the overview, limits and Azure deployment see the [repository README](../README.md) and [deploy/azure](../deploy/azure/README.md).

```
Raw events → Reconstruct trace trees → Map attributes → Export via OTLP → Dynatrace / Arize AX / OTLP
```

## Entry points

| | Continuous bridge service | File import |
|---|---|---|
| Command | `python -m src.main` (add `--once` for one cycle) | `python scripts/import_file.py <files>` |
| Data source | Live KQL queries against Application Insights | JSON exported from Application Insights |
| Settings | `BridgeSettings`: export targets plus Azure and polling | `ExportSettings`: export targets only |
| Needs Azure credentials | Yes (`DefaultAzureCredential`, Monitoring Reader on the resource) | No |

## Install

Python 3.10 or newer.

```bash
cd copilot-insights-bridge
pip install .              # runtime
pip install -e ".[dev]"    # plus pytest, ruff, mypy
```

## Export targets

Targets are **inferred from the credentials you set**. Override with `BRIDGE_EXPORT_TARGETS=dynatrace,arize,otlp`.

| Target | Set | Transport | Attribute convention |
|---|---|---|---|
| Dynatrace | `BRIDGE_DT_ENDPOINT`, `BRIDGE_DT_API_TOKEN` | OTLP/HTTP, binary protobuf, no compression | `gen_ai.*` |
| Arize AX | `BRIDGE_ARIZE_SPACE_ID`, `BRIDGE_ARIZE_API_KEY` | OTLP/gRPC to `otlp.arize.com:443` (HTTP opt-in, unverified) | OpenInference |
| Generic OTLP | `BRIDGE_OTLP_ENDPOINT` (+ `BRIDGE_OTLP_HEADERS`) | OTLP/HTTP, `/v1/traces` appended | `gen_ai.*` |

`BRIDGE_SEMCONV` chooses the convention: `genai`, `openinference` or `both`. The default follows the targets: Arize only gives `openinference`, Dynatrace or OTLP only gives `genai`, Arize plus another target gives `both` (one span carrying both attribute sets).

### Dynatrace

- URL on the **`.live.`** host with no path; the `.apps.` host returns 404. The bridge appends `/api/v2/otlp/v1/traces`.
- Platform token `dt0s16.*` (scope `openpipeline:traces:ingest`) is sent as `Bearer`; access token `dt0c01.*` (scope `openTelemetryTrace.ingest`) as `Api-Token`. `BRIDGE_DT_AUTH_SCHEME` overrides the choice.
- Dynatrace answers HTTP 200 and **silently discards spans older than roughly 30 to 60 minutes** (measured on one tenant). With Dynatrace as a target the bridge therefore clamps its query window to 25 minutes (`BRIDGE_MAX_SPAN_AGE_MINUTES` overrides) and logs a warning when it skips older data. The import script refuses stale traces unless you pass `--shift-to-now` or `--allow-stale`.

## Configuration reference

All variables use the `BRIDGE_` prefix. Examples: [.env.example](.env.example) (targets and common options) and [.env.bridge.example](.env.bridge.example) (full bridge service).

**Export**

| Variable | Default | Description |
|---|---|---|
| `BRIDGE_EXPORT_TARGETS` | inferred | Comma list of `dynatrace`, `arize`, `otlp` |
| `BRIDGE_SEMCONV` | by target | `genai`, `openinference` or `both` |
| `BRIDGE_CAPTURE_CONTENT` | `true` | Export prompts and responses. **Not redacted**; mask downstream or set `false` |
| `BRIDGE_SERVICE_NAME` | `copilot-studio` | `service.name` on the spans |
| `BRIDGE_AGENT_NAME` | none | Fallback agent name when Application Insights gives none |
| `BRIDGE_MODEL_NAME` | none | Opt-in `gen_ai.request.model` on `chat` spans; Copilot Studio exposes no model |
| `BRIDGE_DT_ENDPOINT`, `BRIDGE_DT_API_TOKEN`, `BRIDGE_DT_AUTH_SCHEME` | none, none, `auto` | Dynatrace (see above) |
| `BRIDGE_MAX_SPAN_AGE_MINUTES` | 25 with Dynatrace, else off | Oldest span the bridge will export |
| `BRIDGE_ARIZE_SPACE_ID`, `BRIDGE_ARIZE_API_KEY`, `BRIDGE_ARIZE_PROJECT_NAME`, `BRIDGE_ARIZE_PROTOCOL` | none, none, `copilot-studio`, `grpc` | Arize AX |
| `BRIDGE_OTLP_ENDPOINT`, `BRIDGE_OTLP_HEADERS` | none | Generic OTLP/HTTP, headers as `k1=v1,k2=v2` |

**Bridge service**

| Variable | Default | Description |
|---|---|---|
| `BRIDGE_APPINSIGHTS_RESOURCE_ID` | required | Full Azure resource ID of a workspace-based Application Insights resource |
| `BRIDGE_POLL_INTERVAL_MINUTES` | `5` | Polling interval |
| `BRIDGE_INITIAL_LOOKBACK_HOURS` | `24` | First-run lookback (clamped by the span age limit for Dynatrace) |
| `BRIDGE_INGESTION_LAG_SECONDS` | `300` | The query window ends this far in the past, so late-arriving events are included |
| `BRIDGE_EXCLUDE_DESIGN_MODE` | `true` | Drop test-canvas traffic (`DesignMode=True`) |
| `BRIDGE_CURSOR_PATH` | `.bridge_cursor.json` | Cursor file; must be on persistent storage and used by one instance only |
| `BRIDGE_BUFFER_GRACE_SECONDS` | `0` | Above 0, hold events in memory so a turn split across cycles merges into one trace |
| `BRIDGE_LOG_FORMAT` | `text` | `text` or `json` |
| `BRIDGE_MAX_CONSECUTIVE_FAILURES`, `BRIDGE_BACKOFF_BASE_SECONDS`, `BRIDGE_BACKOFF_MAX_SECONDS` | `5`, `60`, `900` | Failure escalation and exponential backoff |
| `BRIDGE_HEALTH_CHECK_ENABLED`, `BRIDGE_HEALTH_CHECK_PORT` | `true`, `8080` | `/health` and `/ready` endpoints |

### Health checks

- `GET /health` returns 200 (healthy or degraded) or 503 (unhealthy: no run yet, too many consecutive failures, or stale).
- `GET /ready` returns 200 after the first successful cycle (use it as a readiness or startup probe).

### Resilience

- **Cursor resume:** on restart the bridge continues from its high-water mark. The cursor is written with a temp file and `os.replace`.
- **Backoff:** failed cycles retry with exponential backoff (base 60 s, cap 900 s).
- **Buffering:** with `BRIDGE_BUFFER_GRACE_SECONDS > 0`, cursor advancement is held back to the oldest buffered event so a crash re-queries it. A scheduled job cannot use this (no memory between runs).

## Import a file

```bash
python scripts/import_file.py data.json                              # statistics + gap analysis
python scripts/import_file.py data.json --export --shift-to-now      # export to the configured targets
python scripts/import_file.py data.json --export --target dynatrace --target arize
```

| Option | Effect |
|---|---|
| `--stats` / `--diagnose` | Only the statistics, or only the reconstruction gap analysis |
| `--export` | Send traces to the configured targets |
| `--target` | Repeatable: `dynatrace`, `arize`, `otlp`. Default: inferred from credentials |
| `--shift-to-now` | Shift timestamps so the latest span ends now. Needed for Dynatrace and Arize with historical data |
| `--allow-stale` | Export old traces anyway (Dynatrace will drop them) |
| `--include-design-mode` | Keep test-canvas traffic |

To get data out of Application Insights: Logs, run `customEvents | where timestamp > ago(7d) | order by timestamp asc`, then Export, JSON. The loader auto-detects four formats: SDK table (`{"tables": [{"columns", "rows"}]}`), Azure CLI table (positional rows), an event array, and flat row-dicts.

## How it works

```
Application Insights customEvents
  → extraction/      KQL via LogsQueryClient, or file loader
  → reconstruction/  TraceTreeBuilder: flat events → SpanNode trees, one per user turn
  → transformation/  GenAIMapper, OpenInferenceMapper, or both (CompositeMapper)
  → export/          SpanBuilder + one OTLP exporter per target
```

### Reconstruction

- Events are grouped by `conversation_id` and split into a new trace at each `BotMessageReceived` that is a user message.
- `TopicStart`/`TopicEnd` pairs become time windows; events are assigned to the most recently started overlapping window. Topics without a `TopicEnd` close implicitly.
- The agent name comes from `cloud_RoleInstance` (fallback `recipientName`), the ID from `recipientId`, the version from `application_Version`. These propagate to every span in the trace except sub-agent nodes.

### Span mapping

| Copilot Studio | `gen_ai.*` | OpenInference |
|---|---|---|
| Turn root | `invoke_agent <agent>` | `AGENT` |
| Topic window | `invoke_workflow <topic>` | `CHAIN` |
| `Action` event, invoke-style topic action | `execute_tool <tool>` | `TOOL` |
| Question, message, condition and other dialog steps | plain span, `copilot.action_kind` set | `TOOL` |
| Called sub-agent | `invoke_agent` | `LLM` |
| `GenerativeAnswers` | `chat` | `LLM` |

Provider name is `microsoft.copilot_studio`. Messages are JSON in the spec shape `[{role, parts: [{type: "text", content}]}]`. Errors set `error.type` and an exception event. Everything Copilot-specific is under `copilot.*`.

## Docker

```bash
docker build -t copilot-insights-bridge .
docker run --rm \
  -e BRIDGE_APPINSIGHTS_RESOURCE_ID="/subscriptions/.../components/my-app-insights" \
  -e BRIDGE_DT_ENDPOINT="https://<env-id>.live.dynatrace.com" \
  -e BRIDGE_DT_API_TOKEN="<token>" \
  copilot-insights-bridge
```

Inside a container, Azure authentication needs a managed identity or service principal environment variables; `az login` on the host is not visible. Mount a volume for `BRIDGE_CURSOR_PATH`, or every restart re-reads the lookback window.

## Development

```bash
pytest tests/ -v            # 240 tests
ruff check src/ tests/
mypy src/
```

To add an event type, edit `src/reconstruction/tree_builder.py`. To change attribute names, edit `src/transformation/genai_mapper.py` (all `gen_ai.*` names are pinned there) or `mapper.py` for OpenInference. To add an export target, extend `build_targets` in `src/export/otel_exporter.py`.

## Troubleshooting

**No events returned.** Check that Copilot Studio sends telemetry to this resource, that the ID is the full resource ID (not the instrumentation key), that the identity has Monitoring Reader, and that the resource is workspace-based. Remember test-canvas traffic is dropped by default.

**`InsufficientAccessError`.** The identity lacks a role on the Application Insights resource (seen on a real deployment). Grant Monitoring Reader and wait a few minutes.

**Authentication errors.** The bridge uses `DefaultAzureCredential`: `az login`, environment variables or a managed identity. `az account show` confirms the active subscription.

**Nothing in Dynatrace.** Check the logs for HTTP errors from the exporter; confirm the `.live.` host and token scope; check for the warning that older data was skipped; and remember spans older than about 30 to 60 minutes are accepted and then dropped.

**Spans missing in Arize.** Confirm the space ID and API key and outbound access to `otlp.arize.com:443`. For historical data use `--shift-to-now`, otherwise Arize's span detail panel stays blank.

**Test-canvas events appear or are missing.** `BRIDGE_EXCLUDE_DESIGN_MODE` (default `true`) and `--include-design-mode` control this.
