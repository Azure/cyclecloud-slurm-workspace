#!/bin/bash

set -eo pipefail +o histexpand
# this is not set if you run this manually
export PATH=$PATH:/usr/local/bin
ccw_root="/opt/ccw"
install -d -m 0755 -o root -g root "$ccw_root"

# DEV USER: Set this to the path of your build
LOCAL_PACKAGE=""

while (( "$#" )); do
        case $1 in
                --local-package) 
                    if [ -z "$2" ]; then
                        echo "--local-package requires a non-empty argument." >&2
                        exit 1
                    fi
                    LOCAL_PACKAGE="$2"
                    shift
                    ;;
                *) 
                    echo "Unknown parameter passed: $1"
                    exit 1
                    ;;
        esac
        shift
done


read_os()
{
    os_release=$(cat /etc/os-release | grep "^ID\=" | cut -d'=' -f 2 | xargs)
    os_maj_ver=$(cat /etc/os-release | grep "^VERSION_ID\=" | cut -d'=' -f 2 | xargs)
    full_version=$(cat /etc/os-release | grep "^VERSION\=" | cut -d'=' -f 2 | xargs)
}

retry_command() {
    local cmd=$1
    local retries=${2:-5}
    local delay=${3:-10}

    set +eo pipefail

    for ((i=0; i<retries; i++)); do
        echo "Running command: $cmd"
        $cmd

        if [ $? -eq 0 ]; then
            echo "Command succeeded!"
            set -eo pipefail
            return 0
        else
            echo "Command failed. Retrying in ${delay}s..."
            sleep $delay
        fi
    done

    echo "Command failed after $retries retries."
    set -eo pipefail
    return 1
}
read_os

# Install azcopy prior to manual deployment cutoff so the dev user has the option to copy their build
echo "* Installing azcopy"
curl -L -o /tmp/azcopy_linux.tar.gz 'https://aka.ms/downloadazcopy-v10-linux'
tar xzf /tmp/azcopy_linux.tar.gz -C /tmp/ 
mv /tmp/azcopy_linux*/azcopy /usr/local/bin/azcopy 
rm -rf /tmp/azcopy_linux*

echo "* Updating the system"
if command -v apt; then
    apt-mark hold cyclecloud8
    apt-mark hold jetpack8
    retry_command "apt update -y"
    #apt install -y 
else
    dnf clean all
    retry_command "dnf makecache" 5 60
    retry_command "yum update -y --exclude=cyclecloud*" 5 60
    retry_command "yum install -y jq"
fi

printf "\n\n"
printf "Applications installed\n"
printf "===============================================================================\n"
columns="%-16s| %.10s\n"
printf "$columns" Application Version
printf -- "-------------------------------------------------------------------------------\n"
printf "$columns" Python `python3 --version | awk '{ print $2 }'`
printf "$columns" az-cli `az --version 2> /dev/null | head -n 1 | awk '{ print $2 }'`
printf "$columns" azcopy `azcopy --version | awk '{ print $3 }'`
# printf "$columns" yq `yq --version | awk '{ print $4 }'`
printf "===============================================================================\n"

echo "* Logging in to Azure"
mds=$(curl -H Metadata:true "http://169.254.169.254/metadata/instance?api-version=2018-10-01")
cloudenv=$(echo $mds | jq -r '.compute.azEnvironment' | tr '[:upper:]' '[:lower:]')
if [ "$cloudenv" == "azureusgovernmentcloud" ]; then
    echo "Running in Azure US Government Cloud"
    az cloud set --name AzureUSGovernment
    env="usgov" # ="china" for CN, "germany" for DE
else
    echo "Running in Azure Public Cloud"
    az cloud set --name AzureCloud
    env="public"
fi
# Add retry logic as it could take some delay to apply the Managed Identity
timeout 360s bash -c 'until az login -i; do sleep 10; done'

# prod pid
deployment_name='pid-d5d2708b-a4ef-42c0-a89b-b8bd6dd6d29b-partnercenter'
resource_group=$(echo $mds | jq -r '.compute.resourceGroupName')
vm_id=$(echo $mds | jq -r '.compute.vmId')

