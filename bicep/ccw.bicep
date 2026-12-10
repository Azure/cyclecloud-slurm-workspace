targetScope = 'resourceGroup'
import * as types from './types.bicep'

param location string 
param infrastructureOnly bool
param insidersBuild bool

param branch string
param projectVersion string
param oodProjectVersion string

param adminUsername string
@secure()
param adminPassword string
param key types.publicKey_t
param ccVMName string
param ccVMSize string
param cyclecloudBaseImage string
param resourceGroup string
param entraIdInfo types.entra_t
param schedFilesystem types.schedFilesystem_t
param sharedFilesystem types.sharedFilesystem_t
param additionalFilesystem types.additionalFilesystem_t 
param multiRegion types.multiRegion_t = { regions: [] }
param network types.vnet_t 
param storagePrivateDnsZone types.privateDnsZone_t
param clusterInitSpecs types.cluster_init_param_t
param slurmSettings types.slurmSettings_t 
param schedulerNode types.scheduler_t
param loginNodes types.login_t
param htc types.htc_t
param hpc types.hpc_t
param gpu types.hpc_t
param tags types.resource_tags_t
@secure()
param databaseAdminPassword string
param databaseConfig types.databaseConfig_t
param clusterName string
param manualInstall bool
param acceptMarketplaceTerms bool
param ood types.oodConfig_t
param monitoring types.monitoring_t

var anfDefaultMountOptions = 'rw,hard,rsize=262144,wsize=262144,vers=3,tcp,_netdev,nconnect=8'

func getTags(resource_type string, tags types.resource_tags_t) types.tags_t => tags[?resource_type] ?? {}

var useStoredKey = key.type == 'stored'
module ccwPublicKey './publicKey.bicep' = if (!infrastructureOnly && useStoredKey) {
  name: 'ccwPublicKey'
  params: {
    storedKeyId: key.?id ?? 'a0a0a0a0/bbbb/cccc/dddd/eeee/ffff/aaaa/bbbb/c8c8c8c8'
  }
}
var publicKey = infrastructureOnly ? '' : (useStoredKey ? ccwPublicKey!.outputs.publicKey : (key.?value ?? ''))

var createNatGateway = network.?createNatGateway ?? false
module natgateway './natgateway.bicep' = if (createNatGateway) {
  name: 'natgateway'
  params: {
    location: location
    tags: getTags('Microsoft.Network/natGateways', tags)
    name: 'ccw-nat-gateway'
  }
}
var natGateawayId = createNatGateway ? natgateway!.outputs.NATGatewayId : ''

var create_new_vnet = network.type == 'new'
var createNetApp = (schedFilesystem.type == 'anf-new' || sharedFilesystem.type == 'anf-new' || additionalFilesystem.type == 'anf-new') && !infrastructureOnly
var createLustre = additionalFilesystem.type == 'aml-new' && !infrastructureOnly
module ccwNetwork './network-new.bicep' = if (create_new_vnet) {
  name: 'ccwNetwork'
  params: {
    location: location
    tags: getTags('Microsoft.Network/virtualNetworks', tags)
    nsgTags: getTags('Microsoft.Network/networkSecurityGroups', tags)
    network: network
    natGatewayId: natGateawayId
    createNetApp: createNetApp
    createLustre: createLustre
    databaseConfig: databaseConfig
  }
}

var subnets = create_new_vnet
  ? ccwNetwork!.outputs.subnetsCCW
  : {
      cyclecloud: join([network.?id, 'subnets', network.?cyclecloudSubnet], '/') 
      compute: join([network.?id, 'subnets', network.?computeSubnet], '/') 
      netapp: join([network.?id, 'subnets', network.?netappSubnet ?? 'null'], '/') 
      lustre: join([network.?id, 'subnets', network.?lustreSubnet ?? 'null'], '/') 
    }

var existingNetworkId = network.?id ?? 'a0a0a0a0/bbbb/cccc/dddd/eeee/ffff/aaaa/bbbb/c8c8c8c8'

