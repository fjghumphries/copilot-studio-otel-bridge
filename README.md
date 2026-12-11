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

The root span is marked as a `server` span (an entry point). Dynatrace builds services and its Distributed Traces list from entry-point spans, so with all-internal spans the data is stored but those views are empty. Set `BRIDGE_ROOT_SPAN_KIND=internal` to turn this off.

**One service per agent.** By default (`BRIDGE_SERVICE_NAME_MODE=agent`) each Copilot Studio agent becomes its own Dynatrace service, named after the agent, so several agents behind one Application Insights resource stay apart. `BRIDGE_SERVICE_NAME` is only the fallback for traces with no agent name. `service.name` is an OpenTelemetry *Resource* attribute and Dynatrace ignores a span-level one (tested), so the bridge keeps one exporter per agent, capped by `BRIDGE_MAX_AGENT_SERVICES` (default 20; further agents fall back). Set `BRIDGE_SERVICE_NAME_MODE=fixed` for a single service.

In Distributed Tracing, a brand-new service can take a few minutes to appear, and the **Smartscape service** toggle can hide it meanwhile; switch the toggle off to see the transactions straight away.

Attributes include `gen_ai.operation.name`, `gen_ai.provider.name` (`microsoft.copilot_studio`), `gen_ai.conversation.id`, `gen_ai.agent.*`, `gen_ai.input.messages` / `gen_ai.output.messages`, and Copilot-specific details under `copilot.*` (channel, topic, design mode). Dynatrace attached its GenAI agent, provider and service entity IDs to the spans in testing; how they look in the AI Observability app has not been checked yet.

## What it cannot give you

Copilot Studio does not expose these, and the bridge does not invent them:

- **Model names and token counts.** No `gen_ai.request.model` or `gen_ai.usage.*`, so there is no token or cost analysis. You can set `BRIDGE_MODEL_NAME` yourself if you know it.
- **Finish reasons**, and display names of sub-agents (only opaque IDs).
- **Prompt and response masking.** Content capture is **on by default**. Mask or drop it downstream (Dynatrace OpenPipeline or an OpenTelemetry Collector) before sensitive conversations flow, or set `BRIDGE_CAPTURE_CONTENT=false`.
- **Instant delivery.** Expect the Application Insights ingestion delay (about 35 seconds typical) plus up to one poll interval (5 minutes by default, 1 minute is safe). The query window follows App Insights' own ingestion time, so late events are picked up by the next cycle rather than missed.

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

## Test it locally on your laptop

The quickest way to see real data in Dynatrace, and the fallback when you cannot get the Azure role grant. It reads Application Insights with **your own** `az login`, so it needs no deployment and no extra Azure permissions beyond reading that resource.

