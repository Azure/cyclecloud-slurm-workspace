# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.

import ast
from functools import lru_cache
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import unquote

import pytest


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location('ccw_multiregion', ROOT / 'bicep/files-to-load/configure_multiregion.py')
ccw = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ccw)
SUBSCRIPTION = '01234567-89ab-4cde-9abc-000000000001'
GROUP = '/subscriptions/' + SUBSCRIPTION + '/resourceGroups/workspace'


@lru_cache(maxsize=1)
def _ui():
    return json.loads((ROOT / 'uidefinitions/createUiDefinition.json').read_text(encoding='utf8'))['parameters']


def _multi_region_sections():
    advanced = next(step for step in _ui()['steps'] if step['name'] == 'advancedSettings')
    return {element['name']: element for element in advanced['elements']
            if element['name'] == 'multiRegion' or element['name'] in {f'remote{i}' for i in range(1, 5)}}


@lru_cache(maxsize=1)
def _ui_control_references():
    references = {'subscription().id'}

    def collect(elements, prefix):
        for element in elements:
            path = prefix + '.' + element['name']
            references.add(path)
            collect(element.get('elements', []), path)

    collect(_ui()['basics'], "steps('basics')")
    references.update(f"basics('{element['name']}')" for element in _ui()['basics'])
    for step in _ui()['steps']:
        collect(step['elements'], f"steps('{step['name']}')")
    return references


def _evaluate_ui_expression(expression, values):
    """Evaluate tested UI functions, preserving nested-property access and lazy branches."""
    if isinstance(expression, bool):
        return expression
    references = []

    def reference(match):
        path = match.group()
        control = max((key for key in _ui_control_references()
                       if path == key or path.startswith(key + '.')), key=len)
        references.append(control)
        return f'value({len(references) - 1})' + path[len(control):]

    text = re.sub(r"(?:steps|basics)\('[^']+'\)(?:\.\w+)*|subscription\(\)\.id", reference, expression[1:-1])
    text = re.sub(r"'([^']*)'", lambda match: repr(match.group(1)), text)
    text = re.sub(r'\b(and|or|not|if)\(', lambda match: match.group(1) + '_(', text)
    text = re.sub(r'\((\w+)\)\s*=>', r'lambda \1:', text)

    def boolean(value):
        assert type(value) is bool, f'Expected a boolean, got {value!r} in {expression}'
        return value

    def evaluate(node, scope=None):
        scope = {} if scope is None else scope
        if isinstance(node, ast.Constant):
            return node.value
        if isinstance(node, ast.Name):
            if node.id in scope:
                return scope[node.id]
            return {'true': True, 'false': False}[node.id]
        if isinstance(node, ast.Attribute):
            parent = evaluate(node.value, scope)
            assert isinstance(parent, dict) and node.attr in parent, (
                f'Null value referenced. Path: {node.attr} in {expression}')
            return parent[node.attr]
        if isinstance(node, ast.Lambda):
            assert len(node.args.args) == 1
            return lambda item: evaluate(node.body, {**scope, node.args.args[0].arg: item})
        assert isinstance(node, ast.Call) and isinstance(node.func, ast.Name)
        name = node.func.id
        if name == 'value':
            return values.get(references[node.args[0].value])
        if name == 'if_':
            assert len(node.args) == 3
            return evaluate(node.args[1] if boolean(evaluate(node.args[0], scope)) else node.args[2], scope)
        args = [evaluate(arg, scope) for arg in node.args]
        if name in {'and_', 'or_', 'not_'}:
            assert len(args) == 1 if name == 'not_' else len(args) >= 2
            flags = [boolean(arg) for arg in args]
            return not flags[0] if name == 'not_' else all(flags) if name == 'and_' else any(flags)
        if name == 'equals':
            assert len(args) == 2
            return type(args[0]) is type(args[1]) and args[0] == args[1]
        if name == 'coalesce':
            return next((arg for arg in args if arg is not None), None)
        if name == 'greaterOrEquals':
            assert all(type(arg) is int for arg in args)
            return args[0] >= args[1]
        if name == 'empty':
            assert isinstance(args[0], (str, list, dict))
            return len(args[0]) == 0
        if name == 'concat':
            assert all(isinstance(arg, str) for arg in args)
            return ''.join(args)
        if name == 'endsWith':
            assert len(args) == 2 and all(isinstance(arg, str) for arg in args)
            return args[0].endswith(args[1])
        if name == 'int':
            return int(args[0])
        if name == 'parse':
            return json.loads(args[0])
        if name == 'decodeUriComponent':
            return unquote(args[0])
        if name == 'contains':
            assert isinstance(args[0], (dict, list, str))
            return args[1] in args[0]
        if name in {'map', 'filter'}:
            assert isinstance(args[0], list)
            return [args[1](item) for item in args[0]] if name == 'map' else [
                item for item in args[0] if boolean(args[1](item))]
        if name == 'location':
            return values['location()']
        if name == 'startsWith':
            return args[0].startswith(args[1])
        if name == 'toLower':
            assert isinstance(args[0], str)
            return args[0].lower()
        if name == 'split':
            return args[0].split(args[1])
        if name == 'skip':
            return args[0][args[1]:]
        if name == 'first':
            assert isinstance(args[0], list) and args[0]
            return args[0][0]
        raise AssertionError(f'Unsupported test expression function: {name}')

    return evaluate(ast.parse(text, mode='eval').body)


