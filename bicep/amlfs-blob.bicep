// Copyright (c) Microsoft Corporation.
// Licensed under the MIT License.

targetScope = 'resourceGroup'
import * as types from './types.bicep'

@description('Azure Managed Lustre blob integration configuration.')
param blobIntegration types.amlBlobIntegration_t
param location string
param tags types.tags_t = {}

@description('Subnet ID for blob private endpoint (only used when blobIntegration.type == \'new\' and privateEndpoint == true).')
param privateEndpointSubnetId string = ''

@description('When true and integration enabled, expose role assignment scope (storage account contributor + storage blob data contributor) to the HPC Cache Resource Provider service principal. Requires the deploying principal to have role assignment permissions on the storage account.')
param enableRoleAssignments bool = false

@description('Resource ID of the privatelink.blob.* private DNS zone created or referenced by the locker storage module. Required when a private endpoint is deployed for the new AMLFS blob storage account: the private endpoint is always registered in this zone so the storage account is resolvable via its private IP. The same DNS zone configuration chosen for the locker storage in the networking section is reused here.')
param blobPrivateDnsZoneId string = ''

var isNew = blobIntegration.type == 'new'
var isExisting = blobIntegration.type == 'existing'
var isEnabled = blobIntegration.type != 'disabled'

// --- New storage account path -----------------------------------------------
resource newStorageAccount 'Microsoft.Storage/storageAccounts@2025-01-01' = if (isNew) {
  name: blobIntegration.?storageAccountName ?? 'amlfsblob${uniqueString(resourceGroup().id)}'
  location: location
  tags: tags
  sku: {
    name: 'Standard_LRS'
  }
  kind: 'StorageV2'
  properties: {
    accessTier: 'Hot'
    minimumTlsVersion: 'TLS1_2'
    allowBlobPublicAccess: false
    // Note: allowSharedKeyAccess is intentionally left at its default (true).
    // The Azure Managed Lustre / HPC Cache resource provider relies on
    // shared-key access for some management-plane operations against the HSM
    // blob container; setting it to false causes AMLFS provisioning to fail
    // with AscInternalError: Unable to access storage account.
    // Public network access stays Enabled with bypass for trusted Azure
    // services so the Azure Managed Lustre / HPC Cache resource provider can
    // validate blob container access during AMLFS provisioning. When a
    // private endpoint is deployed it provides private DNS resolution and a
    // private data path for clients; the storage firewall is intentionally
    // left permissive to avoid blocking the management-plane access.
    publicNetworkAccess: 'Enabled'
    networkAcls: {
      defaultAction: 'Allow'
      bypass: 'AzureServices'
    }
  }
}

resource newBlobServices 'Microsoft.Storage/storageAccounts/blobServices@2025-01-01' = if (isNew) {
  parent: newStorageAccount
  name: 'default'
}

resource newDataContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2025-01-01' = if (isNew) {
  parent: newBlobServices
  name: blobIntegration.?container ?? 'data'
  properties: {
    publicAccess: 'None'
  }
}

resource newLogsContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2025-01-01' = if (isNew) {
  parent: newBlobServices
  name: blobIntegration.?loggingContainer ?? 'logs'
  properties: {
    publicAccess: 'None'
  }
}

// --- Optional Private Endpoint for new storage account ----------------------
var deployPrivateEndpoint = isNew && (blobIntegration.?privateEndpoint ?? false) && privateEndpointSubnetId != ''
var newPeName = 'amlfsblob-pe'

resource amlfsBlobPrivateEndpoint 'Microsoft.Network/privateEndpoints@2025-05-01' = if (deployPrivateEndpoint) {
  name: newPeName
  location: location
  tags: tags
  properties: {
    privateLinkServiceConnections: [
      {
        name: newPeName
        properties: {
          groupIds: [
            'blob'
          ]
          privateLinkServiceId: newStorageAccount!.id
          privateLinkServiceConnectionState: {
            status: 'Approved'
            description: 'Auto-Approved'
            actionsRequired: 'None'
          }
        }
      }
    ]
    customNetworkInterfaceName: '${newPeName}-nic'
    subnet: {
      id: privateEndpointSubnetId
    }
  }
}

