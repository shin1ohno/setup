#!/usr/bin/env python3
"""Disable one worker-retirement guard per private copy; require its named test to fail.

Usage: python3 test_mutate_retirement.py --output /absolute/new/directory [--gate N01] [--jobs 2]

Rows N01-N14 follow plan 87a217115737471b section 7: each removes one guard of
`tasks.py retirable`, `retire-worker.sh`, `takeover.py --include-retirement-due`
or the retirement Stop hook, in a copy of cookbooks/claude-code, and runs the one
test that must catch it. A row counts as killed only when that test FAILS on an
assertion (no error, import failure or timeout). The shared retirement gate's own
rows (P01-P07) live in test_mutate_worker_placement.py. Fixtures and fake hc only:
nothing here reads or changes a real terminal or ledger.
"""
import argparse
import concurrent.futures
import difflib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

from test_mutate_worker_placement import _link_or_copy, mutate

RETIRABLE = 'test_retirable.RetirableClassTest.'
RETIRE = 'test_retire_worker.RetireWorkerTest.'
HOOK = 'test_watch.HookSuiteTest.test_retirement_hook'
SCRIPT = 'retire-worker.sh'
RUBY_HOOK = 'cookbooks/claude-code/files/hooks/warn-cos-retirement-due.rb'
GATES = []


def gate(identifier, function, expression, test, replacement='False', module='tasks.py'):
    GATES.append(dict(id=identifier, function=function, expression=expression, replacement=replacement,
                      module=module, test=test))


def text_gate(identifier, module, old, new, test):
    GATES.append(dict(id=identifier, function='text', module=module, old=old, replacement=new, test=test))


gate('N01a-status-classify', 'classify_terminal', 'terminal.get("state") == "live" and status not in SETTLED_STATUSES',
     RETIRABLE + 'test_t05_working_blocked_unknown_or_no_status_is_working_and_never_retired')
text_gate('N01b-status-fresh', SCRIPT, '(data.get("state") == "live" and status in ("done", "idle"))',
          '(data.get("state") == "live")',
          RETIRE + 'test_t21_status_or_identity_change_after_the_check_is_refused_before_kill')
gate('N02-owner', 'classify_terminal', 'task.get("owner") != caller',
     RETIRABLE + 'test_t06_worker_of_another_live_controller_is_foreign')
gate('N03a-owner-absent', 'classify_terminal', 'same_core and row["owner_state"] != "live"',
     RETIRABLE + 'test_t07_worker_of_a_finished_or_absent_owner_is_orphan_with_the_takeover_command')
gate('N03b-owner-same-core', 'classify_terminal', 'theirs[0] == session',
     RETIRABLE + 'test_t08_owner_on_another_core_or_namespace_is_never_orphan', 'True')
gate('N04-anchor', 'classify_terminal', 'name.startswith("cos-anchor-") or labels.get("cos.role") == "anchor"',
     RETIRABLE + 'test_t09_anchor_is_never_listed_for_retirement')
gate('N05a-keep', 'classify_terminal', 'terminal.get("keep") is not False',
     RETIRABLE + 'test_t10_owner_own_terminals_are_not_cos_and_not_listed')
gate('N05b-cos-name', 'classify_terminal', 'not name.startswith("cos-")',
     RETIRABLE + 'test_t10_owner_own_terminals_are_not_cos_and_not_listed')
gate('N06a-identity-classify', 'classify_terminal',
     'not same_allocation(terminal, attempt, member, root, task.get("id"), session, core)',
     RETIRABLE + 'test_t11_identity_mismatch_is_ambiguous')
text_gate('N06b-identity-fresh', SCRIPT,
          'data.get("created_ms") != int(created) or data.get("name") != name or data.get("keep") is True', 'False',
          RETIRE + 'test_t21_status_or_identity_change_after_the_check_is_refused_before_kill')
text_gate('N06c-task-id', SCRIPT, 'mode == "ledger" and row.get("task_id") != task', 'False',
          RETIRE + 'test_t19_retirable_ambiguous_or_another_task_refuses_before_kill')
gate('N07-gate-T12', 'classify_terminal', 'retirement_reason(task, matches)',
     RETIRABLE + 'test_t12_starting_with_unknown_start_is_gate_blocked_naming_recover_start', 'None')
gate('N07-gate-T13', 'classify_terminal', 'retirement_reason(task, matches)',
     RETIRABLE + 'test_t13_reviewing_unobserved_is_gate_blocked_naming_observe', 'None')
gate('N08a-parent-classify', 'classify_terminal', 'parent == mine[1]',
     RETIRABLE + 'test_t15_outside_ledger_workers_need_parent_outcome_and_no_allocation', 'True')
text_gate('N08b-parent-fresh', SCRIPT, 'data.get("parent") != owner_address', 'False',
          RETIRE + 'test_t24_outside_of_another_parent_is_refused')
gate('N09a-outcome-classify', 'classify_terminal', 'labels.get("cos.outcome") in OUTSIDE_OUTCOMES',
     RETIRABLE + 'test_t15_outside_ledger_workers_need_parent_outcome_and_no_allocation', 'True')
