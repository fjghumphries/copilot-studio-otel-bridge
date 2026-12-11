# ---------------------------------------------------------------------------
# Required
# ---------------------------------------------------------------------------

variable "app_insights_resource_id" {
  description = "Resource ID of the workspace-based Application Insights resource the Copilot Studio agent writes to."
  type        = string

  validation {
    condition     = can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/microsoft\\.insights/components/[^/]+$", var.app_insights_resource_id))
    error_message = "Use the full resource ID: /subscriptions/<id>/resourceGroups/<rg>/providers/microsoft.insights/components/<name>."
  }
}

variable "dynatrace_endpoint" {
  description = "Dynatrace environment URL on the .live. host, no path. Example: https://abc12345.live.dynatrace.com"
  type        = string

  validation {
    condition     = can(regex("^https://[^/]+$", var.dynatrace_endpoint))
    error_message = "Use https://<host> with no path and no trailing slash."
  }
}

variable "dynatrace_api_token" {
  description = "Dynatrace ingest token: platform token dt0s16.* (scope openpipeline:traces:ingest) or access token dt0c01.* (scope openTelemetryTrace.ingest). Pass it with TF_VAR_dynatrace_api_token, not in a file."
  type        = string
  sensitive   = true
}

# ---------------------------------------------------------------------------
# Placement
# ---------------------------------------------------------------------------

variable "subscription_id" {
  description = "Subscription to deploy into. Leave null to use ARM_SUBSCRIPTION_ID or the Azure CLI default."
  type        = string
  default     = null
}

variable "location" {
  description = "Azure region."
  type        = string
  default     = "westeurope"
}

variable "resource_group_name" {
  description = "Resource group for everything this module creates. Give it a dedicated group."
  type        = string
  default     = "copilot-bridge-rg"
}

variable "create_resource_group" {
  description = "Create the resource group. Set false if the platform team pre-created it and gave you Contributor on it."
  type        = bool
  default     = true
}

variable "name_prefix" {
  description = "3 to 12 lowercase letters or digits. Used to name resources."
  type        = string
  default     = "cstudiobr"

  validation {
    condition     = can(regex("^[a-z0-9]{3,12}$", var.name_prefix))
    error_message = "name_prefix must be 3 to 12 lowercase letters or digits."
  }
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}

variable "register_resource_providers" {
  description = "Let the azurerm provider register resource providers. Needs Contributor on the subscription. Leave false when the platform team has registered Microsoft.App, Microsoft.OperationalInsights and Microsoft.Storage."
  type        = bool
  default     = false
}

# ---------------------------------------------------------------------------
# Who grants the role (see ../azure/WHO-DOES-WHAT.md)
# ---------------------------------------------------------------------------

variable "assign_monitoring_reader" {
  description = "Grant the bridge's managed identity Monitoring Reader on the App Insights resource. Needs Owner or User Access Administrator on that resource. Set false if you lack it, then have someone run the grant_role_command output."
  type        = bool
  default     = true
}

# ---------------------------------------------------------------------------
# Run mode and image
# ---------------------------------------------------------------------------

variable "run_mode" {
  description = "always_on: one Container App that polls (default). scheduled: a Container Apps Job that runs one cycle per schedule."
  type        = string
  default     = "always_on"

  validation {
    condition     = contains(["always_on", "scheduled"], var.run_mode)
    error_message = "run_mode must be always_on or scheduled."
  }
}

variable "image" {
  description = "Container image. Pin a version tag in production."
  type        = string
  default     = "ghcr.io/fjghumphries/copilot-studio-otel-bridge:latest"
}

variable "cron_expression" {
  description = "Schedule for run_mode = scheduled. Five fields, evaluated in UTC."
  type        = string
  default     = "*/5 * * * *"
}

variable "job_timeout_seconds" {
  description = "Run time limit for run_mode = scheduled. Keep it below the cron interval so two runs never overlap (the cursor has a single writer)."
  type        = number
  default     = 240
}

variable "registry_server" {
  description = "Only for a private image: registry host such as myacr.azurecr.io. Empty for the public GHCR image."
  type        = string
  default     = ""
}

variable "registry_username" {
  type    = string
  default = ""
}

variable "registry_password" {
  type      = string
  default   = ""
  sensitive = true
}

# ---------------------------------------------------------------------------
# Bridge behaviour
# ---------------------------------------------------------------------------

variable "exclude_design_mode" {
  description = "Drop Copilot Studio test-canvas traffic (DesignMode=True). Set false to see test conversations."
  type        = bool
  default     = true
}

variable "capture_content" {
  description = "Export prompts and responses. The bridge does not redact them; mask downstream (OpenPipeline or a Collector)."
  type        = bool
  default     = true
}

variable "service_name" {
  description = "service.name on exported spans."
  type        = string
  default     = "copilot-studio"
}

variable "agent_name" {
  description = "Fallback agent name when App Insights carries none. Leave empty normally."
  type        = string
  default     = ""
}

variable "poll_interval_minutes" {
  description = "Polling interval for run_mode = always_on."
  type        = number
  default     = 5
}

# ---------------------------------------------------------------------------
# Optional second target: Arize AX
# ---------------------------------------------------------------------------

variable "enable_arize" {
  description = "Also send to Arize AX. Needs the two Arize values below."
  type        = bool
  default     = false
}

variable "arize_space_id" {
  type    = string
  default = ""
}

variable "arize_api_key" {
  type      = string
  default   = ""
  sensitive = true
}

variable "arize_project_name" {
  type    = string
  default = "copilot-studio"
}

# ---------------------------------------------------------------------------
# Environment readiness
# ---------------------------------------------------------------------------

variable "settle_seconds" {
  description = "Pause between linking the Azure Files share and creating the app. The Bicep deployment showed the Container Apps environment stays in Updating for a few minutes after the link, and creating an app then fails with ManagedEnvironmentNotProvisioned. Not yet verified with azurerm; set 0 to test without it."
  type        = number
  default     = 240
}
