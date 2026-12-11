# Deploy the bridge to Azure

Runs the Copilot Studio bridge in your subscription: it reads the agent's telemetry from Application Insights and sends it to Dynatrace (optionally also Arize AX) as OpenTelemetry `gen_ai.*` spans.

> **Status: deployed once on a throwaway test group.** The infrastructure deploys (environment, Azure Files link, app, probes) and the container starts and authenticates with its managed identity. The Monitoring Reader grant could not be tested because the test account lacked rights to create role assignments (see [What is not verified](#what-is-not-verified)).

> **Deploying in an enterprise subscription?** Read [WHO-DOES-WHAT.md](WHO-DOES-WHAT.md) first. It shows which steps need which rights (only one needs elevated rights), three ways to split the work between the requester and a platform team, and a request sheet you can paste into a change ticket.

## Before you start

| Need | Detail |
|---|---|
| Workspace-based App Insights | Classic App Insights resources do not work with the resource-context query the bridge uses. Check `IngestionMode` is `LogAnalytics`. |
| App Insights resource ID | Portal: the resource, **Properties**, **Resource ID**. |
| Dynatrace environment URL | `https://<env-id>.live.dynatrace.com`. The `.live.` host, no path. The `.apps.` host returns 404. |
| Dynatrace ingest token | Platform token `dt0s16.*` with `openpipeline:traces:ingest`, or access token `dt0c01.*` with `openTelemetryTrace.ingest`. The bridge picks `Bearer` or `Api-Token` from the prefix. |
| Rights | Contributor on the target resource group, plus Owner or User Access Administrator on the App Insights resource if you want the template to grant the role. Without them, turn `assignMonitoringReader` off and have someone with those rights grant the role: see [WHO-DOES-WHAT.md](WHO-DOES-WHAT.md). |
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

## If the deployment fails

Find the failing step first:

```bash
az deployment operation group list -g <rg> -n <deployment-name> \
  --query "[?properties.provisioningState=='Failed'].{res:properties.targetResource.resourceName,err:properties.statusMessage.error}" -o json
```

| Symptom | Cause | Fix |
|---|---|---|
| Module `role` fails with `Authorization failed ... roleAssignments/write` | Your account is not Owner or User Access Administrator on the App Insights resource. One failed module marks the whole deployment failed, although the app itself was created. (Seen on a real test deployment.) | Redeploy with `assignMonitoringReader=false`, then have someone with those rights run the `grantRoleCommand` output, or step 5 of [Install step by step](#install-step-by-step-with-the-cli). |
| Module `app` fails with `ManagedEnvironmentNotProvisioned` | Linking the Azure Files share leaves the Container Apps environment in `Updating` for a few minutes after ARM reports it done. The template waits for this (`settleSeconds` in `modules/environment.bicep`, default 240). (Seen on a real test deployment.) | Redeploy under a new deployment name; the environment has settled by then. If it keeps happening, raise `settleSeconds`. |
| Module `environment` fails on the `settle` script | Deployment scripts need the `Microsoft.ContainerInstance` provider registered, and a storage account that allows key access (some policies forbid it). | `az provider register -n Microsoft.ContainerInstance`, or use the CLI steps below, which poll the environment instead of sleeping. |
| Replica cannot start, logs show an image pull error | The GHCR package is still private (new packages start private) or the tag does not exist. | Make the package public, or pass `registryServer`, `registryUsername`, `registryPassword` to use a private registry. |
| App runs but logs show `AuthorizationFailed`, or no events at all | The identity has no role on App Insights yet, or the grant is still propagating. | Grant the role and wait 5 to 10 minutes; the app retries with backoff. |
| Deployment succeeded, no spans in Dynatrace | See [After deploying](#after-deploying). | |

## Install step by step with the CLI

Use this when the template fails in a way you cannot fix, when policy blocks deployment scripts, or when you want to see each piece. It creates the same resources as Option 1, in order, and polls for the environment instead of sleeping a fixed time.

### Requisites

- **Tools:** Azure CLI 2.60 or newer, signed in (`az login`) to the right subscription (`az account set -s <id>`), with the Container Apps extension (`az extension add --name containerapp --upgrade`). A bash or zsh shell: the commands use `$RANDOM`, `$(...)` and heredocs, so on Windows use WSL or Git Bash.
- **Resource providers registered** on the subscription (once, needs Contributor on the subscription): `az provider register -n Microsoft.App`, `Microsoft.OperationalInsights`, `Microsoft.Storage`. The template path also needs `Microsoft.ContainerInstance`.
- **Permissions:** Contributor on the target resource group (or subscription, to create it). Step 5 additionally needs Owner or User Access Administrator on the App Insights resource; if you do not have that, finish steps 1 to 4 and send step 5 to someone who does.
- **Inputs ready:** the workspace-based App Insights resource ID, the Dynatrace environment URL (`.live.` host) and ingest token with the right scope (see [Before you start](#before-you-start)), and a region that supports Container Apps.
- **Image reachable:** the GHCR package must be public, or use a private registry and add a `registries` block with credentials to the YAML in step 4.
- **Storage policy:** step 2 uses a storage account key, so the subscription must not forbid shared-key access on storage accounts.

```bash
RG=copilot-bridge-rg; LOC=<region>; ENV=cstudiobr-env; APP=cstudiobr-bridge
AI_ID=<app-insights-resource-id>
DT_URL=https://<env-id>.live.dynatrace.com
DT_TOKEN=<token>                     # avoid leaving this in your shell history
IMAGE=ghcr.io/fjghumphries/copilot-studio-otel-bridge:latest
SA=cstudiobr$RANDOM$RANDOM           # 3 to 24 lowercase letters or digits
```

1. Resource group and Container Apps environment:

```bash
az group create -n $RG -l $LOC
az containerapp env create -g $RG -n $ENV -l $LOC
```

2. Storage for the cursor, linked to the environment:

```bash
az storage account create -g $RG -n $SA -l $LOC --sku Standard_LRS --allow-shared-key-access true
az storage share-rm create --storage-account $SA -g $RG -n bridge-state
az containerapp env storage set -g $RG -n $ENV --storage-name bridgestate \
  --azure-file-account-name $SA --azure-file-share-name bridge-state --access-mode ReadWrite \
  --azure-file-account-key "$(az storage account keys list -g $RG -n $SA --query '[0].value' -o tsv)"
```

3. Wait for the environment to settle (the step the template has to sleep through):

```bash
until [ "$(az containerapp env show -g $RG -n $ENV --query properties.provisioningState -o tsv)" = Succeeded ]; do sleep 10; done
```

4. Create the app. The YAML sets the volume, probes and the single replica, which the simple `az containerapp create` flags cannot:

```bash
cat > app.yaml <<EOF
location: $LOC
identity: {type: SystemAssigned}
properties:
  environmentId: $(az containerapp env show -g $RG -n $ENV --query id -o tsv)
  configuration:
    ingress: {external: false, targetPort: 8080}
    secrets: [{name: dt-api-token, value: "$DT_TOKEN"}]
  template:
    containers:
    - name: bridge
      image: $IMAGE
      resources: {cpu: 0.25, memory: 0.5Gi}
      env:
      - {name: BRIDGE_APPINSIGHTS_RESOURCE_ID, value: "$AI_ID"}
      - {name: BRIDGE_DT_ENDPOINT, value: "$DT_URL"}
      - {name: BRIDGE_DT_API_TOKEN, secretRef: dt-api-token}
      - {name: BRIDGE_CURSOR_PATH, value: /state/.bridge_cursor.json}
      - {name: BRIDGE_SERVICE_NAME, value: copilot-studio}
      - {name: BRIDGE_LOG_FORMAT, value: json}
      volumeMounts: [{volumeName: state, mountPath: /state}]
      probes:
      - {type: Startup, httpGet: {path: /ready, port: 8080}, periodSeconds: 10, failureThreshold: 60}
      - {type: Liveness, httpGet: {path: /health, port: 8080}, periodSeconds: 30}
    volumes:
    - name: state
      storageType: AzureFile
      storageName: bridgestate
      mountOptions: uid=0,gid=0,dir_mode=0700,file_mode=0600,nobrl
    scale: {minReplicas: 1, maxReplicas: 1}
EOF
az containerapp create -g $RG -n $APP --yaml app.yaml
rm app.yaml                          # it contains the token
```

5. Let the app read App Insights (needs Owner or User Access Administrator on that resource; otherwise hand this line to someone who has it):

```bash
az role assignment create --assignee-object-id "$(az containerapp show -g $RG -n $APP --query identity.principalId -o tsv)" \
  --assignee-principal-type ServicePrincipal --role "Monitoring Reader" --scope $AI_ID
```

6. Watch it:

```bash
az containerapp logs show -g $RG -n $APP --follow
```

Keep `maxReplicas` at 1. For the scheduled-job variant use `az containerapp job create --trigger-type Schedule --cron-expression "*/5 * * * *"` with the same image and variables, and the command `python -m src.main --once`.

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

**Empty result with no errors** usually means one of: only test-canvas traffic (`DesignMode=True`) with `excludeDesignMode=true`; the identity lacks the role (with some workspace access modes a missing grant may return no rows instead of an error; on the test workspace it raised `InsufficientAccessError`); or nothing was published to a channel yet.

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

## What was verified, and what was not

Verified on a real deployment (Azure Spain Central, test resource group, since deleted):

- All resources deploy, once the environment settle step is in place. Without it the app module fails with `ManagedEnvironmentNotProvisioned`.
- The container starts from the built image, the health server answers, probes pass, and the app reaches Dynatrace's endpoint configuration.
- The system-assigned identity authenticates to App Insights. Without the role, **the query fails loudly** with `InsufficientAccessError`; it does not return empty results on this workspace.
- The Azure Files mount accepts the cursor's temp-file plus `os.replace` write.

Not verified:

- That **Monitoring Reader** alone is enough for the query. The test account could not create the role assignment, so the first successful cycle was never reached on Azure.
- That the cursor survives a restart after a real cycle, and the end-to-end flow of spans from the Azure-hosted app to Dynatrace (the same pipeline was validated from a laptop with `--once`).
- The startup probe window (about 10 minutes) against a first cycle that waits for role propagation.
- The scheduled-job variant (compiled and validated, never deployed).
- Arize delivery from Azure.

## Remove it

Delete the resource group. If the App Insights resource is in a different resource group, the Monitoring Reader assignment on it is not deleted with it: open **Access control (IAM)** on the App Insights resource and remove the leftover entry (it shows as an unknown principal).