gate('N09a-outcome-hook-T40', 'classify_terminal', 'labels.get("cos.outcome") in OUTSIDE_OUTCOMES', HOOK, 'True')
text_gate('N09b-outcome-fresh', SCRIPT, 'labels.get("cos.outcome") not in ("accepted", "cancelled")', 'False',
          RETIRE + 'test_t23_outside_without_an_outcome_label_is_refused')
gate('N10a-labels-classify', 'classify_terminal', 'any((key in labels for key in OUTSIDE_FORBIDDEN_LABELS))',
     RETIRABLE + 'test_t15_outside_ledger_workers_need_parent_outcome_and_no_allocation')
text_gate('N10b-labels-fresh', SCRIPT, 'any(key in labels for key in ("cos.allocation", "herdr.tab", "cos.role"))',
          'False', RETIRE + 'test_t25_outside_with_an_allocation_tab_or_role_label_is_refused')
text_gate('N11-class-before-kill', SCRIPT, 'if row.get("class") not in allowed:', 'if False:',
          RETIRE + 'test_t20_foreign_working_or_gate_blocked_is_refused_before_any_change')
text_gate('N12-hook-policy', RUBY_HOOK,
          'LEDGER_CLASSES.include?(row["class"]) && BLOCKING_TASK_STATES.include?(row["task_state"])',
          'LEDGER_CLASSES.include?(row["class"])', HOOK)
gate('N13-takeover-owner-live', 'retirement_due', "state == 'live'",
     'test_takeover.RetirementDueTakeoverTest.test_t29_a_live_owner_terminal_is_refused_and_nothing_moves',
     module='takeover.py')
gate('N14-root-allow-list', 'allowed_root', 'base in resolved.parents',
     RETIRABLE + 'test_t14_worker_root_is_read_from_its_argv_within_the_allow_list', 'True')


def main():
    cli = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    cli.add_argument('--output', required=True, type=Path)
    cli.add_argument('--gate', action='append', help='Run only gates whose id starts with this prefix.')
    cli.add_argument('--jobs', type=int, default=2)
    args = cli.parse_args()
    if args.jobs < 1:
        raise ValueError('--jobs must be positive')
    args.output.mkdir(parents=True, exist_ok=False, mode=0o700)
    repo = Path(__file__).resolve().parents[6]
    rows = [row for row in GATES if not args.gate or any(row['id'].startswith(g) for g in args.gate)]
    if not rows:
        raise ValueError('no selected gates')
    template = args.output / '_template'
    shutil.copytree(repo / 'cookbooks/claude-code', template / 'cookbooks/claude-code',
                    ignore=shutil.ignore_patterns('__pycache__'))

    def run(name, tests, row=None, timeout=900):
        directory = args.output / name
        copied = directory / 'repo'
        shutil.copytree(template, copied, copy_function=_link_or_copy)
        scripts = copied / 'cookbooks/claude-code/files/skills/chief-of-staff/scripts'
        if row:
            target = copied / row['module'] if '/' in row['module'] else scripts / row['module']
            source = target.read_text()
            changed = mutate(source, row)
            target.unlink()  # a hard link to the template: replace it, never write through it
            target.write_text(changed)
            if row['module'].endswith(('.sh', '.rb')):
                target.chmod(0o755)
            (directory / 'mutation.diff').write_text(''.join(difflib.unified_diff(
                source.splitlines(True), changed.splitlines(True), fromfile=row['module'], tofile=row['id'])))
        env = dict(os.environ, PYTHONDONTWRITEBYTECODE='1', COS_STATE_DIR=str(directory / 'unused-state'))
        env.pop('HC_SOCKET', None)
        result = subprocess.run([sys.executable, '-m', 'unittest', '-v', *tests], cwd=scripts, env=env,
                                capture_output=True, text=True, timeout=timeout)
        output = result.stdout + result.stderr
        (directory / 'output.txt').write_text(output)
        return result.returncode, output

    code, _ = run('baseline', sorted({row['test'] for row in rows}), timeout=3600)
    if code:
        raise RuntimeError('baseline failed; see %s' % (args.output / 'baseline' / 'output.txt'))

    def run_row(row):
        try:
            code, output = run(row['id'], [row['test']], row)
            method = row['test'].rsplit('.', 1)[1]
            killed = (code != 0 and 'FAILED (failures=' in output and '\nERROR:' not in output
                      and not any(text in output for text in ('ImportError:', 'SyntaxError:', 'ModuleNotFoundError:',
                                                              'FileNotFoundError:', 'TimeoutExpired:'))
                      and re.search(r'^FAIL: ' + re.escape(method) + r'\b', output, re.M) is not None)
            return dict(gate=row['id'], module=row['module'], test=row['test'], exit_code=code, killed=killed,
                        log=str(args.output / row['id'] / 'output.txt'))
        except (ValueError, subprocess.TimeoutExpired) as error:
            return dict(gate=row['id'], killed=False, invalid=str(error))

    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
        results = list(pool.map(run_row, rows))
    (args.output / 'summary.json').write_text(json.dumps(results, indent=2) + '\n')
    for result in results:
        print(result['gate'], 'KILLED' if result['killed'] else 'SURVIVED/INVALID', flush=True)
    return 0 if all(result['killed'] for result in results) else 1


if __name__ == '__main__':
    sys.exit(main())
