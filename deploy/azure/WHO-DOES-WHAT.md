# Who does what: deploying the bridge in an enterprise Azure

This page is for deciding **who** performs each step. The deployment itself is described in the [deploy README](README.md). Most steps need ordinary rights; **one step needs elevated rights**, and that is usually the reason a request goes to a platform team.

> A Terraform version of the same deployment, with the same split and an `assign_monitoring_reader` switch, is in [../terraform](../terraform/README.md).

## What is being deployed

A small always-on service (one Azure Container App) that reads a Copilot Studio agent's telemetry from Application Insights and sends it to Dynatrace as OpenTelemetry traces. It runs inside one resource group that is dedicated to it, and it has **read-only** access to one Application Insights resource.

## The people involved

| Role | Typically | Needed for |
|---|---|---|
| **Requester** | The agent owner or observability engineer | Knowing the App Insights resource, running the deployment if allowed |
| **Cloud / platform team** | Azure admins | Subscription-level setup and the one privileged role grant |
| **Dynatrace admin** | Whoever manages the Dynatrace environment | Creating the ingest token |

The same person can hold all three roles. Nothing here requires them to be different.

## The steps, and the rights each needs

| # | Step | Rights needed | Who usually | Effort |
|---|---|---|---|---|
| 1 | Confirm the Application Insights resource is **workspace-based** and note its resource ID | Reader on the resource | Requester | 2 min |
| 2 | Create the Dynatrace ingest token | Token creation in Dynatrace | Dynatrace admin or requester | 2 min |
| 3 | Register resource providers: `Microsoft.App`, `Microsoft.OperationalInsights`, `Microsoft.Storage` | Contributor on the **subscription** (one time; often already done) | Platform team | 1 min |
| 4 | Create the resource group | Contributor on the subscription | Platform team or requester | 1 min |
| 5 | Deploy the resources (environment, storage share, container app) | **Contributor on that resource group only** | Requester or platform team | 10 min, mostly waiting |
| 6 | **Grant the app Monitoring Reader on the App Insights resource** | **Owner or User Access Administrator on that App Insights resource** | **Platform team** | 1 min |
| 7 | Verify that data flows | Reader on the resource group; access to Dynatrace | Requester | 10 min |

Only step 6 needs elevated rights. Steps 3 and 4 need subscription-level Contributor, but they are routine and often already done. Step 5 needs only Contributor on the new, dedicated resource group.

## Three ways to split the work

Pick the one that fits the customer's process.

### A. The requester does everything

Works when the requester holds Owner (or User Access Administrator) on the App Insights resource, typically in a sandbox or a team subscription. Follow the [deploy README](README.md) as written.

### B. The platform team does everything

Works when the requester has no Azure rights at all. The requester gives the platform team:

