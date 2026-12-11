// Copilot Studio -> Dynatrace / Arize bridge, scheduled (Container Apps Job, runs --once).
// Build the portal template with: az bicep build --file main.bicep --outfile azuredeploy.json
targetScope = 'resourceGroup'

@description('Resource ID of the workspace-based Application Insights resource the Copilot Studio agent(s) write to.')
param appInsightsResourceId string

@description('Dynatrace environment URL on the .live. host, no path. Example: https://abc12345.live.dynatrace.com')
param dynatraceEndpoint string

@secure()
@description('Dynatrace ingest token. Platform token dt0s16.* (scope openpipeline:traces:ingest) or access token dt0c01.* (scope openTelemetryTrace.ingest).')
param dynatraceApiToken string

@description('Container image. Pin a version tag in production.')
param image string = 'ghcr.io/fjghumphries/copilot-studio-otel-bridge:latest'

@description('Grant the bridge Monitoring Reader on the App Insights resource. Needs Owner or User Access Administrator on that resource. Turn off and run the az command from the outputs if you lack it.')
param assignMonitoringReader bool = true

@description('Drop Copilot Studio test-canvas traffic (DesignMode=True). Set false to see test conversations.')
param excludeDesignMode bool = true

@description('Export prompts and responses. They are not redacted by the bridge; filter downstream (OpenPipeline or a Collector).')
param captureContent bool = true

@description('service.name on exported spans.')
param serviceName string = 'copilot-studio'

@description('Fallback agent name when App Insights carries none. Leave empty normally.')
param agentName string = ''

@description('Cron expression (5 fields, UTC). Runs must finish before the next one starts; the job times out at 4 minutes.')
param cronExpression string = '*/5 * * * *'


@description('Also send to Arize AX. Needs the two Arize values below.')
param enableArize bool = false
param arizeSpaceId string = ''
@secure()
param arizeApiKey string = ''
param arizeProjectName string = 'copilot-studio'

@description('Only for a private image: registry host (e.g. myacr.azurecr.io), user and password. Leave empty for the public GHCR image.')
param registryServer string = ''
param registryUsername string = ''
@secure()
param registryPassword string = ''

param location string = resourceGroup().location

@minLength(3)
@maxLength(12)
@description('Lowercase letters and digits. Used to name resources.')
param namePrefix string = 'cstudiobr'

var suffix = uniqueString(resourceGroup().id)
var storageAccountName = take('${namePrefix}${suffix}', 24)
var aiParts = split(appInsightsResourceId, '/')
var aiSubscription = aiParts[2]
var aiResourceGroup = aiParts[4]
var aiName = last(aiParts)

module storage 'modules/storage.bicep' = {
  name: 'storage'
  params: {
    location: location
    accountName: storageAccountName
  }
}

module environment 'modules/environment.bicep' = {
  name: 'environment'
  params: {
    location: location
    name: '${namePrefix}-env'
    storageAccountName: storage.outputs.accountName
    shareName: storage.outputs.shareName
  }
}

module config 'modules/bridge-config.bicep' = {
  name: 'config'
  params: {
    appInsightsResourceId: appInsightsResourceId
    dynatraceEndpoint: dynatraceEndpoint
    serviceName: serviceName
    agentName: agentName
    excludeDesignMode: excludeDesignMode
    captureContent: captureContent
    pollIntervalMinutes: 5
    arizeEnabled: enableArize
    arizeSpaceId: arizeSpaceId
    arizeProjectName: arizeProjectName
  }
}

module app 'modules/job.bicep' = {
  name: 'app'
  params: {
    location: location
    name: '${namePrefix}-bridge-job'
    environmentId: environment.outputs.environmentId
    storageLinkName: environment.outputs.storageLinkName
    image: image
    env: config.outputs.env
    dynatraceApiToken: dynatraceApiToken
    arizeApiKey: arizeApiKey
    arizeEnabled: enableArize
    registryServer: registryServer
    registryUsername: registryUsername
    registryPassword: registryPassword
    cronExpression: cronExpression
  }
}

module role 'modules/role.bicep' = if (assignMonitoringReader) {
  name: 'role'
  scope: resourceGroup(aiSubscription, aiResourceGroup)
  params: {
    appInsightsName: aiName
    principalId: app.outputs.principalId
  }
}

output appName string = app.outputs.appName
output principalId string = app.outputs.principalId
output grantRoleCommand string = 'az role assignment create --assignee-object-id ${app.outputs.principalId} --assignee-principal-type ServicePrincipal --role "Monitoring Reader" --scope ${appInsightsResourceId}'
output logsCommand string = 'az containerapp job logs show --name ${app.outputs.appName} --resource-group ${resourceGroup().name} --container bridge'
