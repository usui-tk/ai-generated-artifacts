#!/usr/bin/env python3
"""Authored file-backed EC2 and SSM API responses for the smoke tests."""
import json
import os
from pathlib import Path
import re
import sys

args = sys.argv[1:]
state_file = Path(os.environ['SMOKE_FIXTURE_STATE'])
state = json.loads(state_file.read_text()) if state_file.exists() else {'instances': {}, 'commands': {}, 'calls': []}
service = next(i for i, arg in enumerate(args) if arg in ('ec2', 'ssm'))
_, operation = args[service:service + 2]
state['calls'].append(operation)
scenario = os.getenv('SMOKE_FIXTURE_SCENARIO', 'normal')
account = '123456789012'
image = 'ami-01234567890abcdef'
subnet = 'subnet-01234567890abcdef'
group = 'sg-01234567890abcdef'
version = '3.3.5828.0'
updated_version = '3.3.5900.0'
kernel = '6.18.64-1.1.azl4.x86_64'


def option(name):
    return args[args.index(name) + 1]


def reject(message):
    state_file.write_text(json.dumps(state))
    print(message, file=sys.stderr)
    raise SystemExit(254)


if operation == 'run-instances':
    number = len(state['instances']) + 1
    begin = args.index('--tag-specifications') + 1
    match = re.search(r'SmokeSlot,Value=(\d+)', args[begin])
    assert match and int(match[1]) == number
    assert len(option('--client-token')) == 64
    assert option('--count') == '1'
    assert all(item['token'] != option('--client-token') for item in state['instances'].values())
    instance = 'i-' + f'{number:017x}'
    if scenario == 'duplicate-instance' and number == 2:
        instance = next(iter(state['instances']))
    state['instances'][instance] = {'token': option('--client-token'), 'slot': str(number),
                                    'profile': option('--iam-instance-profile').split('=', 1)[1]}
    result = {'Instances': [{'InstanceId': instance}]}
elif operation == 'describe-instances':
    instance = option('--instance-ids')
    item = state['instances'][instance]
    profile = item['profile'] + ('-mismatch' if scenario == 'wrong-profile' else '')
    result = {'Reservations': [{'OwnerId': account, 'Instances': [{
        'InstanceId': instance, 'ImageId': image, 'SubnetId': subnet, 'InstanceType': 'm8i.large',
        'State': {'Name': 'running'}, 'IamInstanceProfile': {'Arn': profile},
        'CurrentInstanceBootMode': 'legacy-bios' if scenario == 'wrong-boot' else 'uefi',
        'MetadataOptions': {'HttpTokens': 'required', 'HttpEndpoint': 'enabled', 'HttpPutResponseHopLimit': 1},
        'SecurityGroups': [{'GroupId': group}],
        'Tags': [{'Key': 'BuildRunId', 'Value': 'testrun'}, {'Key': 'Purpose', 'Value': 'iso-ami-smoke'},
                 {'Key': 'SmokeSlot', 'Value': item['slot']}]}]}]}
    if scenario == 'missing-boot':
        del result['Reservations'][0]['Instances'][0]['CurrentInstanceBootMode']
elif operation == 'describe-instance-status':
    result = {'InstanceStatuses': [{'InstanceId': option('--instance-ids'), 'InstanceStatus': {'Status': 'ok'},
                                    'SystemStatus': {'Status': 'ok'}, 'AttachedEbsStatus': {'Status': 'ok'}}]}
elif operation == 'get-console-output':
    result = {'InstanceId': option('--instance-id'), 'Output': ''}
elif operation == 'describe-instance-information':
    instance = option('--filters').split('Values=', 1)[1]
    managed_version = version
    if scenario == 'wrong-version':
        managed_version = '1.2.3.4'
    elif scenario in ('approved-update', 'mismatched-live-version'):
        managed_version = updated_version
    result = {'InstanceInformationList': [{'InstanceId': instance, 'PingStatus': 'Online', 'ResourceType': 'EC2Instance',
                                           'PlatformType': 'Linux', 'AgentVersion': managed_version}]}
    if scenario == 'delayed-readback' and state['calls'].count(operation) == 1:
        result['InstanceInformationList'] = []
