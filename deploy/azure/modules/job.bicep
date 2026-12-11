// Scheduled bridge: a Container Apps Job that runs `python -m src.main --once`.
param location string
param name string
param environmentId string
param storageLinkName string
param image string
param env array
@secure()
param dynatraceApiToken string
@secure()
param arizeApiKey string = ''
param arizeEnabled bool = false
@description('Registry host for a private image, e.g. myacr.azurecr.io. Empty for a public image.')
param registryServer string = ''
param registryUsername string = ''
@secure()
param registryPassword string = ''
@description('5-field cron expression, evaluated in UTC.')
param cronExpression string = '*/5 * * * *'
@description('Keep below the cron interval so two runs never overlap (the cursor is single-writer).')
param replicaTimeoutSeconds int = 240

var secrets = concat(
  [
    { name: 'dt-api-token', value: dynatraceApiToken }
  ],
  arizeEnabled ? [
    { name: 'arize-api-key', value: arizeApiKey }
  ] : [],
  empty(registryServer) ? [] : [
    { name: 'registry-password', value: registryPassword }
  ]
)

var registries = empty(registryServer) ? [] : [
  {
    server: registryServer
    username: registryUsername
    passwordSecretRef: 'registry-password'
  }
]

resource job 'Microsoft.App/jobs@2024-03-01' = {
  name: name
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    environmentId: environmentId
    configuration: {
      triggerType: 'Schedule'
      replicaTimeout: replicaTimeoutSeconds
      replicaRetryLimit: 1
      scheduleTriggerConfig: {
        cronExpression: cronExpression
        parallelism: 1
        replicaCompletionCount: 1
      }
      secrets: secrets
      registries: registries
    }
    template: {
      containers: [
        {
          name: 'bridge'
          image: image
          command: [ 'python', '-m', 'src.main', '--once' ]
          env: env
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          volumeMounts: [
            { volumeName: 'state', mountPath: '/state' }
          ]
        }
      ]
      volumes: [
        {
          name: 'state'
          storageType: 'AzureFile'
          storageName: storageLinkName
          mountOptions: 'uid=0,gid=0,dir_mode=0700,file_mode=0600,nobrl'
        }
      ]
    }
  }
}

output principalId string = job.identity.principalId
output appName string = job.name
