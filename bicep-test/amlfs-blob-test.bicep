// Copyright (c) Microsoft Corporation.
// Licensed under the MIT License.

// Standalone test harness that exercises bicep/amlfs-blob.bicep with a chosen
// configuration. Not part of the mainTemplate. Used for local validation only.
//
// Deploy with:
//   az deployment group create -g <rg> -f bicep-test/amlfs-blob-test.bicep \
//        -p scenario=newNoRoles location=<region>

targetScope = 'resourceGroup'

@allowed([
  'newNoRoles'
  'newWithRoles'
  'newWithRolesAndPe'
  'existingNoRoles'
  'existingWithRoles'
])
param scenario string

param location string = resourceGroup().location

@description('Required for the *existing* scenarios. Full resource ID of an existing storage account that contains the data and logging containers.')
param existingStorageAccountId string = ''

@description('Optional override of the new storage account name used by the *new* scenarios.')
param newStorageAccountName string = 'ccwblobtst${uniqueString(resourceGroup().id)}'

@description('Subnet ID to deploy the private endpoint into (only used by newWithRolesAndPe).')
param privateEndpointSubnetId string = ''

var integrationByScenario = {
  newNoRoles: {
    type: 'new'
    storageAccountName: newStorageAccountName
    container: 'data'
    loggingContainer: 'logs'
    assignHpcCacheRoles: false
    privateEndpoint: false
  }
  newWithRoles: {
    type: 'new'
    storageAccountName: newStorageAccountName
    container: 'data'
    loggingContainer: 'logs'
    assignHpcCacheRoles: true
    privateEndpoint: false
  }
  newWithRolesAndPe: {
    type: 'new'
    storageAccountName: newStorageAccountName
    container: 'data'
    loggingContainer: 'logs'
    assignHpcCacheRoles: true
    privateEndpoint: true
  }
  existingNoRoles: {
    type: 'existing'
    storageAccountId: existingStorageAccountId
    container: 'data'
    loggingContainer: 'logs'
    assignHpcCacheRoles: false
  }
  existingWithRoles: {
    type: 'existing'
    storageAccountId: existingStorageAccountId
    container: 'data'
    loggingContainer: 'logs'
    assignHpcCacheRoles: true
  }
}

var integration = integrationByScenario[scenario]

module amlfsBlob '../bicep/amlfs-blob.bicep' = {
  name: 'amlfs-blob-${scenario}'
  params: {
    location: location
    blobIntegration: integration
    privateEndpointSubnetId: privateEndpointSubnetId
    enableRoleAssignments: integration.?assignHpcCacheRoles ?? false
  }
}

output storageAccountId string = amlfsBlob.outputs.storageAccountId
output dataContainerName string = amlfsBlob.outputs.dataContainerName
output loggingContainerName string = amlfsBlob.outputs.loggingContainerName
