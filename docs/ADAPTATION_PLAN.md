# Plan: Copilot Studio bridge → Dynatrace (OTLP, `gen_ai.*`) + Arize

Source: `Arize-ai/msft-copilot-integration` by Rich Young (Python, 168 tests, no LICENSE file). `fjghumphries/msft-copilot-integration` is a public fork of it.
This repo's owner: **fjghumphries**.
Research 2026-12-11, validated against vendor docs the same day. Phase 0 started 2026-12-11: this repo is a private copy of upstream with full history, upstream = `Arize-ai/msft-copilot-integration`.

Scope: the **standard harness** Copilot Studio agent only. Power Apps managed-environment / environment-level telemetry is explicitly out of scope.

---

## Phase 0 status (2026-12-11)

| Item | State |
|---|---|
| Private repo `fjghumphries/copilot-studio-otel-bridge`, full 54-commit upstream history | ✅ Done. `upstream` remote points at Arize-ai, push disabled. |
| Attribution (`NOTICE.md`, README banner), no LICENSE added | ✅ Done. **Still needed:** written OK from Rich Young / Arize and a license. |
| Hygiene (Perplexity artifacts, local paths) | ✅ Done. |
| `.gitignore` | ✅ Fixed: the blanket `*.json` rule would have hidden `deploy/azure/azuredeploy.json`. |
| Baseline tests | ✅ 168/168 pass on Python 3.14.7. Note: 3 CLI tests in `test_import.py` shell out to a bare `python`, which does not exist on a stock macOS PATH. Fix with `sys.executable` when the script is renamed (Phase 2). |
| Dynatrace ingest + max-span-age test | ✅ **First run done (sprint tenant, 2026-12-11).** Platform token (`Bearer`) accepted by `/api/v2/otlp/v1/traces` on the `*.sprint.dynatracelabs.com` host. All 5 spans returned HTTP 200, but **only the 6-minute-old span was stored.** The 2-day and 7-day spans were silently dropped (still absent after 90 s of polling, no clamped copy). 30-day and 90-day spans are untestable here: every spans bucket has 10-day retention. **Second run (same tenant): 30 min old stored, 1 h / 3 h / 6 h / 12 h / 24 h all accepted with HTTP 200 but silently dropped.** Cutoff is between 30 min and 1 h (likely 1 h; not tested more finely). Design consequence: the continuous bridge must clamp every export window to well under 1 h, so `initial_lookback_hours=24` and any catch-up after downtime would lose almost everything with no error, and historical file import needs `--shift-to-now`. Single tenant, single run: re-verify on a production tenant. |
| App Insights inspection | ✅ **Run against a real resource** (`scripts/phase0/run_appinsights_inspect.py`, same `LogsQueryClient` path as the bridge; works with the signed-in identity, Monitoring Reader specifically still untested). 1 agent, 3 conversations, 38 events, all test canvas. Findings in §3.4 and §7: `cloud_RoleInstance` carries the agent display name on every event; **every event has `DesignMode=True`, so the default `BRIDGE_EXCLUDE_DESIGN_MODE=true` exports nothing**; ingestion lag p50 32 s, p95/max 200 s versus the bridge's hard-coded 2-minute margin. |

## 1. What the source repo does today

Pipeline: `extraction/` (App Insights KQL) → `reconstruction/` (flat events → `SpanNode` trees) → `transformation/` (OpenInference attrs) → `export/` (OTel SDK spans → Arize).

The vendor coupling is small and well isolated:

