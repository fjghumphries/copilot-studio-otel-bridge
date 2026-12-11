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
| `BRIDGE_ROOT_SPAN_KIND` | `server` | Span kind of each turn's root span. `server` makes Dynatrace create a service and list the traces in Distributed Traces; `internal` stores the spans but those views stay empty |
| `BRIDGE_SPAN_QUEUE_SIZE`, `BRIDGE_FLUSH_EVERY_SPANS` | `8192`, `2000` | Export back-pressure; see [Limits and capacity](#limits-and-capacity) |

**Bridge service**

| Variable | Default | Description |
|---|---|---|
| `BRIDGE_APPINSIGHTS_RESOURCE_ID` | required | Full Azure resource ID of a workspace-based Application Insights resource |
| `BRIDGE_POLL_INTERVAL_MINUTES` | `5` | Polling interval |
| `BRIDGE_INITIAL_LOOKBACK_HOURS` | `24` | First-run lookback (clamped by the span age limit for Dynatrace) |
| `BRIDGE_SERVICE_NAME_MODE` | `agent` | `agent`: one Dynatrace service per Copilot Studio agent, named after the agent. `fixed`: every span goes to `BRIDGE_SERVICE_NAME`. `service.name` is a Resource attribute (Dynatrace ignores a span-level one), so each agent gets its own exporter |
| `BRIDGE_MAX_AGENT_SERVICES` | `20` | `agent` mode: cap on agent services; further agents fall back to `BRIDGE_SERVICE_NAME` |
| `BRIDGE_WINDOW_BY` | `ingestion` | What the query window is measured against: `ingestion` (App Insights `ingestion_time()`, so late events are never missed) or `event` (event timestamp, needs a long lag) |
| `BRIDGE_INGESTION_LAG_SECONDS` | `30` for `ingestion`, `300` for `event` | The query window ends this far in the past |
| `BRIDGE_EVENT_TIME_MARGIN_MINUTES` | `60` | `ingestion` mode: how far an event's own timestamp may trail its ingestion time. Bounds the table scan; older stragglers are not exported |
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

## Limits and capacity

Measured on a laptop (Python 3.14, synthetic events, a stub exporter at 80 ms per batch), not on Azure. Treat the figures as the shape of the curve rather than exact numbers for your hardware.

### Spans per cycle

The exporter's queue is **not** back-pressured: once full, the OpenTelemetry SDK discards spans and logs `Queue full, dropping Span.` Nothing fails, and the cursor still advances, so the spans are gone. With the SDK's default queue of 2,048 and no periodic flush, a single cycle lost 15% of 3,000 spans and 70% of 12,000.

The bridge therefore sizes the queue itself and flushes every `BRIDGE_FLUSH_EVERY_SPANS` spans, which caps how many are ever in flight. With the defaults (queue 8,192, flush every 2,000), cycles of 3,000, 6,000, 12,000 and 48,000 spans were all delivered whole, the last in 9.8 s.

| Setting | Default | Raise it when |
|---|---|---|
| `BRIDGE_SPAN_QUEUE_SIZE` | `8192` | Flushes are slow and you want more headroom between them. Costs memory. |
| `BRIDGE_FLUSH_EVERY_SPANS` | `2000` | Rarely. Must stay below the queue size; startup fails otherwise. |

Spans are roughly one per Application Insights event, and a user turn is about 6 events. One span is emitted per target, so two targets double the export work (not the queue, which is per target).

### Memory

Resident memory for one cycle, before any spans are built: **109 MB at 12,000 events, 249 MB at 36,000, 460 MB at 72,000**. Nothing chunks a cycle; the whole window is read, reconstructed and exported in one piece.

The Azure templates request **0.5 GiB**, so a backlog beyond roughly 40,000 to 50,000 events will be killed by the container runtime. Raise the memory in `deploy/azure/modules/app.bicep` (or `deploy/terraform`) before pointing the bridge at a busy agent, and keep `BRIDGE_INITIAL_LOOKBACK_HOURS` modest.

### Azure Application Insights

Per [Azure Monitor service limits](https://learn.microsoft.com/azure/azure-monitor/fundamentals/service-limits):

- **500,000 rows** and about **100 MB** per query. The bridge issues one query per cycle and does not paginate, so a cycle beyond that is truncated.
- **3-minute** default server timeout, 10 minutes maximum. A timeout returns HTTP 504, which fails the cycle and is retried with backoff — no data is lost.
- **200 queries per 30 seconds** and 5 concurrent queries per user. A 5-minute poll is nowhere near either.

### Reconstruction

Not a bottleneck: 24,000 events became trees in 0.13 s, scaling linearly. Trees are shallow, so the depth-first walk needs no recursion limit.

### Known gaps at high volume

These are **not** fixed, and they matter above a few thousand events per cycle:

- **Partial query results advance the cursor.** If Azure returns partial data, the bridge logs a warning, exports what arrived, and moves the cursor to the end of the window. The remainder is never re-queried.
- **No chunking.** A cycle is read, held and exported whole, which is what sets the memory ceiling above.
- **No catch-up.** The loop sleeps a fixed `BRIDGE_POLL_INTERVAL_MINUTES` after each cycle, so a slow cycle widens the next window and slows the one after. With Dynatrace, the 25-minute age clamp eventually discards the backlog instead of draining it.
- **A failed export still advances the cursor.** A rejected batch (for example an invalid Arize key) is logged by the exporter, but the cycle completes and the events are not retried. Fix the cause, then delete the cursor file to re-read the lookback window.
- **A timed-out final flush still advances the cursor.** `force_flush` defaults to 30 seconds; a very large cycle against a slow backend can exceed it.

For sustained high volume, run the bridge on a schedule with a short interval rather than a long one, give the container more memory than the template's default, and watch the logs for `Queue full` and `force_flush() timed out`.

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
pytest tests/ -v            # 250 tests
ruff check src/ tests/
mypy src/
```

To add an event type, edit `src/reconstruction/tree_builder.py`. To change attribute names, edit `src/transformation/genai_mapper.py` (all `gen_ai.*` names are pinned there) or `mapper.py` for OpenInference. To add an export target, extend `build_targets` in `src/export/otel_exporter.py`.

## Troubleshooting

**No events returned.** Check that Copilot Studio sends telemetry to this resource, that the ID is the full resource ID (not the instrumentation key), that the identity has Monitoring Reader, and that the resource is workspace-based. Remember test-canvas traffic is dropped by default.

**`InsufficientAccessError`.** The identity lacks a role on the Application Insights resource (seen on a real deployment). Grant Monitoring Reader and wait a few minutes.

**Authentication errors.** The bridge uses `DefaultAzureCredential`: `az login`, environment variables or a managed identity. `az account show` confirms the active subscription.

**Nothing in Dynatrace.** Check the logs for HTTP errors from the exporter; confirm the `.live.` host and token scope; check for the warning that older data was skipped; and remember spans older than about 30 to 60 minutes are accepted and then dropped.

**`Illegal header value` / `Invalid metadata` from the Arize exporter.** The API key or space ID contains a line break, space or other illegal character, usually from pasting a wrapped key into its file. Keep each on one line (`tr -d '[:space:]'` cleans a file), then delete the cursor file so the missed window is re-read.

**Service missing in Distributed Tracing.** A new service can take a few minutes, and the *Smartscape service* toggle can hide it. Switch the toggle off, or query `fetch spans | filter gen_ai.agent.name == "<agent>"`.

**Spans missing in Arize.** Confirm the space ID and API key and outbound access to `otlp.arize.com:443`. For historical data use `--shift-to-now`, otherwise Arize's span detail panel stays blank.

**Test-canvas events appear or are missing.** `BRIDGE_EXCLUDE_DESIGN_MODE` (default `true`) and `--include-design-mode` control this.