output vnet types.networkOutput_t = {
  type: network.type
  id: create_new_vnet ? ccwNetwork!.outputs.vnetCCWId : existingNetworkId
  computeSubnetId: subnets.compute
}

var deploy_bastion = network.?bastion ?? false
module ccwBastion './bastion.bicep' = if (deploy_bastion) {
  name: 'ccwBastion'
  scope: az.resourceGroup() 
  params: {
    location: location
    tags: getTags('Microsoft.Network/bastionHosts', tags)
    subnetId: subnets.?bastion ?? ''
  }
}

module ccwVM './vm.bicep' = if (!infrastructureOnly) {
  name: 'ccwVM-cyclecloud'
  params: {
    location: location
    tags: getTags('Microsoft.Compute/virtualMachines', tags)
    networkInterfacesTags: getTags('Microsoft.Network/networkInterfaces', tags)
    name: ccVMName
    deployScript: loadTextContent('./install.sh')
    osDiskSku: 'StandardSSD_LRS'
    image: {
      plan: cyclecloudBaseImage
      ref: contains(cyclecloudBaseImage, '/')
        ? {
            id: cyclecloudBaseImage
          }
        : {
            publisher: split(cyclecloudBaseImage, ':')[0]
            offer: split(cyclecloudBaseImage, ':')[1]
            sku: split(cyclecloudBaseImage, ':')[2]
            version: split(cyclecloudBaseImage, ':')[3]
          }
    }
    subnetId: subnets.cyclecloud
    adminUser: adminUsername
    adminPassword: adminPassword
    databaseAdminPassword: databaseAdminPassword
    adminSshPublicKey: publicKey
    vmSize: ccVMSize
    dataDisks: [
      {
        name: '${ccVMName}-datadisk0'
        disksku: 'Premium_LRS'
        size: split(cyclecloudBaseImage, ':')[0] == 'azurecyclecloud' ? 0 : 128
        caching: 'ReadWrite'
        createOption: split(cyclecloudBaseImage, ':')[0] == 'azurecyclecloud' ? 'FromImage' : 'Empty'
      }
    ]
  }
}

var miName = 'ccwLockerManagedIdentity'
module ccwManagedIdentity 'mi.bicep' = if (!infrastructureOnly) {
  name: miName
  params: {
    name: miName
    location: location
    storageAccountName: ccwStorage!.outputs.storageAccountName
    monitoringEnabled: monitoring.type == 'enabled'
    dcrId: monitoring.?dcrId ?? 'a0a0a0a0/bbbb/cccc/dddd/eeee/ffff/aaaa/bbbb/c8c8c8c8'
    tags: getTags('Microsoft.ManagedIdentity/userAssignedIdentities', tags)
  }
}

module ccwRoleAssignments './vmRoleAssignments.bicep' = if (!infrastructureOnly) {
  name: 'ccwRoleFor-${ccVMName}-${location}'
  scope: subscription()
  params: {
    roles: [
      'Contributor'
      'Storage Account Contributor'
      'Storage Blob Data Contributor'
    ]
    principalId: ccwVM!.outputs.principalId
  }
}

var monitorWorkspaceRoleAssignmentScope = monitoring.type == 'enabled' ? split(monitoring.monitorWorkspaceId, '/')[4] : resourceGroup
module ccwMonitorWorkspaceRoleAssignment './vmMonitoringRoleAssignments.bicep' = if (!infrastructureOnly) {
  name: 'ccwMonitorWorkspaceRoleFor-${ccVMName}'
  scope: az.resourceGroup(monitorWorkspaceRoleAssignmentScope)
  params: {
    roles: [
      'Monitoring Metrics Publisher'
    ]
    principalId: ccwVM!.outputs.principalId
  }
}

