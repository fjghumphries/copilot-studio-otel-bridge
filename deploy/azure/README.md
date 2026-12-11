# Deploy the bridge to Azure

Runs the Copilot Studio bridge in your subscription: it reads the agent's telemetry from Application Insights and sends it to Dynatrace (optionally also Arize AX) as OpenTelemetry `gen_ai.*` spans.

> **Status: templates validated, not yet deployed.** Both templates compile, lint clean and pass Azure's preflight validation. A real deployment, the Monitoring Reader grant and the Azure Files cursor have not been exercised yet (see [What is not verified](#what-is-not-verified)).

## Before you start

| Need | Detail |
|---|---|
| Workspace-based App Insights | Classic App Insights resources do not work with the resource-context query the bridge uses. Check `IngestionMode` is `LogAnalytics`. |
| App Insights resource ID | Portal: the resource, **Properties**, **Resource ID**. |
| Dynatrace environment URL | `https://<env-id>.live.dynatrace.com`. The `.live.` host, no path. The `.apps.` host returns 404. |
| Dynatrace ingest token | Platform token `dt0s16.*` with `openpipeline:traces:ingest`, or access token `dt0c01.*` with `openTelemetryTrace.ingest`. The bridge picks `Bearer` or `Api-Token` from the prefix. |
| Rights | Contributor on the target resource group, plus Owner or User Access Administrator on the App Insights resource if you want the template to grant the role (otherwise turn `assignMonitoringReader` off). |
| Published agent traffic | Test-canvas conversations are flagged `DesignMode=True` and are **dropped by default** (`excludeDesignMode=true`). Chat with the published agent through the demo website or another channel, or set `excludeDesignMode=false` to see test traffic. |

## Option 1: always-on (default)

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Ffjghumphries%2Fcopilot-studio-otel-bridge%2Fmain%2Fdeploy%2Fazure%2Fazuredeploy.json)

> The button fetches the template from `raw.githubusercontent.com` anonymously, so it only works while this repository is **public**, and the container image must be public too (see [Publishing the image](#publishing-the-image)).

The same deployment from the CLI, which also works from a private clone:

```bash
az group create -n copilot-bridge-rg -l <region>
az deployment group create -g copilot-bridge-rg \
  --template-file deploy/azure/main.bicep \
  --parameters appInsightsResourceId=<resource-id> \
               dynatraceEndpoint=https://<env-id>.live.dynatrace.com \
               dynatraceApiToken=<token>
```

What it creates (one resource group):

```
Log Analytics workspace  (Container Apps logs)
Container Apps environment
  └─ Azure Files link ──► storage account + share "bridge-state"  (the cursor)
Container App  (min = max = 1 replica, system-assigned identity, internal ingress :8080)
Role assignment: Monitoring Reader on the App Insights resource
```

Why exactly one replica: the cursor is a single JSON file with no locking, so two instances would double-export. The Azure Files share keeps the cursor across restarts and revisions; without it every restart re-reads the lookback window and duplicates spans.

## Option 2: scheduled job

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Ffjghumphries%2Fcopilot-studio-otel-bridge%2Fmain%2Fdeploy%2Fazure%2Fazuredeploy.job.json)

A Container Apps Job that runs `python -m src.main --once` on a cron schedule (default every 5 minutes, UTC). Cheaper, since you pay only while it runs. Differences: no health endpoints, the in-memory event buffer cannot survive between runs (`BRIDGE_BUFFER_GRACE_SECONDS` is forced to 0), and the job times out after 4 minutes so two runs never overlap.

```bash
az deployment group create -g copilot-bridge-rg \
  --template-file deploy/azure/main.job.bicep \
  --parameters appInsightsResourceId=<resource-id> dynatraceEndpoint=... dynatraceApiToken=...
```

## Parameters

| Parameter | Default | Meaning |
|---|---|---|
| `appInsightsResourceId` | required | Workspace-based App Insights resource. |
| `dynatraceEndpoint` | required | Environment URL, `.live.` host. |
| `dynatraceApiToken` | required, secret | Stored as a Container Apps secret. |
| `image` | `ghcr.io/fjghumphries/copilot-studio-otel-bridge:latest` | Pin a version tag in production. |
| `assignMonitoringReader` | `true` | Grants the app's identity Monitoring Reader on the App Insights resource. If you lack rights, set `false` and run the `grantRoleCommand` output. |
| `excludeDesignMode` | `true` | Drop test-canvas traffic. |
| `captureContent` | `true` | Export prompts and responses. **The bridge does not redact.** Mask downstream with Dynatrace OpenPipeline (or a Collector) before sensitive conversations flow. |
| `serviceName` | `copilot-studio` | `service.name` on the spans. |
| `agentName` | empty | Fallback only. The name normally comes from App Insights (`cloud_RoleInstance`). |
| `pollIntervalMinutes` | `5` | Always-on only. |
| `enableArize`, `arizeSpaceId`, `arizeApiKey`, `arizeProjectName` | off | Also send to Arize AX. Arize is reached over gRPC. |
| `namePrefix` | `cstudiobr` | 3 to 12 lowercase letters or digits. |

## After deploying

1. If you left `assignMonitoringReader` off, run the `grantRoleCommand` from the deployment outputs. Role propagation can take a few minutes; the app retries with backoff.
2. Watch the logs (the `logsCommand` output). A healthy cycle logs `Cycle complete: N events, M trees exported`.
3. Chat with the published agent, wait about 5 to 10 minutes (ingestion lag, then the poll), and check Dynatrace:

```
fetch spans, from: now()-30m
| filter service.name == "copilot-studio"
| summarize spans = count(), by: {gen_ai.operation.name, gen_ai.agent.name}
```

**Empty result with no errors** usually means one of: only test-canvas traffic (`DesignMode=True`) with `excludeDesignMode=true`; the identity lacks the role (with some workspace access modes a missing grant returns no rows instead of an error); or nothing was published to a channel yet.

**Dynatrace silently drops spans older than roughly 30 to 60 minutes** (HTTP 200, nothing stored). The bridge therefore never queries further back than 25 minutes when Dynatrace is a target, so downtime longer than that loses the gap instead of replaying it.

## Publishing the image

Pushing a tag like `v0.1.0` runs `.github/workflows/release-image.yml`, which publishes `ghcr.io/fjghumphries/copilot-studio-otel-bridge`. A new GHCR package starts **private**: open it under the repository's Packages and set visibility to public, or the Container App cannot pull it without registry credentials.

## Keeping the templates in sync

Edit the Bicep, then rebuild the JSON the button uses:

```bash
cd deploy/azure
az bicep build --file main.bicep --outfile azuredeploy.json
az bicep build --file main.job.bicep --outfile azuredeploy.job.json
```

CI fails if the committed JSON differs from a fresh compile. Once releases exist, point the button at a tag instead of `main` so template changes don't reach users unannounced.

## What is not verified

- A real deployment end to end (only `az deployment group validate`).
- That **Monitoring Reader** alone is enough for the query. Microsoft's docs imply it but never state it; test with the role removed and with it granted.
- The cursor on Azure Files: it is written with a temp file and `os.replace`, which needs to be checked on an SMB share (restart the app and confirm no spans are re-exported).
- The startup probe window (about 10 minutes) against a first cycle that waits for role propagation.
- The container image build (no Docker on the authoring machine; CI builds it).
- Arize delivery.

## Remove it

Delete the resource group. If the App Insights resource is in a different resource group, the Monitoring Reader assignment on it is not deleted with it: open **Access control (IAM)** on the App Insights resource and remove the leftover entry (it shows as an unknown principal).