echo "* Waiting for deployment to complete"
while deployment_state=$(az deployment group show -g $resource_group -n $deployment_name --query properties.provisioningState -o tsv); [ "$deployment_state" != "Succeeded" ]; do
    case "$deployment_state" in
        Failed|Canceled) echo "Workspace deployment $deployment_state; stopping bootstrap." >&2; exit 1 ;;
    esac
    echo "Deployment is not yet complete (currently $deployment_state). Waiting..."
    sleep 10
done

pushd $ccw_root
echo "* Extracting deployment output"
az deployment group show -g $resource_group -n $deployment_name --query properties.outputs > ccwOutputs.json
BRANCH=$(jq -r .branch.value $ccw_root/ccwOutputs.json)
MANUAL=$(jq -r .manualInstall.value $ccw_root/ccwOutputs.json)

if [ "$MANUAL" == "true" ]; then
    echo "Manual install requested."
    if [ -z "$LOCAL_PACKAGE" ]; then
        echo "No local package path provided."
        echo "Copying install.sh to /opt/ccw and exiting."
        popd
        cp /var/lib/cloud/instance/user-data.txt $ccw_root/install.sh
        exit 0
    else 
        echo "Local package path provided."
        if [[ ! -f "$LOCAL_PACKAGE" ]]; then
            echo "No file found at $LOCAL_PACKAGE. Exiting."
            popd 
            exit 0
        else 
            echo "File found at $LOCAL_PACKAGE. Continuing."
        fi
    fi
fi

mkdir -p $ccw_root/bin

PROJECT_VERSION=$(jq -r .projectVersion.value ccwOutputs.json)
SECRETS_FILE_PATH="/root/ccw.secrets.json"

FILES=$(jq -r .files.value ccwOutputs.json)
#get all the keys in FILES
keys=$(echo $FILES | jq -r 'keys[]')
for key in $keys; do
    # Split the string on '_'
    IFS='_' read -r -a split_key <<< "$key"
    # Take the last bit
    extension="${split_key[-1]}"
    filename="${key%_$extension}"
    filecontent=$(echo $FILES | jq -r .$key)
    # Print the file name
    echo "Processing $filename.$extension"
    # Create the file with the value decoded from base 64
    echo $filecontent | base64 --decode > "$filename.$extension"
done

while [ ! -f "$SECRETS_FILE_PATH" ]; do
    echo "Waiting for VM to create secrets file..."
    sleep 1
done
DATABASE_ADMIN_PASSWORD=$(jq -r .databaseAdminPassword $SECRETS_FILE_PATH)

CYCLECLOUD_USERNAME=$(jq -r .adminUsername.value ccwOutputs.json)
CYCLECLOUD_PASSWORD=$(jq -r .adminPassword "$SECRETS_FILE_PATH")
CYCLECLOUD_USER_PUBKEY=$(jq -r .publicKey.value ccwOutputs.json)
CYCLECLOUD_STORAGE="$(jq -r .storageAccountName.value ccwOutputs.json)"
SLURM_CLUSTER_NAME=$(jq -r .clusterName.value ccwOutputs.json)

# Copy the Slurm template and deployment outputs to the admin user's home directory
ADMIN_USER_HOME_DIR="/home/${CYCLECLOUD_USERNAME}"
SLURM_TEMPLATE_PATH=$(find /opt/cycle_server/system/work/.plugins_expanded/.expanded/cloud*/plugins/cloud/initial_data/templates/slurm/slurm_template_*.txt)
HOME_CLUSTER_DIR="${ADMIN_USER_HOME_DIR}/${SLURM_CLUSTER_NAME}"
mkdir -p "${HOME_CLUSTER_DIR}"
cp "${SLURM_TEMPLATE_PATH}" "${HOME_CLUSTER_DIR}/slurm_template.txt"
cp ccwOutputs.json "${HOME_CLUSTER_DIR}/deployment.json"

if [[ "$MANUAL" == "true" ]]; then
    USE_INSIDERS_BUILD="false"
else
    USE_INSIDERS_BUILD=$(jq -r .insidersBuild.value ccwOutputs.json)
fi
MANAGED_IDENTITY_ID=$(jq -r .managedIdentityId.value ccwOutputs.json)