var managedGrafanaRoleAssignmentScope = monitoring.type == 'enabled' ? split(monitoring.grafanaId, '/')[4] : resourceGroup
module ccwManagedGrafanaRoleAssignment './vmMonitoringRoleAssignments.bicep' = if (!infrastructureOnly) {
  name: 'ccwManagedGrafanaRoleFor-${ccVMName}'
  scope: az.resourceGroup(managedGrafanaRoleAssignmentScope)
  params: {
    roles: [
      'Grafana Admin'
    ]
    principalId: ccwVM!.outputs.principalId
  }
}

module ccwStorage './storage.bicep' = {
  name: 'ccwStorage'
  params: {
    location: location
    tags: getTags('Microsoft.Storage/storageAccounts', tags)
    saName: 'ccwstorage${uniqueString(az.resourceGroup().id)}'
  }
}

module ccwStoragePrivateEndpoint './privateEndpoint.bicep' = {
  name: 'ccwStoragePrivateEndpoint'
  params: {
    location: location
    tags: getTags('Microsoft.Storage/storageAccounts', tags)
    resourceId: ccwStorage.outputs.storageAccountId
    computeSubnetId: subnets.cyclecloud
    privateDnsZone: storagePrivateDnsZone
    groupId: 'blob'
  }
}

var create_database = contains(slurmSettings, 'databaseAdminPassword')
var db_name = 'ccw-mysqldb-${uniqueString(az.resourceGroup().id)}'

module mySQLccw './mysql.bicep' = if (create_database) {
  name: 'MySQLDB-ccw'
  params: {
    location: location
    tags: getTags('Microsoft.DBforMySQL/flexibleServers', tags)
    Name: db_name
    adminUser: adminUsername
    adminPassword: databaseAdminPassword
    subnetId: subnets.?database ?? ''
  }
}

module ccwAMLFSBlob 'amlfs-blob.bicep' = if (createLustre && (additionalFilesystem.?blobIntegration.?type ?? 'disabled') != 'disabled') {
  name: 'ccwAMLFSBlob'
  params: {
    location: location
    tags: getTags('Microsoft.Storage/storageAccounts', tags)
    blobIntegration: additionalFilesystem.?blobIntegration ?? { type: 'disabled' }
    privateEndpointSubnetId: subnets.cyclecloud
    enableRoleAssignments: (additionalFilesystem.?blobIntegration.?assignHpcCacheRoles ?? false)
    blobPrivateDnsZoneId: ccwStoragePrivateEndpoint.outputs.privateDnsZoneId
  }
}

var newHomeHsm = createLustre && (additionalFilesystem.?blobIntegration.?type ?? 'disabled') != 'disabled' ? {
  dataContainer: '${ccwAMLFSBlob!.outputs.storageAccountId}/blobServices/default/containers/${ccwAMLFSBlob!.outputs.dataContainerName}'
  loggingContainer: '${ccwAMLFSBlob!.outputs.storageAccountId}/blobServices/default/containers/${ccwAMLFSBlob!.outputs.loggingContainerName}'
  importPrefix: ccwAMLFSBlob!.outputs.importPrefix
} : { dataContainer: '', loggingContainer: '', importPrefix: '' }

module ccwAMLFS 'amlfs.bicep' = if (createLustre) {
  name: 'ccwAMLFS-additional'
  // Explicit dependency on ccwAMLFSBlob (which is itself dependent on the
  // locker's private DNS zone). This guarantees that, when blob integration
  // is enabled, the AMLFS HSM source storage account, its private endpoint
  // and the privateDnsZoneGroup that registers the PE in the locker private
  // DNS zone are all fully created before the AMLFS resource itself is
  // provisioned. AMLFS provisioning otherwise races the DNS registration and
  // can fail with AscInternalError / Unavailable.
  dependsOn: (createLustre && (additionalFilesystem.?blobIntegration.?type ?? 'disabled') != 'disabled') ? [ccwAMLFSBlob] : []
  params: {
    location: location
    tags: getTags('Microsoft.StorageCache/amlFileSystems', tags)
    name: 'ccw-lustre'
    subnetId: subnets.?lustre ?? ''
    sku: additionalFilesystem.?lustreTier
    capacity: additionalFilesystem.?lustreCapacityInTib
    availabilityZone:  additionalFilesystem.?availabilityZone ?? []
    infrastructureOnly: infrastructureOnly
    hsmContainerId: newHomeHsm.dataContainer
    hsmLoggingContainerId: newHomeHsm.loggingContainer
    hsmImportPrefix: newHomeHsm.importPrefix
  }
}