1. The [request sheet](#request-sheet-to-send-to-the-platform-team) below.
2. The App Insights resource ID and the Dynatrace environment URL.
3. The Dynatrace token, **through the team's secret channel** (never in a ticket or chat).

The platform team then follows [Install step by step with the CLI](README.md#install-step-by-step-with-the-cli) end to end, or deploys the templates.

### C. Split: requester deploys, platform team grants one role (most common)

The requester gets Contributor on a dedicated resource group, and the platform team does one small thing.

1. **Requester** deploys with the role grant switched off:

   ```bash
   az deployment group create -g <rg> --template-file deploy/azure/main.bicep \
     --parameters appInsightsResourceId=<resource-id> \
                  dynatraceEndpoint=https://<env-id>.live.dynatrace.com \
                  dynatraceApiToken=<token> \
                  assignMonitoringReader=false
   ```

   With the portal button, set **Assign Monitoring Reader** to `false`.

2. **Requester** reads the identity of the new app and sends it to the platform team:

   ```bash
   az containerapp show -g <rg> -n cstudiobr-bridge --query identity.principalId -o tsv
   ```

   The deployment outputs also contain a ready-made `grantRoleCommand`.

3. **Platform team** runs one command (needs Owner or User Access Administrator on the App Insights resource):

   ```bash
   az role assignment create \
     --assignee-object-id <principal-id-from-step-2> \
     --assignee-principal-type ServicePrincipal \
     --role "Monitoring Reader" \
     --scope <app-insights-resource-id>
   ```

4. **Requester** waits 5 to 10 minutes for the role to propagate and runs the checks in [After deploying](README.md#after-deploying). Until then the app logs `InsufficientAccessError` and retries on its own; that is expected, not a fault.

## Request sheet to send to the platform team

Copy this into the change request.

> **Purpose.** Send telemetry from the Microsoft Copilot Studio agent `<agent name>` to Dynatrace for AI observability.
>
> **What gets created** (one new, dedicated resource group `<rg>`, region `<region>`):
> - A Container Apps environment and its Log Analytics workspace (platform logs, 30 days retention)
> - A storage account with one Azure Files share (holds a small JSON file that remembers how far the service has read)
> - One Container App, fixed at one replica, with a system-assigned managed identity, no public ingress
>
> **Permissions requested.**
> - Contributor on `<rg>` for `<requester>`.
> - **Monitoring Reader** for the app's managed identity on **one** resource: `<app-insights-resource-id>`. Read-only; no write access, no access to other resources.
> - Resource providers registered on the subscription: `Microsoft.App`, `Microsoft.OperationalInsights`, `Microsoft.Storage`.
>
> **Network egress from the Container App (outbound HTTPS 443).**
> - `<env-id>.live.dynatrace.com` (sending traces)
> - `api.loganalytics.io` (reading Application Insights; the default endpoint of the Azure Monitor query library, confirm if egress is restricted)
> - `ghcr.io` (pulling the container image), unless the image is mirrored to an internal registry
> - `otlp.arize.com` only if Arize is enabled
>
> **Secrets.** One Dynatrace ingest token, stored as a Container Apps secret. Scope: trace ingest only.
>
> **Data.** Conversation text (user messages and agent replies) is exported to Dynatrace by default. Masking or disabling it is possible (`captureContent=false`); `<owner>` has confirmed whether this is acceptable.
>
> **Cost.** Small and continuous: one 0.25 vCPU container, a Log Analytics workspace and a storage account. Estimate with the Azure pricing calculator for `<region>`.
>
> **Removal.** Delete the resource group, and remove the Monitoring Reader assignment on the App Insights resource (it remains as an unknown principal if the group is deleted).

## Decisions to settle before asking

| Question | Why it matters |
|---|---|
| Can the container image be pulled from `ghcr.io`? | If not, mirror the image to the internal registry and pass `registryServer`, `registryUsername` and `registryPassword`. |
| Is exporting conversation text to Dynatrace acceptable? | It is on by default and the bridge does not redact. Decide before the first real traffic. |
| Is shared-key access allowed on storage accounts? | The Azure Files link uses the account key. If policy forbids it, the cursor share cannot be mounted and the deployment fails at the storage step. |
| Can policy deploy Container Apps and deployment scripts? | The template uses a short deployment script to wait for the environment. If policy blocks it, use the CLI steps, which poll instead. |
| Which subscription and region? | Everything lives in one resource group; the App Insights resource may be in another group or subscription. |

## After the work is done

- Who owns the Dynatrace token, and when is it rotated? Updating it means a new secret value on the Container App.
- Who is notified if the service stops? The app exposes `/health`; a failed role grant or an expired token shows up in the Container App logs.
- Who removes it when the agent is retired? See "Remove it" in the [deploy README](README.md#remove-it).

## Known gaps in this guide

- Whether **Monitoring Reader alone** is enough for the query has not been proven on Azure (the test account could not create the grant). If the app still logs `InsufficientAccessError` after 10 minutes, try **Log Analytics Reader** on the same resource and tell us.
- The egress list is derived from the code and library defaults, not from a firewall test.