def test_ui_expression_sources_contain_no_literal_control_characters():
    def check(node, path):
        if isinstance(node, dict):
            for name, value in node.items():
                check(value, f'{path}.{name}')
        elif isinstance(node, list):
            for index, value in enumerate(node):
                check(value, f'{path}[{index}]')
        elif isinstance(node, str) and node.startswith('[') and node.endswith(']'):
            assert not any(ord(character) < 32 for character in node), (
                f'Literal control character in expression at {path}; generate formatting at evaluation time')

    check(_ui(), 'parameters')


def test_ui_evaluator_detects_null_and_missing_api_properties():
    unsafe = "[coalesce(coalesce(steps('advancedSettings').multiRegion.networks, parse('{}')).value, parse('[]'))]"
    for response in [None, {}, {'id': '/subscriptions/' + SUBSCRIPTION}]:
        with pytest.raises(AssertionError, match='Null value referenced. Path: value'):
            _evaluate_ui_expression(unsafe, {"steps('advancedSettings').multiRegion.networks": response})


@pytest.mark.parametrize('index', range(1, 5))
@pytest.mark.parametrize('response', [None, {}, {'id': '/subscriptions/' + SUBSCRIPTION}, {'value': []},
                                    {'error': {'code': 'AuthorizationFailed'}}])
def test_multi_region_dropdowns_handle_unavailable_api_results(index, response):
    section = _multi_region_sections()[f'remote{index}']
    values = {
        "steps('basics').locationInfoApi": response,
        "steps('advancedSettings').multiRegion.networks": response,
        f"steps('advancedSettings').remote{index}.subnets": response,
        "steps('filesystem').additionalCheck.checkbox": True,
        "steps('filesystem').additional.filertype": 'aml',
        "steps('filesystem').additional.newexisting": 'new',
        "steps('filesystem').additional.blobIntegrationEnabled": True,
        'location()': 'eastus',
    }
    for name in ['region', 'vnetId', 'subnetId', 'lustreSubnetId']:
        control = next(element for element in section['elements'] if element['name'] == name)
        assert _evaluate_ui_expression(control['constraints']['allowedValues'], values) == []


