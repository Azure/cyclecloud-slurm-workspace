// Copyright (c) Microsoft Corporation.
// Licensed under the MIT License.

extension microsoftGraphV1
targetScope = 'resourceGroup'

// Resolves the Object ID of the HPC Cache Resource Provider service principal
// in the current tenant from its well-known application ID.
// NOTE: Microsoft Graph Bicep file deployment is only supported in Public Cloud.

// HPC Cache Resource Provider (a.k.a. StorageCache RP, used by Azure Managed Lustre)
var hpcCacheRpAppId = '4392ab71-2ce2-4b0d-8770-b352745c73f5'

resource hpcCacheRpServicePrincipal 'Microsoft.Graph/servicePrincipals@v1.0' existing = {
  appId: hpcCacheRpAppId
}

output principalId string = hpcCacheRpServicePrincipal.id
