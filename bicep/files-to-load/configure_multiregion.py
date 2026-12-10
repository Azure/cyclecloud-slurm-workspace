# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.

import argparse
from copy import deepcopy
import hashlib
import importlib.util
import ipaddress
import json
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
from urllib.request import urlopen


PROJECT_NAME = 'cyclecloud-multiregion-amlfs'
PROJECT_VERSION = '0.2.0'
RELEASE_URL = f'https://github.com/Azure/{PROJECT_NAME}/releases/download/{PROJECT_VERSION}'
LOCKER = 'azure-storage'


def fetch_project(work):
    project = work / f'{PROJECT_NAME}-{PROJECT_VERSION}'
    archive = work / (project.name + '.tar.gz')
    with urlopen(f'{RELEASE_URL}/{archive.name}', timeout=60) as response, archive.open('xb') as dest:
        shutil.copyfileobj(response, dest)
    with urlopen(f'{RELEASE_URL}/{archive.name}.sha256', timeout=60) as response:
        checksum = response.read(256).decode('ascii').split()
    if checksum != [hashlib.sha256(archive.read_bytes()).hexdigest(), archive.name]:
        raise ValueError('Release checksum mismatch: ' + archive.name)
    with tarfile.open(archive, 'r:gz') as package:
        package.extractall(work, filter='data')
    with tarfile.open(project / 'blobs' / (PROJECT_NAME + '.tar.gz'), 'r:gz') as payload:
        payload.extract('scripts/configure.py', project, filter='data')
    return project


def load_generator(project):
    spec = importlib.util.spec_from_file_location('amlfs_configure', project / 'scripts/configure.py')
    generator = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(generator)
    return generator


def resource_parts(resource_id, provider, child_type, subscription):
    parts = resource_id.strip('/').split('/')
    if (len(parts) < 8 or parts[0].lower() != 'subscriptions' or parts[1].lower() != subscription.lower()
            or parts[2].lower() != 'resourcegroups' or parts[4].lower() != 'providers'
            or parts[5].lower() != provider.lower() or parts[6].lower() != child_type.lower()):
        raise ValueError('Unexpected regional resource ID: ' + resource_id)
    return parts


def subnet_name(resource_id, subscription, generator):
    parts = resource_parts(resource_id, 'Microsoft.Network', 'virtualNetworks', subscription)
    if len(parts) != 10 or parts[8].lower() != 'subnets':
        raise ValueError('Expected a compute subnet ID')
    return generator.subnet('/'.join((parts[3], parts[7], parts[9])))


def filesystem_settings(inventory, subscription, mountpoint):
    parts = resource_parts(inventory['id'], 'Microsoft.StorageCache', 'amlFileSystems', subscription)
    if len(parts) != 8:
        raise ValueError('Expected an AMLFS resource ID')
    return dict(subscription_id=subscription, resource_group=parts[3], filesystem=parts[7],
                mountpoint=mountpoint, source='{}@tcp:/lustrefs'.format(ipaddress.IPv4Address(inventory['mgs'])))


def add_compute_arrays(cluster, tree, regions, parameters):
    definitions = tree.add('parameters Regional Compute')
    for region in regions:
        node = cluster.add('nodearray ' + region['partition'])
        node.set('Extends', 'nodearraybase')
        node.set('InitialCount', 0)
        for property_name, field, kind in [('Region', 'location', 'String'), ('SubnetId', 'subnet', 'String'),
                                           ('MachineType', 'machine_type', 'String'), ('ImageName', 'image', 'String'),
                                           ('MaxCount', 'max_count', 'Integer')]:
            key = 'MultiRegion' + region['letter'] + property_name
            definitions.add('parameter ' + key).set('ParameterType', kind)
            node.set(property_name, '$' + key)
            parameters[key] = region[field]
        config = node.add('configuration')
        config.set('slurm.partition', region['partition'])
        config.set('slurm.default_partition', 'false')
        config.set('slurm.hpc', 'false')