@pytest.mark.parametrize('index', range(1, 5))
def test_multi_region_dropdowns_filter_populated_api_results(index):
    controls = {element['name']: element for element in _multi_region_sections()[f'remote{index}']['elements']}
    vnet = GROUP + '/providers/Microsoft.Network/virtualNetworks/regional'
    other_vnet = GROUP + '/providers/Microsoft.Network/virtualNetworks/other'
    values = {
        'location()': 'eastus',
        "steps('filesystem').additionalCheck.checkbox": True,
        "steps('filesystem').additional.filertype": 'aml',
        "steps('filesystem').additional.newexisting": 'new',
        "steps('filesystem').additional.blobIntegrationEnabled": True,
        "steps('basics').locationInfoApi": {'value': [
            {'name': name, 'displayName': name.upper(), 'metadata': {'regionType': region_type}}
            for name, region_type in [('eastus', 'Physical'), ('westus3', 'Physical'),
                                      ('eastus2', 'Physical'), ('logical', 'Logical')]
        ]},
        "steps('advancedSettings').remote1.region": 'eastus2',
        f"steps('advancedSettings').remote{index}.region": 'westus3',
        f"steps('advancedSettings').remote{index}.vnetId": vnet,
        f"steps('advancedSettings').remote{index}.subnetId": vnet + '/subnets/compute',
        "steps('advancedSettings').multiRegion.networks": {'value': [
            {'name': 'regional', 'id': vnet, 'location': 'westus3'},
            {'name': 'other', 'id': other_vnet, 'location': 'eastus'},
        ]},
        f"steps('advancedSettings').remote{index}.subnets": {'value': [
            {'name': 'compute', 'id': vnet + '/subnets/compute'},
            {'name': 'lustre', 'id': vnet + '/subnets/lustre'},
            {'name': 'foreign', 'id': other_vnet + '/subnets/foreign'},
        ]},
    }
    for previous in range(2, index):
        values[f"steps('advancedSettings').remote{previous}.region"] = 'eastus2'
    regions = _evaluate_ui_expression(controls['region']['constraints']['allowedValues'], values)
    expected = ['westus3', 'eastus2'] if index == 1 else ['westus3']
    assert [region['value'] for region in regions] == expected
    networks = _evaluate_ui_expression(controls['vnetId']['constraints']['allowedValues'], values)
    assert networks == [{'label': 'regional (workspace)', 'value': vnet}]
    subnets = _evaluate_ui_expression(controls['subnetId']['constraints']['allowedValues'], values)
    assert subnets == [{'label': name, 'value': vnet + '/subnets/' + name} for name in ['compute', 'lustre']]
    lustre = _evaluate_ui_expression(controls['lustreSubnetId']['constraints']['allowedValues'], values)
    assert lustre == [{'label': 'lustre', 'value': vnet + '/subnets/lustre'}]


@pytest.mark.parametrize('selection,expected', [(None, ''), ({}, ''), ({'id': 'primary-filesystem'}, 'primary-filesystem')])
def test_multi_region_home_filesystem_output_handles_unset_selection(selection, expected):
    expression = _ui()['outputs']['multiRegion']['homeFilesystemId']
    assert _evaluate_ui_expression(expression, {"steps('advancedSettings').multiRegion.homeFilesystem": selection}) == expected


@pytest.mark.parametrize('enabled', [None, False, True])
@pytest.mark.parametrize('movement', [None, False, True])
@pytest.mark.parametrize('primary,expected_message', [
    ({}, 'Add another file-system mount'),
    ({'checkbox': False, 'filertype': 'aml', 'newexisting': 'existing'}, 'Add another file-system mount'),
    ({'checkbox': True, 'filertype': 'nfs', 'newexisting': 'new'}, 'Add another file-system mount'),
    ({'checkbox': True, 'filertype': 'aml', 'newexisting': 'new'}, 'select Enable Azure Blob Storage integration'),
    ({'checkbox': True, 'filertype': 'aml', 'newexisting': 'new', 'blobIntegrationEnabled': False},
     'select Enable Azure Blob Storage integration'),
    ({'checkbox': True, 'filertype': 'aml', 'newexisting': 'new', 'blobIntegrationEnabled': True}, ''),
    ({'checkbox': True, 'filertype': 'aml', 'newexisting': 'existing'}, 'Verify that Blob Storage integration'),
])
def test_multi_region_has_one_contextual_notice(enabled, movement, primary, expected_message):
    sections = _multi_region_sections()
    boxes = [element for section in sections.values() for element in section['elements']
             if element['type'] == 'Microsoft.Common.InfoBox']
    assert len(boxes) == 1
    box = boxes[0]
    values = {
        "steps('advancedSettings').multiRegion.enabled": enabled,
        "steps('advancedSettings').multiRegion.amlfsDataMovement": movement,
        "steps('filesystem').additionalCheck.checkbox": primary.get('checkbox'),
        **{f"steps('filesystem').additional.{key}": value for key, value in primary.items() if key != 'checkbox'},
    }
    visible = _evaluate_ui_expression(box['visible'], values)
    assert visible is (enabled is True and (bool(expected_message) or movement is True))
    text = _evaluate_ui_expression(box['options']['text'], values)
    icon = _evaluate_ui_expression(box['options']['icon'], values)
    if expected_message:
        assert expected_message in text
    assert ('separately billed' in text) is (movement is True)
    assert text.count('\n\n') == int(bool(expected_message) and movement is True)
    assert text == text.strip()
    if visible:
        assert text
        assert icon == ('Error' if expected_message and not expected_message.startswith('Verify') else 'Warning')


