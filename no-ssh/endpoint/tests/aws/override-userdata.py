#!/usr/bin/env python3
"""Post-process the cloud-config files of gen-userdata.sh (IMAGE_UNITS=1) for an AMI that does not have the fixed scripts.

The script adds the current scripts and units to the user-data:
  - the scripts go to /etc/mke3/bin (write_files),
  - the unit files go to /etc/systemd/system (bootcmd, then daemon-reload), and replace the units of the image,
  - a test-only unit (postcheck.sh) prints the state of the node to the console after the install.
The script keeps the bootcmd and the runcmd of the generator, so firewalld and sshd follow FIREWALLD and DISABLE_SSHD.
Usage: override-userdata.py <units dir> <scripts dir> <cloud-config file>... [--extra-bootcmd FILE=<cmd>]
The units dir is bootc/mke3/static of bootc-mirantis. The scripts dir is endpoint/files.
"""
import base64, gzip, os, sys, yaml

units_dir, scripts_dir = sys.argv[1], sys.argv[2]
here = os.path.dirname(os.path.abspath(__file__))
postcheck = '--no-postcheck' not in sys.argv
leak = '--leak-token' in sys.argv
pc_env = {}
for a in sys.argv[3:]:
    if a.startswith('--postcheck-env='):
        k, v = a.split('=', 1)[1].split('::', 1)
        pc_env[k] = v.replace(';', '\n') + '\n'
image_mode = '--image' in sys.argv  # the image has the current scripts and units: add only the extra commands
files = [a for a in sys.argv[3:] if not a.startswith('--')]
extra = {}
for a in sys.argv[3:]:
    if a.startswith('--extra-bootcmd'):
        k, v = a.split('=', 1)[1].split('::', 1)
        extra[k] = v

def gz64(data):
    return base64.b64encode(gzip.compress(data, 9, mtime=0)).decode()

def unit_text(name):
    t = open(os.path.join(units_dir, name)).read()
    return (t.replace('/usr/libexec/mke3/join-handler', '/etc/mke3/bin/join-handler')
             .replace('/usr/libexec/mke3/endpoint-install', '/etc/mke3/bin/endpoint-install')
             .replace('/usr/libexec/mke3/endpoint-join', '/etc/mke3/bin/endpoint-join'))

SCRIPTS = {'join-handler': 'join-handler.sh', 'endpoint-install': 'endpoint-install.sh', 'endpoint-join': 'endpoint-join.sh'}
for f in files:
    y = yaml.safe_load(open(f))
    name = os.path.basename(f).split('.')[0]
    paths = [w['path'] for w in y['write_files']]
    is_boot = any(p.startswith('/etc/mke3/install/') for p in paths)
    is_join = any(p.startswith('/etc/mke3/join-client/') for p in paths)
    need = ['endpoint-install', 'join-handler'] if is_boot else ['endpoint-join'] if is_join else []
    units = ['mke3-endpoint-install.service', 'mke3-join-api.service'] if is_boot else ['mke3-endpoint-join.service'] if is_join else []
    for s in ([] if image_mode else need):
        data = open(os.path.join(scripts_dir, SCRIPTS[s]), 'rb').read()
        y['write_files'].append(dict(path='/etc/mke3/bin/' + s, permissions='0755', owner='root:root',
                                     encoding='gz+b64', content=gz64(data)))
    boot = list(y.get('bootcmd', []))
    for u in ([] if image_mode else units):
        boot.append("echo %s | base64 -d | gunzip > /etc/systemd/system/%s" % (gz64(unit_text(u).encode()), u))
    if postcheck:
        y['write_files'].append(dict(path='/etc/mke3/bin/postcheck', permissions='0755', owner='root:root',
                                     encoding='gz+b64', content=gz64(open(os.path.join(here, 'postcheck.sh'), 'rb').read())))
        unit = ('[Unit]\nDescription=Test only: print the state of the node\nAfter=multi-user.target\n'
                '[Service]\nType=simple\nExecStart=/etc/mke3/bin/postcheck\nStandardOutput=journal+console\n')
        boot.append("echo %s | base64 -d | gunzip > /etc/systemd/system/mke3-postcheck.service" % gz64(unit.encode()))
        boot.append('systemctl daemon-reload')
        boot.append('systemctl enable --now --no-block mke3-postcheck.service')
    if postcheck and name in pc_env:
        y['write_files'].append(dict(path='/etc/mke3/postcheck.env', permissions='0644', owner='root:root', content=pc_env[name]))
    if leak and is_boot:
        y['write_files'].append(dict(path='/etc/mke3/bin/leak-token', permissions='0755', owner='root:root',
                                     encoding='gz+b64', content=gz64(open(os.path.join(here, 'leak-token.sh'), 'rb').read())))
        unit = ('[Unit]\nDescription=Test only: print the worker token\nAfter=multi-user.target\n'
                '[Service]\nType=simple\nExecStart=/etc/mke3/bin/leak-token\nStandardOutput=journal+console\n')
        boot.append("echo %s | base64 -d | gunzip > /etc/systemd/system/mke3-leak.service" % gz64(unit.encode()))
        boot.append('systemctl daemon-reload')
        boot.append('systemctl enable --now --no-block mke3-leak.service')
    if name in extra:
        boot.append(extra[name])
    boot.append('systemctl daemon-reload')
    y['bootcmd'] = boot
    out = '#cloud-config\n' + yaml.safe_dump(y, width=10**9)
    open(f, 'w').write(out)
    print('%s: %d bytes' % (f, len(out.encode())))
