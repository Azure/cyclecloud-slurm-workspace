# Azure CycleCloud Workspace for Slurm

Azure CycleCloud Workspace for Slurm is a new solution that simplifies and streamlines the creation and management of Slurm clusters on Azure. Azure CycleCloud Workspace for Slurm is an Azure marketplace solution template that allows users to easily create and configure pre-defined Slurm clusters with Azure CycleCloud without requiring any prior knowledge of the cloud or Slurm. Slurm clusters will be pre-configured with PMix v4, Pyxis, and enroot to support containerized AI Slurm jobs. Users can access the provisioned login node using SSH or Visual Studio Code to perform common tasks such as submitting and managing Slurm jobs.

Refer to [the Azure CycleCloud product documentation](https://learn.microsoft.com/azure/cyclecloud/overview-ccws) for more details.

Azure CycleCloud Workspace for Slurm will deploy the following resources in your Azure subscription as shown in the architecture below.
- a VNET and subnets to host CycleCloud, compute, Bastion and storage,
- a VM with CycleCloud pre-configured and a System Managed Identity with the proper roles assigned to create resources,
- a Network Security Group with rules defined and attached to the subnets,
- a storage account used by CycleCloud,
- (optionally) an Azure Bastion and its public IP,
- (optionally) a NAT Gateway and its public IP in order to provide outbound connectivity,
- (optionally) an Azure NetApp Files account, pool, and volume and its subnet,
- (optionally) an Azure Managed Filesystem and its subnet, and
- (optionally) a VNET Peering to a provided hub VNET


<img src="./images/architecture.png" width="100%">

## Multi-region Slurm (preview)

Extend a workspace with Slurm compute partitions in up to four additional Azure regions. The primary region continues to host the scheduler and shared storage. Each additional region provides independent VM size, image, Azure Spot, and scaling settings through a dedicated `multi-<azure-location>` partition.

Two deployment modes are available:

- **Compute only:** Regional compute nodes access the existing shared file systems.
- **AMLFS data movement:** Each additional region receives an Azure Managed Lustre file system backed by the primary file system's Blob HSM containers, with data-staging support from the [multi-region AMLFS project](https://github.com/Azure/cyclecloud-multiregion-amlfs).

### Configuration

On **File-system**, configure the additional primary Azure Managed Lustre file system with Blob Storage integration (HSM), which is required for both modes. On **Advanced**, enable multi-region deployment, select the additional regions, and configure their compute and network settings. Enable **AMLFS data movement** when regional file systems and data staging are required.

### Key considerations

- Verify regional VM availability, quotas, and image compatibility. The VM size picker lists sizes for the Basics region; Lustre clients must match the selected image's kernel.
- Use non-overlapping network address ranges. Existing VNets require preconfigured connectivity, DNS, and outbound access; the deployment does not modify them.
- Deploy with permission to create the required custom roles and role assignments. Data movement uses the locker managed identity, so its transfer permissions also apply to compute nodes sharing that identity. For existing HSM storage accounts, configure deployment-principal access in advance.
- The CycleCloud VM requires access to the published GitHub release assets, and the scheduler requires access to the plugin's Python dependencies. The pinned plugin targets Azure public cloud.
- Additional storage, networking, and inter-region transfers can incur charges.

Regional node arrays start with zero nodes. After deployment, verify the regional partitions with `sinfo` and, when data movement is enabled, follow the [validation guidance](https://github.com/Azure/cyclecloud-multiregion-amlfs/blob/0.2.0/docs/usage.md). A successful infrastructure deployment does not confirm scheduler or data-movement readiness.

Leaving multi-region deployment disabled preserves the standard single-region workflow.

## Contributing

This project welcomes contributions and suggestions.  Most contributions require you to agree to a
Contributor License Agreement (CLA) declaring that you have the right to, and actually do, grant us
the rights to use your contribution. For details, visit https://cla.opensource.microsoft.com.

When you submit a pull request, a CLA bot will automatically determine whether you need to provide
a CLA and decorate the PR appropriately (e.g., status check, comment). Simply follow the instructions
provided by the bot. You will only need to do this once across all repos using our CLA.

This project has adopted the [Microsoft Open Source Code of Conduct](https://opensource.microsoft.com/codeofconduct/).
For more information see the [Code of Conduct FAQ](https://opensource.microsoft.com/codeofconduct/faq/) or
contact [opencode@microsoft.com](mailto:opencode@microsoft.com) with any additional questions or comments.

## Trademarks

This project may contain trademarks or logos for projects, products, or services. Authorized use of Microsoft 
trademarks or logos is subject to and must follow 
[Microsoft's Trademark & Brand Guidelines](https://www.microsoft.com/en-us/legal/intellectualproperty/trademarks/usage/general).
Use of Microsoft trademarks or logos in modified versions of this project must not cause confusion or imply Microsoft sponsorship.
Any use of third-party trademarks or logos are subject to those third-party's policies.