def render(generator, original, parameters, outputs, version):
    tree = generator.parse_template(original)
    cluster, _ = generator.inspect_template(tree)
    transfer = outputs['multiRegionConfig']['value']
    movement = transfer['amlfsDataMovement']
    subscription = generator.subscription(outputs['subscriptionId']['value'])
    parameters = dict(parameters, ManagedIdentity=outputs['managedIdentityId']['value'])
    home = dict(letter='A', key='regionA', location=parameters['Region'], subnet=parameters['SubnetId'])
    regions = []
    seen = {home['location']}
    for index, entry in enumerate(outputs['regionalInventory']['value'], start=1):
        location = generator.checked(entry['location'], r'[a-z][a-z0-9]+', 'Invalid regional location')
        if location in seen:
            raise ValueError('Duplicate region: ' + location)
        seen.add(location)
        letter = generator.region_letter(index)
        regions.append(dict(letter=letter, key='region' + letter, location=location, partition='multi-' + location,
                            machine_type=entry['sku'], image=entry['osImage'], max_count=entry['maxNodes'],
                            subnet=subnet_name(entry['computeSubnetId'], subscription, generator),
                            hpc=False, use_pcpu=False, spot=entry['useSpot']))
    if movement:
        mountpoint = generator.mount_path(outputs['filerInfoFinal']['value']['additional']['mountPath'])
        home.update(filesystem_settings(transfer['home'], subscription, mountpoint))
        for region, entry in zip(regions, outputs['regionalInventory']['value']):
            region.update(filesystem_settings(entry['filesystem'], subscription, mountpoint))
        partitions = []
        for array in generator.home_arrays(cluster):
            config = array.child('configuration')
            props = config.properties() if config else {}
            if props.get('slurm.role') != 'login':
                partitions.append(generator.identifier(props.get('slurm.partition', array.name.split(' ', 1)[1])))
        parameters['AdditionalNFS'] = False
        settings = dict(parameters=parameters, subscription=subscription, locker=LOCKER,
                        state='/sched/cyclecloud-multi-region', home_partitions=partitions,
                        enabled=True, regions=[home] + regions)
        _, files = generator.configure_template(tree, settings, generator.release(version))
        defaults = cluster.child('node defaults')
        plugin = defaults.child(f'cluster-init {PROJECT_NAME}:default:{PROJECT_VERSION}')
        defaults.children.remove(plugin)
        for role in ('scheduler', 'login', 'execute'):
            for node in cluster.children:
                native = node.child(f'cluster-init cyclecloud/slurm:{role}:{version.lstrip("v")}')
                if native:
                    node.children.insert(node.children.index(native) + 1, deepcopy(plugin))
        parameters = files['parameters.json']
    else:
        add_compute_arrays(cluster, tree, regions, parameters)
    for region in regions:
        node = cluster.child('nodearray ' + region['partition'])
        node.set('Interruptible', 'true' if region['spot'] else 'false')
        node.set('AdditionalClusterInitSpecs', '$HTCClusterInitSpecs')
    return cluster.name.split(' ', 1)[1], tree.render(), parameters


def main():
    parser = argparse.ArgumentParser()
    for name in ('template', 'parameters', 'outputs'):
        parser.add_argument('--' + name, required=True, type=Path)
    parser.add_argument('--slurm-project-version', required=True)
    args = parser.parse_args()
    outputs = json.loads(args.outputs.read_text())
    with tempfile.TemporaryDirectory(prefix='ccw-multiregion-') as work:
        project = fetch_project(Path(work))
        generator = load_generator(project)
        source, template, parameters = render(generator, args.template.read_text(),
                                              json.loads(args.parameters.read_text()), outputs, args.slurm_project_version)
        if outputs['multiRegionConfig']['value']['amlfsDataMovement']:
            subprocess.run(['cyclecloud', 'project', 'upload', LOCKER], cwd=project, check=True)
        bundle = Path(work) / 'cluster'
        generator.write_bundle(bundle, {'cluster.txt': template, 'parameters.json': json.dumps(parameters)})
        subprocess.run(['cyclecloud', 'import_cluster', outputs['clusterName']['value'], '-c', source,
                        '-f', str(bundle / 'cluster.txt'), '-p', str(bundle / 'parameters.json')], check=True)


if __name__ == '__main__':
    main()