def test_multi_region_visibility_is_boolean_before_initialization():
    for section in _multi_region_sections().values():
        for element in [section, *section['elements']]:
            assert type(_evaluate_ui_expression(element.get('visible', True), {})) is bool
            if 'request' in element:
                values = {'subscription().id': '/subscriptions/' + SUBSCRIPTION}
                assert _evaluate_ui_expression(element['request']['path'], values).endswith('?api-version=2022-12-01')
    contract = _ui()['outputs']['multiRegion']
    assert _evaluate_ui_expression(contract['count'], {}) == 0
    assert _evaluate_ui_expression(contract['amlfsDataMovement'], {}) is False
    for slot in contract['regions']:
        assert _evaluate_ui_expression(slot['computeSubnetId'], {}) == ''
        assert _evaluate_ui_expression(slot['lustreSubnetId'], {}) == ''
        assert _evaluate_ui_expression(slot['osImage'], {}) == ''


@pytest.mark.parametrize('index', range(1, 5))
@pytest.mark.parametrize('tier,minimum,maximum', [
    (None, 4, 1024),
    ('AMLFS-Durable-Premium-40', 48, 12768),
    ('AMLFS-Durable-Premium-125', 16, 4096),
    ('AMLFS-Durable-Premium-250', 8, 2048),
    ('AMLFS-Durable-Premium-500', 4, 1024),
])
def test_multi_region_slider_bounds_with_uninitialized_or_selected_tier(index, tier, minimum, maximum):
    slider = next(element for element in _multi_region_sections()[f'remote{index}']['elements']
                  if element['name'] == 'lustreCapacityInTib')
    values = {f"steps('advancedSettings').remote{index}.lustreTier": tier}
    for name in ['min', 'step', 'defaultValue']:
        assert _evaluate_ui_expression(slider[name], values) == minimum
    assert _evaluate_ui_expression(slider['max'], values) == maximum


@pytest.mark.parametrize('index', range(1, 5))
@pytest.mark.parametrize('universal', [None, False, True])
@pytest.mark.parametrize('custom', [False, True])
def test_multi_region_image_output_uses_active_image_selection(index, universal, custom):
    values = {
        "steps('scheduler').schedulerSection.universalImage": universal,
        "steps('scheduler').schedulerSection.ImageName": 'custom' if custom else 'cycle.image.ubuntu24',
        "steps('scheduler').schedulerSection.customImageName": 'home-custom-image',
        f"steps('advancedSettings').remote{index}.ImageName": 'custom' if custom else 'almalinux9',
        f"steps('advancedSettings').remote{index}.customImageName": 'remote-custom-image',
    }
    slot = _ui()['outputs']['multiRegion']['regions'][index - 1]
    expected = ('home-custom-image' if custom else 'cycle.image.ubuntu24') if universal is True else (
        'remote-custom-image' if custom else 'almalinux9')
    assert _evaluate_ui_expression(slot['osImage'], values) == expected


@pytest.mark.parametrize('count', [None, 1, 2, 3, 4])
@pytest.mark.parametrize('enabled', [None, False, True])
def test_multi_region_count_gates_sections_and_api_requests(enabled, count):
    values = {
        "steps('advancedSettings').multiRegion.enabled": enabled,
        "steps('advancedSettings').multiRegion.count": count,
        'subscription().id': '/subscriptions/' + SUBSCRIPTION,
    }
    for index in range(1, 5):
        section = _multi_region_sections()[f'remote{index}']
        active = enabled is True and (index == 1 or (count or 0) >= index)
        assert _evaluate_ui_expression(section['visible'], values) is active
        values[f"steps('advancedSettings').remote{index}.existingNetwork"] = True
        values[f"steps('advancedSettings').remote{index}.vnetId"] = GROUP + '/providers/Microsoft.Network/virtualNetworks/test'
        request = next(element for element in section['elements'] if element['name'] == 'subnets')
        assert ('/subnets?' in _evaluate_ui_expression(request['request']['path'], values)) is active
    expected_count = (count if count is not None else 1) if enabled is True else 0
    assert _evaluate_ui_expression(_ui()['outputs']['multiRegion']['count'], values) == expected_count


