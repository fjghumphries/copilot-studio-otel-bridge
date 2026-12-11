# Copilot Studio → Dynatrace (and Arize AX) telemetry bridge

Turns Microsoft Copilot Studio agent telemetry into OpenTelemetry traces and sends them to **Dynatrace** (OTLP, OpenTelemetry `gen_ai.*` semantic conventions) and, optionally, **Arize AX** (OpenInference) or any OTLP endpoint.

> **Status: work in progress, private.** Derived from [Arize-ai/msft-copilot-integration](https://github.com/Arize-ai/msft-copilot-integration) by Rich Young, whose extraction, reconstruction and span-building pipeline this project builds on (see [NOTICE.md](NOTICE.md)). The upstream repository publishes no license, so this repository stays private and must not be redistributed until the reuse terms are agreed. Plan and validation log: [docs/ADAPTATION_PLAN.md](docs/ADAPTATION_PLAN.md).

**Scope:** standard-harness Copilot Studio agents that send telemetry to Application Insights. Environment-level telemetry for Power Apps managed environments is out of scope.

## The problem

Copilot Studio agents only emit telemetry to Azure Application Insights, as flat `customEvents` rows. Observability backends want hierarchical OpenTelemetry traces. The bridge reads the events, rebuilds one trace per user turn, and exports it.

```
Copilot Studio agent
        │ customEvents
        ▼
Azure Application Insights ──────────────┐
        │ KQL poll (every 5 min)          │ JSON export
        ▼                                 ▼
   Bridge service                   import_file.py
        └───────────┬───────────────────┘
          reconstruct trace trees per conversation turn
                    │
        ┌───────────┼─────────────────┐
        ▼           ▼                 ▼
   Dynatrace     Arize AX       any OTLP endpoint
 (gen_ai.*, OTLP/HTTP)  (OpenInference, gRPC)   (OTLP/HTTP)
```

Both entry points share one pipeline: `extraction → reconstruction → transformation → export`.

## What you get in Dynatrace

One trace per user message, with the agent identified by name, ID and version:

```
invoke_agent <agent name>          root, one per turn; carries the user message and the reply
└── invoke_workflow <topic>        one per topic that ran
    ├── execute_tool <tool>        connector, flow, HTTP or AI Builder calls only
    ├── invoke_agent               a called sub-agent
    └── <dialog step>              questions, messages, conditions as plain spans
```

Attributes include `gen_ai.operation.name`, `gen_ai.provider.name` (`microsoft.copilot_studio`), `gen_ai.conversation.id`, `gen_ai.agent.*`, `gen_ai.input.messages` / `gen_ai.output.messages`, and Copilot-specific details under `copilot.*` (channel, topic, design mode). Dynatrace attached its GenAI agent, provider and service entity IDs to the spans in testing; how they look in the AI Observability app has not been checked yet.

## What it cannot give you

Copilot Studio does not expose these, and the bridge does not invent them:

- **Model names and token counts.** No `gen_ai.request.model` or `gen_ai.usage.*`, so there is no token or cost analysis. You can set `BRIDGE_MODEL_NAME` yourself if you know it.
- **Finish reasons**, and display names of sub-agents (only opaque IDs).
- **Prompt and response masking.** Content capture is **on by default**. Mask or drop it downstream (Dynatrace OpenPipeline or an OpenTelemetry Collector) before sensitive conversations flow, or set `BRIDGE_CAPTURE_CONTENT=false`.
- **Instant delivery.** Expect 5 to 10 minutes: Application Insights ingestion lag (p95 about 3 minutes) plus the poll interval.

## Choose how to run it

| | Azure (recommended) | Continuous service, anywhere | One-off file import |
|---|---|---|---|
| Use | Always-on or scheduled, managed by Azure | Your own VM or Kubernetes | Analysis of an exported JSON file |
| Setup | Bicep templates, [deploy/azure](deploy/azure/README.md) | `python -m src.main` or Docker | `python scripts/import_file.py` |
| Needs | An Azure subscription | Azure credentials to read App Insights | Only an export target |

### Quick start: continuous service

```bash
cd copilot-insights-bridge
pip install .
cp .env.example .env        # set BRIDGE_APPINSIGHTS_RESOURCE_ID and BRIDGE_DT_ENDPOINT / BRIDGE_DT_API_TOKEN
set -a; source .env; set +a
python -m src.main          # continuous; add --once for a single cycle
```

Authentication to Azure uses `DefaultAzureCredential` (`az login`, a managed identity or a service principal) and needs **Monitoring Reader** on the Application Insights resource.

### Quick start: import a file

```bash
cd copilot-insights-bridge
python scripts/import_file.py data.json                        # statistics and gap analysis
python scripts/import_file.py data.json --export --shift-to-now   # send to the configured targets
```

Dynatrace silently drops spans older than roughly 30 to 60 minutes, so historical files need `--shift-to-now`; the script refuses to export stale traces to Dynatrace without it.

### Dynatrace requirements

- Environment URL on the **`.live.`** host (the `.apps.` host returns 404), no path.
- A platform token `dt0s16.*` with `openpipeline:traces:ingest`, or an access token `dt0c01.*` with `openTelemetryTrace.ingest`. The bridge picks `Bearer` or `Api-Token` from the prefix.
- Only OTLP over HTTP with binary protobuf is accepted, with no compression. The bridge handles this.

### Prerequisites on the Copilot Studio side

1. Application Insights must be **workspace-based**.
2. In Copilot Studio: **Settings → Advanced → Application Insights**, paste the connection string, save and publish.
3. Test-canvas conversations are flagged `DesignMode=True` and are **dropped by default**. Chat with the published agent (demo website or another channel), or set `BRIDGE_EXCLUDE_DESIGN_MODE=false`.

## Deploy to Azure

Who needs which Azure rights, and how to split the work with a platform team: [deploy/azure/WHO-DOES-WHAT.md](deploy/azure/WHO-DOES-WHAT.md). Templates for an always-on Container App or a scheduled Container Apps Job, with a step-by-step CLI install and a troubleshooting table, are in [deploy/azure](deploy/azure/README.md). The Deploy to Azure buttons there only work once this repository and the container image are public. Teams that standardise on Terraform can use the module in [deploy/terraform](deploy/terraform/README.md) (validated, not yet applied).

## Project layout

```
README.md, NOTICE.md, CLAUDE.md
copilot-insights-bridge/    source, tests, scripts, Dockerfile (detailed docs in its README)
deploy/azure/               Bicep, compiled ARM JSON, deployment README
docs/                       adaptation plan, research notes, event types, Azure setup
scripts/phase0/             tools used to inspect App Insights and test Dynatrace ingest
.github/workflows/          CI (tests, ARM drift check) and container image release
```

## Development

```bash
cd copilot-insights-bridge
pip install -e ".[dev]"
pytest tests/ -v            # 240 tests
ruff check src/ tests/
mypy src/
```

## Documentation

- **[copilot-insights-bridge/README.md](copilot-insights-bridge/README.md)**: configuration reference, targets, span mapping, troubleshooting
- **[deploy/azure/README.md](deploy/azure/README.md)**: Azure deployment and install steps
- **[docs/ADAPTATION_PLAN.md](docs/ADAPTATION_PLAN.md)**: design decisions, measured Dynatrace and App Insights behaviour, validation log
- **[copilot-insights-bridge/DATA_SCHEMA.md](copilot-insights-bridge/DATA_SCHEMA.md)**: event structures and mappings
- **[docs/](docs/)**: Copilot event types, Azure configuration, OpenInference notes

## Key design decisions

1. **Session ID** is the `conversation_id`, not Copilot's `session_Id` (a persistent user or channel ID). IDs over 128 characters are SHA-256 hashed (Arize limit).
2. **Missing `TopicEnd` events:** many topics never emit one, so topics close implicitly at the turn boundary.
3. **Parent-child links** use the SDK-assigned span IDs; deterministic IDs are ignored by the OpenTelemetry SDK.
4. **Agent identity** comes from `cloud_RoleInstance` in Application Insights (the display name), with the version from `application_Version`. The agent name, not the bot GUID, is the stable key across channels.
5. **Only real tool calls** (`Action` events and invoke-style topic actions) become `execute_tool`. Dialog flow control stays as plain spans.

## Known limitations

- The cursor is a local JSON file: run **one instance only**. On Azure it lives on an Azure Files share.
- Downtime longer than 25 minutes (Dynatrace targets) loses the gap rather than replaying it, because Dynatrace would drop the old spans anyway.
- The `gen_ai.*` conventions are still in Development status; attribute names are pinned in one module (`src/transformation/genai_mapper.py`).
