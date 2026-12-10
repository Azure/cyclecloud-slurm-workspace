// Copyright (c) Microsoft Corporation.
// Licensed under the MIT License.

targetScope = 'resourceGroup'
import * as exports from './exports.bicep'

param storageAccountName string
param principalId string
param roles array
param resolvePrincipalType bool = false

resource storageAccount 'Microsoft.Storage/storageAccounts@2025-01-01' existing = {
  name: storageAccountName
}

resource roleAssignments 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for role in roles: {
  name: guid(storageAccount.id, principalId, exports.role_lookup[role])
  scope: storageAccount
  properties: union({
    roleDefinitionId: exports.role_lookup[role]
    principalId: principalId
  }, resolvePrincipalType ? {} : { principalType: 'ServicePrincipal' })
}]