module ccwANFAccount 'anf-account.bicep' = if(createNetApp) {
  name: 'ccwANFAccount'
  params: {
    location: location
  }
}

module ccwANF 'anf.bicep' = [
  for filer in items({ sched: schedFilesystem, home: sharedFilesystem, additional: additionalFilesystem }): if (filer.value.type == 'anf-new' && !infrastructureOnly) {
    name: 'ccwANF-${filer.key}'
    params: {
      location: location
      tags: getTags('Microsoft.NetApp/netAppAccounts', tags)
      name: filer.key
      subnetId: subnets.?netapp ?? ''
      serviceLevel: filer.value.anfServiceLevel
      sizeTiB: filer.value.anfCapacityInTiB
      throughputMibps: filer.value.?anfFlexThroughputMiBps ?? 0
      defaultMountOptions: anfDefaultMountOptions
      availabilityZone:  filer.value.?availabilityZone ?? []
      infrastructureOnly: infrastructureOnly
    }
    dependsOn: [
      ccwANFAccount
    ]
  }
]

var deployOOD = ood.type != 'disabled'
// Temporary deprecation of automatic registration of Entra app registration
var registerOODApp = false // ood.?registerEntraIDApp ?? false 
var createOODMI = deployOOD && ood.?appManagedIdentityId == null

var oodNicName = 'ccwOpenOnDemandNIC'
module oodNIC 'ood-NIC.bicep' = if (deployOOD) {
  name: oodNicName
  params: {
    location: location
    name: 'ood-${uniqueString(az.resourceGroup().id)}'
    networkInterfacesTags: getTags('Microsoft.Network/networkInterfaces', tags)
    subnetId: subnets.compute
  }
}

// create a user assigned managed identity to be assigned to the OOD VM
var oodManagedIdentityName = 'ccwOpenOnDemandManagedIdentity'
resource oodNewManagedIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = if (createOODMI) {
  name: oodManagedIdentityName
  location: location
}

var oodAppName = 'CycleCloudOpenOnDemandApp-${uniqueString(az.resourceGroup().id)}'
module oodApp 'entra/ccwEntraApp.bicep' = if (registerOODApp) {
  name: 'oodApp'
  params: {
    umiName: oodManagedIdentityName
    appName: oodAppName
    // fqdn: oodNIC.outputs.privateIp
  }
}

