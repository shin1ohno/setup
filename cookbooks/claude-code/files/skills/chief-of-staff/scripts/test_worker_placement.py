"""Observe allocation commands, native identities and the receiving topology."""
import copy
import json
import os
from pathlib import Path
import tempfile
import unittest
import subprocess
from unittest.mock import patch

import tasks


class NativeWorld:
    """A receiver: creation changes topology/focus, never just an exit code."""
    def __init__(self, route='herdr1'):
        self.route = route
        self.owner = '/fixture/socket#w1:p1' if route == 'herdr1' else 'hc:fixture#t1'
        self.proof = dict(verified=True, owner=self.owner, socket='/fixture/socket',
                          pane_id='w1:p1', workspace_id='w1', tab_id='w1:t1',
                          session='fixture', server='fixture', terminal_id='t1')
        self.calls = []
        self.next = 10
        self.core = 'fixture-core'
        self.conflicts = 0
        self.version = 4
        self.fail_after = None
        self.doc_timeout = False
        self.focus = ('w1', 'w1:t1', 'w1:p1')
        self.input = '所有者の書きかけです'.encode()
        self.geometry = {'w1:p1': (0, 0, 120, 40, False)}
        self.spaces = [dict(workspace_id='w1', label='owner')]
        self.tabs = {'w1': [dict(tab_id='w1:t1')]}
        self.panes = [dict(workspace_id='w1', tab_id='w1:t1', pane_id='w1:p1',
                           terminal_id='controller', agent='codex', agent_status='working')]
        self.terminals = {'t1': self.terminal('t1', {'herdr.space': 'owner',
                                                    'herdr.tab': 'owner-tab'}, status={'state': 'working'})}
        self.doc = dict(unknown={'order': [3, 1, 2]}, selection='owner', spaces=[dict(
            id='owner', name='Owner', folder='/owner', extension=42,
            tabs=[dict(id='owner-tab', name='Owner', root=dict(id='owner-tab', type='row',
                children=[dict(id='owner-pane', type='block', content=dict(terminal='t1'))]))])])

    def terminal(self, address, labels, **extra):
        return dict(address=address, created_ms=self.next, pid=self.next,
                    argv=['/bin/zsh'], cwd='/fixture', state='live', status=None,
                    reported=False, labels=labels, notify=False, parent='t1',
                    die_with_parent=False, foreground=dict(pid=self.next, argv=['/bin/zsh']), **extra) if not extra else {
                        **self.terminal(address, labels), **extra}

    def native(self, argv, env=None, raw=False):
        self.calls.append(copy.deepcopy(argv))
        if argv[-1] == 'resolve':
            return copy.deepcopy(self.proof)
        if argv[0] == 'herdr':
            if argv[1:3] == ['machine', 'list']:
                return [dict(id='machine-id', session='remote', enabled=True)]
            args = argv[3:]
            if args == ['status', 'server']:
                return 'socket: /fixture/socket\n'
            if args == ['workspace', 'list']:
                return {'result': {'workspaces': copy.deepcopy(self.spaces)}}
            if args[:2] == ['tab', 'list']:
                return {'result': {'tabs': copy.deepcopy(self.tabs[args[-1]])}}
            if args[:2] == ['pane', 'list']:
                return {'result': {'panes': copy.deepcopy([p for p in self.panes if p['workspace_id'] == args[-1]])}}
            if args[:2] == ['pane', 'process-info']:
                pane = next(p for p in self.panes if p['pane_id'] == args[-1])
                shell = pane.get('shell', True)
                return {'result': {'process_info': dict(shell_pid=1,
                    foreground_processes=[dict(pid=1 if shell else 2, argv=['/bin/zsh' if shell else 'vim'])])}}
            if args[:2] in (['workspace', 'create'], ['tab', 'create']):
                self.next += 1
                wid = 'w' + str(self.next) if args[0] == 'workspace' else args[args.index('--workspace')+1]
                tid, pid = wid+':t'+str(self.next), wid+':p'+str(self.next)
                if args[0] == 'workspace':
                    self.spaces.append(dict(workspace_id=wid, label=args[args.index('--label')+1]))
                    self.tabs[wid] = []
                self.tabs[wid].append(dict(tab_id=tid))
                pane = dict(workspace_id=wid, tab_id=tid, pane_id=pid,
                            terminal_id='term'+str(self.next), agent=None, agent_status='unknown')
                self.panes.append(pane)
                self.geometry[pid] = (0, 0, 120, 40, False)
                if '--no-focus' not in args:
                    self.focus = (wid, tid, pid)
                if self.fail_after == args[0]:
                    raise ValueError('native response lost after creation')
                return {'result': dict(workspace=dict(workspace_id=wid), tab=dict(tab_id=tid), root_pane=copy.deepcopy(pane))}
            if args[:2] == ['pane', 'split']:
                self.geometry['w1:p1'] = (0, 0, 60, 40, False)
                raise AssertionError('allocation split the receiving controller')
            if args[:2] in (['agent', 'get'], ['pane', 'get']):
                pane = next(p for p in self.panes if p['pane_id'] == args[-1] or p.get('name') == args[-1])
                return {'result': {'agent' if args[0] == 'agent' else 'pane': copy.deepcopy(pane)}}
        if argv[0] == 'hc':
            assert env['HC_SESSION'] == 'fixture'
            args = argv[1:]
            if args == ['server', 'status', '--json']:
                return dict(core=dict(id=self.core))
            if args[:2] == ['get', '--json']:
                return copy.deepcopy(self.terminals[args[2]])
            if args[:2] == ['ls', '--all']:
                return dict(terminals=copy.deepcopy(list(self.terminals.values())), machines=[], hidden_finished=0)
            if args[0] == 'run':
                self.next += 1
                labels = dict(args[i+1].split('=', 1) for i, v in enumerate(args) if v == '--label')
                address = 't'+str(self.next)
                terminal = self.terminal(address, labels,
                    name=args[args.index('--name')+1], cwd=args[args.index('--cwd')+1],
                    parent=args[args.index('--parent')+1], notify='--no-notify' not in args,
                    die_with_parent='--outlive-parent' not in args)
                if '--' in args:
                    terminal['argv'] = args[args.index('--')+1:]
                    terminal['foreground']['argv'] = terminal['argv']
                self.terminals[address] = terminal
                if terminal['notify']:
                    self.input += b'parent note'
                if self.fail_after == 'run':
                    raise ValueError('native response lost after creation')
                return copy.deepcopy(terminal)
        raise AssertionError('unsupported native command: '+repr(argv))

    def rpc(self, method, params):
        self.calls.append(['rpc', method, copy.deepcopy(params)])
        if method == 'hello':
            return dict(core=dict(id=self.core))
        if method == 'terminal.get':
            return copy.deepcopy(self.terminals[params['terminal']])
        if method == 'doc.get':
            return dict(version=self.version, value=copy.deepcopy(self.doc))
        if method == 'doc.set':
            import placement
            if self.conflicts:
                self.conflicts -= 1
                self.version += 1
                self.doc['concurrent'] = self.version
                raise placement.Conflict('conflict')
            assert params['version'] == self.version
            assert params['name'] == 'herdr-app'
            self.doc = copy.deepcopy(params['value'])
            self.version += 1
            if self.doc_timeout:
                self.doc_timeout = False
                raise TimeoutError('set response lost')
            return dict(version=self.version)
        raise AssertionError('unsupported RPC: '+method)


class PlacementTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.owner = '/fixture/socket#w1:p1'

    def world(self, route='herdr1'):
        import placement
        world = NativeWorld(route)
        self.owner = world.owner
        self.addCleanup(patch.stopall)
        patch.object(placement, 'native', world.native).start()
        patch.object(placement.Connect, 'request', lambda connection, method, params: world.rpc(method, params)).start()
        patch.object(placement.Connect, '__enter__', lambda connection: connection).start()
        patch.object(placement.Connect, '__exit__', lambda *args: None).start()
        patch.dict(os.environ, {}, clear=False).start()
        os.environ.pop('HC_SOCKET', None)
        os.environ['HC_SESSION'] = 'fixture'
        return world

    def task(self, route='herdr1'):
        new = tasks.run(tasks.parser().parse_args(['new', '--owner', self.owner,
            '--topic', 'fixture', '--cwd', str(self.root), '--scope', 'fixture',
            '--acceptance', 'fixture', '--linear-waiver', 'fixture owner waiver']), self.root)['task']
        plan = self.root / ('plan-'+new['id']+'.json')
        recipe = dict(route=route, harness='codex', profile='dev', launch_ready=True,
                      argv=['codex', '--no-daemon', '-m', 'model', '-c', 'model_reasoning_effort=low'],
                      env_set={}, env_unset=[])
        plan.write_text(json.dumps(recipe))
        tasks.run(tasks.parser().parse_args(['attempt', new['id'], '--owner', self.owner,
            '--kind', 'codex', '--model', 'model', '--effort', 'low', '--profile', 'dev',
            '--route', route, '--plan', str(plan), '--reason', 'fixture']), self.root)
        return new['id']

    def open(self, task, route='herdr1', command='worker-open', extra=()):
        argv = [command, task, '--owner', self.owner,
                '--hc-session' if route == 'hc' else '--herdr-session', 'fixture', *extra]
        if route == 'hc' and command == 'worker-open':
            recipe = tasks.run(tasks.parser().parse_args(['launch-command', task,
                '--owner', self.owner, '--prompt', 'fixture prompt']), self.root)
            path = self.root / task / 'launch-1.json'
            path.write_text(json.dumps(recipe))
            argv += ['--launch-file', str(path)]
        return tasks.run(tasks.parser().parse_args(argv), self.root)

    def creates(self, world):
        return [c for c in world.calls if 'create' in c or (c[0] == 'hc' and c[1] == 'run')]

    def test_target_proof_refuses_before_mutation(self):
        world = self.world()
        task = self.task()
        for field, bad in [('verified', False), ('socket', '/other'), ('session', 'other'),
                           ('pane_id', 'w1:p9'), ('owner', '/other#w1:p1')]:
            original = world.proof[field]
            world.proof[field] = bad
            with self.assertRaises(ValueError):
                self.open(task)
            self.assertEqual(self.creates(world), [])
            world.proof[field] = original
        world.panes = []
        with self.assertRaises(ValueError):
            self.open(task)
        self.assertEqual(self.creates(world), [])

    def test_group_and_allocation_reuse(self):
        import placement
        world = self.world()
        task = self.task()
        first = self.open(task)
        repeated = self.open(task)
        self.assertFalse(first['already_open'])
        self.assertTrue(repeated['already_open'])
        self.assertEqual(first['placement'], repeated['placement'])
        other = self.open(self.task())
        self.assertEqual(first['placement']['workspace_id'], other['placement']['workspace_id'])
        self.assertNotEqual(first['placement']['tab_id'], other['placement']['tab_id'])
        self.assertEqual(sum(c[3:5] == ['workspace', 'create'] for c in world.calls), 1)
        self.assertEqual(sum(c[3:5] == ['tab', 'create'] for c in world.calls), 2)
        group = next(iter(placement.read_registry(self.root)['groups'].values()))
        self.assertEqual(group['anchor']['role'], 'anchor')
        self.assertNotEqual(group['anchor']['pane'], first['placement']['pane'])

    def test_native_creation_response_loss_never_duplicates(self):
        world = self.world()
        task = self.task()
        world.fail_after = 'workspace'
        with self.assertRaises(ValueError):
            self.open(task)
        before = self.creates(world)
        world.fail_after = None
        with self.assertRaises(ValueError):
            self.open(task)
        self.assertEqual(self.creates(world), before)

    def test_receipt_and_anchor_identity_refuse_reuse(self):
        import placement
        world = self.world()
        self.open(self.task())
        group = next(iter(placement.read_registry(self.root)['groups'].values()))
        anchor = next(p for p in world.panes if p['pane_id'] == group['anchor']['pane'])
        registry = (self.root / 'worker-spaces.json').read_bytes()
        for field, bad in [('terminal_id', 'replacement'), ('agent', 'codex'), ('shell', False),
                           ('tab_id', 'moved')]:
            old = copy.deepcopy(anchor)
            (self.root / 'worker-spaces.json').write_bytes(registry)
            anchor[field] = bad
            with self.assertRaises(ValueError):
                self.open(self.task())
            anchor.clear(); anchor.update(old)
        (self.root / 'worker-spaces.json').write_bytes(registry)
        self.open(self.task())  # The anchor test cannot pass by always refusing reuse.
        Path(group['creation_receipt']).write_text('{}')
        before = self.creates(world)
        with self.assertRaises(ValueError):
            self.open(self.task())
        self.assertEqual(self.creates(world), before)

    def test_controller_and_focused_worker_geometry_unchanged(self):
        world = self.world()
        original = (world.focus, copy.deepcopy(world.geometry), world.input)
        first = self.open(self.task())['placement']
        self.assertEqual((world.focus, {k:world.geometry[k] for k in original[1]}, world.input), original)
        world.focus = (first['workspace_id'], first['tab_id'], first['pane'])
        before = (world.focus, copy.deepcopy(world.geometry), world.input)
        self.open(self.task())
        self.assertEqual((world.focus, {k:world.geometry[k] for k in before[1]}, world.input), before)

    def test_hc_exact_labels_native_identity_and_cas(self):
        world = self.world('hc')
        original = copy.deepcopy(world.doc)
        world.conflicts = 2
        first = self.open(self.task('hc'), 'hc')['placement']
        worker = world.terminals[first['pane']]
        self.assertEqual(worker['labels']['herdr.space'], first['workspace_id'])
        self.assertEqual(worker['labels']['herdr.tab'], first['tab_id'])
        self.assertEqual(worker['labels']['cos.allocation'], first['allocation_id'])
        self.assertFalse(worker['notify'])
        self.assertFalse(worker['die_with_parent'])
        self.assertEqual(worker['parent'], 't1')
        self.assertEqual(world.doc['spaces'][0], original['spaces'][0])
        self.assertEqual(world.doc['selection'], original['selection'])
        self.assertEqual(world.doc['unknown'], original['unknown'])
        owned = world.doc['spaces'][1]
        self.assertEqual(owned['id'], first['workspace_id'])
        self.assertEqual(len(owned['tabs']), 2)
        self.assertTrue(owned['name'].startswith('cos-workers-'))
        self.assertIn('concurrent', world.doc)
        self.assertEqual(world.input, '所有者の書きかけです'.encode())
        repeated = self.open(first['task_id'], 'hc')
        self.assertTrue(repeated['already_open'])
        self.assertEqual(len([c for c in self.creates(world) if c[0] == 'hc']), 2)

    def test_owner_closed_group_preserves_old_bindings(self):
        import placement
        world = self.world()
        task = self.task()
        original = self.open(task)['placement']
        wid = original['workspace_id']
        world.spaces = [s for s in world.spaces if s['workspace_id'] != wid]
        world.tabs.pop(wid)
        world.panes = [p for p in world.panes if p['workspace_id'] != wid]
        calls = self.creates(world)
        with self.assertRaises(ValueError):
            self.open(task)
        self.assertEqual(self.creates(world), calls)
        replacement = self.open(self.task())['placement']
        self.assertEqual(replacement['generation'], 2)
        self.assertNotEqual(replacement['workspace_id'], wid)
        self.assertEqual(tasks.read_task(self.root, task)['attempts'][0]['placement'], original)
        group = next(iter(placement.read_registry(self.root)['groups'].values()))
        self.assertEqual(group['history'][0]['generation'], 1)
        self.assertEqual(group['history'][0]['state'], 'missing')

    def test_moved_member_is_drift_and_never_rebound(self):
        world = self.world()
        task = self.task()
        original = self.open(task)['placement']
        worker = next(p for p in world.panes if p['pane_id'] == original['pane'])
        worker.update(pane_id='w1:p99', tab_id='w1:t1', workspace_id='w1',
                      name=tasks.read_task(self.root, task)['attempts'][0]['agent'],
                      agent='codex', agent_status='working')
        calls = self.creates(world)
        with self.assertRaises(ValueError):
            self.open(task)
        current = tasks.read_task(self.root, task)['attempts'][0]
        self.assertEqual(current['placement'], original)
        self.assertEqual(current['placement_drift']['pane'], 'w1:p99')
        self.assertEqual(self.creates(world), calls)
        self.assertFalse(any('move' in c or 'rebind' in c for c in world.calls))

    def preview(self, route='herdr1'):
        argv = ['closable', '--containers', '--owner', self.owner,
                '--hc-session' if route == 'hc' else '--herdr-session', 'fixture']
        return tasks.run(tasks.parser().parse_args(argv), self.root)

    def test_empty_anchor_positive_and_every_live_agent_negative(self):
        for route in ['herdr1', 'hc']:
            with self.subTest(route=route):
                patch.stopall()
                self.root = Path(self.tmp.name) / route
                self.root.mkdir(mode=0o700)
                world = self.world(route)
                first = self.open(self.task(route), route)['placement']
                if route == 'herdr1':
                    world.panes = [p for p in world.panes if p['pane_id'] != first['pane']]
                    world.tabs[first['workspace_id']] = [t for t in world.tabs[first['workspace_id']] if t['tab_id'] != first['tab_id']]
                    anchor = next(p for p in world.panes if p['workspace_id'] == first['workspace_id'])
                else:
                    del world.terminals[first['pane']]
                    world.doc['spaces'][1]['tabs'] = world.doc['spaces'][1]['tabs'][:1]
                    anchor = world.terminals[world.doc['spaces'][1]['tabs'][0]['root']['children'][0]['content']['terminal']]
                self.assertEqual(len(self.preview(route)['candidates']), 1)
                for status in ['working', 'idle', 'done', 'blocked', 'unknown']:
                    if route == 'herdr1':
                        anchor.update(agent='codex', agent_status=status)
                    else:
                        anchor.update(status={'state': status}, reported=True)
                    observed = self.preview(route)
                    self.assertEqual(observed['candidates'], [])
                    self.assertIn('live_agent', str(observed['refused']))
                self.assertFalse(any('close' in c or 'kill' in c or 'rm' in c for c in world.calls))

    def test_hc_target_override_replacement_and_missing_controller(self):
        world = self.world('hc')
        task = self.task('hc')
        with patch.dict(os.environ, HC_SOCKET='/other'):
            with self.assertRaises(ValueError):
                self.open(task, 'hc')
        self.assertEqual(self.creates(world), [])
        world.terminals['t1']['state'] = 'finished'
        with self.assertRaises(ValueError):
            self.open(task, 'hc')
        self.assertEqual(self.creates(world), [])
        world.terminals['t1']['state'] = 'live'
        self.open(task, 'hc')
        before = self.creates(world)
        world.core = 'replacement-core'
        with self.assertRaises(ValueError):
            self.open(task, 'hc')
        self.assertEqual(self.creates(world), before)

    def test_hc_timeout_reads_back_and_never_restarts(self):
        world = self.world('hc')
        world.doc_timeout = True
        task = self.task('hc')
        first = self.open(task, 'hc')
        self.assertEqual(len([c for c in self.creates(world) if c[0] == 'hc']), 2)
        self.assertTrue(self.open(task, 'hc')['already_open'])
        self.assertEqual(first['placement']['pane'], tasks.read_task(self.root, task)['attempts'][0]['placement']['pane'])

    def test_hc_third_conflict_stops_and_preserves_terminal(self):
        world = self.world('hc')
        task = self.task('hc')
        world.conflicts = 3
        with self.assertRaises(ValueError):
            self.open(task, 'hc')
        self.assertEqual(len([c for c in self.creates(world) if c[0] == 'hc']), 1)
        self.assertEqual(len([c for c in world.calls if c[:2] == ['rpc', 'doc.set']]), 3)
        self.assertEqual(len(world.terminals), 2)
        self.assertFalse(any('kill' in c or 'rm' in c for c in world.calls))

    def test_saved_creation_receipt_recovers_a_failed_ledger_save(self):
        import placement
        world = self.world()
        task = self.task()
        original = tasks.save_task
        injected = []
        def saving(root, record):
            member = record['attempts'][-1].get('placement', {})
            if member.get('state') == 'started' and not injected:
                injected.append(True)
                raise OSError('injected ledger save failure after native creation')
            return original(root, record)
        with patch.object(tasks, 'save_task', saving):
            with self.assertRaises(OSError):
                self.open(task)
        before = self.creates(world)
        recovered = self.open(task)
        self.assertTrue(recovered['already_open'])
        self.assertEqual(self.creates(world), before)
        self.assertEqual(recovered['placement']['state'], 'ready')
        placement.check_receipt(recovered['placement'])

    def test_saved_anchor_receipt_recovers_without_second_workspace(self):
        import placement
        world = self.world()
        task = self.task()
        original = placement.save_registry
        def saving(root, registry):
            group = next(iter(registry['groups'].values()))
            if group.get('creation_receipt'):
                raise OSError('injected post-create registry save failure')
            return original(root, registry)
        with patch.object(placement, 'save_registry', saving):
            with self.assertRaises(OSError):
                self.open(task)
        self.assertEqual(sum(c[3:5] == ['workspace', 'create'] for c in world.calls), 1)
        opened = self.open(task)
        self.assertFalse(opened['already_open'])
        self.assertEqual(sum(c[3:5] == ['workspace', 'create'] for c in world.calls), 1)
        self.assertEqual(sum(c[3:5] == ['tab', 'create'] for c in world.calls), 1)

    def test_foreign_label_and_missing_receipt_cannot_be_adopted(self):
        import placement
        world = self.world()
        target = dict(route='herdr1', session='fixture', socket_or_core='/fixture/socket', machine_id=None)
        key = placement.group_key(self.owner, target)
        world.spaces.append(dict(workspace_id='w9', label='cos-workers-'+key[:12]))
        world.tabs['w9'] = []
        with self.assertRaises(ValueError):
            self.open(self.task())
        self.assertEqual(self.creates(world), [])
        world.spaces.pop(); del world.tabs['w9']
        first = self.open(self.task())
        Path(first['placement']['creation_receipt']).unlink()
        before = self.creates(world)
        with self.assertRaises(ValueError):
            self.open(first['placement']['task_id'])
        self.assertEqual(self.creates(world), before)

    def test_hc_foreign_tree_refuses_before_another_native_run(self):
        world = self.world('hc')
        first = self.open(self.task('hc'), 'hc')
        before = self.creates(world)
        world.doc['spaces'][1]['tabs'].append(dict(id='foreign-tab', name='foreign',
            root=dict(id='foreign-root', type='block', content={'mod':'foreign'})))
        with self.assertRaises(ValueError):
            self.open(self.task('hc'), 'hc')
        self.assertEqual(self.creates(world), before)
        self.assertEqual(first['placement']['workspace_id'], world.doc['spaces'][1]['id'])

    def test_worker_open_parser_preserves_native_target(self):
        choices = tasks.parser()._subparsers._group_actions[0].choices
        self.assertIn('worker-open', choices)
        args = tasks.parser().parse_args(['worker-open', 'a'*16, '--owner', self.owner,
                                          '--herdr-session', 'fixture'])
        self.assertEqual(args.herdr_session, 'fixture')
        self.assertIsNone(args.hc_session)

    def test_registry_read_does_not_create_state(self):
        import placement
        missing = self.root / 'missing'
        self.assertEqual(placement.read_registry(missing), {'version': 1, 'groups': {}})
        self.assertFalse(missing.exists())

    def test_canonical_target_is_full_and_route_normalized(self):
        import placement
        target = dict(route='herdr', session='fixture', socket_or_core='/fixture/socket',
                      machine_id=None)
        key = placement.group_key(self.owner, target)
        self.assertEqual(len(key), 64)
        target['route'] = 'herdr1'
        self.assertEqual(key, placement.group_key(self.owner, target))
        for field, value in [('session', 'other'), ('socket_or_core', '/other/socket'),
                             ('machine_id', 'saved-machine')]:
            other = dict(target, **{field: value})
            self.assertNotEqual(key, placement.group_key(self.owner, other))
        self.assertNotEqual(key, placement.group_key('/fixture/socket#w1:p2', target))

    def test_registry_refuses_symlink_fifo_and_oversize(self):
        import placement
        registry = self.root / 'worker-spaces.json'
        other = self.root / 'other'
        other.write_text('{"version":1,"groups":{}}')
        registry.symlink_to(other)
        with self.assertRaises(ValueError):
            placement.read_registry(self.root)
        registry.unlink()
        os.mkfifo(registry)
        with self.assertRaises(ValueError):
            placement.read_registry(self.root)
        registry.unlink()
        registry.write_bytes(b' ' * (2*1024*1024+1))
        with self.assertRaises(ValueError):
            placement.read_registry(self.root)


if __name__ == '__main__':
    unittest.main()
