// Monitoring Reader on the App Insights resource. Scoped to the resource's own
// resource group, which may differ from the deployment's.
param appInsightsName string
param principalId string

var monitoringReaderId = '43d0d8ad-25c7-4714-9337-8ba259a9fe05'

resource appInsights 'Microsoft.Insights/components@2020-02-02' existing = {
  name: appInsightsName
}

resource assignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(appInsights.id, principalId, monitoringReaderId)
  scope: appInsights
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', monitoringReaderId)
    principalId: principalId
    principalType: 'ServicePrincipal'
  }
}