| File | Coupling | Change needed |
|---|---|---|
| `src/transformation/mapper.py` | `OpenInferenceMapper` emits `openinference.span.kind`, `llm.*`, `input.value`, `session.id`, `tool.name`, `tag.tags`. Also a **reverse** `gen_ai.* → OpenInference` passthrough. | Add `GenAIMapper`. Keep the OpenInference mapper. Drop the reverse passthrough. |
| `src/export/otel_exporter.py` | OTLP/**gRPC** to `otlp.arize.com:443`, headers `space_id`/`api_key`, resource `model_id`. | Rebuild around OTLP/**HTTP** for both backends (see §3.2). |
| `src/config.py` | `ArizeSettings` has required Arize credentials. | Make Arize optional. Add Dynatrace settings and target selection. |
| `src/main.py`, `scripts/import_to_arize.py` | Wiring. Only a `run_loop()` entrypoint exists. | Select mappers/exporters from config. Add a `--once` entrypoint (needed for the scheduled-job deploy option, §4). Rename the script. |
| `src/reconstruction/tree_builder.py`, `span_models.py` | None. | Carry `agent_name`/`agent_id` on `SpanNode` from `recipient_name`/`recipient_id` (§3.4). |
| `src/state/cursor.py` | None. | Unchanged, but **its file must land on durable storage in Azure** (§4). |
| `extraction/*`, `health.py` | None. | Untouched. This is the bulk of the code and tests. |

`span_builder.py` is vendor-neutral already: it takes an `attributes_map` callable and explicit timestamps.

Data facts that shape the design:
- Copilot Studio events carry **no model name and no token counts**. The existing mapper invents `llm.model_name="copilot-studio-generative"`.
- Events **do** carry agent identity: every `BotMessageReceived` has `recipientName` (display name) and `recipientId`. `AppInsightsEvent` already parses both; nothing downstream uses them.
  - Careful: on `BotMessageSend` the `recipientName` is the **user**, not the agent. Only read it from `BotMessageReceived`.
- Sub-agent events (`AgentStarted`/`AgentCompleted`) carry no name. `agent_type` is always the literal `"SubAgent"`.
- Trees are grouped by `conversation_id`, so different agents' conversations never merge into one trace.
- Span shape per turn: `AGENT` root → `CHAIN` (topic) → `LLM` / `TOOL` / `CHAIN` (BotMessageReceived, BotMessageSend).

---

## 2. Dynatrace ingest requirements (verified in Dynatrace docs)

- **OTLP over HTTP only. gRPC is not supported.** Dynatrace suggests a Collector to convert if you need gRPC.
- **Binary protobuf only. JSON is not accepted.** The docs state "JSON is not supported for Protocol Buffers. Binary format must be used," and the 415 response names `application/x-protobuf`.
- Full URL, used verbatim by the SDK exporter: `https://<env>.live.dynatrace.com/api/v2/otlp/v1/traces`.
  - Host is `.live.dynatrace.com`. The docs explicitly warn that `.live.apps.dynatrace.com` returns 404 — easy to hit, because the browser address bar shows the `.apps.` form.
- **Auth header depends on the token type.** Arize's cookbook detects it from the prefix, which is the cleanest rule:
  - `dt0c01.*` (classic access token) → `Authorization: Api-Token <token>`, scope `openTelemetryTrace.ingest`
  - `dt0s16.*` (platform token) → `Authorization: Bearer <token>`, scope `openpipeline:traces:ingest`
- **Observed: old spans are dropped silently.** On a sprint tenant, spans 2 days and 7 days old got HTTP 200 but were never stored; the 6-minute-old control was. The exact cutoff is being measured (Phase 0). Separately, spans bucket retention (10 days on that tenant) caps how far back anything is queryable.
- **Limits are undocumented.** Max span age, future-timestamp tolerance, payload size, attribute count and rate limits are not published. A 200 means "received and will be processed", not stored. The max-span-age question matters because this bridge exports reconstructed historical spans — it must be tested, not assumed (§5 Phase 0).
- Dynatrace GenAI views key on `service.name` (Resource) and span-level `gen_ai.*`. The acceptance contract is `sdk-comparison-baseline.json` in `dynatrace-oss/dynatrace-ai-agent-instrumentation-examples`:
  - requires `gen_ai.provider.name` **or** `gen_ai.system` (prefer `provider.name`)
  - the generic profile also wants `gen_ai.request.model`, `gen_ai.response.model`, token usage on inference spans
  - `gen_ai.conversation.id` is optional
  - guidance is explicit: **do not fabricate** attributes the platform doesn't provide

---

## 3. Design

### 3.1 Dual-write on one span
One reconstructed span carries both attribute families, switched by `BRIDGE_SEMCONV=genai|openinference|both`.
- Default `both`, so existing Arize users don't regress.
- `genai` for a Dynatrace-only deployment, avoiding roughly double the attribute payload.

Worth knowing before you commit to `both`: **Arize AX now ingests `gen_ai.*` spans natively** and derives its span kind from `gen_ai.operation.name`. So `genai` alone would likely satisfy both backends. Phase 3 should test `genai`-only against Arize; if it renders correctly, `genai` becomes the recommended default and `both` stays available for older Arize behaviour.

### 3.2 One HTTP exporter class, two destinations
**This replaces the two-protocol design in the first draft.** Arize does expose an OTLP/**HTTP** endpoint at `https://otlp.arize.com/v1/traces`, so a single `opentelemetry-exporter-otlp-proto-http` dependency serves both backends. gRPC is no longer needed.

`BRIDGE_EXPORT_TARGETS=dynatrace,arize`. One `TracerProvider`, one `BatchSpanProcessor` per target:

| Target | Endpoint | Headers |
|---|---|---|
| Dynatrace | `{DT_ENV_URL}/api/v2/otlp/v1/traces` | `Authorization: {Api-Token\|Bearer} <token>` |
| Arize | `https://otlp.arize.com/v1/traces` | `arize-space-id`, `authorization` |
| Collector | `{BRIDGE_OTLP_ENDPOINT}/v1/traces` | configurable |

Two caveats from Arize's docs:
- **Compression must be off for Arize's HTTP endpoint** — it rejects gzip bodies with a 400. Set `compression=None` on that exporter and make sure `OTEL_EXPORTER_OTLP_COMPRESSION` isn't globally `gzip`.
- Arize's docs disagree with each other on header names across pages (`space_id`/`api_key` vs `arize-space-id`/`arize-api-key` vs `arize-space-id`/`authorization`). A wrong header **fails silently with no spans**. Phase 2 must verify spans actually land, not just that the call returned 200.

**Reference implementation:** Arize publishes a cookbook for this exact architecture — [send telemetry to Arize and Dynatrace](https://arize.com/docs/ax/cookbooks/instrument/send-telemetry-to-arize-and-dynatrace.md), with a working sample at [Arize-ai/tutorials/python/cookbooks/dynatrace_dual_export](https://github.com/Arize-ai/tutorials/tree/main/python/cookbooks/dynatrace_dual_export). Phase 2 should follow its exporter setup rather than inventing one. It also ships a full OTel Collector config for the fan-out route (§3.6).

### 3.3 Span mapping (`GenAIMapper`)

| Reconstructed node | Span name | `gen_ai.operation.name` | Key attributes |
|---|---|---|---|
| AGENT root (one per turn) | `invoke_agent {agent.name}` | `invoke_agent` | `gen_ai.agent.name` ← `recipientName`, `gen_ai.agent.id` ← `recipientId`, `gen_ai.agent.invocation.root=true`, `gen_ai.conversation.id`, `gen_ai.provider.name` |
| Sub-agent (`AgentStarted`/`AgentCompleted`) | `invoke_agent` | `invoke_agent` | nested, `invocation.root` unset, name omitted (§3.4) |
| TOOL (Action / TopicAction) | `execute_tool {tool}` | `execute_tool` | `gen_ai.tool.name` (required by spec), `gen_ai.tool.call.id` ← `action_id`, `gen_ai.tool.type` |
| LLM (GenerativeAnswers) | `chat` | `chat` | `gen_ai.provider.name`; model attrs only if configured |
| CHAIN topic window | `invoke_workflow {topic}` | `invoke_workflow` | Topics are author-defined control flow, which is what the spec assigns to `invoke_workflow` |
| CHAIN BotMessageReceived / BotMessageSend | plain internal span | none | `copilot.*` only |

Cross-cutting rules:
- `gen_ai.provider.name` has no well-known value for Copilot Studio → custom value `microsoft.copilot_studio`. Don't claim `azure.ai.openai`; that pulls in the Azure profile's content-filter requirements.
- `gen_ai.conversation.id` is the raw `conversation_id`. SHA-256 truncation stays an Arize-only concern (`session.id`, 128-char limit).
- Errors: set `error.type` and span status. Fix the current exception event, which sets `exception.type` to the error **message** (`span_builder.py:81`).
- `service.name` from `BRIDGE_SERVICE_NAME` (default `copilot-studio`). Keep the Arize `model_id` resource attribute only when Arize is a target.
- Copilot-specific attributes (`topic_name`, `channel_id`, `locale`, `design_mode`, `knowledge_search_detected`, `is_system_topic`) go under `copilot.*`, never under `gen_ai.*`.
- Content capture **ON by default**: `gen_ai.input.messages` / `gen_ai.output.messages` in the spec's `[{role, parts:[{type:"text", content}]}]` shape; tool spans get `gen_ai.tool.call.arguments`/`result`. `BRIDGE_CAPTURE_CONTENT=false` disables.
  - The bridge does **no** redaction. Filtering happens downstream in a Collector `transform`/`redaction` processor or Dynatrace OpenPipeline.
  - Direct-to-Dynatrace with no Collector means OpenPipeline is the only filter point. The README must say this plainly, and Phase 3 ships a sample masking rule.
  - Content goes to every configured target. Route through a Collector if Arize should see less than Dynatrace.
- Note for the Collector route: the two plain `CHAIN` spans carry neither `openinference.span.kind` nor `gen_ai.operation.name`, so Arize's documented `filter/ai-spans-only` would drop them. Harmless (they're message envelopes), but don't be surprised by the span-count difference between backends.

### 3.4 Multiple agents in one App Insights resource
This works today at the trace level — grouping is by `conversation_id`, so agents never bleed into each other's traces. What's missing is **attribution**.

**Observed in a real resource (2026-12-11, one agent, test canvas, 38 events):**
- `cloud_RoleInstance` = `Standard Telemetry Demo Agent` (the display name) on **every** event; `cloud_RoleName` = `Microsoft Copilot Studio`; `application_Version` looks like the agent version.
- `recipientName` = `cr689_StandardTelemetryDemoAgent` (the schema name, not the display name). `recipientId` = `Default-<env-guid>/<bot-guid>`; the bot GUID is the last path segment.
- All three conversations begin with `TopicStart`, not `BotMessageReceived`, so a `recipientName`-from-first-message approach would leave the early spans unnamed.
- Caveat: only one agent was present, so that `cloud_RoleInstance` varies per agent is **unverified**. Create a second agent on the same resource to confirm before relying on it.

Agent name resolution, in priority order:
1. `cloud_RoleInstance` on the event itself (display name). Needs `cloud_RoleName`, `cloud_RoleInstance` and `application_Version` added to the KQL `project` in `extraction/queries.py` and to `AppInsightsEvent`. This is per event, so **no conversation→agent cache is needed**.
2. `recipientName` from the conversation's `BotMessageReceived` events (schema name), kept as `copilot.agent.recipient_name`.
3. `BRIDGE_AGENT_NAME` fallback for a single-agent resource.
4. Otherwise **omit** — the spec says not to capture `gen_ai.agent.name` when no meaningful low-cardinality name exists.

Other agent attributes: `gen_ai.agent.id` = bot GUID parsed from `recipientId`; `gen_ai.agent.version` = `application_Version`.

Edge cases:
- **Name arrives in an earlier poll cycle.** Only matters if resolution falls back to `recipientName` (priority 2). With `cloud_RoleInstance` present on every event it does not arise; if the fallback is needed, add a small conversation→(name, id) cache persisted alongside the cursor.
- **`recipientId` varies by channel.** Fixtures show `28:<guid>` (Teams) and `Default-<env>/<bot-guid>` (test canvas) — the same agent can present different IDs. Use the display name as the primary key, keep the ID as-is, put the channel in `copilot.channel_id`.
- **Duplicate display names** merge in name-based views; `gen_ai.agent.id` still separates them.
- **Sub-agents** have no name of their own. Default to omitting rather than inheriting the parent's, which would hide the delegation in agent views.
- **Renamed agents** change name going forward; the ID stays stable.

`BRIDGE_RESOURCE_MODE`:
- `fixed` (default, v1): one `service.name`; agents separated by `gen_ai.agent.name`.
- `per-agent` (**deferred to v2**): `service.name = copilot-studio.<agent-slug>`, giving each agent its own Dynatrace service and Arize project. Needs one `TracerProvider` per agent, since an OTel Resource is fixed per provider. Arize's cookbook advises one provider per process; here each trace belongs wholly to one agent so splitting is safe, but it's extra machinery for v1.
- `BRIDGE_AGENT_INCLUDE` / `BRIDGE_AGENT_EXCLUDE` scope which agents are exported.

### 3.5 Honest gaps, not fabricated
- No model name and no token counts, so Dynatrace model, token and cost views stay empty for this service.
- `BRIDGE_MODEL_NAME` is an opt-in escape hatch for an operator who knows the tenant's model. **No synthetic default.**
- Document the expected contract gaps (`gen_ai.request.model`, `gen_ai.response.model`, token fields) and define a "copilot-studio" expectation set where agent, tool, conversation and error views work fully.
- `gen_ai.client.*` metrics are out of scope for v1 — the bridge is span-only. Later: Collector `spanmetrics` or OpenPipeline span→metric extraction. Dynatrace needs **delta** temporality for metrics when that day comes.

### 3.6 Collector route (optional, documented not required)
For users who want one pipeline to many backends, tail sampling, or asymmetric redaction, Arize's cookbook ships a Collector config using the `forward` connector to fan out. The bridge supports it with a single generic OTLP target; no bridge-side code is needed beyond that.

---

## 4. Azure deployment

Goal: a user gets from zero to a running bridge without reading Python. Recommendation is a **"Deploy to Azure" button backed by Bicep**, with a scheduled-job variant and an `azd` path for developers.

### 4.1 Why Container Apps
The workload is a small always-on poller with a tiny bit of durable state and no inbound traffic. Container Apps gives managed identity, secrets, scale pinning, Azure Files mounts, and health probes without the operational weight of AKS. ACI lacks the identity and storage story; App Service is awkward for a non-HTTP worker.

### 4.2 Recommended topology (always-on)

```
Resource group
├── Log Analytics workspace          (required by the Container Apps environment)
├── Container Apps Environment
│   └── storage: Azure Files share   (durable cursor + agent-name cache)
├── Storage account + file share     (classic fileServices/shares — see gotcha below)
├── User/system-assigned identity    → Monitoring Reader on the App Insights resource
└── Container App  (min=1, max=1)
    ├── image: ghcr.io/fjghumphries/copilot-bridge:<tag>
    ├── volumeMount /state           → BRIDGE_CURSOR_PATH=/state/.bridge_cursor.json
    ├── secret: dt-api-token         (secure param, or Key Vault reference)
    ├── internal ingress :8080       (so /health and /ready probes have a path)
    └── probes: liveness /health, readiness /ready
```

Decisions behind that shape:
- **`minReplicas = maxReplicas = 1`, non-negotiable.** The cursor is a single JSON file and the repo's own README says it is not safe for multi-instance deployments. Two replicas would double-export and corrupt the high-water mark. Azure Files doesn't require this; the app does.
- **Durable cursor.** Container App restarts and revision changes wipe the container filesystem. Without the Files mount the bridge re-reads `initial_lookback_hours` on every restart and re-exports duplicate spans.
- **System-assigned identity preferred.** Microsoft's docs state that a user-assigned identity must be named explicitly to the Azure Identity library, and they do *not* document `AZURE_CLIENT_ID` alone as the selector for `DefaultAzureCredential`. System-assigned sidesteps the ambiguity entirely — no client ID, no env var. Use user-assigned only if the identity must pre-exist, and then pass `managed_identity_client_id` explicitly in `client.py` rather than relying on env-var pickup.
- **Internal ingress, not external.** The docs don't state whether probes work with ingress disabled, and exec probes aren't supported. Internal ingress costs nothing, isn't publicly reachable, and gives the probes a documented path.

### 4.3 Prerequisites and gotchas to put in the README
- **The App Insights resource must be workspace-based.** Microsoft's docs state resource-context queries are "supported for resource-context only when using a workspace-based Application Insights resource". A classic App Insights resource will not work with the `query_resource` call this bridge makes. Check before deploying.
- **RBAC.** The documented requirement is read access (`*/read` or `Microsoft.Insights/logs/*/read`) on the App Insights resource. **Monitoring Reader** carries `*/read` and should satisfy it, but Microsoft never states that sentence outright — verify in Phase 5 rather than assuming. If the workspace uses protected tables or `DataActionsOnly` mode, a data-action grant is needed as well, and a missing grant returns **no rows rather than a 403**, which looks exactly like "no data".
- **Azure Files resource type.** Container Apps supports the classic `Microsoft.Storage/storageAccounts/fileServices/shares` only — the newer top-level `Microsoft.FileShares` type is explicitly unsupported.
- **Deploy to Azure needs ARM JSON.** The portal button "doesn't support deploying remote Bicep files". Author in Bicep, compile with `az bicep build`, commit `azuredeploy.json`, and point the button at its raw GitHub URL. Keep both files and compile in CI so they can't drift.
- **Role assignment scope.** The button deploys at resource-group scope, but App Insights often lives elsewhere. Simplest reliable design: the template creates everything, outputs the identity's `principalId`, and the README gives the exact one-line `az role assignment create`. Add an optional `assignRoleInThisResourceGroup` switch for the common case where App Insights is in the same group.

### 4.4 Scheduled alternative (Container Apps Job)
Cheaper — you pay only while it runs. `triggerType: Schedule`, `scheduleTriggerConfig.cronExpression: "*/5 * * * *"`, evaluated in UTC. Trade-offs:
- Requires the new `--once` entrypoint (`main.py` only exposes `run_loop()` today).
- The in-memory event buffer cannot survive between runs, so `BRIDGE_BUFFER_GRACE_SECONDS=0` — which brings back the cross-cycle trace splitting the buffer exists to prevent.
- Durable cursor becomes mandatory, not merely advisable.
- Set `replicaRetryLimit >= 1`; Microsoft warns platform maintenance can interrupt replicas, so design for at-least-once.
- Job execution history keeps only the last 100 successes and failures.

Offer it as a documented second template, not the default.

### 4.5 Where the button lives

The button is a markdown image link at the top of the new repo's `README.md`, in a "Deploy" section. It points at a compiled ARM template committed in the same repo:

```
deploy/azure/
├── main.bicep              ← the source you edit
├── modules/                ← storage, identity, container app, role assignment
├── azuredeploy.json        ← compiled from main.bicep in CI; the button points here
├── azuredeploy.job.json    ← scheduled-job variant (second button)
└── README.md               ← prerequisites + post-deploy role assignment
```

README snippet (the URL is the portal's template-deploy URL plus the URL-encoded raw file URL):

```markdown
[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Ffjghumphries%2F<repo>%2F<tag>%2Fdeploy%2Fazure%2Fazuredeploy.json)
```

Things that follow from that:
- **The repo must be public for the button to work.** The portal fetches the template from `raw.githubusercontent.com` anonymously. While the repo is private (Phase 0), the button 404s. Until it goes public, either host `azuredeploy.json` in a public blob (or a SAS-protected one, which the docs support) or deploy with `az deployment group create` from a clone.
- **The container image must be public too.** A public GHCR image lets the Container App pull without registry credentials. A private image needs a registry credential parameter on the template.
- **Pin the button to a release tag, not `main`.** Otherwise a template change lands for users who haven't read the changelog. CI rewrites the tag in the README link on each release.
- **Optional form:** a `createUIDefinition.json` can be added to give the portal a friendly form (pick the App Insights resource, paste the token) instead of the default parameter list. Not needed for v1.
- **Compile and commit `azuredeploy.json` in CI** (`az bicep build`), and fail the build if the committed copy differs from a fresh compile. That keeps the Bicep and the button's template from drifting apart.

### 4.6 Developer path
`azure.yaml` + `azd up` for a one-command dev deploy from source, reusing the same Bicep modules. Publish the image to GHCR from CI so the button never requires a local build.

---

## 5. Phases

**Phase 0 — Repo and prerequisites**
1. Create `fjghumphries/<new-name>`, private at first. Same account as the source, so just push a copy with history preserved and add attribution.
2. Licensing: owner has OK'd reuse — get it in writing (issue comment or note in the repo) and add a LICENSE once terms are agreed.
3. Hygiene: drop the Perplexity-pasted `docs/copilot-event-types.md`, the `/Users/richardyoung/...` paths in `DATA_SCHEMA.md`, and the "publish prep" leftovers.
4. Dynatrace token with trace-ingest scope. **Test ingest with a real protobuf payload, not curl+JSON** — JSON is rejected. A 15-line Python script using `OTLPSpanExporter` is the right test.
5. **Test the historical-span question explicitly** (§2): export one span dated 7 days back and one dated 90 days back, then query for both. This decides whether the file-import path needs `--shift-to-now` permanently.
6. **Inspect the real App Insights resource** (read-only KQL): confirm it is workspace-based; list `customDimensions` keys and top-level columns; count distinct `recipientName`/`recipientId` per channel; check for a `BotId` key.

**Phase 1 — Mapper** (pure code, fully unit-testable) — ✅ **done 2026-12-11**, 195 tests pass. Not yet wired into `main.py` or the import script (that is Phase 2). Deviations from the list below: step 1 needs no persisted conversation→agent cache because `cloud_RoleInstance` is on every event (§3.4); the two-agent fixture is built inline in `tests/test_genai_mapper.py`; `SpanBuilder` gained an optional `name_map` so span names can come from the mapper; `exception.type` is now `CopilotStudioError` with the text in `exception.message`, and `error.type` is set by `GenAIMapper`. `gen_ai.output.messages` omits `finish_reason` (Copilot Studio supplies none; not fabricated).
1. Reconstruction: add `agent_name`/`agent_id` to `SpanNode`, filled from `BotMessageReceived.recipient_*` across the conversation. Add the persisted conversation→agent cache. New fixture: two agents, interleaved conversations, one conversation missing its first event.
2. `transformation/genai_mapper.py` + a shared `BaseMapper` interface.
3. Composite mapper for `SEMCONV=both`.
4. Remove the reverse `gen_ai → OpenInference` passthrough.
5. Tests across all fixtures: required attributes per operation, span names, no `gen_ai.*` keys outside the spec, content toggle, agent attribution.

**Phase 2 — Exporters and config** — ✅ **code done 2026-12-11** (231 tests pass); steps 6 and the live Dynatrace check are still open. Deviations: **Arize stays on gRPC by default.** Arize's own dual-export cookbook uses gRPC to `otlp.arize.com:443` with `space_id`/`api_key` headers (the same path this bridge was live-validated on); Arize over HTTP is available as `BRIDGE_ARIZE_PROTOCOL=http` (sends both header spellings) but is **unverified**, so both exporter packages are dependencies. The Arize project is also set via the `openinference.project.name` resource attribute, as in the cookbook. Targets are inferred from the credentials present; the default conventions are `openinference` for Arize-only (no change for existing users), `genai` for Dynatrace/OTLP only, `both` when Arize is combined with another target. `BRIDGE_INGESTION_LAG_SECONDS` defaults to 300; the overlap re-read is **deferred** (the dedup set is cleared per exported conversation, so a naive overlap would re-export). Window start is clamped to `BRIDGE_MAX_SPAN_AGE_MINUTES` (default 25 with Dynatrace); the `/health` counter for skipped windows is not done, it logs a warning. `scripts/import_file.py` refuses to send stale traces to Dynatrace unless `--shift-to-now` or `--allow-stale`.
1. Rebuild `otel_exporter.py` around `create_tracer_provider(targets)` using OTLP/HTTP for every target; token-prefix auth-scheme detection for Dynatrace; `compression=None` for Arize.
2. Swap the gRPC dependency for `opentelemetry-exporter-otlp-proto-http`.
3. Settings: `BRIDGE_DT_ENDPOINT`, `BRIDGE_DT_API_TOKEN` (never logged), `BRIDGE_SERVICE_NAME`, `BRIDGE_RESOURCE_MODE`, `BRIDGE_AGENT_NAME`, `BRIDGE_AGENT_INCLUDE`/`EXCLUDE`, `BRIDGE_EXPORT_TARGETS`, `BRIDGE_SEMCONV`, `BRIDGE_CAPTURE_CONTENT` (default `true`), `BRIDGE_MODEL_NAME`. Arize settings required only when Arize is a target.
4. Add the `--once` entrypoint. Rename `scripts/import_to_arize.py` → `scripts/import_file.py --target …`.
5. Update `test_export.py` for multi-target with in-memory exporters.
6. **Verify spans actually arrive in Arize over HTTP** — wrong headers fail silently (§3.2).

**Phase 3 — Live validation in Dynatrace** (`dtctl`)
1. Import `live_data_dump.json`, with or without `--shift-to-now` per the Phase 0 finding.
2. Run the L1–L3 GenAI validation queries filtered by `service.name`. Expect spans present, `gen_ai.operation.name` populated, agent and tool names present; model and token fields are documented gaps.
   - Multi-agent: `summarize count(), by:{gen_ai.agent.name, gen_ai.agent.id}` shows each agent, nothing unattributed except sub-agents.
   - Content: `gen_ai.input.messages`/`output.messages` land, and a sample OpenPipeline masking rule redacts them.
3. Check the parent-child tree in Distributed Tracing and the AI Observability agent/conversation views.
4. Test `SEMCONV=genai` alone against Arize (§3.1). If it renders, make it the default.
5. Run the continuous bridge against a real App Insights resource.

**Phase 4 — Azure deployment assets** — ✅ **authored 2026-12-11, deployed once on a throwaway test group (see test note below).** `deploy/azure/` has `main.bicep` (always-on) and `main.job.bicep` (scheduled) over shared modules (storage, environment, app, job, role, config), compiled `azuredeploy.json` / `azuredeploy.job.json`, and a README. Both compiled templates pass `az bicep lint` and `az deployment group validate` (preflight only, nothing created). Added `.github/workflows/ci.yml` (tests, plus a check that the committed ARM JSON matches a fresh compile) and `release-image.yml` (GHCR on `v*` tags), a `.dockerignore`, and a tidier Dockerfile. Deviations: **no `azure.yaml`/`azd up`** (it would need a registry and an untested service mapping; the CLI path in the README covers developers); the role assignment defaults to **on** and works across resource groups; the cursor mount uses `uid=0,nobrl` mount options and the container stays root. Unverified until Phase 5: a real deployment, Monitoring Reader sufficiency, `os.replace` on Azure Files, the 10-minute startup probe, and the image build (no Docker locally).

> **Deploy test 2026-12-11 (always-on template, spaincentral, group deleted afterwards).** Three findings. (1) The first two attempts failed in the `app` module with `ManagedEnvironmentNotProvisioned`: linking the Azure Files share leaves the environment `Updating` for a few minutes after ARM reports the link done. Fixed with a `deploymentScripts` sleep (`settleSeconds`, default 240) in `modules/environment.bicep`; it works but adds about 4 minutes, and the CLI install path in the README polls instead. (2) The role module failed because the test account could not write role assignments on the App Insights resource, which fails the whole deployment although the app exists; the README now documents `assignMonitoringReader=false` plus the manual grant. (3) With the app running and no role, every cycle failed with `InsufficientAccessError` (loud, not an empty result), which shows the managed identity authenticates; and `os.replace` of the cursor file on the Azure Files mount worked. Still unverified: Monitoring Reader sufficiency, cursor survival across a restart after a real cycle, spans flowing from the Azure-hosted app, the job template, Arize from Azure.

> **Decision 2026-12-11 (enterprise handover).** Considered a two-stage Bicep (admin creates a user-assigned identity and the role, requester deploys) and a Terraform module. Decided **not to automate for now**: the customer decides who does what, so the deliverable is documentation only, `deploy/azure/WHO-DOES-WHAT.md` (steps with required rights, three split models, a paste-ready request sheet, decisions to settle first). Revisit templates or Terraform once the customer's platform team names its tooling.

> **Terraform module 2026-12-11.** Added `deploy/terraform/` (azurerm 4.x, mirrors the Bicep: always-on app or scheduled job, `assign_monitoring_reader` switch, optional resource group, `time_sleep` settle wait). `terraform fmt` and `validate` pass; **never planned or applied**. Open questions: whether azurerm waits for the environment by itself (`settle_seconds=0` test), file-share creation through the storage data plane from locked-down networks, and that the role assignment works across resource groups.
1. Bicep modules per §4.2 under `deploy/azure/` (layout in §4.5); compile `azuredeploy.json` in CI. The repo goes public, or the template moves to a public blob, before the button is announced.
2. "Deploy to Azure" button in the README; second template for the scheduled-job variant.
3. Publish the image to GHCR from CI.
4. `azure.yaml` for `azd up`.

**Phase 5 — Deployment validation**
1. Deploy end to end into a clean resource group via the button.
2. **Confirm Monitoring Reader is actually sufficient** (§4.3) — and that a missing grant is distinguishable from an empty result.
3. Restart the container app, confirm the cursor survives and no spans are re-exported.
4. Confirm probes report healthy with internal ingress.

**Phase 6 — Docs**
1. Rewrite README, CLAUDE.md and the architecture diagram: Dynatrace first, Arize alongside.
2. Add `docs/dynatrace-genai-mapping.md` (§3.3) and `docs/azure-deploy.md` (§4), with the Collector fan-out documented as the optional route.
3. Update the test count and CI.

---

## 6. Decisions

Settled:
- Repo owner: **fjghumphries**.
- Licensing: owner OK with reuse; get it in writing.
- Agent name: from `recipientName`/`recipientId`, `BRIDGE_AGENT_NAME` as fallback.
- Model name: no placeholder.
- Content capture: ON, filtered downstream.
- Scope: standard harness only; environment-level telemetry excluded.

- Deployment default: **always-on Container App**. The scheduled Job stays a documented alternative.

Open:
1. **`SEMCONV` default** — `both` now, or `genai` if Phase 3 confirms Arize renders `gen_ai.*` natively. I'd ship `both` and switch after the test.

---

## 7. Risks
- `gen_ai.*` conventions are **Development** status and may change. Pin names in one module and test against them.
- **Dynatrace silently drops old spans (observed, HTTP 200 returned).** File import therefore needs `--shift-to-now`. More important for the *continuous* bridge: after downtime longer than the cutoff, or with the default `initial_lookback_hours=24` (measured cutoff is only 30–60 min), spans for older events would be lost with no error. Mitigations to design in Phase 2: clamp `initial_lookback_hours` and any catch-up window to the measured cutoff, log/skip events older than it, and surface a counter in `/health`.
- **Arize HTTP header names conflict across Arize's own docs**, and a wrong header drops spans silently. Verify by querying, not by status code.
- Dual-write roughly doubles attribute volume; `SEMCONV=genai` is the mitigation.
- `gen_ai.agent.name` must stay low cardinality. Renames split series; duplicates merge them. The ID is the tie-breaker.
- Content is exported by default. A direct-to-Dynatrace deploy with no masking rule stores raw prompts and responses.
- **Ingestion lag exceeds the cursor margin (observed).** Lag p50 32 s, p95/max 200 s (small sample) versus the hard-coded 2-minute margin (`_INGESTION_LAG`, `main.py:24,159`): late events are skipped permanently. Phase 2: make it configurable (`BRIDGE_INGESTION_LAG_SECONDS`, default ~300) and re-read the overlap, relying on the existing dedup keys.
- **Design-mode default exports nothing on a dev resource (observed).** All 38 events were `DesignMode=True`, and `BRIDGE_EXCLUDE_DESIGN_MODE` defaults to true. Document this prominently, expose it as a template parameter, and set it to false for the demo resource.
- The single-replica constraint is a real availability ceiling: during a revision swap the bridge is briefly down. Harmless given the cursor, worth stating.

---

## 8. Validation log

What the first draft got right, verified against vendor docs on 2026-12-11:
- Dynatrace is HTTP-only, no gRPC. ✅ Confirmed verbatim.
- Endpoint `https://<env>.live.dynatrace.com/api/v2/otlp/v1/traces`, and the `.apps.` 404 trap. ✅ Confirmed.
- Token scopes `openTelemetryTrace.ingest` (classic) and `openpipeline:traces:ingest` (platform). ✅ Confirmed.
- Agent identity in `recipientName`/`recipientId`. ✅ Confirmed in fixtures; also confirmed the `BotMessageSend` trap.
- `exception.type` set to the error message. ✅ Confirmed at `span_builder.py:81`.
- 168 tests. ✅ Counted.
- `DefaultAzureCredential` already used, so managed identity works with no code change. ✅ Confirmed at `client.py:30`.

