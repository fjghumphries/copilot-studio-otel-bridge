// Always-on bridge: one Container App, exactly one replica.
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

var secrets = concat(
  [
    { name: 'dt-api-token', value: dynatraceApiToken }
  ],
  arizeEnabled ? [
    { name: 'arize-api-key', value: arizeApiKey }
  ] : []
)

resource app 'Microsoft.App/containerApps@2024-03-01' = {
  name: name
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    managedEnvironmentId: environmentId
    configuration: {
      activeRevisionsMode: 'Single'
      // Internal only: gives the /health and /ready probes a path, nothing is exposed.
      ingress: {
        external: false
        targetPort: 8080
        transport: 'http'
      }
      secrets: secrets
    }
    template: {
      containers: [
        {
          name: 'bridge'
          image: image
          env: env
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          volumeMounts: [
            { volumeName: 'state', mountPath: '/state' }
          ]
          probes: [
            {
              // The first cycle can wait on role propagation, so allow ~10 minutes.
              type: 'Startup'
              httpGet: { path: '/ready', port: 8080 }
              periodSeconds: 10
              failureThreshold: 60
              timeoutSeconds: 5
            }
            {
              type: 'Liveness'
              httpGet: { path: '/health', port: 8080 }
              periodSeconds: 30
              failureThreshold: 3
              timeoutSeconds: 5
            }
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
      // The cursor file is not safe for more than one instance.
      scale: { minReplicas: 1, maxReplicas: 1 }
    }
  }
}

output principalId string = app.identity.principalId
output appName string = app.name