output filerInfoFinal types.filerInfo_t = {
  sched: {
    type: schedFilesystem.type
    nfsCapacityInGb: schedFilesystem.?nfsCapacityInGb ?? -1
    ipAddress: schedFilesystem.type == 'anf-new' ? ccwANF[2]!.outputs.ipAddress : schedFilesystem.?ipAddress ?? ''
    exportPath: schedFilesystem.type == 'anf-new' ? ccwANF[2]!.outputs.exportPath : schedFilesystem.?exportPath ?? ''
    mountOptions: schedFilesystem.type == 'anf-new'
      ? ccwANF[2]!.outputs.mountOptions
      : schedFilesystem.?mountOptions ?? ''
    mountPath: '/sched'
  }
  home: {
    type: sharedFilesystem.type
    nfsCapacityInGb: sharedFilesystem.?nfsCapacityInGb ?? -1
    ipAddress: sharedFilesystem.type == 'anf-new' ? ccwANF[1]!.outputs.ipAddress : sharedFilesystem.?ipAddress ?? ''
    exportPath: sharedFilesystem.type == 'anf-new' ? ccwANF[1]!.outputs.exportPath : sharedFilesystem.?exportPath ?? ''
    mountOptions: sharedFilesystem.type == 'anf-new'
      ? ccwANF[1]!.outputs.mountOptions
      : sharedFilesystem.?mountOptions ?? ''
    mountPath: '/shared'
  }
  additional: {
    type: additionalFilesystem.type
    ipAddress: additionalFilesystem.type == 'anf-new'
      ? ccwANF[0]!.outputs.ipAddress
      : additionalFilesystem.type == 'aml-new' ? ccwAMLFS!.outputs.ipAddress : additionalFilesystem.?ipAddress ?? ''
    exportPath: additionalFilesystem.type == 'anf-new'
      ? ccwANF[0]!.outputs.exportPath
      :additionalFilesystem.?exportPath ?? ''
    mountOptions: additionalFilesystem.type == 'anf-new'
      ? ccwANF[0]!.outputs.mountOptions
      : additionalFilesystem.type == 'aml-new' ? ccwAMLFS!.outputs.mountOptions : additionalFilesystem.?mountOptions ?? ''
    mountPath: additionalFilesystem.?mountPath ?? ''
  }
}

output cyclecloudPrincipalId string = infrastructureOnly ? '' : ccwVM!.outputs.principalId

output managedIdentityId string = infrastructureOnly ? '' : ccwManagedIdentity!.outputs.managedIdentityId

// Automatically inject the ccw cluster init spec

var ccwClusterInitSpec = {
  type: 'gitHubReleaseURL'
  gitHubReleaseURL: uri('https://github.com/Azure/cyclecloud-slurm-workspace/releases/tag/', projectVersion)
  spec: 'default'
  target: ['login', 'scheduler', 'htc', 'hpc', 'gpu', 'dynamic']
}

var requiredClusterInitSpecs = [ccwClusterInitSpec]

output clusterInitSpecs types.cluster_init_param_t = union(requiredClusterInitSpecs, clusterInitSpecs)

output slurmSettings types.slurmSettings_t = slurmSettings

var remoteRegions = take(multiRegion.regions, multiRegion.?count ?? length(multiRegion.regions))
var selectedLocations = map(remoteRegions, region => toLower(region.location))
var validLocations = !contains(selectedLocations, toLower(location)) && length(union(selectedLocations, selectedLocations)) == length(remoteRegions)
var primaryConfigured = additionalFilesystem.type == 'aml-existing' || (additionalFilesystem.type == 'aml-new' && (additionalFilesystem.?blobIntegration.?type ?? 'disabled') != 'disabled')
var validRegionCount = (multiRegion.?count ?? length(multiRegion.regions)) <= length(multiRegion.regions)
var deployRegions = infrastructureOnly || empty(remoteRegions) ? [] : (validRegionCount && validLocations && primaryConfigured ? remoteRegions : fail('Multi-region requires unique non-home regions and a primary Azure Managed Lustre filesystem with Blob HSM. Check the region count.'))
var moveData = !empty(deployRegions) && (multiRegion.?amlfsDataMovement ?? false)
var requestedHomeId = multiRegion.?homeFilesystemId ?? ''
var existingHomeId = moveData && additionalFilesystem.type == 'aml-existing' && (!startsWith(toLower(requestedHomeId), '${toLower(subscription().id)}/resourcegroups/') || !contains(toLower(requestedHomeId), '/providers/microsoft.storagecache/amlfilesystems/') || length(split(requestedHomeId, '/')) != 9) ? fail('Supply the primary AMLFS resource ID in the workspace subscription.') : requestedHomeId

module transferRoles './amlfsRuntimeRoles.bicep' = if (moveData) {
  name: 'ccw-transfer-${uniqueString(az.resourceGroup().id)}'
  scope: subscription()
  params: { lockerPrincipalId: ccwManagedIdentity!.outputs.principalId }
}