Corrected:
- ❌ "protobuf or JSON" → **protobuf only**; JSON is explicitly unsupported. The Phase 0 curl+JSON test would have failed and looked like a config error.
- ❌ "Header: `Authorization: Api-Token`" → depends on token type; platform tokens need `Bearer`.
- ❌ "Arize is gRPC, so one exporter cannot serve both" → **Arize supports OTLP/HTTP**. One exporter type serves both, which removes a dependency and simplifies §3.2 substantially.
- ❌ Environment-level telemetry suggestion → removed; it needs a Power Apps managed environment and targets a different agent type.
- ⚠️ "Dynatrace may reject historical spans" → not documented either way. Promoted from a risk note to an explicit Phase 0 test.
- ⚠️ `per-agent` resource mode → deferred to v2.

Added:
- Arize's own [Arize + Dynatrace dual-export cookbook](https://arize.com/docs/ax/cookbooks/instrument/send-telemetry-to-arize-and-dynatrace.md) and [working sample](https://github.com/Arize-ai/tutorials/tree/main/python/cookbooks/dynatrace_dual_export) — a reference implementation for this exact architecture, including a Collector fan-out config.
- Arize AX ingests `gen_ai.*` natively, which may make OpenInference optional rather than necessary.
- Arize's HTTP endpoint rejects gzip.
- The workspace-based App Insights prerequisite — a hard blocker if unmet.
- The durable-cursor and single-replica constraints for any Azure deployment.