@pytest.mark.parametrize('index', range(1, 5))
def test_multi_region_retained_values_do_not_override_visibility(index):
    sections = _multi_region_sections()
    controls = {element['name']: element for element in sections[f'remote{index}']['elements']}
    values = {
        "steps('advancedSettings').multiRegion.enabled": True,
        "steps('advancedSettings').multiRegion.count": 4,
        "steps('advancedSettings').multiRegion.amlfsDataMovement": False,
        "steps('scheduler').schedulerSection.universalImage": True,
        f"steps('advancedSettings').remote{index}.ImageName": 'custom',
        f"steps('advancedSettings').remote{index}.existingNetwork": False,
    }
    for name in ['ImageName', 'customImageName', 'vnetId', 'subnetId', 'lustreSubnetId',
                 'zone', 'lustreTier', 'lustreCapacityInTib']:
        assert _evaluate_ui_expression(controls[name]['visible'], values) is False
    assert _evaluate_ui_expression(controls['addressSpace']['visible'], values) is True
    values["steps('scheduler').schedulerSection.universalImage"] = False
    values["steps('advancedSettings').multiRegion.amlfsDataMovement"] = True
    values[f"steps('advancedSettings').remote{index}.existingNetwork"] = True
    for name in ['ImageName', 'customImageName', 'vnetId', 'subnetId', 'lustreSubnetId',
                 'zone', 'lustreTier', 'lustreCapacityInTib']:
        assert _evaluate_ui_expression(controls[name]['visible'], values) is True
    values["steps('advancedSettings').multiRegion.enabled"] = False
    assert _evaluate_ui_expression(sections[f'remote{index}']['visible'], values) is False
    box = next(element for element in sections['multiRegion']['elements'] if element['name'] == 'requirementsInfo')
    assert _evaluate_ui_expression(box['visible'], values) is False


@pytest.mark.parametrize('added', [None, False, True])
@pytest.mark.parametrize('movement', [None, False, True])
def test_multi_region_existing_home_selector_requires_active_filesystem(added, movement):
    selector = next(element for element in _multi_region_sections()['multiRegion']['elements']
                    if element['name'] == 'homeFilesystem')
    values = {
        "steps('advancedSettings').multiRegion.enabled": True,
        "steps('advancedSettings').multiRegion.amlfsDataMovement": movement,
        "steps('filesystem').additionalCheck.checkbox": added,
        "steps('filesystem').additional.newexisting": 'existing',
        "steps('filesystem').additional.filertype": 'aml',
    }
    assert _evaluate_ui_expression(selector['visible'], values) is (added is True and movement is True)


def test_ui_emits_only_selected_count_and_regional_fields():
    ui = json.loads((ROOT / 'uidefinitions/createUiDefinition.json').read_text(encoding='utf8'))['parameters']
    contract = ui['outputs']['multiRegion']
    assert 'multiRegion.enabled' in contract['count'] and contract['count'].endswith(', 0)]')
    assert len(contract['regions']) == 4
    for index, slot in enumerate(contract['regions'], 1):
        assert set(slot) == {'location', 'sku', 'osImage', 'maxNodes', 'useSpot', 'computeSubnetId',
                             'lustreSubnetId', 'addressSpace', 'zone', 'lustreTier', 'lustreCapacityInTib'}
        for expression in slot.values():
            assert f'.remote{index}.' in expression


@pytest.mark.parametrize('index', range(1, 5))
def test_ui_has_one_vm_size_picker_per_additional_region(index):
    ui = json.loads((ROOT / 'uidefinitions/createUiDefinition.json').read_text(encoding='utf8'))['parameters']
    advanced = next(step for step in ui['steps'] if step['name'] == 'advancedSettings')
    region = next(element for element in advanced['elements'] if element['name'] == f'remote{index}')
    pickers = [element for element in region['elements']
               if element['type'] == 'Microsoft.Compute.SizeSelector' or element['name'] in {'sku', 'sizePicker'}]
    assert len(pickers) == 1
    assert pickers[0]['name'] == 'sku'
    assert pickers[0]['type'] == 'Microsoft.Compute.SizeSelector'
    assert ui['outputs']['multiRegion']['regions'][index - 1]['sku'] == f"[coalesce(steps('advancedSettings').remote{index}.sku, '')]"
    serialized = json.dumps(ui)
    assert 'Regional compute VM size' not in serialized
    assert 'sizePicker' not in serialized
    assert f'remote{index}.skus' not in serialized
    assert not any(element['name'] == 'skus' for element in region['elements'])