// --- Optional Private DNS zone group for the new storage account PE --------
// The DNS zone itself is created or referenced by the locker storage module
// (storage.bicep) based on the storagePrivateDnsZone choice in the networking
// section. Whenever a private endpoint is deployed for the AMLFS blob storage
// account it is registered in that same zone, so the storage account is
// resolvable via its private IP from the VNet. The DNS zone is therefore a
// hard dependency of the private endpoint: blobPrivateDnsZoneId must be a
// non-empty resource ID of an existing privatelink.blob.<suffix> zone.
var deployDnsZoneGroup = deployPrivateEndpoint

resource amlfsBlobPrivateDnsZoneGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2025-05-01' = if (deployDnsZoneGroup) {
  parent: amlfsBlobPrivateEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'privatelink-blob'
        properties: {
          privateDnsZoneId: blobPrivateDnsZoneId
        }
      }
    ]
  }
}

// --- Existing storage account path ------------------------------------------
// Note: containers on an existing storage account are expected to exist.
// We split the storage account id to derive name and resource group.
var existingSaId = isExisting ? (blobIntegration.?storageAccountId ?? '/dummy/dummy/dummy/dummy/dummy/dummy/dummy/dummy') : '/dummy/dummy/dummy/dummy/dummy/dummy/dummy/dummy'
var existingSaIdParts = split(existingSaId, '/')
var existingSaSubscriptionId = length(existingSaIdParts) > 2 ? existingSaIdParts[2] : subscription().subscriptionId
var existingSaResourceGroupName = length(existingSaIdParts) > 4 ? existingSaIdParts[4] : resourceGroup().name
var existingSaName = length(existingSaIdParts) > 8 ? existingSaIdParts[8] : 'placeholder'

resource existingStorageAccount 'Microsoft.Storage/storageAccounts@2025-01-01' existing = if (isExisting) {
  name: existingSaName
  scope: az.resourceGroup(existingSaSubscriptionId, existingSaResourceGroupName)
}

// --- Role assignments to HPC Cache Resource Provider ------------------------
// The HPC Cache Resource Provider service principal must have:
//  - Storage Account Contributor
//  - Storage Blob Data Contributor
// on the storage account in order to manage the AMLFS HSM blob integration.
// The principal Object ID is resolved at deploy time via Microsoft Graph
// using the well-known HPC Cache RP application ID. The deploying principal
// must have permissions to assign roles on the storage account.
var doRoleAssignments = isEnabled && enableRoleAssignments

module hpcCacheRpLookup './entra/amlfs-blob-rpLookup.bicep' = if (doRoleAssignments) {
  name: 'amlfsBlobHpcCacheRpLookup'
}

var hpcCacheRpObjectId = doRoleAssignments ? hpcCacheRpLookup!.outputs.principalId : ''
var rolesToAssign = [
  'Storage Account Contributor'
  'Storage Blob Data Contributor'
]

module callerRoleAssignments './amlfs-blob-roleAssignments.bicep' = if (isNew) {
  name: 'amlfsBlobCallerRoleAssignments'
  params: {
    storageAccountName: newStorageAccount!.name
    principalId: deployer().objectId
    resolvePrincipalType: true
    roles: rolesToAssign
  }
}

module newRoleAssignments './amlfs-blob-roleAssignments.bicep' = if (doRoleAssignments && isNew) {
  name: 'amlfsBlobNewRoleAssignments'
  params: {
    storageAccountName: newStorageAccount!.name
    principalId: hpcCacheRpObjectId
    roles: rolesToAssign
  }
}

module existingRoleAssignments './amlfs-blob-roleAssignments.bicep' = if (doRoleAssignments && isExisting) {
  name: 'amlfsBlobExistingRoleAssignments'
  scope: az.resourceGroup(existingSaSubscriptionId, existingSaResourceGroupName)
  params: {
    storageAccountName: existingSaName
    principalId: hpcCacheRpObjectId
    roles: rolesToAssign
  }
}

// --- Outputs ----------------------------------------------------------------
output enabled bool = isEnabled
output storageAccountId string = isNew ? newStorageAccount!.id : (isExisting ? existingStorageAccount!.id : '')
output dataContainerName string = isNew ? newDataContainer!.name : (isExisting ? (blobIntegration.?container ?? '') : '')
output loggingContainerName string = isNew ? newLogsContainer!.name : (isExisting ? (blobIntegration.?loggingContainer ?? '') : '')
output importPrefix string = isEnabled ? (blobIntegration.?importPrefix ?? '') : ''