### Live check: bridge code to Dynatrace (sprint tenant, 2026-12-11)
`scripts/import_file.py tests/fixtures/live_data_dump.json --export --shift-to-now --include-design-mode`, Dynatrace target only (`BRIDGE_DT_ENDPOINT` on the `.sprint.dynatracelabs.com` ingest host, platform token, `Bearer`). Queried back with `dtctl` (`--context my-sprint`, `from: now()-30m`):
- **10 traces, 57 spans, all stored**, including the first run's 10/10 HTTP-level acceptance. Every trace has exactly one root span.
- Span names and operations as designed: `invoke_agent Demo Copilot Bot` (10 roots, `gen_ai.agent.invocation.root=true`), `invoke_workflow <topic>`, `execute_tool <kind>`, plain `BotMessageReceived`/`BotMessageSend` with no operation name, and 3 unnamed nested `invoke_agent` spans (sub-agents, by design).
- `gen_ai.agent.name`/`gen_ai.agent.id`/`gen_ai.conversation.id`, `gen_ai.provider.name=microsoft.copilot_studio` and `gen_ai.input.messages`/`output.messages` (spec JSON shape) are all present; no `llm.*`/`openinference.*` attributes (conventions `genai`).
- **Not yet checked:** the AI Observability app's agent and conversation views, content masking in OpenPipeline, the continuous bridge against the live App Insights resource, and Arize.
- **Finding, fixed the same day:** topic action nodes (`Question`, `ConditionGroup`, `SendActivity`, ...) first came out as `execute_tool` spans, which would inflate tool-usage views. Now only `Action` events and `TopicAction` kinds starting `Invoke`/`HttpRequest` are `execute_tool`; the rest are plain spans with `copilot.action_kind`. Plain spans (flow control and message envelopes) carry no `gen_ai.input/output.messages`, since the turn's content lives on the `invoke_agent` root. OpenInference output is unchanged (everything stays `TOOL`). The `Invoke*` prefix list is an assumption: the real data seen so far contains no connector/flow actions, so confirm kind names when one appears.

