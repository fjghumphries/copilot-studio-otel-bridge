output "resource_group" {
  value = local.resource_group_name
}

output "app_name" {
  description = "Container App (always_on) or Job (scheduled) name."
  value       = local.app_name
}

output "principal_id" {
  description = "Managed identity that needs Monitoring Reader on the App Insights resource."
  value       = local.principal_id
}

output "grant_role_command" {
  description = "Run this (as Owner or User Access Administrator on the App Insights resource) if assign_monitoring_reader is false."
  value       = "az role assignment create --assignee-object-id ${local.principal_id} --assignee-principal-type ServicePrincipal --role \"Monitoring Reader\" --scope ${var.app_insights_resource_id}"
}

output "logs_command" {
  value = local.always_on ? "az containerapp logs show --name ${local.app_name} --resource-group ${local.resource_group_name} --follow" : "az containerapp job execution list --name ${local.app_name} --resource-group ${local.resource_group_name} -o table"
}