module homeInventory './amlfsInventory.bicep' = if (moveData && createLustre) {
  name: 'ccw-home-inventory-${uniqueString(az.resourceGroup().id)}'
  params: {
    filesystemName: ccwAMLFS!.outputs.filesystemName
    expectedMgs: ccwAMLFS!.outputs.ipAddress
    expectedLocation: location
    lockerPrincipalId: ccwManagedIdentity!.outputs.principalId
    runtimeRoleId: transferRoles!.outputs.runtimeRoleId
  }
}

module existingHomeInventory './amlfsInventory.bicep' = if (moveData && !createLustre) {
  name: 'ccw-existing-home-${uniqueString(az.resourceGroup().id)}'
  scope: az.resourceGroup(additionalFilesystem.type == 'aml-existing' && !empty(existingHomeId) ? split(existingHomeId, '/')[4] : resourceGroup)
  params: {
    filesystemName: last(split(existingHomeId, '/'))
    expectedMgs: additionalFilesystem.?ipAddress ?? ''
    expectedLocation: location
    lockerPrincipalId: ccwManagedIdentity!.outputs.principalId
    runtimeRoleId: transferRoles!.outputs.runtimeRoleId
  }
}

@batchSize(1)
module remoteNetwork './remoteRegion.bicep' = [for region in deployRegions: {
  name: 'ccw-region-${region.location}'
  params: {
    region: region
    tags: getTags('Microsoft.Network/virtualNetworks', tags)
    homeVnetId: create_new_vnet ? ccwNetwork!.outputs.vnetCCWId : existingNetworkId
    lockerDnsZoneId: ccwStoragePrivateEndpoint.outputs.privateDnsZoneId
    movement: moveData
  }
}]

var regionalHsm = createLustre ? newHomeHsm : (moveData ? existingHomeInventory!.outputs.inventory : {})
module remoteLustre './amlfs.bicep' = [for (region, index) in deployRegions: if (moveData) {
  name: 'ccw-${region.location}-lustre'
  params: {
    name: 'ccw-${region.location}'
    location: region.location
    tags: getTags('Microsoft.StorageCache/amlFileSystems', tags)
    subnetId: remoteNetwork[index].outputs.filesystemSubnetId
    sku: region.lustreTier
    capacity: region.lustreCapacityInTib
    availabilityZone: [region.zone]
    hsmContainerId: regionalHsm.dataContainer
    hsmLoggingContainerId: regionalHsm.loggingContainer
    hsmImportPrefix: regionalHsm.importPrefix
  }
}]

module remoteInventory './amlfsInventory.bicep' = [for (region, index) in deployRegions: if (moveData) {
  name: 'ccw-${region.location}-runtime'
  params: {
    filesystemName: remoteLustre[index]!.outputs.filesystemName
    expectedMgs: remoteLustre[index]!.outputs.ipAddress
    expectedLocation: region.location
    lockerPrincipalId: ccwManagedIdentity!.outputs.principalId
    runtimeRoleId: transferRoles!.outputs.runtimeRoleId
  }
}]

output regionalInventory array = [for (region, index) in deployRegions: union(region, {
  computeSubnetId: remoteNetwork[index].outputs.computeId
  filesystem: moveData ? remoteInventory[index]!.outputs.inventory : {}
})]

output multiRegionConfig object = {
  amlfsDataMovement: moveData
  home: moveData ? (createLustre ? homeInventory!.outputs.inventory : existingHomeInventory!.outputs.inventory) : {}
}

output schedulerNode types.scheduler_t = schedulerNode

output loginNodes types.login_t = loginNodes

output partitions types.partitions_t = {
  htc: union({
    sku: htc.sku
    maxNodes: htc.maxNodes
    osImage: htc.osImage
    useSpot: htc.?useSpot ?? false
  }, contains(htc,'availabilityZone') ? { availabilityZone: htc.?availabilityZone } : {})
  hpc: hpc
  gpu: gpu
}

