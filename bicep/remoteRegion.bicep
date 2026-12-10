// Copyright (c) Microsoft Corporation.
// Licensed under the MIT License.

import * as types from './types.bicep'

param region types.remoteRegion_t
param homeVnetId string
param lockerDnsZoneId string
param tags types.tags_t
param movement bool

var createNetwork = empty(region.computeSubnetId)
var name = 'ccw-${region.location}'
var prefix = int(last(split(region.addressSpace, '/')))

var subnetParts = split(region.computeSubnetId, '/')
var existingVnetId = join(take(subnetParts, 9), '/')
resource existingVnet 'Microsoft.Network/virtualNetworks@2025-01-01' existing = if (!createNetwork) {
  name: !createNetwork ? subnetParts[8] : 'unused'
  scope: resourceGroup(!createNetwork ? subnetParts[4] : resourceGroup().name)
}

module nat './natgateway.bicep' = if (createNetwork) {
  name: '${name}-egress'
  params: { name: '${name}-nat', location: region.location, tags: tags }
}

resource securityGroup 'Microsoft.Network/networkSecurityGroups@2025-01-01' = if (createNetwork) {
  name: '${name}-nsg'
  location: region.location
  tags: tags
}

var subnetPolicies = createNetwork ? {
  networkSecurityGroup: { id: securityGroup!.id }
  natGateway: { id: nat!.outputs.NATGatewayId }
} : {}

resource vnet 'Microsoft.Network/virtualNetworks@2025-01-01' = if (createNetwork) {
  name: '${name}-vnet'
  location: region.location
  tags: tags
  properties: {
    addressSpace: { addressPrefixes: [region.addressSpace] }
    subnets: concat([{
      name: 'compute'
      properties: union(subnetPolicies, { addressPrefix: cidrSubnet(region.addressSpace, prefix + 1, 0) })
    }], movement ? [{
      name: 'lustre'
      properties: union(subnetPolicies, { addressPrefix: cidrSubnet(region.addressSpace, prefix + 1, 1) })
    }] : [])
  }
}

var validExistingSubnet = createNetwork ? false : (length(subnetParts) == 11 && toLower(subnetParts[2]) == toLower(subscription().subscriptionId) && existingVnet!.location == region.location && contains(map(existingVnet!.properties.subnets, subnet => toLower(subnet.id)), toLower(region.computeSubnetId)))
var computeSubnetId = createNetwork ? '${vnet!.id}/subnets/compute' : (validExistingSubnet ? region.computeSubnetId : fail('Select a compute subnet in this region and subscription.'))
var lustreSubnetId = createNetwork ? '${vnet!.id}/subnets/lustre' : region.lustreSubnetId

module toHome './network-peering.bicep' = if (createNetwork) {
  name: '${name}-to-home'
  params: { name: 'to-home', vnetName: vnet!.name, vnetId: homeVnetId, allowGateway: false }
}

module fromHome './network-peering.bicep' = if (createNetwork) {
  name: '${name}-from-home'
  scope: resourceGroup(split(homeVnetId, '/')[4])
  params: { name: 'to-${name}', vnetName: split(homeVnetId, '/')[8], vnetId: vnet!.id, allowGateway: false }
  dependsOn: [toHome]
}

module lockerDnsLink './vnetLink.bicep' = if (createNetwork && !empty(lockerDnsZoneId)) {
  name: '${name}-locker-dns'
  scope: resourceGroup(!empty(lockerDnsZoneId) ? split(lockerDnsZoneId, '/')[4] : resourceGroup().name)
  params: { resourceId: vnet!.id, subnetId: computeSubnetId, privateDnsZoneName: last(split(lockerDnsZoneId, '/')), tags: tags }
}

output computeId string = computeSubnetId
output filesystemSubnetId string = !movement ? '' : (createNetwork || (startsWith(toLower(lustreSubnetId), '${toLower(existingVnetId)}/subnets/') && toLower(lustreSubnetId) != toLower(computeSubnetId)) ? lustreSubnetId : fail('Select a dedicated regional AMLFS subnet in the compute VNet, distinct from the compute subnet.'))