elif operation == 'send-command':
    assert os.getenv('AWS_MAX_ATTEMPTS') == '1'
    instance = option('--instance-ids')
    slot = int(state['instances'][instance]['slot'])
    assert option('--document-name') == 'AWS-RunShellScript'
    script = json.loads(option('--parameters'))['commands'][0]
    nonce = script.splitlines()[0].removeprefix('probe_nonce=')
    assert re.fullmatch('[0-9a-f]{64}', nonce)
    assert 'systemctl is-active' in script and 'lsblk ' in script and '/sys/class/net/' in script
    assert 'findmnt -nr -o MAJ:MIN --target /' in script
    assert 'cloud-init status --wait' in script and 'aws --version' in script and 'os_value VERSION_ID' in script
    assert 'ISOAMI_PROBE_V2' in script
    assert 'http://169.254.169.254/latest/meta-data/instance-id' in script and '/iam/security-credentials' not in script
    marker = option('--comment')
    assert marker == 'iso-ami-smoke-' + nonce
    command = 'xxxxxxxx-0000-0000-0000-000000000000'.replace('xxxxxxxx', f'{slot:08x}')
    saved = {'CommandId': command, 'InstanceIds': [instance], 'Comment': marker, 'DocumentName': 'AWS-RunShellScript'}
    state['commands'][command] = saved
    if scenario == 'lost-response':
        reject('transport interrupted after submitting')
    result = {'Command': saved}
elif operation == 'list-commands':
    instance = option('--instance-id')
    assert option('--filters') == 'key=DocumentName,value=AWS-RunShellScript'
    result = {'Commands': [record for record in state['commands'].values() if record['InstanceIds'] == [instance]]}
elif operation == 'get-command-invocation':
    command = option('--command-id')
    record = state['commands'][command]
    instance = option('--instance-id')
    assert record['InstanceIds'] == [instance]
    if scenario == 'delayed-readback' and state['calls'].count(operation) == 1:
        # Use the header observed with AWS CLI 2.43.3 in legacy mode.
        reject('\naws: [ERROR]: An error occurred (InvocationDoesNotExist) '
               'when calling the GetCommandInvocation operation: invocation is pending in the fixture')
    nonce = record['Comment'].removeprefix('iso-ami-smoke-')
    slot = 1 if scenario == 'duplicate-boot' else int(state['instances'][instance]['slot'])
    driver = 'virtio_net' if scenario == 'bad-ena' else 'ena'
    if scenario == 'wrong-nonce':
        nonce = '0' * 64
    imds_instance = 'i-fffffffffffffffff' if scenario == 'wrong-imds-instance' else instance
    probe_version = updated_version if scenario == 'approved-update' else version
    os_id = 'ol' if scenario == 'wrong-os' else 'azurelinux'
    os_release = '3.0' if scenario == 'wrong-release' else '4.0'
    cli = '2.21.8' if scenario == 'wrong-cli' else '2.33.0'
    cloud = 'disabled' if scenario == 'wrong-cloud' else 'done'
    record_line = f'{nonce} uefi {driver} {kernel} {probe_version} {slot:08x}-0000-0000-0000-000000000000 {imds_instance}'
    reply = f'ISOAMI_PROBE_V2 {record_line} {os_id} {os_release} {cli} {cloud}\n'
    if scenario == 'legacy-probe':
        reply = f'ISOAMI_PROBE_V1 {record_line}\n'
    result = {'CommandId': command, 'InstanceId': instance, 'Status': 'Success', 'ResponseCode': 0,
              'Comment': record['Comment'], 'DocumentName': 'AWS-RunShellScript',
              'StandardOutputContent': reply}
else:
    reject(f'unexpected mocked operation: {operation}')
state_file.write_text(json.dumps(state))
print(json.dumps(result))
