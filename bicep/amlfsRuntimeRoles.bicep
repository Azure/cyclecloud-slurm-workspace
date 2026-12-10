// Copyright (c) Microsoft Corporation.
// Licensed under the MIT License.

targetScope = 'subscription'

param lockerPrincipalId string

resource runtime 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(subscription().id, 'ccw-amlfs-jobs-v1')
  properties: {
    roleName: 'CCW AMLFS transfer jobs ${subscription().subscriptionId}'
    type: 'CustomRole'
    assignableScopes: [subscription().id]
    permissions: [{
      actions: [
        'Microsoft.StorageCache/amlFilesystems/read'
        'Microsoft.StorageCache/amlFilesystems/autoExportJobs/read'
        'Microsoft.StorageCache/amlFilesystems/autoExportJobs/write'
        'Microsoft.StorageCache/amlFilesystems/autoExportJobs/delete'
        'Microsoft.StorageCache/amlFilesystems/importJobs/read'
        'Microsoft.StorageCache/amlFilesystems/importJobs/write'
        'Microsoft.StorageCache/amlFilesystems/importJobs/delete'
      ]
    }]
  }
}

resource polling 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(subscription().id, 'ccw-amlfs-poll-v1')
  properties: {
    roleName: 'CCW AMLFS operation status ${subscription().subscriptionId}'
    type: 'CustomRole'
    assignableScopes: [subscription().id]
    permissions: [{ actions: ['Microsoft.StorageCache/locations/ascOperations/read'] }]
  }
}

resource statusReader 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(subscription().id, lockerPrincipalId, polling.id)
  properties: {
    roleDefinitionId: polling.id
    principalId: lockerPrincipalId
    principalType: 'ServicePrincipal'
  }
}

output runtimeRoleId string = runtime.id