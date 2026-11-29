#!/usr/bin/env python3
"""Owned worker allocations. The caller holds tasks.py's ledger lock."""
import copy
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import selectors
import stat
import subprocess
import sys
import tempfile
import time

LIMIT = 2 * 1024 * 1024
DOC_LIMIT = 1024 * 1024
CONTROLLER_ENV = {'COS_CONTROLLER_PANE', 'COS_CONTROLLER_SESSION'}


class Conflict(ValueError):
    """A document version changed; reapply the same intent to a fresh value."""


def compact(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'), ensure_ascii=False)


def group_key(owner, target):
    canonical = dict(target, route='herdr1' if target['route'] == 'herdr' else target['route'])
    return hashlib.sha256(compact(dict(creator_owner=owner, **canonical)).encode()).hexdigest()


def directory(path, create=False):
    path = Path(path).absolute()
    for parent in [*reversed(path.parents), path]:
        try:
            info = parent.lstat()
        except FileNotFoundError:
            if not create:
                raise
            parent.mkdir(mode=0o700)
            info = parent.lstat()
        if not stat.S_ISDIR(info.st_mode):
            raise ValueError('directory is not a plain directory: '+str(parent))
    return path


def read_bytes(path, limit=LIMIT):
    path = Path(path)
    if '..' in path.parts:
        raise ValueError('record path cannot traverse parents')
    directory(path.parent)
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError as error:
        raise ValueError('cannot read regular record: '+str(path)) from error
    with os.fdopen(fd, 'rb') as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise ValueError('record is not a regular file: '+str(path))
        data = stream.read(limit + 1)
    if len(data) > limit:
        raise ValueError('record exceeds size limit: '+str(path))
    return data


def write_json(path, value, exclusive=False):
    path = Path(path)
    directory(path.parent, create=True)
    data = (compact(value)+'\n').encode()
    if len(data) > LIMIT:
        raise ValueError('record exceeds size limit')
    if exclusive:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        temporary = None
    else:
        if path.exists() or path.is_symlink():
            read_bytes(path)
        fd, temporary = tempfile.mkstemp(prefix='.placement-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        if temporary:
            os.replace(temporary, path)
        parent_fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            os.fsync(parent_fd)
        finally:
            os.close(parent_fd)
    finally:
        if temporary and os.path.exists(temporary):
            os.unlink(temporary)


def read_registry(root):
    path = Path(root) / 'worker-spaces.json'
    if not path.exists() and not path.is_symlink():
        return {'version': 1, 'groups': {}}
    value = json.loads(read_bytes(path))
    if (not isinstance(value, dict) or value.get('version') != 1
            or not isinstance(value.get('groups'), dict)):
        raise ValueError('invalid worker space registry')
    return value


def save_registry(root, value):
    directory(root, create=True)
    os.chmod(root, 0o700)
    write_json(Path(root) / 'worker-spaces.json', value)


def receipt(path, native_response):
    write_json(path, native_response, exclusive=True)
    return str(path), hashlib.sha256(read_bytes(path)).hexdigest()


def check_receipt(record):
    path, expected = record.get('creation_receipt'), record.get('creation_sha256')
    if not path or not expected or not Path(path).is_absolute():
        raise ValueError('missing creation receipt or hash')
    raw = read_bytes(path)
    if hashlib.sha256(raw).hexdigest() != expected:
        raise ValueError('creation receipt hash changed')
    return json.loads(raw)


def native(argv, env=None, raw=False):
    with tempfile.TemporaryFile() as output, tempfile.TemporaryFile() as errors:
        result = subprocess.run(argv, env=env, stdin=subprocess.DEVNULL,
                                stdout=output, stderr=errors, timeout=10)
        output.seek(0); errors.seek(0)
        data = output.read(LIMIT + 1)
        error = errors.read(1000)
    if len(data) > LIMIT:
        raise ValueError('native response exceeds 2 MiB')
    if result.returncode:
        raise ValueError('native command failed: '+error.decode(errors='replace'))
    return data.decode() if raw else json.loads(data)


def caller_proof(owner):
    caller = Path(os.environ.get('COS_CALLER_CONTEXT',
                  '~/.agents/skills/herdr/caller-context.py')).expanduser()
    proof = native([sys.executable, str(caller), 'resolve'])
    found = proof.get('owner') or (str(proof.get('socket', ''))+'#'+str(proof.get('pane_id', '')))
    if not proof.get('verified') or found != owner:
        raise ValueError('placement requires the verified controller owner')
    return proof


class Connect:
    """One bounded newline JSON-RPC connection; no framed mode or reconnect."""
    def __init__(self, session, env):
        self.session, self.env = session, env
        self.process = None

    def __enter__(self):
        self.errors = tempfile.TemporaryFile()
        self.process = subprocess.Popen(['hc', 'connect', '--session', self.session],
            env=self.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.errors)
        self.deadline = time.monotonic() + 10
        self.buffer, self.total, self.pending = b'', 0, set()
        os.set_blocking(self.process.stdin.fileno(), False)
        os.set_blocking(self.process.stdout.fileno(), False)
        return self

    def request(self, method, params):
        identifier = secrets.token_hex(12)
        self.pending.add(identifier)
        payload = (compact(dict(jsonrpc='2.0', id=identifier, method=method, params=params))+'\n').encode()
        with selectors.DefaultSelector() as poll:
            poll.register(self.process.stdin, selectors.EVENT_WRITE)
            poll.register(self.process.stdout, selectors.EVENT_READ)
            while time.monotonic() < self.deadline:
                while b'\n' in self.buffer:
                    line, self.buffer = self.buffer.split(b'\n', 1)
                    response = json.loads(line)
                    response_id = response.get('id')
                    if response_id not in self.pending:
                        raise ValueError('unexpected document response identity')
                    self.pending.remove(response_id)
                    if response_id != identifier:
                        continue
                    if 'error' in response:
                        error = response['error']
                        if error.get('data', {}).get('kind') == 'conflict':
                            raise Conflict('conflict')
                        raise ValueError('document RPC refused: '+compact(error))
                    return response['result']
                for key, _ in poll.select(max(0, self.deadline-time.monotonic())):
                    if key.fileobj is self.process.stdin:
                        count = os.write(key.fd, payload[:65536])
                        payload = payload[count:]
                        if not payload:
                            poll.unregister(key.fileobj)
                    else:
                        chunk = os.read(key.fd, 65536)
                        if not chunk:
                            raise ValueError('document transport closed; stop mutations')
                        if len(self.buffer) + len(chunk) > LIMIT:
                            raise ValueError('document response exceeds 2 MiB')
                        self.buffer += chunk
        raise TimeoutError('document connection exceeded ten seconds')

    def __exit__(self, *error):
        if self.process:
            self.process.stdin.close()
            self.process.terminate()
            try:
                self.process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=1)
            self.process.stdout.close()
            self.errors.close()


def leaves(value):
    """Read terminal locations without reducing or rewriting unrelated trees."""
    found = []
    if isinstance(value, dict):
        content = value.get('content')
        if isinstance(content, dict) and isinstance(content.get('terminal'), str):
            found.append((value.get('id'), content['terminal']))
        for key, child in value.items():
            if key != 'content':
                found.extend(leaves(child))
    elif isinstance(value, list):
        for child in value:
            found.extend(leaves(child))
    return found


def document_shape(value):
    if value is None:
        return {'spaces': []}
    if len(compact(value).encode()) > DOC_LIMIT:
        raise ValueError('document exceeds 1 MiB')
    if not isinstance(value, dict) or not isinstance(value.get('spaces'), list):
        raise ValueError('unreadable herdr-app document shape')
    space_ids, tab_ids, terminals = set(), set(), set()
    for space in value['spaces']:
        if (not isinstance(space, dict) or not isinstance(space.get('id'), str)
                or space['id'] in space_ids or not isinstance(space.get('tabs'), list)):
            raise ValueError('ambiguous document space')
        space_ids.add(space['id'])
        for tab in space['tabs']:
            if (not isinstance(tab, dict) or not isinstance(tab.get('id'), str)
                    or tab['id'] in tab_ids or not isinstance(tab.get('root'), dict)):
                raise ValueError('ambiguous document tab')
            tab_ids.add(tab['id'])
            for _, address in leaves(tab['root']):
                if address in terminals:
                    raise ValueError('duplicate terminal in document')
                terminals.add(address)
    return copy.deepcopy(value)


def owned_tab(tab):
    root = tab.get('root', {})
    children = root.get('children', [])
    if (root.get('type') != 'row' or len(children) != 1
            or children[0].get('type') != 'block'
            or set(children[0].get('content', {})) != {'terminal'}
            or not isinstance(children[0].get('id'), str)):
        raise ValueError('foreign/mod/split/unrecognized tree in owned space')
    return children[0]['id'], children[0]['content']['terminal']


class Herdr:
    def __init__(self, owner, session, machine, proof):
        self.owner, self.proof, self.machine = owner, proof, machine
        socket, _, pane = owner.rpartition('#')
        if machine:
            profiles = native(['herdr', 'machine', 'list', '--json'])
            profile = [p for p in profiles if p.get('id') == machine and p.get('enabled')]
            if len(profile) != 1 or profile[0].get('session') != session:
                raise ValueError('saved machine ID/session does not match target')
            self.prefix = ['herdr', '--machine', machine]
            endpoint = 'machine:'+machine
        else:
            if (proof.get('socket') != socket or proof.get('pane_id') != pane
                    or proof.get('session') != session):
                raise ValueError('Herdr target differs from caller proof')
            self.prefix = ['herdr', '--session', session]
            endpoint = socket
        self.target = dict(route='herdr1', session=session, socket_or_core=endpoint, machine_id=machine)
        self.controller = pane if not machine else None

    def call(self, *args, raw=False):
        return native([*self.prefix, *args], raw=raw)

    def inventory(self):
        status = self.call('status', 'server', raw=True)
        if not self.machine and ('socket: '+self.target['socket_or_core']) not in status.splitlines():
            raise ValueError('Herdr session does not resolve to owner socket')
        spaces, panes = {}, {}
        for workspace in self.call('workspace', 'list')['result']['workspaces']:
            wid = workspace['workspace_id']
            if wid in spaces:
                raise ValueError('duplicate native workspace')
            tabs = self.call('tab', 'list', '--workspace', wid)['result']['tabs']
            items = self.call('pane', 'list', '--workspace', wid)['result']['panes']
            spaces[wid] = dict(native=workspace, tabs=tabs, panes=items)
            for item in items:
                if item['pane_id'] in panes:
                    raise ValueError('ambiguous native pane inventory')
                item = dict(item, workspace_id=wid)
                panes[item['pane_id']] = item
        if self.controller and self.controller not in panes:
            raise ValueError('verified controller pane is absent')
        return dict(spaces=spaces, panes=panes)

    def create_group(self, group, cwd):
        return self.call('workspace', 'create', '--cwd', cwd, '--label', group['name'], '--no-focus')

    def create_member(self, group, member, cwd, recipe):
        args = ['tab', 'create', '--workspace', group['workspace_id'], '--cwd', cwd,
                '--label', member['label'], '--no-focus']
        for key, value in (recipe or {}).get('env_set', {}).items():
            args += ['--env', key+'='+value]
        return self.call(*args)

    def identities(self, response, member):
        data = response['result']
        pane = data['root_pane']
        pid = pane['pane_id']
        return dict(workspace_id=data.get('workspace', {}).get('workspace_id') or pid.split(':')[0],
                    tab_id=data['tab']['tab_id'], pane=('machine:'+self.machine+'#'+pid if self.machine else pid),
                    native_pane=pid, terminal_id=pane['terminal_id'], created_ms=None)

    def locate(self, member, inventory):
        old = member.get('native_pane', member.get('pane'))
        item = inventory['panes'].get(old)
        if item is not None and item.get('terminal_id') == member.get('terminal_id'):
            return item
        found = [p for p in inventory['panes'].values() if p.get('terminal_id') == member.get('terminal_id')
                 and p.get('name') == member.get('agent_name') and p.get('agent') == member.get('kind')]
        if len(found) == 1:
            return found[0]
        if item is not None or found or any(p.get('name') == member.get('agent_name')
                and p.get('agent') == member.get('kind') for p in inventory['panes'].values()):
            raise ValueError('replaced or ambiguous terminal identity')
        return None

    def anchor_ok(self, anchor, item, check_agent=True):
        if check_agent and item.get('agent'):
            raise ValueError('live_agent')
        if (item.get('terminal_id') != anchor.get('terminal_id')
                or item.get('pane_id') != anchor.get('native_pane')
                or item.get('tab_id') != anchor.get('tab_id')
                or item.get('workspace_id') != anchor.get('workspace_id')):
            raise ValueError('anchor identity or placement changed')
        process = self.call('pane', 'process-info', '--pane', item['pane_id'])['result']['process_info']
        foreground = process.get('foreground_processes')
        if (not isinstance(foreground, list) or len(foreground) != 1
                or not process.get('shell_pid') or foreground[0].get('pid') != process['shell_pid']
                or Path(foreground[0].get('argv', [''])[0]).name not in {'sh', 'bash', 'zsh', 'fish', 'nu'}):
            raise ValueError('anchor foreground is not an unused shell')

    def publish(self, group, member):
        return None


class Hc:
    def __init__(self, owner, session, machine, proof):
        if 'HC_SOCKET' in os.environ:
            raise ValueError('HC_SOCKET override is forbidden')
        self.owner, self.proof = owner, proof
        if (machine or proof.get('server') != session
                or owner != 'hc:'+session+'#'+str(proof.get('terminal_id'))):
            raise ValueError('hc namespace/controller differs from caller proof')
        self.env = dict(os.environ, HC_SESSION=session)
        self.controller = proof['terminal_id']
        status = self.call('server', 'status', '--json')
        self.target = dict(route='hc', session=session, socket_or_core=status['core']['id'], machine_id=None)
        self.check_core()

    def call(self, *args):
        return native(['hc', *args], env=self.env)

    def check_core(self):
        if self.call('server', 'status', '--json')['core']['id'] != self.target['socket_or_core']:
            raise ValueError('hc core was replaced')
        controller = self.call('get', '--json', self.controller)
        if controller.get('address') != self.controller or controller.get('state') != 'live':
            raise ValueError('hc controller is gone')

    def connect(self):
        return Connect(self.target['session'], self.env)

    def attest_connection(self, connection):
        hello = connection.request('hello', {})
        controller = connection.request('terminal.get', {'terminal': self.controller})
        if (hello['core']['id'] != self.target['socket_or_core']
                or controller.get('address') != self.controller or controller.get('state') != 'live'):
            raise ValueError('document connection changed core/controller')

    def inventory(self):
        self.check_core()
        listed = self.call('ls', '--all', '--json')
        if listed.get('hidden_finished') != 0 or any(m.get('state') != 'connected' for m in listed.get('machines', [])):
            raise ValueError('incomplete hc discovery')
        terminals = {}
        for terminal in listed['terminals']:
            address = terminal['address']
            if '/' in address:
                continue
            if address in terminals:
                raise ValueError('duplicate native terminal')
            terminals[address] = terminal
        with self.connect() as connection:
            self.attest_connection(connection)
            doc = connection.request('doc.get', {'name': 'herdr-app'})
        value = document_shape(doc['value'])
        spaces, panes = {}, {}
        for space in value['spaces']:
            spaces[space['id']] = dict(native=space, tabs=space['tabs'], panes=[])
            for tab in space['tabs']:
                for pid, address in leaves(tab['root']):
                    terminal = terminals.get(address, {})
                    item = dict(terminal, pane_id=address, terminal_id=address,
                                workspace_id=space['id'], tab_id=tab['id'], doc_pane=pid)
                    spaces[space['id']]['panes'].append(item)
                    panes[address] = item
        return dict(spaces=spaces, panes=panes, terminals=terminals, document=value)

    def run(self, group, member, cwd, recipe):
        self.check_core()
        labels = self.labels(group, member)
        member['labels'] = labels
        args = ['run', '--json', '--bg', '--name', member['agent_name'], '--cwd', cwd,
                '--parent', self.controller, '--outlive-parent', '--no-notify']
        for key, value in labels.items():
            args += ['--label', key+'='+value]
        if recipe:
            command = ['/usr/bin/env']
            for key in recipe['env_unset']:
                command += ['-u', key]
            command += [key+'='+value for key, value in recipe['env_set'].items()]
            args += ['--', *command, *recipe['argv']]
        response = self.call(*args)
        return response

    def labels(self, group, member):
        labels = {'herdr.space': group['workspace_id'], 'herdr.tab': member['tab_id'], 'cos.owner': group['key']}
        labels.update({'cos.role': 'anchor'} if member['role'] == 'anchor' else {'cos.allocation': member['allocation_id']})
        return labels

    def create_group(self, group, cwd):
        return self.run(group, group['anchor'], cwd, None)

    def create_member(self, group, member, cwd, recipe):
        return self.run(group, member, cwd, recipe)

    def identities(self, response, member):
        return dict(workspace_id=member['workspace_id'], tab_id=member['tab_id'],
                    pane=response['address'], terminal_id=response['address'],
                    core_id=self.target['socket_or_core'], created_ms=response['created_ms'],
                    pid=response.get('pid'), labels=member['labels'], parent=response.get('parent'))

    def verify_terminal(self, member):
        self.check_core()
        item = self.call('get', '--json', member['pane'])
        if (item.get('address') != member['pane'] or item.get('created_ms') != member['created_ms']
                or any(item.get('labels', {}).get(key) != value for key, value in member['labels'].items())
                or item.get('notify') is not False
                or member.get('core_id') != self.target['socket_or_core']
                or item.get('parent') != member.get('parent') or item.get('parent') != member.get('expected_parent')
                or item.get('name') != member.get('agent_name') or item.get('cwd') != member.get('cwd')
                or (member.get('expected_argv') is not None and item.get('argv') != member['expected_argv'])
                or item.get('die_with_parent') is not False):
            raise ValueError('hc native identity/labels/notification differs from receipt')
        return item

    def locate(self, member, inventory):
        item = inventory['terminals'].get(member.get('pane'))
        if item is None or item.get('state') == 'finished':
            return None
        self.verify_terminal(member)
        location = inventory['panes'].get(member['pane'])
        return dict(item, pane_id=member['pane'], terminal_id=member['pane'],
                    workspace_id=location.get('workspace_id') if location else None,
                    tab_id=location.get('tab_id') if location else None,
                    doc_pane=location.get('doc_pane') if location else None)

    def anchor_ok(self, anchor, item, check_agent=True):
        if check_agent and (item.get('reported') or item.get('status') is not None):
            raise ValueError('live_agent')
        response = check_receipt(anchor)
        if (item.get('state') != 'live' or item.get('argv') != response.get('argv')
                or not item.get('argv') or Path(item['argv'][0]).name not in {'sh', 'bash', 'zsh', 'fish', 'nu'}
                or not item.get('pid') or item.get('foreground', {}).get('pid') != item.get('pid')
                or item.get('workspace_id') != anchor['workspace_id'] or item.get('tab_id') != anchor['tab_id']):
            raise ValueError('anchor shell/foreground/location changed')

    def intent(self, value, group, member):
        value = document_shape(value)
        known = {m.get('pane'): m for m in [group['anchor'], *group['members']] if m.get('pane')}
        spaces = [s for s in value['spaces'] if s['id'] == group['workspace_id']]
        if not spaces:
            if any(tab.get('id') == member['tab_id'] for s in value['spaces'] for tab in s['tabs']):
                raise ValueError('foreign tab ID collision')
            space = dict(id=group['workspace_id'], name=group['name'], folder=group['cwd'], tabs=[])
            value['spaces'].append(space)
        else:
            space = spaces[0]
        for tab in space['tabs']:
            pid, address = owned_tab(tab)
            existing = known.get(address)
            if not existing or existing['tab_id'] != tab['id']:
                raise ValueError('foreign/unreceipted terminal in owned space')
            self.verify_terminal(existing)
        if any(address == self.controller for _, address in leaves(space)):
            raise ValueError('controller space is forbidden')
        locations = [(s, t, pid) for s in value['spaces'] for t in s['tabs']
                     for pid, address in leaves(t['root']) if address == member['pane']]
        if locations:
            actual_space, tab, pid = locations[0]
            if actual_space['id'] != space['id'] or tab['id'] != member['tab_id']:
                raise ValueError('terminal was moved; never relocate it')
            tab['name'] = member['label']
            member['doc_pane'] = pid
        else:
            if any(t['id'] == member['tab_id'] for s in value['spaces'] for t in s['tabs']):
                raise ValueError('tab ID holds a different terminal')
            tab = dict(id=member['tab_id'], name=member['label'], root=dict(id=member['tab_id'], type='row',
                children=[dict(id=member['doc_pane'], type='block', content=dict(terminal=member['pane']))]))
            space['tabs'].append(tab)
        space['name'] = group['name']
        if len(compact(value).encode()) > DOC_LIMIT:
            raise ValueError('document exceeds 1 MiB')
        return value

    def publish(self, group, member):
        self.verify_terminal(member)
        with self.connect() as connection:
            for attempt in range(3):
                self.attest_connection(connection)
                current = connection.request('doc.get', {'name': 'herdr-app'})
                candidate = self.intent(current['value'], group, member)
                try:
                    result = connection.request('doc.set', dict(name='herdr-app',
                        version=current['version'], value=candidate))
                    actual = connection.request('doc.get', {'name': 'herdr-app'})
                    if self.intent(actual['value'], group, member) != actual['value']:
                        raise ValueError('publication readback differs from intent')
                    return result
                except Conflict:
                    if attempt == 2:
                        raise ValueError('third document conflict; publication is ambiguous')
                except TimeoutError:
                    # Read-only reconciliation may use a new bounded connection, never another run/set.
                    with self.connect() as readback:
                        self.attest_connection(readback)
                        actual = readback.request('doc.get', {'name': 'herdr-app'})
                    if self.intent(actual['value'], group, member) == actual['value']:
                        return dict(version=actual['version'], reconciled=True)
                    raise ValueError('publication timeout; intent is ambiguous')


def adapter(owner, args):
    proof = caller_proof(owner)
    if args.hc_session:
        return Hc(owner, args.hc_session, getattr(args, 'machine', None), proof)
    return Herdr(owner, args.herdr_session, getattr(args, 'machine', None), proof)


def sanitized(recipe, task, attempt, root, hc=False):
    result = copy.deepcopy(recipe)
    env_set, env_unset = result.get('env_set', {}), result.get('env_unset', [])
    if (not isinstance(env_set, dict) or not isinstance(env_unset, list)
            or any(not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', key) or not isinstance(value, str)
                   for key, value in env_set.items())
            or any(not isinstance(key, str) or not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', key)
                   for key in env_unset)):
        raise ValueError('invalid launch environment')
    result['env_set'] = {key: value for key, value in env_set.items()
                         if key not in CONTROLLER_ENV and not key.startswith('COS_')}
    result['env_unset'] = list(dict.fromkeys([*env_unset, *sorted(CONTROLLER_ENV)]))
    if hc:
        result['env_set']['PATH'] = os.environ['PATH']
    result['env_set'].update(COS_WORKER_TASK_ID=task['id'], COS_WORKER_ATTEMPT=str(attempt['number']),
                             COS_STATE_DIR=str(Path(root).absolute()))
    return result


def launch_recipe(root, task, attempt, args, helper=False):
    path = getattr(args, 'launch_file', None)
    hc = bool(args.hc_session)
    if path:
        path = Path(path)
        task_dir = Path(root) / task['id']
        if not path.is_absolute() or not path.is_relative_to(task_dir):
            raise ValueError('launch file must be contained in this task directory')
        recipe = json.loads(read_bytes(path))
        if (not isinstance(recipe.get('argv'), list) or not recipe['argv']
                or not all(isinstance(arg, str) and '\0' not in arg for arg in recipe['argv'])
                or recipe.get('cwd') != task['cwd']):
            raise ValueError('launch recipe has invalid argv/cwd')
        plan = attempt.get('launch_plan')
        if plan and plan.get('launch_ready'):
            prefix = list(plan['argv'])
            if attempt.get('reuse'):
                session = attempt.get('resume_session')
                if not session or not re.fullmatch(r'[0-9a-f-]{36}', session):
                    raise ValueError('resume requires its observed native UUID')
                prefix[1:1] = ['--resume', session] if attempt['kind'] == 'claude' else ['resume', session]
            wanted = sanitized(plan, task, attempt, root, hc)
            actual = sanitized(recipe, task, attempt, root, hc)
            if (recipe['argv'][:len(prefix)] != prefix
                    or len(recipe['argv']) != len(prefix)+1+len(attempt.get('launch_options', []))
                    or (attempt.get('launch_options') and recipe['argv'][-len(attempt['launch_options']):] != attempt['launch_options'])
                    or actual['env_set'] != wanted['env_set'] or actual['env_unset'] != wanted['env_unset']):
                raise ValueError('launch recipe differs from immutable profile/session/options')
        elif (recipe.get('source') != 'legacy-native' or not recipe.get('fallback_reason')
                or any(recipe.get(field) != attempt.get(field) for field in ('kind', 'model', 'effort', 'profile'))):
            raise ValueError('legacy native launch requires its recorded fallback and model/profile/effort')
        else:
            argv = recipe['argv']
            executable = Path(argv[0]).name
            def flag_value(names, value):
                return any(arg in names and index+1 < len(argv) and argv[index+1] == value
                           for index, arg in enumerate(argv))
            if (executable != attempt['kind'] or not flag_value({'-m', '--model'}, attempt['model'])
                    or (attempt['kind'] == 'claude' and not flag_value({'--effort'}, attempt['effort']))
                    or (attempt['kind'] == 'codex' and not flag_value({'-c', '--config'}, 'model_reasoning_effort='+attempt['effort']))):
                raise ValueError('legacy argv must explicitly match the reserved harness/model/effort')
            if attempt.get('reuse'):
                session = attempt.get('resume_session')
                expected = ['--resume', session] if attempt['kind'] == 'claude' else ['resume', session]
                if not session or argv[1:3] != expected:
                    raise ValueError('legacy resume must preserve the recorded native session')
        if hc and attempt['kind'] == 'codex' and '--no-daemon' not in recipe['argv']:
            raise ValueError('hc Codex requires --no-daemon')
        return sanitized(recipe, task, attempt, root, hc)
    if hc:
        if helper:
            return None
        raise ValueError('hc worker-open requires --launch-file')
    return sanitized(attempt.get('launch_plan') or {}, task, attempt, root)


def history_group(registry, key, generation):
    group = registry['groups'].get(key)
    if group is None:
        raise ValueError('allocation group is absent from registry')
    if group['generation'] == generation:
        return group
    old = [item for item in group.get('history', []) if item['generation'] == generation]
    if len(old) != 1:
        raise ValueError('ambiguous/missing historical generation')
    return old[0]


def validate_record(root, backend, record):
    path = Path(record.get('creation_receipt') or '/')
    if not path.is_relative_to(Path(root).absolute()):
        raise ValueError('foreign receipt path')
    if record.get('role') == 'anchor':
        expected = Path(root) / 'worker-spaces' / record['group_key'] / ('g'+str(record['generation'])) / 'anchor.json'
    else:
        expected = Path(root) / record['task_id'] / ('placement-'+str(record['attempt'])) / (record['allocation_id']+'.json')
    if path != expected:
        raise ValueError('receipt path belongs to another allocation')
    response = check_receipt(record)
    identity = backend.identities(response, record)
    for field in ('workspace_id', 'tab_id', 'pane', 'terminal_id', 'created_ms'):
        if identity.get(field) != record.get(field):
            raise ValueError('creation receipt belongs to another allocation')
    if isinstance(backend, Hc):
        if response.get('labels') != record.get('labels') or response.get('notify') is not False:
            raise ValueError('creation receipt labels/notify disagree')
    return response


def controller_spaces(root, backend, inventory):
    controllers = {backend.controller} if backend.controller else set()
    for path in Path(root).glob('*/task.json'):
        task = json.loads(read_bytes(path))
        owner = task.get('owner', '')
        prefix, _, identity = owner.rpartition('#')
        if ((backend.target['route'] == 'hc' and prefix == 'hc:'+backend.target['session'])
                or (backend.target['route'] == 'herdr1' and prefix == backend.target['socket_or_core'])):
            controllers.add(identity)
    spaces = {item.get('workspace_id') for key, item in inventory['panes'].items() if key in controllers}
    if isinstance(backend, Hc):
        spaces.update(item.get('labels', {}).get('herdr.space') for key, item in inventory['terminals'].items()
                      if key in controllers)
    return spaces


def reconcile_group(root, registry, group, backend, inventory):
    if (group.get('key') != group_key(group['creator_owner'], group['target'])
            or group['target'] != backend.target):
        raise ValueError('group full-key/target identity differs')
    validate_record(root, backend, group['anchor'])
    check_receipt(group)
    if group['workspace_id'] != group['anchor']['workspace_id']:
        raise ValueError('group workspace differs from anchor receipt')
    if group['workspace_id'] in controller_spaces(root, backend, inventory):
        raise ValueError('controller space is forbidden')
    if group['state'] in {'creating', 'ambiguous'}:
        raise ValueError('unresolved creation/publication intent; reconcile before allocation')
    anchor = backend.locate(group['anchor'], inventory)
    if group['workspace_id'] not in inventory['spaces']:
        live = [backend.locate(m, inventory) for m in [group['anchor'], *group['members']] if m.get('pane')]
        group['state'] = 'displaced' if any(live) else 'missing'
        save_registry(root, registry)
        if group['state'] == 'displaced':
            raise ValueError('group layout is absent but native members are live')
        return 'missing'
    if anchor is None:
        group['state'] = 'displaced'
        save_registry(root, registry)
        raise ValueError('anchor is missing or replaced')
    if isinstance(backend, Hc):
        known = {m.get('pane'): m for m in [group['anchor'], *group['members']] if m.get('pane')}
        for tab in inventory['spaces'][group['workspace_id']]['tabs']:
            _, address = owned_tab(tab)
            if address not in known or known[address]['tab_id'] != tab['id']:
                raise ValueError('foreign/unreceipted tab in owned space')
    try:
        backend.anchor_ok(group['anchor'], anchor)
    except ValueError:
        group['state'] = 'displaced'
        save_registry(root, registry)
        raise
    for member in group['members']:
        if not member.get('pane'):
            if member.get('state') != 'reserved':
                raise ValueError('ambiguous member creation intent')
            continue
        validate_record(root, backend, member)
        item = backend.locate(member, inventory)
        if item is not None and (item.get('workspace_id') != member['workspace_id']
                or item.get('tab_id') != member['tab_id'] or item.get('pane_id') != member.get('native_pane', member['pane'])):
            group['state'] = 'displaced'
            group['drift'] = dict(allocation_id=member['allocation_id'], pane=item['pane_id'],
                                  workspace_id=item.get('workspace_id'), tab_id=item.get('tab_id'))
            save_registry(root, registry)
            raise ValueError('live member was moved; preserve original binding')
    if group['state'] == 'displaced':
        raise ValueError('displaced group needs explicit reconciliation')
    return 'ready'


def creation_path(root, member):
    if member['role'] == 'anchor':
        return Path(root) / 'worker-spaces' / member['group_key'] / ('g'+str(member['generation'])) / 'anchor.json'
    return Path(root) / member['task_id'] / ('placement-'+str(member['attempt'])) / (member['allocation_id']+'.json')


def recover_creation(root, backend, member):
    """Only a saved native response can resolve a lost registry/ledger save."""
    path = creation_path(root, member)
    if not path.exists():
        raise ValueError('ambiguous native creation without a saved response; never create again')
    raw = read_bytes(path)
    response = json.loads(raw)
    member.update(creation_receipt=str(path), creation_sha256=hashlib.sha256(raw).hexdigest())
    member.update(backend.identities(response, member))
    validate_record(root, backend, member)


def recover_group(root, registry, group, backend):
    if group['state'] not in {'creating', 'ambiguous'}:
        return
    if group['target'] != backend.target or group['key'] != group_key(group['creator_owner'], group['target']):
        raise ValueError('ambiguous group target differs')
    anchor = group['anchor']
    recover_creation(root, backend, anchor)
    group.update(workspace_id=anchor['workspace_id'], creation_receipt=anchor['creation_receipt'],
                 creation_sha256=anchor['creation_sha256'])
    current = backend.inventory()
    if isinstance(backend, Hc):
        actual = current['document']
        if backend.intent(actual, group, anchor) != actual:
            raise ValueError('anchor publication remains ambiguous; stop without another run/set')
    if group['workspace_id'] in controller_spaces(root, backend, current):
        raise ValueError('controller space is forbidden')
    item = backend.locate(anchor, current)
    if item is None:
        raise ValueError('saved anchor response has no live native identity')
    backend.anchor_ok(anchor, item)
    group['state'] = 'ready'
    save_registry(root, registry)


def new_group(root, registry, key, task, backend, previous=None):
    generation = previous['generation']+1 if previous else 1
    group = dict(key=key, creator_owner=task['owner'], supervisor_owner=task['owner'],
        target=backend.target, generation=generation, state='creating', name='cos-workers-'+key[:12],
        cwd=backend.proof.get('cwd') or os.getcwd(), workspace_id=None, members=[],
        history=previous.get('history', []) + [{k:v for k,v in previous.items() if k != 'history'}] if previous else [])
    anchor = dict(role='anchor', allocation_id='anchor', creator_owner=task['owner'], target=backend.target,
                  group_key=key, generation=generation, label='Workers', kind='shell',
                  agent_name='cos-anchor-'+secrets.token_hex(8), cwd=group['cwd'])
    group['anchor'] = anchor
    if isinstance(backend, Hc):
        group['workspace_id'] = 'cos-workers-'+key+'-g'+str(generation)
        anchor.update(workspace_id=group['workspace_id'], tab_id='cos-anchor-'+secrets.token_hex(16),
                      doc_pane='cos-pane-'+secrets.token_hex(16))
        anchor['labels'] = backend.labels(group, anchor)
        anchor['expected_parent'] = backend.controller
    inventory = backend.inventory()
    for space in inventory['spaces'].values():
        existing = space['native']
        if (existing.get('label') == group['name'] or existing.get('name') == group['name']
                or (group['workspace_id'] and existing.get('id') == group['workspace_id'])):
            raise ValueError('foreign display label/space ID collision; never adopt')
    registry['groups'][key] = group
    save_registry(root, registry)
    path = Path(root) / 'worker-spaces' / key / ('g'+str(generation)) / 'anchor.json'
    try:
        response = backend.create_group(group, group['cwd'])
        anchor['creation_receipt'], anchor['creation_sha256'] = receipt(path, response)
        anchor.update(backend.identities(response, anchor))
        group.update(workspace_id=anchor['workspace_id'], creation_receipt=anchor['creation_receipt'],
                     creation_sha256=anchor['creation_sha256'])
        save_registry(root, registry)
        if isinstance(backend, Hc):
            backend.verify_terminal(anchor)
            anchor['publication_receipt'] = backend.publish(group, anchor)
        current = backend.inventory()
        if group['workspace_id'] in controller_spaces(root, backend, current):
            raise ValueError('controller space is forbidden')
        item = backend.locate(anchor, current)
        if item is None:
            raise ValueError('new anchor did not survive native readback')
        backend.anchor_ok(anchor, item)
        group['state'] = 'ready'
        save_registry(root, registry)
        return group
    except (ValueError, OSError, KeyError, TypeError, subprocess.SubprocessError):
        group['state'] = 'ambiguous'
        save_registry(root, registry)
        raise


def open_allocation(root, task, args, save_task):
    attempt = task['attempts'][-1]
    helper = args.command == 'helper-open'
    backend = adapter(task['owner'], args)
    route = 'herdr1' if attempt.get('route', 'herdr') == 'herdr' else attempt['route']
    if route != backend.target['route']:
        raise ValueError('allocation route differs from reserved attempt')
    recipe = launch_recipe(root, task, attempt, args, helper)
    registry = read_registry(root)
    for old in registry['groups'].values():
        if (old['creator_owner'] == task['owner'] and old['target']['route'] == backend.target['route']
                and old['target']['session'] == backend.target['session'] and not old['target']['machine_id']
                and old['target']['socket_or_core'] != backend.target['socket_or_core']):
            raise ValueError('controller target was replaced; never redirect an existing owner')
    key = group_key(task['owner'], backend.target)
    inventory = backend.inventory()
    if helper:
        ordinal = getattr(args, 'ordinal', None)
        helpers = attempt.setdefault('helpers', [])
        if ordinal is None:
            pending = [h for h in helpers if h.get('placement', {}).get('state') in {'reserved', 'creating', 'started'}]
            ordinal = pending[-1]['ordinal'] if pending else attempt.get('next_helper_ordinal', 1)
        record = next((h for h in helpers if h.get('ordinal') == ordinal), None)
        if record is None:
            if ordinal != attempt.get('next_helper_ordinal', 1):
                raise ValueError('helper ordinal must be the next reserved ordinal')
            record = dict(ordinal=ordinal, kind=getattr(args, 'kind', None) or 'shell', agent=getattr(args, 'agent_name', None))
            helpers.append(record)
            attempt['next_helper_ordinal'] = ordinal+1
    else:
        record = attempt
    member = record.get('placement')
    if member and member.get('generation') is not None:
        if member['target'] != backend.target:
            raise ValueError('allocation target differs from immutable placement')
        group = history_group(registry, member['group_key'], member['generation'])
        if member.get('state') in {'creating', 'started'}:
            recover_creation(root, backend, member)
            group['members'] = [member if m['allocation_id'] == member['allocation_id'] else m for m in group['members']]
            record['watch_required'] = isinstance(backend, Hc)
            save_task(root, task)
            save_registry(root, registry)
            if isinstance(backend, Hc):
                actual = backend.inventory()['document']
                if backend.intent(actual, group, member) != actual:
                    raise ValueError('worker publication remains ambiguous; watcher required, never restart')
            member['state'] = 'ready'
            save_task(root, task)
            save_registry(root, registry)
        if member.get('pane'):
            validate_record(root, backend, member)
            try:
                state = reconcile_group(root, registry, group, backend, inventory)
            except ValueError:
                if group.get('drift', {}).get('allocation_id') == member['allocation_id']:
                    record['placement_drift'] = copy.deepcopy(group['drift'])
                    save_task(root, task)
                raise
            item = backend.locate(member, inventory)
            if state != 'ready' or item is None:
                raise ValueError('old allocation is gone; reconcile attempt before explicit retry')
            if member['state'] != 'ready':
                raise ValueError('recorded native process needs publication reconciliation; never run again')
            return dict(placement=member, helper=record if helper else None, already_open=True, process_created=False)
        if member.get('state') != 'reserved':
            raise ValueError('ambiguous allocation intent; never duplicate native creation')
    elif member is None:
        member = dict(allocation_id=secrets.token_hex(16), group_key=key, generation=None,
            role='helper' if helper else 'worker', task_id=task['id'], attempt=attempt['number'],
            creator_owner=task['owner'], target=backend.target, state='reserved',
            cwd=task['cwd'],
            label=task['id']+'-'+str(attempt['number'])+('-helper'+str(record['ordinal']) if helper else '-worker'),
            agent_name=(record.get('agent') or ('cos-h-'+secrets.token_hex(8))) if helper else attempt['agent'],
            kind=record['kind'])
        record['placement'] = member
        save_task(root, task)
    group = registry['groups'].get(key)
    if group:
        if group['creator_owner'] != task['owner']:
            raise ValueError('foreign creator cannot own this group')
        recover_group(root, registry, group, backend)
        inventory = backend.inventory()
        state = reconcile_group(root, registry, group, backend, inventory)
        if state == 'missing':
            group = new_group(root, registry, key, task, backend, group)
    else:
        group = new_group(root, registry, key, task, backend)
    member.update(generation=group['generation'], workspace_id=group['workspace_id'])
    if isinstance(backend, Hc):
        member.update(tab_id='cos-tab-'+member['allocation_id'], doc_pane='cos-pane-'+member['allocation_id'])
        member['labels'] = backend.labels(group, member)
        member['expected_parent'] = backend.controller
        member['expected_argv'] = (['/usr/bin/env', *[arg for key in recipe['env_unset'] for arg in ['-u', key]],
            *[key+'='+value for key,value in recipe['env_set'].items()], *recipe['argv']] if recipe else None)
        # Collision checks precede run, including foreign labeled terminals outside the document.
        current = backend.inventory()
        if (any(t.get('labels', {}).get('herdr.tab') == member['tab_id'] for t in current['terminals'].values())
                or any(t['id'] == member['tab_id'] for s in current['document']['spaces'] for t in s['tabs'])):
            raise ValueError('reserved tab ID collides with a foreign object')
    member['state'] = 'creating'
    group['members'].append(member)
    save_task(root, task)
    save_registry(root, registry)
    path = Path(root) / task['id'] / ('placement-'+str(attempt['number'])) / (member['allocation_id']+'.json')
    try:
        response = backend.create_member(group, member, task['cwd'], recipe)
        member['creation_receipt'], member['creation_sha256'] = receipt(path, response)
        member.update(backend.identities(response, member))
        member['state'] = 'started'
        record.update(creation_receipt=member['creation_receipt']) if helper else None
        if isinstance(backend, Hc):
            record.update(pane=member['pane'], terminal_id=member['terminal_id'], watch_required=True)
        save_task(root, task)
        save_registry(root, registry)
        member['publication_receipt'] = backend.publish(group, member)
        validate_record(root, backend, member)
        item = backend.locate(member, backend.inventory())
        if item is None or item.get('workspace_id') != member['workspace_id'] or item.get('tab_id') != member['tab_id']:
            raise ValueError('allocation native location readback differs')
        member['state'] = 'ready'
        if helper:
            record.update(pane=member['pane'], terminal_id=member['terminal_id'])
        save_task(root, task)
        save_registry(root, registry)
        return dict(placement=member, helper=record if helper else None, already_open=False,
                    process_created=isinstance(backend, Hc), env_unset=(recipe or {}).get('env_unset', []))
    except (ValueError, OSError, KeyError, TypeError, subprocess.SubprocessError):
        record['watch_required'] = bool(member.get('pane') and isinstance(backend, Hc))
        save_task(root, task)
        save_registry(root, registry)
        raise


def containers(root, args):
    """Read-only eligibility, including positive anchor-only retained groups."""
    backend = adapter(args.owner, args)
    registry = read_registry(root)
    inventory = backend.inventory()
    candidates, refused = [], []
    for key, group in registry['groups'].items():
        if group['target'] != backend.target or group['creator_owner'] != args.owner:
            continue
        try:
            if key != group_key(group['creator_owner'], group['target']):
                raise ValueError('foreign full key')
            validate_record(root, backend, group['anchor'])
            check_receipt(group)
            if group['state'] not in {'ready', 'retained'}:
                raise ValueError('group is missing/displaced/ambiguous')
            if group['workspace_id'] in controller_spaces(root, backend, inventory):
                raise ValueError('controller')
            space = inventory['spaces'].get(group['workspace_id'])
            if space is None:
                raise ValueError('missing group')
            items = space['panes']
            for item in items:
                if (item.get('agent') or item.get('reported') or item.get('status') is not None):
                    raise ValueError('live_agent')
            anchor = backend.locate(group['anchor'], inventory)
            if anchor is None:
                raise ValueError('missing anchor')
            backend.anchor_ok(group['anchor'], anchor, check_agent=False)
            if (len(items) != 1 or len(space['tabs']) != 1
                    or items[0].get('terminal_id') != group['anchor']['terminal_id']):
                raise ValueError('foreign/unreceipted/live non-anchor occupant')
            if isinstance(backend, Hc):
                owned_tab(space['tabs'][0])
                hidden = [t for t in inventory['terminals'].values()
                    if t.get('state') == 'live' and t.get('labels', {}).get('herdr.space') == group['workspace_id']
                    and t.get('address') != group['anchor']['pane']]
                if hidden:
                    raise ValueError('foreign/unreceipted terminal outside document')
            candidates.append(dict(group_key=key, workspace_id=group['workspace_id'],
                generation=group['generation'], retained='conditional_container_close_unavailable'))
        except (ValueError, KeyError, TypeError) as error:
            refused.append(dict(group_key=key, reason=str(error)))
    return dict(candidates=candidates, refused=refused, read_only=True,
                retained='conditional_container_close_unavailable')


def validate_binding(root, task, record, pane, terminal_id, kind=None, name=None):
    from types import SimpleNamespace
    member = record['placement']
    target = member['target']
    args = SimpleNamespace(hc_session=target['session'] if target['route'] == 'hc' else None,
                           herdr_session=target['session'] if target['route'] == 'herdr1' else None,
                           machine=target['machine_id'])
    backend = adapter(task['owner'], args)
    if backend.target != target or pane != member.get('pane') or terminal_id != member.get('terminal_id'):
        raise ValueError('binding differs from allocation receipt/target')
    validate_record(root, backend, member)
    group = history_group(read_registry(root), member['group_key'], member['generation'])
    inventory = backend.inventory()
    if member['workspace_id'] in controller_spaces(root, backend, inventory):
        raise ValueError('cannot bind a controller space')
    item = backend.locate(member, inventory)
    if (item is None or item.get('workspace_id') != member['workspace_id']
            or item.get('tab_id') != member['tab_id'] or group['state'] != 'ready'):
        raise ValueError('allocation moved or disappeared; never rebind')
    if kind and kind != 'shell':
        if isinstance(backend, Herdr):
            agent = backend.call('agent', 'get', member.get('native_pane', pane))['result']['agent']
            if agent.get('agent') != kind or agent.get('name') != name or agent.get('terminal_id') != terminal_id:
                raise ValueError('helper live kind/name/terminal differs')
        elif item.get('name') != name or member['kind'] != kind:
            raise ValueError('hc helper live name/kind differs')


def settlement_location(root, record, pane):
    member = record['placement']
    try:
        check_receipt(member)
        group = history_group(read_registry(root), member['group_key'], member['generation'])
        return (group['state'] == 'ready' and not record.get('placement_drift')
                and pane.get('pane_id') == member.get('native_pane', member['pane'])
                and pane.get('tab_id') == member['tab_id']
                and pane.get('workspace_id', member['workspace_id']) == member['workspace_id']
                and pane.get('terminal_id') == member['terminal_id'])
    except (ValueError, OSError, KeyError, TypeError):
        return False


def transfer_supervision(root, task, successor):
    registry = read_registry(root)
    changed = False
    for attempt in task.get('attempts', []):
        for record in [attempt, *attempt.get('helpers', [])]:
            member = record.get('placement')
            if not member:
                continue
            check_receipt(member)
            group = history_group(registry, member['group_key'], member['generation'])
            if group['key'] != group_key(group['creator_owner'], group['target']) or member['target'] != group['target']:
                raise ValueError('handoff placement target/creator differs')
            found = [m for m in group['members'] if m['allocation_id'] == member['allocation_id']
                     and m['task_id'] == task['id'] and m['attempt'] == attempt['number']]
            if len(found) != 1 or any(found[0].get(k) != member.get(k) for k in
                    ('creator_owner', 'target', 'pane', 'terminal_id', 'creation_receipt', 'creation_sha256')):
                raise ValueError('handoff has no matching immutable allocation')
            found[0]['supervisor_owner'] = successor
            group['supervisor_owner'] = successor
            changed = True
    if changed:
        save_registry(root, registry)