@pytest.fixture(scope='module')
def upstream():
    source = os.environ.get('CCW_MULTIREGION_PROJECT')
    template = os.environ.get('CCW_SLURM_TEMPLATE')
    if not source or not template:
        pytest.skip('Set CCW_MULTIREGION_PROJECT and CCW_SLURM_TEMPLATE for upstream integration tests')
    assert subprocess.check_output(['git', '-C', source, 'rev-parse', 'HEAD'], text=True).strip() == '3a14582b584bac38ee3e8618d6de3a6047e8ef9f'
    return ccw.load_generator(Path(source)), Path(template).read_text(encoding='utf8')


@pytest.mark.parametrize('movement', [True, False])
@pytest.mark.parametrize('count', [1, 4])
def test_real_slurm_import_bundle(upstream, movement, count):
    generator, original = upstream
    locations = ['westus3', 'eastus2', 'westus2', 'centralus'][:count]
    prefix = GROUP + '/providers/Microsoft.StorageCache/amlFileSystems/'
    transfer = dict(amlfsDataMovement=movement, home={'id': prefix + 'home', 'mgs': '10.1.0.8'})
    regions = [dict(location=location, sku='Standard_D4as_v5', osImage='cycle.image.ubuntu24', maxNodes=index,
                    useSpot=index % 2 == 0, computeSubnetId=GROUP + '/providers/Microsoft.Network/virtualNetworks/'
                    + location + '/subnets/compute', filesystem={'id': prefix + location, 'mgs': f'10.2.{index}.8'} if movement else {})
               for index, location in enumerate(locations)]
    outputs = {key: {'value': value} for key, value in dict(multiRegionConfig=transfer, regionalInventory=regions,
               subscriptionId=SUBSCRIPTION, managedIdentityId='locker', filerInfoFinal={'additional': {'mountPath': '/data'}}).items()}
    base = dict(Region='eastus', SubnetId='workspace/home/compute', AdditionalNFS=True, SiteSetting='keep')
    source, text, params = ccw.render(generator, original, base, outputs, os.environ.get('CCW_SLURM_PROJECT_VERSION', '4.0.11'))
    cluster = generator.parse_template(text).child('cluster ' + source)
    assert params['SiteSetting'] == 'keep'
    assert params['AdditionalNFS'] is not movement
    assert params['ManagedIdentity'] == 'locker'
    assert cluster.child('node defaults').properties()['Azure.Identities'] == '$ManagedIdentity'
    scheduler = cluster.child('node scheduler')
    assert 'Azure.Identities' not in scheduler.properties()
    assert not {'cluster.identities.default', 'cyclecloud.monitoring.identity_client_id'} & scheduler.child('configuration').properties().keys()
    assert ('cluster-init cyclecloud-multiregion-amlfs:' in text) == movement
    assert ('MultiRegionConfigJson' in params) == movement
    for index, region in enumerate(regions):
        key = 'MultiRegion' + generator.region_letter(index + 1)
        name = 'multi-' + region['location']
        props = cluster.child('nodearray ' + name).properties()
        assert props['Extends'] == 'nodearraybase'
        assert props['InitialCount'] == '0'
        assert props['Interruptible'] == str(region['useSpot']).lower()
        assert params[key + 'MaxCount'] == region['maxNodes']
        assert params[key + 'SubnetId'] == 'workspace/' + region['location'] + '/compute'
        if movement:
            config = json.loads(params['MultiRegionConfigJson'])
            assert config['REGIONS'][config['PARTITION_REGIONS'][name]]['filesystem'] == region['location']
            assert json.loads(params[key + 'MountsJson'])[0]['source'] == region['filesystem']['mgs'] + '@tcp:/lustrefs'
    if movement:
        assert config['PARTITION_REGIONS']['hpc'] == config['HOME_REGION']
        plugin = f'cluster-init {ccw.PROJECT_NAME}:default:{ccw.PROJECT_VERSION}'
        assert cluster.child('node defaults').child(plugin) is None
        for node, role in [('node scheduler', 'scheduler'), ('nodearray login', 'login'), ('node nodearraybase', 'execute')]:
            specs = [child.name for child in cluster.child(node).children if child.name.startswith('cluster-init ')]
            assert specs.count(plugin) == 1
            assert specs[specs.index(plugin) - 1].startswith(f'cluster-init cyclecloud/slurm:{role}:')
        assert cluster.child('node scheduler').child('configuration').properties().get('cyclecloud.multi_region.reconfigure', 'false') == 'false'


