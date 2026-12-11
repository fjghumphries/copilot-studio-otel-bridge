// Non-secret environment for the bridge container. Secrets are wired in the app/job modules.
@description('App Insights resource ID the bridge reads from.')
param appInsightsResourceId string
param dynatraceEndpoint string
param serviceName string
param agentName string
param excludeDesignMode bool
param captureContent bool
param pollIntervalMinutes int
param arizeEnabled bool
param arizeSpaceId string
param arizeProjectName string
@description('Folder the Azure Files share is mounted on.')
param statePath string = '/state'

var baseEnv = [
  { name: 'BRIDGE_APPINSIGHTS_RESOURCE_ID', value: appInsightsResourceId }
  { name: 'BRIDGE_DT_ENDPOINT', value: dynatraceEndpoint }
  { name: 'BRIDGE_DT_API_TOKEN', secretRef: 'dt-api-token' }
  { name: 'BRIDGE_CURSOR_PATH', value: '${statePath}/.bridge_cursor.json' }
  { name: 'BRIDGE_SERVICE_NAME', value: serviceName }
  { name: 'BRIDGE_EXCLUDE_DESIGN_MODE', value: string(excludeDesignMode) }
  { name: 'BRIDGE_CAPTURE_CONTENT', value: string(captureContent) }
  { name: 'BRIDGE_POLL_INTERVAL_MINUTES', value: string(pollIntervalMinutes) }
  { name: 'BRIDGE_LOG_FORMAT', value: 'json' }
]
var agentEnv = empty(agentName) ? [] : [
  { name: 'BRIDGE_AGENT_NAME', value: agentName }
]
var arizeEnv = !arizeEnabled ? [] : [
  { name: 'BRIDGE_ARIZE_SPACE_ID', value: arizeSpaceId }
  { name: 'BRIDGE_ARIZE_API_KEY', secretRef: 'arize-api-key' }
  { name: 'BRIDGE_ARIZE_PROJECT_NAME', value: arizeProjectName }
]

output env array = concat(baseEnv, agentEnv, arizeEnv)
