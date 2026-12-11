# Copilot Studio -> Dynatrace / Arize bridge on Azure Container Apps.
# Mirrors ../azure (Bicep): same resources, same settings.

locals {
  always_on = var.run_mode == "always_on"
  scheduled = var.run_mode == "scheduled"

  resource_group_name = var.create_resource_group ? azurerm_resource_group.this[0].name : data.azurerm_resource_group.existing[0].name
  resource_group_id   = var.create_resource_group ? azurerm_resource_group.this[0].id : data.azurerm_resource_group.existing[0].id
  location            = var.create_resource_group ? azurerm_resource_group.this[0].location : data.azurerm_resource_group.existing[0].location

  storage_account_name = substr("${var.name_prefix}${md5(local.resource_group_id)}", 0, 24)
  state_path           = "/state"
  use_registry         = var.registry_server != ""

  # Secret names are plain strings (usable in for_each); values stay sensitive.
  secret_values = merge(
    { "dt-api-token" = var.dynatrace_api_token },
    var.enable_arize ? { "arize-api-key" = var.arize_api_key } : {},
    local.use_registry ? { "registry-password" = var.registry_password } : {},
  )
  secret_names = toset(compact([
    "dt-api-token",
    var.enable_arize ? "arize-api-key" : "",
    local.use_registry ? "registry-password" : "",
  ]))

  # Non-secret environment plus references to the secrets above.
  env = concat(
    [
      { name = "BRIDGE_APPINSIGHTS_RESOURCE_ID", value = var.app_insights_resource_id, secret_name = null },
      { name = "BRIDGE_DT_ENDPOINT", value = var.dynatrace_endpoint, secret_name = null },
      { name = "BRIDGE_DT_API_TOKEN", value = null, secret_name = "dt-api-token" },
      { name = "BRIDGE_CURSOR_PATH", value = "${local.state_path}/.bridge_cursor.json", secret_name = null },
      { name = "BRIDGE_SERVICE_NAME", value = var.service_name, secret_name = null },
      { name = "BRIDGE_EXCLUDE_DESIGN_MODE", value = tostring(var.exclude_design_mode), secret_name = null },
      { name = "BRIDGE_CAPTURE_CONTENT", value = tostring(var.capture_content), secret_name = null },
      { name = "BRIDGE_POLL_INTERVAL_MINUTES", value = tostring(var.poll_interval_minutes), secret_name = null },
      { name = "BRIDGE_LOG_FORMAT", value = "json", secret_name = null },
    ],
    var.agent_name == "" ? [] : [
      { name = "BRIDGE_AGENT_NAME", value = var.agent_name, secret_name = null },
    ],
    !var.enable_arize ? [] : [
      { name = "BRIDGE_ARIZE_SPACE_ID", value = var.arize_space_id, secret_name = null },
      { name = "BRIDGE_ARIZE_API_KEY", value = null, secret_name = "arize-api-key" },
      { name = "BRIDGE_ARIZE_PROJECT_NAME", value = var.arize_project_name, secret_name = null },
    ],
  )

  # Exactly one of the two resources exists, so one() picks its value.
  principal_id = one(concat(
    azurerm_container_app.bridge[*].identity[0].principal_id,
    azurerm_container_app_job.bridge[*].identity[0].principal_id,
  ))
  app_name = one(concat(azurerm_container_app.bridge[*].name, azurerm_container_app_job.bridge[*].name))

  tags = merge({ workload = "copilot-studio-otel-bridge" }, var.tags)
}

# ---------------------------------------------------------------------------
# Resource group
# ---------------------------------------------------------------------------

resource "azurerm_resource_group" "this" {
  count    = var.create_resource_group ? 1 : 0
  name     = var.resource_group_name
  location = var.location
  tags     = local.tags
}

data "azurerm_resource_group" "existing" {
  count = var.create_resource_group ? 0 : 1
  name  = var.resource_group_name
}

# ---------------------------------------------------------------------------
# State: a storage account and one Azure Files share for the cursor file.
# Without it every restart re-reads the lookback window and duplicates spans.
# ---------------------------------------------------------------------------

resource "azurerm_storage_account" "state" {
  name                     = local.storage_account_name
  resource_group_name      = local.resource_group_name
  location                 = local.location
  account_tier             = "Standard"
  account_replication_type = "LRS"
  account_kind             = "StorageV2"

  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  allow_nested_items_to_be_public = false
  # Container Apps mounts Azure Files with the account key.
  shared_access_key_enabled = true

  tags = local.tags
}

resource "azurerm_storage_share" "state" {
  name               = "bridge-state"
  storage_account_id = azurerm_storage_account.state.id
  quota              = 1
  enabled_protocol   = "SMB"
}

# ---------------------------------------------------------------------------
# Container Apps environment
# ---------------------------------------------------------------------------

resource "azurerm_log_analytics_workspace" "env" {
  name                = "${var.name_prefix}-env-logs"
  resource_group_name = local.resource_group_name
  location            = local.location
  sku                 = "PerGB2018"
  retention_in_days   = 30
  tags                = local.tags
}

resource "azurerm_container_app_environment" "this" {
  name                       = "${var.name_prefix}-env"
  resource_group_name        = local.resource_group_name
  location                   = local.location
  log_analytics_workspace_id = azurerm_log_analytics_workspace.env.id
  tags                       = local.tags
}

