// Log Analytics workspace + Container Apps environment + the Azure Files link.
param location string
param name string
param storageAccountName string
param shareName string
param storageLinkName string = 'bridgestate'
@description('Seconds to wait after the storage link is added. Adding it puts the environment into an Updating state for ~2-3 minutes, and creating an app before that fails with ManagedEnvironmentNotProvisioned.')
param settleSeconds int = 240
@description('Changes on every deployment so the wait script runs each time.')
param forceUpdateTag string = utcNow()

resource storageAccount 'Microsoft.Storage/storageAccounts@2023-05-01' existing = {
  name: storageAccountName
}

resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: '${name}-logs'
  location: location
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}

resource env 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: name
  location: location
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logs.properties.customerId
        sharedKey: logs.listKeys().primarySharedKey
      }
    }
  }
}

resource storageLink 'Microsoft.App/managedEnvironments/storages@2024-03-01' = {
  parent: env
  name: storageLinkName
  properties: {
    azureFile: {
      accountName: storageAccountName
      accountKey: storageAccount.listKeys().keys[0].value
      shareName: shareName
      accessMode: 'ReadWrite'
    }
  }
}

// ARM reports the storage link done while the environment is still Updating, and
// Container Apps has no wait primitive. A short sleep in a deployment script (it
// needs no identity) holds the app module back. The nested deployment only
// completes once this script has finished.
resource settle 'Microsoft.Resources/deploymentScripts@2023-08-01' = {
  name: '${name}-settle'
  location: location
  kind: 'AzureCLI'
  properties: {
    azCliVersion: '2.63.0'
    scriptContent: 'sleep ${settleSeconds}'
    retentionInterval: 'PT1H'
    timeout: 'PT15M'
    cleanupPreference: 'Always'
    forceUpdateTag: forceUpdateTag
  }
  dependsOn: [
    storageLink
  ]
}

output environmentId string = env.id
output storageLinkName string = storageLink.name