Requirements: Python 3.10 or newer, the Azure CLI signed in as a user who can read the Application Insights resource, a Dynatrace ingest token, and a **published** Copilot Studio agent that has been chatted with (see [Prerequisites on the Copilot Studio side](#prerequisites-on-the-copilot-studio-side)).

**1. Install, once.** The virtual environment goes outside the repository so it cannot be committed.

```bash
cd copilot-insights-bridge
python3 -m venv ~/copilot-bridge-venv
source ~/copilot-bridge-venv/bin/activate
pip install .
az login            # skip if `az account show` already shows the right subscription
```

**2. Configure.** Put the token in a file that is not tracked (the repository already ignores `dynatrace_token`), and read it from there so it never appears in your shell history or on screen.

```bash
export BRIDGE_APPINSIGHTS_RESOURCE_ID="/subscriptions/<sub-id>/resourceGroups/<rg>/providers/microsoft.insights/components/<name>"
export BRIDGE_DT_ENDPOINT="https://<env-id>.live.dynatrace.com"
export BRIDGE_DT_API_TOKEN="$(cat ../dynatrace_token)"
export BRIDGE_SERVICE_NAME="copilot-studio-laptop"            # fallback service for traces without an agent name
export BRIDGE_CURSOR_PATH="$HOME/.copilot-bridge-cursor.json"  # remembers how far it has read
```

**3. Run one cycle.** It reads the last 25 minutes and exits. The last log line should be `Cycle complete: N events, M trees exported`. `N` is 0 when nobody chatted with the published agent in that window, which is not an error.

```bash
python -m src.main --once
```

**4. Run continuously.** `caffeinate -i` keeps the Mac from sleeping while it runs. Stop with `Ctrl-C`; the cursor lets the next start continue where it stopped.

```bash
caffeinate -i python -m src.main
```

**5. Generate traffic and check.** Chat with the **published** agent (demo website or another channel; test-canvas chats are dropped by default), wait up to one poll interval (5 minutes by default) plus the ingestion delay, then query Dynatrace, for example in a notebook:

```
fetch spans, from: now()-30m
| filter isNotNull(gen_ai.agent.name)
| summarize spans = count(), by: {service.name, gen_ai.operation.name, gen_ai.agent.name}
```

With the default per-agent mode, `service.name` is the agent's name.

You should see `invoke_agent` roots named after your agent, plus `invoke_workflow` spans for the topics that ran.

Things to know:

- The laptop must stay awake and online. Downtime longer than 25 minutes loses that gap, because Dynatrace silently drops spans older than about 30 to 60 minutes.
- To start over, delete the cursor file; the next run re-exports the last 25 minutes.
- For lower latency, `export BRIDGE_POLL_INTERVAL_MINUTES=1 BRIDGE_BUFFER_GRACE_SECONDS=60`. The query window follows Application Insights' own ingestion time, so a 1-minute poll does not miss late events; expect roughly 2 minutes from chat to Dynatrace.
- If port 8080 is taken, `export BRIDGE_HEALTH_CHECK_PORT=8081`. To leave conversation text out of the export, `export BRIDGE_CAPTURE_CONTENT=false`.
- To test without any live traffic, replay a file: `python scripts/import_file.py tests/fixtures/live_data_dump.json --export --shift-to-now --include-design-mode`.

### Send to Arize AX instead, or as well

Targets follow the credentials you set. For Arize only, set the Arize variables and **no** Dynatrace ones (or force it with `BRIDGE_EXPORT_TARGETS=arize`):

```bash
export BRIDGE_EXPORT_TARGETS=arize
export BRIDGE_ARIZE_SPACE_ID="$(cat ../arize_space_id)"   # untracked files, like dynatrace_token
export BRIDGE_ARIZE_API_KEY="$(cat ../arize_api_key)"
export BRIDGE_ARIZE_PROJECT_NAME="copilot-studio-laptop"
export BRIDGE_SERVICE_NAME_MODE=fixed          # Arize groups by project, so per-agent exporters add nothing
export BRIDGE_INITIAL_LOOKBACK_HOURS=1         # Arize needs span times close to ingestion time
export BRIDGE_CURSOR_PATH="$HOME/.copilot-bridge-arize-cursor.json"
export BRIDGE_HEALTH_CHECK_PORT=8081           # if the Dynatrace bridge runs alongside
python -m src.main
```

- To feed **both** from one process, set the Dynatrace and Arize variables together and drop `BRIDGE_EXPORT_TARGETS`; spans then carry both attribute sets. Running two processes also works if each has its own cursor file and health port.
- The space ID and API key must each be a **single line**. A line break in the key file (common when pasting a wrapped key) makes every export fail with `Metadata value for key api_key is invalid: Illegal header value`, and see the gap below: those events are not retried.
- The bridge cannot tell whether the key is *right*, only that it is well-formed. Check the Arize project for spans after the first cycle.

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
pytest tests/ -v            # 250 tests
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

- **A failed export still advances the cursor.** If the backend rejects a batch (for example a malformed Arize key), the bridge logs the exporter error and the cycle still counts as complete, so those events are not retried. After fixing the cause, delete the cursor file to re-read the last lookback window.
- The cursor is a local JSON file: run **one instance only**. On Azure it lives on an Azure Files share.
- Volume per poll cycle is bounded by memory, not by the exporter: about 40,000 to 50,000 events in the Azure template's 0.5 GiB container, and one Azure query returns at most 500,000 rows. See [Limits and capacity](copilot-insights-bridge/README.md#limits-and-capacity).
- Downtime longer than 25 minutes (Dynatrace targets) loses the gap rather than replaying it, because Dynatrace would drop the old spans anyway.
- The `gen_ai.*` conventions are still in Development status; attribute names are pinned in one module (`src/transformation/genai_mapper.py`).
