// Copyright (c) Microsoft Corporation.
// Licensed under the MIT License.

param filesystemName string
param runtimeRoleId string
param lockerPrincipalId string
param expectedLocation string
param expectedMgs string

resource filesystem 'Microsoft.StorageCache/amlFileSystems@2026-01-01' existing = {
  name: filesystemName
}

var hsm = filesystem.properties.?hsm.?settings
var validFilesystem = filesystem.location =~ expectedLocation && filesystem.properties.clientInfo.mgsAddress == expectedMgs && !empty(hsm.?container) && !empty(hsm.?loggingContainer)

resource runtimeGrant 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: filesystem
  name: guid(filesystem.id, lockerPrincipalId, runtimeRoleId)
  properties: {
    roleDefinitionId: runtimeRoleId
    principalId: validFilesystem ? lockerPrincipalId : fail('AMLFS location, MGS address or HSM container configuration does not match the deployment.')
    principalType: 'ServicePrincipal'
  }
}

output inventory object = {
  id: filesystem.id
  mgs: filesystem.properties.clientInfo.mgsAddress
  dataContainer: hsm!.container
  loggingContainer: hsm!.loggingContainer
  importPrefix: hsm.?importPrefix ?? ''
}