resource "azurerm_container_app_environment_storage" "state" {
  name                         = "bridgestate"
  container_app_environment_id = azurerm_container_app_environment.this.id
  account_name                 = azurerm_storage_account.state.name
  share_name                   = azurerm_storage_share.state.name
  access_key                   = azurerm_storage_account.state.primary_access_key
  access_mode                  = "ReadWrite"
}

# The environment stays in Updating for a few minutes after the storage link
# (seen with the Bicep deployment). Hold the app back until it settles.
resource "time_sleep" "environment_settle" {
  count           = var.settle_seconds > 0 ? 1 : 0
  create_duration = "${var.settle_seconds}s"

  depends_on = [azurerm_container_app_environment_storage.state]
}

# ---------------------------------------------------------------------------
# Always-on: one Container App, exactly one replica (the cursor has no locking)
# ---------------------------------------------------------------------------

resource "azurerm_container_app" "bridge" {
  count = local.always_on ? 1 : 0

  name                         = "${var.name_prefix}-bridge"
  resource_group_name          = local.resource_group_name
  container_app_environment_id = azurerm_container_app_environment.this.id
  revision_mode                = "Single"
  tags                         = local.tags

  identity {
    type = "SystemAssigned"
  }

  dynamic "secret" {
    for_each = local.secret_names
    content {
      name  = secret.value
      value = local.secret_values[secret.value]
    }
  }

  dynamic "registry" {
    for_each = local.use_registry ? [1] : []
    content {
      server               = var.registry_server
      username             = var.registry_username
      password_secret_name = "registry-password"
    }
  }

  # Internal only: gives the /health and /ready probes a path, nothing is exposed.
  ingress {
    external_enabled = false
    target_port      = 8080
    transport        = "http"

    traffic_weight {
      latest_revision = true
      percentage      = 100
    }
  }

  template {
    min_replicas = 1
    max_replicas = 1

    container {
      name   = "bridge"
      image  = var.image
      cpu    = 0.25
      memory = "0.5Gi"

      dynamic "env" {
        for_each = local.env
        content {
          name        = env.value.name
          value       = env.value.value
          secret_name = env.value.secret_name
        }
      }

      volume_mounts {
        name = "state"
        path = local.state_path
      }

      # The first cycle can wait on role propagation, so allow about 10 minutes
      # (10 attempts, 60 s apart).
      startup_probe {
        transport               = "HTTP"
        port                    = 8080
        path                    = "/ready"
        interval_seconds        = 60
        timeout                 = 5
        failure_count_threshold = 10
      }

      liveness_probe {
        transport               = "HTTP"
        port                    = 8080
        path                    = "/health"
        interval_seconds        = 30
        timeout                 = 5
        failure_count_threshold = 3
      }
    }

    volume {
      name          = "state"
      storage_type  = "AzureFile"
      storage_name  = azurerm_container_app_environment_storage.state.name
      mount_options = "uid=0,gid=0,dir_mode=0700,file_mode=0600,nobrl"
    }
  }

  depends_on = [time_sleep.environment_settle]
}

# ---------------------------------------------------------------------------
# Scheduled: a Container Apps Job that runs one cycle (python -m src.main --once)
# ---------------------------------------------------------------------------

resource "azurerm_container_app_job" "bridge" {
  count = local.scheduled ? 1 : 0

  name                         = "${var.name_prefix}-bridge"
  resource_group_name          = local.resource_group_name
  location                     = local.location
  container_app_environment_id = azurerm_container_app_environment.this.id
  replica_timeout_in_seconds   = var.job_timeout_seconds
  replica_retry_limit          = 1
  tags                         = local.tags

  schedule_trigger_config {
    cron_expression          = var.cron_expression
    parallelism              = 1
    replica_completion_count = 1
  }

  identity {
    type = "SystemAssigned"
  }

  dynamic "secret" {
    for_each = local.secret_names
    content {
      name  = secret.value
      value = local.secret_values[secret.value]
    }
  }

  dynamic "registry" {
    for_each = local.use_registry ? [1] : []
    content {
      server               = var.registry_server
      username             = var.registry_username
      password_secret_name = "registry-password"
    }
  }

  template {
    container {
      name    = "bridge"
      image   = var.image
      cpu     = 0.25
      memory  = "0.5Gi"
      command = ["python", "-m", "src.main", "--once"]

      dynamic "env" {
        for_each = local.env
        content {
          name        = env.value.name
          value       = env.value.value
          secret_name = env.value.secret_name
        }
      }

      volume_mounts {
        name = "state"
        path = local.state_path
      }
    }

    volume {
      name          = "state"
      storage_type  = "AzureFile"
      storage_name  = azurerm_container_app_environment_storage.state.name
      mount_options = "uid=0,gid=0,dir_mode=0700,file_mode=0600,nobrl"
    }
  }

  depends_on = [time_sleep.environment_settle]
}

# ---------------------------------------------------------------------------
# The one privileged step: read access to the App Insights resource.
# Needs Owner or User Access Administrator on that resource.
# ---------------------------------------------------------------------------

resource "azurerm_role_assignment" "monitoring_reader" {
  count = var.assign_monitoring_reader ? 1 : 0

  scope                = var.app_insights_resource_id
  role_definition_name = "Monitoring Reader"
  principal_id         = local.principal_id
  principal_type       = "ServicePrincipal"
}
