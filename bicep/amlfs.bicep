targetScope = 'resourceGroup'
import {tags_t, availabilityZone_t} from './types.bicep'

param location string
param tags tags_t
param name string
param subnetId string
@allowed([
  'AMLFS-Durable-Premium-40'
  'AMLFS-Durable-Premium-125'
  'AMLFS-Durable-Premium-250'
  'AMLFS-Durable-Premium-500'
])
param sku string
@description('''
The step sizes are dependent on the SKU.
- AMLFS-Durable-Premium-40: 48TB
- AMLFS-Durable-Premium-125: 16TB
- AMLFS-Durable-Premium-250: 8TB
- AMLFS-Durable-Premium-500: 4TB
''')
param capacity int
param infrastructureOnly bool = false
param availabilityZone availabilityZone_t[]

@description('Resource ID of the storage account container used for HSM data. When empty, HSM/blob integration is not configured.')
param hsmContainerId string = ''
@description('Resource ID of the storage account container used for HSM logging. Only used when hsmContainerId is set.')
param hsmLoggingContainerId string = ''
@description('Optional import prefix used by the HSM blob integration.')
param hsmImportPrefix string = ''

var enableHsm = hsmContainerId != '' && hsmLoggingContainerId != ''

resource fileSystem 'Microsoft.StorageCache/amlFileSystems@2026-01-01' = if (!infrastructureOnly){
  name: '${name}-${uniqueString(resourceGroup().id,deployment().name)}'
  location: location
  tags: tags
  sku: {
    name: sku
  }
  zones: availabilityZone
  properties: union({
    storageCapacityTiB: capacity
    filesystemSubnet: subnetId
    maintenanceWindow: {
      dayOfWeek: 'Saturday'
      timeOfDayUTC: '23:00'
    }
  }, enableHsm ? {
    hsm: {
      settings: union({
        container: hsmContainerId
        loggingContainer: hsmLoggingContainerId
      }, hsmImportPrefix != '' ? { importPrefix: hsmImportPrefix } : {})
    }
  } : {})
}

// All fs modules must output ipAddress, exportPath and mountOptions
output ipAddress string = infrastructureOnly ? '' : fileSystem!.properties.clientInfo.mgsAddress
output filesystemName string = infrastructureOnly ? '' : fileSystem!.name
// TODO we are fighting the chef cookbooks here by adding tcp:/lustrefs, as it simply prepends all paths
// with tcp:/lustrefs
output exportPath string = '' //what should our placeholder be for new amlfs??
output mountOptions string = 'noatime,user_xattr'