INCLUDE_OOD=true
if [ $(jq -r .ood.value.type ccwOutputs.json) == 'disabled'  ]; then
    INCLUDE_OOD=false
fi

INSIDERS_BUILD_ARG=
if [ "$USE_INSIDERS_BUILD" == "true" ] || [ "$MANUAL" == "true" ]; then
    if [ "$USE_INSIDERS_BUILD" == "true" ]; then 
        echo -n "Using insiders build"
        INSIDERS_BUILD_ARG="--insidersBuild"
    else 
        echo -n "Using local package build"
    fi
    echo " - we first need to uninstall cyclecloud8 and remove all files."
    if command -v apt; then
        apt remove -y cyclecloud8
    else
        yum remove -y cyclecloud8
    fi
    rm -rf /opt/cycle_server/*
    echo "cyclecloud8 is uninstalled and all files are removed under /opt/cycle_server."
    if [ "$MANUAL" == "true" ]; then 
        echo "Now installing the cyclecloud8 build from local package."
        if command -v apt; then
            retry_command "apt install -y $LOCAL_PACKAGE"
        else
            retry_command "yum install -y $LOCAL_PACKAGE"
        fi
        echo "Successfully installed the cyclecloud8 build from local package."
    fi
fi

ACCEPT_MP_TERMS=$(jq -r .acceptMarketplaceTerms.value ccwOutputs.json)
MP_TERMS_ARG=
if [ "$ACCEPT_MP_TERMS" == "true" ]; then
    MP_TERMS_ARG="--acceptMarketplaceTerms"
fi

python3 /opt/ccw/cyclecloud_install.py --acceptTerms $MP_TERMS_ARG \
    --useManagedIdentity --username=${CYCLECLOUD_USERNAME} --password="${CYCLECLOUD_PASSWORD}" \
    --publickey="${CYCLECLOUD_USER_PUBKEY}" \
    --storageAccount=${CYCLECLOUD_STORAGE} \
    --azureSovereignCloud="${env}" \
    --webServerPort=80 --webServerSslPort=443 $INSIDERS_BUILD_ARG --storageManagedIdentity="${MANAGED_IDENTITY_ID}"

echo "CC install script successful"
# Configuring distribution_method
cat > /tmp/ccw_site_id.txt <<EOF
AdType = "Application.Setting"
Name = "site_id"
Value = "${vm_id}"

AdType = "Application.Setting"
Name = "distribution_method"
Value = "ccw-$PROJECT_VERSION"
EOF
chown cycle_server:cycle_server /tmp/ccw_site_id.txt
chmod 664 /tmp/ccw_site_id.txt
mv /tmp/ccw_site_id.txt /opt/cycle_server/config/data/ccw_site_id.txt

echo Waiting for records to be imported
timeout 360s bash -c 'until (! ls /opt/cycle_server/config/data/*.txt 2> /dev/null); do sleep 10; done'

echo Restarting cyclecloud so that new records take effect
cycle_server stop
cycle_server start --wait
# this will block until CC responds
timeout 360s bash -c 'until (curl -k https://localhost); do sleep 5; done'

cyclecloud initialize --batch --url=https://localhost --username=${CYCLECLOUD_USERNAME} --password="${CYCLECLOUD_PASSWORD}" --verify-ssl=false --name=$SLURM_CLUSTER_NAME --force
# Keep credentials out of sudo's command arguments (sudo is logged to /var/log/secure).
{
    printf '%q ' /usr/local/bin/cyclecloud initialize \
        --batch --url=https://localhost \
        "--username=$CYCLECLOUD_USERNAME" \
        "--password=$CYCLECLOUD_PASSWORD" \
        --verify-ssl=false "--name=$SLURM_CLUSTER_NAME" --force
    printf '\n'
} | sudo -i -u "$CYCLECLOUD_USERNAME" bash -s
echo "CC CLI initialize successful"

# Ensure CC properly initializes
lockerStatus=
while  [ -z "$lockerStatus" ]; do 
    for i in $(seq 1 24); do
        lockerStatus=$(/opt/cycle_server/./cycle_server execute 'select * from Cloud.Locker Where State=="Created" && Name=="azure-storage"')
        if [ -n "$lockerStatus" ]; then
            break
        fi
        sleep 5
    done
    # We strictly need to retry creating the locker record after waiting for two minutes, not after each successive check at the 5 second interval mark
    # Resetting too frequently will cause the locker record to never be created as needed
    if [ -z "$lockerStatus" ]; then
        /opt/cycle_server/./cycle_server run_action Retry:Cloud.Locker -f 'Name=="azure-storage"'
    fi
done

# needs to be done after initialization, as we now call fetch/upload
(python3 create_cc_param.py slurm --dbPassword="${DATABASE_ADMIN_PASSWORD}") > slurm_params.json 

SLURM_PROJ_VERSION=$(cycle_server execute --format json 'SELECT Version FROM Cloud.Project WHERE Name=="Slurm"' | jq -r '.[0].Version')

# copying template parameters file to admin user's home directory
SLURM_PARAMS_COPY="${HOME_CLUSTER_DIR}/slurm_params.json"
cp slurm_params.json "${SLURM_PARAMS_COPY}"
chown "${CYCLECLOUD_USERNAME}:${CYCLECLOUD_USERNAME}" "${SLURM_PARAMS_COPY}"

if jq -e '(.regionalInventory.value // []) | length > 0' ccwOutputs.json >/dev/null; then
    if ! command -v git >/dev/null; then
        if command -v apt-get >/dev/null; then apt-get install -y git; else dnf install -y git; fi
    fi
    shopt -s nullglob
    slurm_templates=(/opt/cycle_server/system/work/.plugins_expanded/.expanded/cloud*/plugins/cloud/initial_data/templates/slurm/"slurm_template_${SLURM_PROJ_VERSION}.txt")
    shopt -u nullglob
    if (( ${#slurm_templates[@]} != 1 )); then
        echo "Expected one installed Slurm template for project ${SLURM_PROJ_VERSION}; found ${#slurm_templates[@]}." >&2
        exit 1
    fi
    python3 configure_multiregion.py --template "${slurm_templates[0]}" --parameters slurm_params.json \
        --outputs ccwOutputs.json --slurm-project-version "$SLURM_PROJ_VERSION"
else
    cyclecloud create_cluster "slurm_template_${SLURM_PROJ_VERSION}" "$SLURM_CLUSTER_NAME" -p slurm_params.json
fi
echo "CC create_cluster for Slurm successful"

# When we add OOD as an icon to CycleCloud, only parameter creation and create_cluster calls should
# remain. The fetch / upload / import_template calls should be removed. 
OOD_PROJECT_VERSION=$(jq -r .ood.value.version ccwOutputs.json)
ood_url="https://github.com/Azure/cyclecloud-open-ondemand/releases/${OOD_PROJECT_VERSION}"
echo fetching OOD project from $ood_url
cyclecloud project fetch $ood_url ood
cd ood
cyclecloud project upload azure-storage
ood_template_name=OpenOnDemand_${OOD_PROJECT_VERSION}
cyclecloud import_template -c OpenOnDemand -f templates/OpenOnDemand.txt $ood_template_name --force
echo "Open OnDemand template import successful"
cd ..
if [ $INCLUDE_OOD == true ]; then
    (python3 create_cc_param.py ood) > ood_params.json
    cyclecloud create_cluster $ood_template_name OpenOnDemand -p ood_params.json
    echo "CC create_cluster for OpenOnDemand successful "
fi
# ensure machine types are loaded ASAP
cycle_server run_action 'Run:Application.Timer' -eq 'Name' 'plugin.azure.monitor_reference'

# Wait for Azure.MachineType to be populated
while [ $(/opt/cycle_server/./cycle_server execute --format json "
                        SELECT Name, M.Name as MachineType, CM.Name as CMName FROM Cloud.Node
                        OUTER JOIN Azure.MachineType M
                        ON  MachineType === M.Name &&
                            Region === M.Location
                        OUTER JOIN Cloud.MachineType CM
                        ON  MachineType === CM.Name
                        WHERE (ClusterName == "OpenOnDemand" || ClusterName == \"$SLURM_CLUSTER_NAME\")"  | jq -r ".[] | select(.MachineType == null or .CMName == null).Name" | wc -l) != 0 ]; do
    echo "Waiting for Azure.MachineType to be populated..."
    sleep 10
done
echo All Azure.MachineType records are loaded.

# it usually takes less than 2 seconds, so before starting the longer timeouts, optimistically sleep.
sleep 2
echo Waiting for accelerated network records to be imported
timeout 360s bash -c 'until (! ls /opt/cycle_server/config/data/*.txt); do sleep 10; done'

START_SLURM_CLUSTER=$(jq -r .slurmSettings.value.startCluster ccwOutputs.json)
if [ "$START_SLURM_CLUSTER" == "true" ]; then
    cyclecloud start_cluster "$SLURM_CLUSTER_NAME"
    echo "CC start_cluster for $SLURM_CLUSTER_NAME successful"
fi
rm -f slurm_params.json
echo "Deleted Slurm input parameters file" 

if [ $INCLUDE_OOD == true ]; then
    START_OOD_CLUSTER=$(jq -r .ood.value.startCluster ccwOutputs.json)
    if [ "$START_OOD_CLUSTER" == "true" ]; then
        cyclecloud start_cluster OpenOnDemand
        echo "CC start_cluster for Open OnDemand successful"
    fi
    OOD_CLUSTER_DIR="${ADMIN_USER_HOME_DIR}/OpenOnDemand"
    mkdir -p "${OOD_CLUSTER_DIR}"
    # copying template file to admin user's home directory
    cp ood/templates/OpenOnDemand.txt "${OOD_CLUSTER_DIR}/OpenOnDemand_template.txt"
    # copying template parameters file to admin user's home directory
    OOD_PARAMS_COPY="${OOD_CLUSTER_DIR}/ood_params.json"
    cp ood_params.json "${OOD_PARAMS_COPY}"
    # set permissions for OOD 
    chown -R "${CYCLECLOUD_USERNAME}:${CYCLECLOUD_USERNAME}" "${OOD_CLUSTER_DIR}"
    rm -f ood_params.json
    echo "Deleted OOD input parameters file" 
fi

# move OOD discovery reader to cron directory
install -o root -g root -m 0700 "$ccw_root/ood_discovery_reader.py" /root/ood_discovery_reader.py
cat << EOF > /etc/cron.d/ood_discovery_reader
* * * * * root /usr/bin/python3 /root/ood_discovery_reader.py 2>&1 | /usr/bin/logger -t ood-discovery-reader
EOF
chmod 0644 /etc/cron.d/ood_discovery_reader

ENABLE_ENTRA_AUTH=false
if [ $(jq -r .entraIdInfo.value.type ccwOutputs.json) == 'enabled'  ]; then
    ENABLE_ENTRA_AUTH=true
fi

if [ $ENABLE_ENTRA_AUTH == true ]; then
    echo "Configuring Entra ID authentication for CycleCloud"
    ENTRA_TENANT_ID=$(jq -r .entraIdInfo.value.tenantId ccwOutputs.json)
    ENTRA_CLIENT_ID=$(jq -r .entraIdInfo.value.clientId ccwOutputs.json)
    ENTRA_OBJECT_ID=$(jq -r .cyclecloudPrincipalId.value ccwOutputs.json)
    ENTRA_AUTH_ENDPOINT=$(jq -r .entraIdInfo.value.loginEndpoint ccwOutputs.json)
    # Note to future dev: These indentations are with tab characters, not spaces.
    # Pressing the tab key in VSCode will insert four spaces unless you change the settings.
    # This is needed for the file to be properly parsed.
	cat > /tmp/entra_auth.txt <<-EOF
	Category = "Authorization"
	AdType = "Application.Setting"
	Description = "The tenant ID to use for Entra ID authentication"
	Label = "Tenant ID"
	Value = "${ENTRA_TENANT_ID}"
	Name = "authentication.entra.tenantid"
	ParameterType = "String"

	Category = "Authorization"
	AdType = "Application.Setting"
	Description = "The client ID (application ID) to use for Entra ID authentication"
	Label = "Client ID"
	Value = "${ENTRA_CLIENT_ID}"
	Name = "authentication.entra.clientid"
	ParameterType = "String"

	Category = "Authorization"
	AdType = "Application.Setting"
	Description = "The Entra ID authentication endpoint to use, including the protocol (Example: '${ENTRA_AUTH_ENDPOINT%.*}.com')."
	Label = "Endpoint"
	Value = "${ENTRA_AUTH_ENDPOINT}"
	Name = "authentication.entra.endpoint"
	ParameterType = "String"

	Category = "Authorization"
	AdType = "Application.Setting"
	Description = "If set to true, use Entra ID for authentication"
	Value = true
	Name = "authentication.entra.enabled"
	ParameterType = "Boolean"

	Authentication = "internal"
	EntraTID = "${ENTRA_TENANT_ID}"
	UID = 19000
	EntraOID = "${ENTRA_OBJECT_ID}"
	Superuser = true
	NodeAccessDisabled = true
	AdType = "AuthenticatedUser"
	Roles = {"Administrator","User","Cluster Creator"}
	NodeUserName = "cc-vm-mi"
	ServiceAccount = true
	Name = "cc-vm-mi"
	ForcePasswordReset = false
	EOF

    chown cycle_server:cycle_server /tmp/entra_auth.txt # unsure if this is necessary
    chmod 664 /tmp/entra_auth.txt # unsure if this is necessary
    mv /tmp/entra_auth.txt /opt/cycle_server/config/data/entra_auth.txt
    echo Waiting for Entra records to be imported
    timeout 360s bash -c 'until (! ls /opt/cycle_server/config/data/*.txt 2> /dev/null); do sleep 10; done'
    echo "Entra ID authentication records imported"

    # initializing CycleCloud CLI with Entra ID auth
    echo "Initializing CycleCloud CLI with Entra ID authentication"
    cyclecloud initialize --batch --identity --object_id=${ENTRA_OBJECT_ID} --url=https://localhost --verify-ssl=false --loglevel=debug --force
    sudo -i -u ${CYCLECLOUD_USERNAME} bash -c "/usr/local/bin/cyclecloud initialize --batch --identity --object_id=${ENTRA_OBJECT_ID} --url=https://localhost --verify-ssl=false --loglevel=debug --force"
    echo "CycleCloud CLI initialization with Entra ID successful"
fi

# add Slurm dashboards to Azure Managed Grafana
if [ $(jq -r .monitoring.value.type ccwOutputs.json) == 'enabled' ]; then
    GRAFANA_NAME=$(jq -r '.monitoring.value.grafanaName' ccwOutputs.json)
    MONITORING_RESOURCE_GROUP=$(jq -r '.monitoring.value.grafanaResourceGroup' ccwOutputs.json)
    MONITORING_PROJECT_VERSION=$(/opt/cycle_server/./cycle_server execute --format json 'select * from Cloud.Project where Name=="monitoring" order by Version desc limit 1' | jq -r '.[0].Version')
    EXTRACTED_DIR="cyclecloud-monitoring-${MONITORING_PROJECT_VERSION}"
    MONITORING_TARBALL="${EXTRACTED_DIR}.tar.gz"
    curl --fail --location --silent --show-error -o "${MONITORING_TARBALL}" "https://github.com/Azure/cyclecloud-monitoring/archive/refs/tags/${MONITORING_PROJECT_VERSION}.tar.gz"
    tar -xzf "${MONITORING_TARBALL}"
    pushd "${EXTRACTED_DIR}/infra"
    echo "Adding Slurm dashboards to Grafana instance ${GRAFANA_NAME} in resource group ${MONITORING_RESOURCE_GROUP}"
    az config set extension.use_dynamic_install=yes_without_prompt
    ./add_dashboards.sh "$MONITORING_RESOURCE_GROUP" "$GRAFANA_NAME" --slurm
    popd
    rm -rf "${EXTRACTED_DIR}"
    rm -rf "${MONITORING_TARBALL}"
fi

#TODO next step: wait for scheduler node to be running, get IP address of scheduler + login nodes (if enabled)
popd

rm -f "$SECRETS_FILE_PATH"
echo "Deleting secrets file"
echo "exiting after install"
exit 0