@pytest.mark.parametrize('failure', [None, 'upload', 'checksum'])
def test_bootstrap_upload_precedes_import(upstream, tmp_path, monkeypatch, failure):
    _, original = upstream
    template = tmp_path / 'base.txt'
    template.write_text(original, encoding='utf8')
    parameters = tmp_path / 'params.json'
    parameters.write_text(json.dumps({'Region': 'eastus', 'SubnetId': 'workspace/home/compute'}))
    filesystem = GROUP + '/providers/Microsoft.StorageCache/amlFileSystems/'
    inventory = [{'location': 'westus3', 'sku': 'Standard_D4as_v5', 'osImage': 'cycle.image.ubuntu24',
                  'maxNodes': 3, 'useSpot': True, 'computeSubnetId': GROUP + '/providers/Microsoft.Network/virtualNetworks/west/subnets/compute',
                  'filesystem': {'id': filesystem + 'west', 'mgs': '10.2.0.8'}}]
    config = {'amlfsDataMovement': True, 'home': {'id': filesystem + 'home', 'mgs': '10.1.0.8'}}
    outputs = tmp_path / 'outputs.json'
    outputs.write_text(json.dumps({key: {'value': value} for key, value in dict(
        regionalInventory=inventory, multiRegionConfig=config, subscriptionId=SUBSCRIPTION, clusterName='test-cluster',
        managedIdentityId='locker', filerInfoFinal={'additional': {'mountPath': '/data'}}).items()}))
    source = tmp_path / 'source'
    subprocess.run(['git', 'clone', '--quiet', '--no-hardlinks', os.environ['CCW_MULTIREGION_PROJECT'], str(source)], check=True)
    release = tmp_path / 'release'
    subprocess.run([sys.executable, 'scripts/build_project.py', '--tag', ccw.PROJECT_VERSION,
                    '--release-dir', str(release)], cwd=source, check=True)
    monkeypatch.setattr(ccw, 'RELEASE_URL', release.as_uri())
    if failure == 'checksum':
        (release / f'{ccw.PROJECT_NAME}-{ccw.PROJECT_VERSION}.tar.gz').write_bytes(b'corrupt')
    monkeypatch.setattr(sys, 'argv', ['configure_multiregion', '--outputs', str(outputs), '--parameters', str(parameters),
                                      '--template', str(template), '--slurm-project-version', os.environ.get('CCW_SLURM_PROJECT_VERSION', '4.0.11')])
    calls = []

    def run(args, **kwargs):
        assert args[0] == 'cyclecloud'
        calls.append(args[1])
        if args[1] == 'project':
            assert args[2:] == ['upload', 'azure-storage']
            assert (kwargs['cwd'] / 'project.ini').is_file()
            assert (kwargs['cwd'] / 'blobs' / (ccw.PROJECT_NAME + '.tar.gz')).is_file()
            if failure == 'upload':
                raise subprocess.CalledProcessError(1, args)
        else:
            assert args[1:3] == ['import_cluster', 'test-cluster']
            assert 'nodearray multi-westus3' in Path(args[args.index('-f') + 1]).read_text()
            assert json.loads(Path(args[args.index('-p') + 1]).read_text())['MultiRegionEnabled'] is True

    monkeypatch.setattr(subprocess, 'run', run)
    if failure == 'checksum':
        with pytest.raises(ValueError, match='Release checksum mismatch'):
            ccw.main()
        assert calls == []
    elif failure == 'upload':
        with pytest.raises(subprocess.CalledProcessError):
            ccw.main()
        assert calls == ['project']
    else:
        ccw.main()
        assert calls == ['project', 'import_cluster']