### Live check: full pipeline on a published channel (2026-12-11)
Chatted with the published **Standard Telemetry Demo Agent** through the demo website (`directline` channel). App Insights showed 16 events with `DesignMode=False` within seconds (ingestion lag is still p50 34 s / p95 200 s); the test-canvas events remain `DesignMode=True`. Then `python -m src.main --once` (App Insights via `az login`, Dynatrace target only, default `BRIDGE_EXCLUDE_DESIGN_MODE=true`, 5-minute lag) read 53 events from 1 conversation and exported 9 traces. Queried back with `dtctl`:
- 9 `invoke_agent Standard Telemetry Demo Agent` roots (one per user turn), 9 `invoke_workflow`, 29 plain spans; 8 of 9 turns have output text; one stable `gen_ai.agent.id`; agent version `64162187`. The span rows carry Dynatrace's `GENAI_AGENT`/`GENAI_PROVIDER`/`GENAI_SERVICE` entity ids, so its GenAI recognition picked the spans up (a name lookup in Smartscape for this agent was inconclusive).
- **Corrections from this data:** (1) on Direct Line `recipientId` is `<bot-guid>@<opaque suffix>`; the suffix is now dropped so the agent id is the bare GUID. (2) `recipientName` is the display name on Direct Line but the `cr689_...` schema name on the test canvas, so the attribute was renamed `copilot.agent.recipient_name`. (3) The bot GUID differs between the test canvas and Direct Line, so the **name** is the stable key, not the id. (4) No `GenerativeAnswers` or `AgentStarted` events appeared even for open questions, so there are no `chat` spans for this agent; model, token and cost views stay empty, as planned. (5) The Azure SDK logged every HTTP header at INFO; now silenced.