var envNameToCloudMap = {
  AzureCloud: 'AZUREPUBLICCLOUD'
  AzureUSGovernment: 'AZUREUSGOVERNMENT'
  AzureGermanCloud: 'AZUREGERMANCLOUD'
  AzureChinaCloud: 'AZURECHINACLOUD'
}

var acceptedChars = ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'o', 'p', 'q', 'r', 's', 't', 'u', 'v', 'w', 'x', 'y', 'z','A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M', 'N', 'O', 'P', 'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z','0', '1', '2', '3', '4', '5', '6', '7', '8', '9', '@', '-', '_']
var clusterNameArr = [for i in range(0, length(clusterName)): substring(clusterName, i, 1)]
var clusterNameArrCleaned = [for c in clusterNameArr: contains(acceptedChars, c) ? c : '_']
var clusterNameCleaned = join(clusterNameArrCleaned,'')

output resourceGroup string = resourceGroup
output location string = location
output storageAccountName string = ccwStorage.outputs.storageAccountName
output clusterName string = clusterNameCleaned
output publicKey string = publicKey
output adminUsername string = adminUsername
output subscriptionId string = subscription().subscriptionId
output tenantId string = subscription().tenantId
// output databaseFQDN string = create_database ? mySQLccw.outputs.fqdn : ''
output databaseInfo types.databaseOutput_t = databaseConfig.type != 'disabled' ?{
  databaseUser: databaseConfig.?databaseUser
  url: databaseConfig.type == 'fqdn' ? databaseConfig.?fqdn : databaseConfig.type == 'privateIp' ? databaseConfig.?privateIp : ccwNetwork!.outputs.?databaseFQDN 
} : {}
output azureEnvironment string = envNameToCloudMap[environment().name]
output nodeArrayTags types.tags_t = tags[?'Node Array'] ?? {}

output branch string = branch
output projectVersion string = projectVersion
output insidersBuild bool = insidersBuild
output manualInstall bool = manualInstall
output acceptMarketplaceTerms bool = acceptMarketplaceTerms

output entraIdInfo object = union(entraIdInfo,
  {loginEndpoint: environment().authentication.loginEndpoint})

output ood object = union(ood, {
  version: oodProjectVersion
  nic: deployOOD ? oodNIC!.outputs.NICId : ''
  managedIdentity: deployOOD ? createOODMI ? oodNewManagedIdentity.id : ood.?appManagedIdentityId : ''
  clientId: deployOOD ? registerOODApp ? oodApp!.outputs.ccwEntraClientAppId : ood.?appId : ''
  tenantId: deployOOD ? registerOODApp ? oodApp!.outputs.ccwEntraClientTenantId : ood.?appTenantId : ''
})

output oodManualRegistration object = {
  appName: oodAppName
  umiName: oodManagedIdentityName
  fqdn: deployOOD ? oodNIC!.outputs.privateIp : ''
}

output monitoring object = {
  type: monitoring.type
  ingestionEndpoint: monitoring.type == 'enabled' ? monitoring.ingestionEndpoint : ''
  managedIdentityClientId: monitoring.type == 'enabled' ? ccwManagedIdentity!.outputs.managedIdentityClientId : ''
  grafanaName: monitoring.type == 'enabled' ? split(monitoring.grafanaId, '/')[8] : ''
  grafanaResourceGroup: monitoring.type == 'enabled' ? split(monitoring.grafanaId, '/')[4] : ''
}

output files object = {
  configure_multiregion_py: loadFileAsBase64('./files-to-load/configure_multiregion.py')
  create_cc_param_py: loadTextContent('./files-to-load/encoded/create_cc_param.py.base64')
  cyclecloud_install_py: loadTextContent('./files-to-load/encoded/cyclecloud_install.py.base64')
  initial_params_json: loadTextContent('./files-to-load/encoded/initial_params.json.base64')
  ood_discovery_reader_py: loadTextContent('./files-to-load/encoded/ood_discovery_reader.py.base64')
}
