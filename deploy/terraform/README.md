# Deploy the bridge with Terraform

The same deployment as the [Bicep templates](../azure/README.md), for teams that standardise on Terraform. It creates one resource group's worth of resources and grants the app read access to Application Insights.

> **Status: validated, never planned or applied.** `terraform fmt` and `terraform validate` pass on Terraform 1.17 with `azurerm` 4.81 and `time` 0.14 (the committed lock file). It has not been through `plan` or `apply`. The Bicep version was deployed once (see the [deploy README](../azure/README.md#what-was-verified-and-what-was-not)); this one mirrors it resource for resource but is unproven. Treat the first `terraform plan` as the test, and report what breaks.

Who needs which rights, and how to split the work with a platform team: [WHO-DOES-WHAT.md](../azure/WHO-DOES-WHAT.md). It applies unchanged here; the switch is `assign_monitoring_reader`.

## What it creates

```
Resource group (optional)
├─ Log Analytics workspace          Container Apps platform logs, 30 days
├─ Container Apps environment
│   └─ Azure Files link ──► storage account + share "bridge-state"   the cursor file
├─ Container App                    always_on: one replica, system-assigned identity, internal ingress :8080
│   or Container Apps Job           scheduled: one cycle per cron tick
└─ Role assignment                  Monitoring Reader on the App Insights resource (optional)
```

Exactly one replica: the cursor is a single JSON file with no locking. The Azure Files share keeps it across restarts; without it every restart re-reads the lookback window and duplicates spans.

## Requisites

- Terraform 1.5 or newer, and the Azure CLI signed in (`az login`) or another way for the `azurerm` provider to authenticate. The provider needs a subscription: set `subscription_id` or `ARM_SUBSCRIPTION_ID`.
- Resource providers registered on the subscription: `Microsoft.App`, `Microsoft.OperationalInsights`, `Microsoft.Storage`. By default the module does **not** try to register them (that needs subscription-level rights). Set `register_resource_providers = true` if you want it to.
- Rights: **Contributor on the resource group** (or on the subscription if the module creates the group). The role assignment additionally needs **Owner or User Access Administrator on the App Insights resource**; if you lack that, use the split below.
- A **workspace-based** Application Insights resource, the Dynatrace environment URL (`.live.` host) and an ingest token. See [Before you start](../azure/README.md#before-you-start).
- **Network path from the machine running Terraform to the storage account.** The file share is created through the storage data plane with the account key. If the storage account is behind a firewall or private endpoint that your runner cannot reach, `azurerm_storage_share` fails. Run from a runner that can, or ask the platform team to create the share and import it.
- Storage policy must allow shared-key access (Container Apps mounts Azure Files with the account key).
- The container image must be pullable: the GHCR package is public, or set the `registry_*` variables.

## Use it

```bash
cd deploy/terraform
cp terraform.tfvars.example terraform.tfvars      # edit the first three values
export TF_VAR_dynatrace_api_token='<token>'       # never put the token in a file
terraform init
terraform plan -out tfplan
terraform apply tfplan
```

Terraform state stores the token and the storage key **in clear text**. Keep the state in a protected remote backend (for example an Azure Storage container with restricted access), never in git. `.gitignore` already excludes `*.tfstate` and `*.tfvars`.

## Splitting the work with a platform team

The usual case: the requester has Contributor on a resource group but cannot create role assignments.

1. **Requester** applies with the grant switched off:

   ```bash
   terraform apply -var assign_monitoring_reader=false
   ```

2. **Requester** sends the platform team the `grant_role_command` output (it contains the app's identity):

   ```bash
   terraform output -raw grant_role_command
   ```

3. **Platform team** runs it, as Owner or User Access Administrator on the App Insights resource. Wait 5 to 10 minutes for propagation; until then the app logs `InsufficientAccessError` and retries, which is expected.

   Alternatively the platform team can apply the role assignment from their own Terraform configuration, using the `principal_id` output.

If the platform team pre-creates the resource group and grants you Contributor on it, set `create_resource_group = false`.

## Inputs

| Variable | Default | Meaning |
|---|---|---|
| `app_insights_resource_id` | required | Workspace-based App Insights resource. |
| `dynatrace_endpoint` | required | Environment URL, `.live.` host, no path. |
| `dynatrace_api_token` | required, sensitive | Stored as a Container Apps secret. |
| `subscription_id` | `null` | Else `ARM_SUBSCRIPTION_ID` or the CLI default. |
| `location`, `resource_group_name` | `westeurope`, `copilot-bridge-rg` | Placement. |
| `create_resource_group` | `true` | `false` to use an existing group. |
| `name_prefix` | `cstudiobr` | 3 to 12 lowercase letters or digits. |
| `run_mode` | `always_on` | `scheduled` deploys a Container Apps Job instead. |
| `cron_expression`, `job_timeout_seconds` | `*/5 * * * *`, `240` | Scheduled mode only (UTC; keep the timeout below the interval). |
| `image` | GHCR `latest` | Pin a version tag in production. |
| `registry_server`, `registry_username`, `registry_password` | empty | Private image. |
| `assign_monitoring_reader` | `true` | Create the role assignment. |
| `exclude_design_mode` | `true` | Drop test-canvas traffic. |
| `capture_content` | `true` | Export prompts and responses. **Not redacted** by the bridge. |
| `service_name`, `agent_name`, `poll_interval_minutes` | `copilot-studio`, empty, `5` | Bridge behaviour. |
| `enable_arize`, `arize_space_id`, `arize_api_key`, `arize_project_name` | off | Also send to Arize AX. |
| `settle_seconds` | `240` | Wait before creating the app (see below). |
| `tags`, `register_resource_providers` | `{}`, `false` | |

## Things that may need adjusting

- **Environment settle wait.** In the Bicep deployment the app failed with `ManagedEnvironmentNotProvisioned` because the environment stays in `Updating` for a few minutes after the storage link. This module waits `settle_seconds` with the `time` provider. Whether `azurerm` already waits long enough is unknown; test with `settle_seconds = 0`.
- **Probe limits.** The startup probe is 10 attempts at 60-second intervals (about 10 minutes), within the provider's documented limits (startup threshold up to 240). The Bicep version uses 60 attempts at 10 seconds for the same window.
- **Provider version.** Pinned to `azurerm ~> 4.0`. `azurerm_storage_share` takes `storage_account_id` in 4.x; on 3.x it takes `storage_account_name`.
- **Lock file.** `.terraform.lock.hcl` pins the provider versions validated here. Commit it, and update it with `terraform init -upgrade` deliberately.

## Remove it

```bash
terraform destroy
```

This deletes everything the module created, including the role assignment, and the resource group too if the module created it. The Container Apps environment can take 15 minutes or more to delete.
