#!/usr/bin/env python3
"""Run focused quota/agy mutations in private copies and retain their evidence."""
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

SOURCE = Path(__file__).resolve().parent
MUTATIONS = [
    ('codex_resume_bound_reservation', 'tasks.py', "if (not session or binding.get('session') != session\n            or placement.verify_policy_binding(root, task, previous, binding) is not True):", 'if False:', 'test_worker_placement.PlacementTest.test_codex_frozen_prompt_carries_brief_and_exact_nonce_line'),
    ('codex_resume_prior_inode', 'quota.py', "if (before.st_dev, before.st_ino) != (previous.get('device'), previous.get('inode')):", 'if False:', 'test_quota.CodexFrozenSessionTest.test_resume_requires_bound_original_and_new_nonce_turn'),
    ('codex_resume_original_prompt', 'quota.py', 'or first != original_prompt or not new_turn):', 'or not new_turn):', 'test_quota.CodexFrozenSessionTest.test_resume_requires_bound_original_and_new_nonce_turn'),
    ('codex_resume_new_turn', 'quota.py', 'or first != original_prompt or not new_turn):', 'or first != original_prompt):', 'test_quota.CodexFrozenSessionTest.test_resume_requires_bound_original_and_new_nonce_turn'),
    ('native_observe_streams_claude', 'tasks.py', 'for record in stream_native_log(path) if stream else read_log(path):', 'for record in read_log(path):', 'test_quota.ClaudeFrozenSessionTest.test_managed_observation_streams_without_the_legacy_file_cap'),
    ('policy_binding_derived_path', 'placement.py', "if str(asserted_path) != identity['path']:\n        raise ValueError('transcript is only an assertion on the derived source')", "if False:\n        raise ValueError('transcript is only an assertion on the derived source')", 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('policy_binding_receipt_hash', 'placement.py', "if hashlib.sha256(raw).hexdigest() != binding.get('receipt_sha256'):\n        raise ValueError('native policy binding receipt changed')", "if False:\n        raise ValueError('native policy binding receipt changed')", 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('policy_binding_prefix_hash', 'placement.py', "if digest.hexdigest() != document.get('sha256'):\n            raise ValueError('native policy transcript prefix changed')", "if False:\n            raise ValueError('native policy transcript prefix changed')", 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('codex_session_unique', 'quota.py', "if len(matches) != 1:\n        raise ValueError('Codex rollout discovery did not find exactly one match')", "if not matches:\n        raise ValueError('Codex rollout discovery did not find exactly one match')", 'test_quota.CodexFrozenSessionTest.test_unique_rollout_and_double_match'),
    ('codex_session_cwd', 'quota.py', "meta.get('id') == match.group(1) and meta.get('cwd') == cwd and first == first_prompt", "meta.get('id') == match.group(1) and first == first_prompt", 'test_quota.CodexFrozenSessionTest.test_wrong_cwd_and_missing_nonce_do_not_match'),
    ('codex_session_nonce', 'quota.py', "or not isinstance(first_prompt, str) or ('Attempt nonce: ' + nonce) not in first_prompt.split('\\n')):", 'or not isinstance(first_prompt, str)):', 'test_quota.CodexFrozenSessionTest.test_wrong_cwd_and_missing_nonce_do_not_match'),
    ('codex_session_birth', 'quota.py', 'if not lower < created <= upper:', 'if not created <= upper:', 'test_quota.CodexFrozenSessionTest.test_rollout_created_before_start_is_not_a_match'),
    ('claude_fresh_uuid_unique', 'tasks.py', "if ((old.get('launch_plan') or {}).get('native_session_id') == session", 'if (False', 'test_worker_placement.PlacementTest.test_claude_fresh_uuid_cannot_be_reused_and_unbound_resume_is_refused'),
    ('claude_resume_bound', 'tasks.py', "if (not previous or previous.get('observed_session') != session or binding.get('session') != session\n                or verifier is None or verifier(root, task, previous, binding) is not True):", 'if False:', 'test_worker_placement.PlacementTest.test_claude_fresh_uuid_cannot_be_reused_and_unbound_resume_is_refused'),
    ('claude_resume_uuid', 'placement.py', 'if position + 1 >= len(prefix) or prefix[position + 1] != session:', 'if False:', 'test_worker_placement.PlacementTest.test_claude_resume_argv_uses_only_the_previously_bound_uuid'),
    ('codex_prompt_nonce', 'tasks.py', "return prompt + '\\n' + marker", 'return prompt', 'test_worker_placement.PlacementTest.test_codex_frozen_prompt_carries_brief_and_exact_nonce_line'),
    ('claude_bound_uuid', 'quota.py', "if not isinstance(row, dict) or row.get('sessionId') not in (None, session):", 'if not isinstance(row, dict):', 'test_quota.ClaudeFrozenSessionTest.test_missing_file_and_mismatched_uuid_are_refused'),
    ('claude_bound_original_prompt', 'quota.py', 'first != first_prompt or (resume and not new_entry)', 'False or (resume and not new_entry)', 'test_quota.ClaudeFrozenSessionTest.test_resume_needs_a_new_entry_and_exact_original_prompt'),
    ('claude_resume_new_entry', 'quota.py', '(resume and not new_entry)', 'False', 'test_quota.ClaudeFrozenSessionTest.test_resume_needs_a_new_entry_and_exact_original_prompt'),
    ('hc_start_intent_before_run', 'placement.py', 'hc_intent_record(root, task, attempt, member, hc_token, ticks, datetime.now(timezone.utc).isoformat())', 'pass', 'test_worker_placement.PlacementTest.test_auto_hc_does_not_create_before_native_start_verifier_exists'),
    ('hc_lost_response_unknown', 'placement.py', "if hc_token and (attempt.get('native_start') or {}).get('state') != 'started':\n            attempt['start_unknown'] = True", "if hc_token and (attempt.get('native_start') or {}).get('state') != 'started':\n            attempt['start_unknown'] = False", 'test_worker_placement.PlacementTest.test_hc_start_response_loss_is_unknown_and_never_retried'),
    ('hc_creation_parent', 'placement.py', "document.get('intent_sha256') != intent.get('sha256')", 'False', 'test_worker_placement.PlacementTest.test_auto_hc_does_not_create_before_native_start_verifier_exists'),
    ('hc_argv_exact', 'placement.py', "or first['argv'][1:] != expected_argv[1:]):", 'or False):', 'test_worker_placement.PlacementTest.test_hc_start_refuses_argv_outside_recipe'),
    ('hc_readback_bracket', 'placement.py', 'if foreground() != first:', 'if False:', 'test_worker_placement.PlacementTest.test_hc_start_refuses_changed_foreground_readback'),
    ('hc_reconcile_unique', 'placement.py', "if len(matches) != 1:\n            result['reason'] = 'ambiguous_hc_terminal_inventory'", "if not matches:\n            result['reason'] = 'ambiguous_hc_terminal_inventory'", 'test_worker_placement.PlacementTest.test_hc_start_response_loss_is_unknown_and_never_retried'),
    ('hc_reconcile_creation_time', 'placement.py', "or item['created_ms'] < int(started.timestamp() * 1000)):", 'or False):', 'test_worker_placement.PlacementTest.test_hc_start_response_loss_is_unknown_and_never_retried'),
    ('hc_observation_model_clear', 'tasks.py', "attempt['observed_model'] = attempt['observed_effort'] = None\n        attempt.pop('observed_agy_proof', None)", "pass\n        attempt.pop('observed_agy_proof', None)", 'test_worker_placement.PlacementTest.test_auto_hc_does_not_create_before_native_start_verifier_exists'),
    ('hc_observation_lease_clear', 'tasks.py', "attempt.pop('observed_agy_proof', None)\n        task.pop('quota_selection', None)", "attempt.pop('observed_agy_proof', None)\n        pass", 'test_worker_placement.PlacementTest.test_auto_hc_does_not_create_before_native_start_verifier_exists'),
    ('settlement_cmdline_path', 'placement.py', 'matched = directory.encode() in command or nonce.encode() in command', 'matched = nonce.encode() in command', 'test_worker_placement.PlacementTest.test_attribution_finds_detached_cmdline_and_ppid_descendants'),
    ('settlement_cmdline_nonce', 'placement.py', 'matched = directory.encode() in command or nonce.encode() in command', 'matched = directory.encode() in command', 'test_worker_placement.PlacementTest.test_attribution_finds_detached_cmdline_and_ppid_descendants'),
    ('settlement_parent_chain', 'placement.py', 'if parent == worker_pid:', 'if False:', 'test_worker_placement.PlacementTest.test_attribution_finds_detached_cmdline_and_ppid_descendants'),
    ('settlement_attributed_live', 'placement.py', "if scan['attributed_live_pids']:\n        raise ValueError('attributed worker processes remain: ' + ', '.join(map(str, scan['attributed_live_pids'])))\n    return {'start_receipt_sha256': attempt['native_start']['receipt_sha256'], 'shell': shell,", "if False:\n        raise ValueError('attributed worker processes remain: ' + ', '.join(map(str, scan['attributed_live_pids'])))\n    return {'start_receipt_sha256': attempt['native_start']['receipt_sha256'], 'shell': shell,", 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('settlement_evidence_class', 'placement.py', "or evidence[-1].get('evidence_class') != SETTLEMENT_EVIDENCE_CLASS", 'or False', 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('y1_account_no_prior_label', 'placement.py', "continuity = 'not proven (no pre-start receipt); same prepared home'", "continuity = 'account continuity proven'", 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('y1_account_mismatch', 'placement.py', "if prior.get('account_sha256') != evidence.get('account_sha256'):", 'if False:', 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('y1_account_matching_receipt', 'placement.py', "continuity = 'matching pre-start account hash; same prepared home'", "continuity = 'not proven (no pre-start receipt); same prepared home'", 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('y1_account_home', 'placement.py', "or evidence.get('codex_home') != plan.get('codex_home')", 'or False', 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('y1_account_binary', 'placement.py', "or evidence.get('native_executable_sha256') != plan.get('native_executable_sha256')):", 'or False):', 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('y1_screen_registered', 'placement.py', "if len(matches) != 1:\n        raise ValueError('native interruption inspection is not registered')", "if len(matches) != 1:\n        return {'screen_confirmed': True}", 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('y1_screen_scope', 'placement.py', "if any(record.get(key) != value for key, value in expected.items()):\n        raise ValueError('native interruption inspection belongs", "if False:\n        raise ValueError('native interruption inspection belongs", 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('y1_screen_digest', 'placement.py', "if (hashlib.sha256(raw).hexdigest() != record.get('sha256')\n            or hashlib.sha256(saved).hexdigest() != record.get('receipt_sha256')):", 'if False:', 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('y2_decision_time', 'quota.py', 'if observed.tzinfo is None or at <= observed or at > datetime.now(timezone.utc):', 'if False:', 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),
    ('y2_decision_terminal', 'quota.py', 'if key in expected and (expected[key] is None or episode.get(key) != expected[key]):', 'if False:', 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),
    ('y2_front_evidence_class', 'tasks.py', "episode['front_evidence_class'] = 'controller-attested decision file'", "episode['front_evidence_class'] = 'native'", 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),
    ('y2_front_false_without_decision', 'tasks.py', "'asked_by': proof['front_owner'], 'front_available': False}", "'asked_by': proof['front_owner'], 'front_available': True}", 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('worker_row_default', 'quota.py', "'Implementation, well specified': ('codex', ('sonnet', 'medium'), ('gpt-6.1-sol', 'high'))", "'Implementation, well specified': ('claude', ('sonnet', 'medium'), ('gpt-6.1-sol', 'high'))", 'test_quota.NativeQuotaTest.test_worker_rows_preserve_default_and_existing_model_cells'),
    ('worker_row_fallback', 'quota.py', "'codex_quota_fallback': ({'model': 'gpt-6.1-sol', 'effort': 'high',", "'codex_quota_fallback': ({'model': 'wrong', 'effort': 'high',", 'test_quota.NativeQuotaTest.test_worker_rows_preserve_default_and_existing_model_cells'),
    ('selection_repository_eligibility', 'quota.py', "'repository_not_declared' if name == 'codex' and mode == 'no_repository' else None)", "'repository_not_declared' if False else None)", 'test_quota.NativeQuotaTest.test_selection_proposal_prefilters_scope_before_quota_walk'),
    ('selection_route_eligibility', 'quota.py', "'route_unsupported' if name == 'agy' and route != 'herdr1' else", "'route_unsupported' if False else", 'test_quota.NativeQuotaTest.test_selection_proposal_prefilters_scope_before_quota_walk'),
    ('read_scope_untracked_content', 'placement.py', "identity['sha256'] = digest.hexdigest()", "identity['sha256'] = 'ignored'", 'test_quota.NewTaskOriginTest.test_read_scope_captures_git_and_untracked_changes_without_attribution'),
    ('read_scope_acceptance_gate', 'tasks.py', "if scope['status'] != 'scope_clean':", 'if False:', 'test_quota.NewTaskOriginTest.test_read_scope_captures_git_and_untracked_changes_without_attribution'),
    ('read_scope_remote_host', 'tasks.py', "if attempt.get('observed_remote_cwd') or target.get('machine_id'):", 'if False:', 'test_quota.NewTaskOriginTest.test_read_scope_captures_git_and_untracked_changes_without_attribution'),
    ('continuation_turn_bound', 'quota.py', 'len(rejected_turn.encode()) > 1024 * 1024', 'False', 'test_quota.QuotaDecisionTest.test_unresolved_denial_allows_only_explicit_disjoint_continuation'),
    ('native_prompt_bound', 'tasks.py', 'len(prompt.encode()) > 1024 * 1024', 'False', 'test_quota.NewTaskOriginTest.test_native_launch_freezes_first_and_resumed_turn_requests'),
    ('continuation_empty_remainder', 'quota.py', 'if not isinstance(allowed, str) or not allowed.strip():', 'if False:', 'test_quota.QuotaDecisionTest.test_continuation_cannot_replay_an_operation_reference'),
    ('continuation_dispatch_scope', 'tasks.py', "if verifier is None or verifier(root, task, args) is not True:\n            raise ValueError('continuation dispatch requires", "if False:\n            raise ValueError('continuation dispatch requires", 'test_quota.NewTaskOriginTest.test_continuation_launch_cannot_bypass_scope_verification'),
    ('continuation_launch_scope', 'tasks.py', 'if verifier is None or verifier(root, task, attempt, args.prompt) is not True:', 'if False:', 'test_quota.NewTaskOriginTest.test_continuation_launch_cannot_bypass_scope_verification'),
    ('continuation_bound_source', 'tasks.py', "hashlib.sha256(proof['rejected_turn'].encode()).hexdigest() != proof.get('rejected_turn_sha256')", 'False', 'test_quota.NewTaskOriginTest.test_task_continuation_requires_bound_source_and_preserves_exclusion'),
    ('continuation_active_hold', 'tasks.py', "if not exclusions or hold.get('state') == 'active':", 'if not exclusions:', 'test_quota.NewTaskOriginTest.test_task_continuation_requires_bound_source_and_preserves_exclusion'),
    ('continuation_turn_replay', 'quota.py', 'if rejected_turn in allowed:', 'if False:', 'test_quota.QuotaDecisionTest.test_continuation_cannot_replay_an_operation_reference'),
    ('continuation_turn_hash', 'quota.py', "if doc['rejected_turn_sha256'] != hashlib.sha256(rejected_turn.encode()).hexdigest():", 'if False:', 'test_quota.QuotaDecisionTest.test_unresolved_denial_allows_only_explicit_disjoint_continuation'),
    ('continuation_scope_subtraction', 'quota.py', 'if scope in allowed or allowed.strip() in scope:', 'if False:', 'test_quota.QuotaDecisionTest.test_unresolved_denial_allows_only_explicit_disjoint_continuation'),
    ('continuation_reference_replay', 'quota.py', "any(item in refs for item in doc['requested_refs'])", 'False', 'test_quota.QuotaDecisionTest.test_continuation_cannot_replay_an_operation_reference'),
    ('auto_helper_scope', 'tasks.py', "if verifier is None or verifier(root, task, args) is not True:\n            raise ValueError('auto-v1 helper decision", "if False:\n            raise ValueError('auto-v1 helper decision", 'test_quota.NewTaskOriginTest.test_auto_v1_helper_requires_scoped_decision_before_allocation'),
    ('claude_untimed_interval', 'quota.py', 'if parent_time < start:', 'if False:', 'test_quota.ClaudePolicyScanTest.test_untimestamped_denial_requires_current_linked_tool_ancestry'),
    ('claude_tool_source_file', 'quota.py', "if linked and linked[1]['path'] != str(path):", 'if False:', 'test_quota.ClaudePolicyScanTest.test_denial_cannot_resolve_tool_input_from_another_native_file'),
    ('claude_missing_linked_child', 'quota.py', "or bool(parent_links - {item['child_id'] for item in manifest if item['child_id']})", 'or False', 'test_quota.ClaudePolicyScanTest.test_linked_missing_child_cannot_produce_clear_coverage'),
    ('rerun_episode_history', 'tasks.py', "task['quota_episode_history'] = inherited_episodes", "task['quota_episode_history'] = []", 'test_quota.NewTaskOriginTest.test_rerun_inherits_completed_and_active_quota_episode_history'),
    ('workspace_receipt_scope', 'tasks.py', 'or any(receipt.get(key) != value for key, value in expected.items())', 'or False', 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('workspace_idle_state', 'tasks.py', "if task.get('state') not in {'queued', 'retry', 'needs-user'}:\n            raise ValueError('workspace attachment", "if False:\n            raise ValueError('workspace attachment", 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('workspace_settlement', 'tasks.py', "if verifier is None or verifier(root, task) is not True:\n                raise ValueError('workspace change", "if False:\n                raise ValueError('workspace change", 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('workspace_branch', 'tasks.py', "facts['branch'] != receipt.get('branch')", 'False', 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('workspace_source_repository', 'tasks.py', "facts['common_dir'] != source['common_dir']", 'False', 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('workspace_exclusive_owner', 'tasks.py', "and (other.get('workspace_receipt') or {}).get('facts', {}).get('root') == facts['root']", 'and False', 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('workspace_terminal_settlement', 'tasks.py', "if other.get('attempts'):\n                    verifier = getattr(placement, 'verify_lineage_settled', None)", "if False:\n                    verifier = getattr(placement, 'verify_lineage_settled', None)", 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('workspace_clean', 'placement.py', "if require_clean and git('status', '--porcelain=v1', '-z', '--untracked-files=all'):", 'if False:', 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('workspace_selection_invalidation', 'tasks.py', "task.pop('quota_selection', None)\n        event(task, 'Attached verified dedicated workspace'", "pass\n        event(task, 'Attached verified dedicated workspace'", 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('workspace_dispatch_binding', 'tasks.py', "if task.get('workspace_mode') == 'repository_write':\n            placement.verify_workspace_binding(root, task, Path.home())", "if task.get('workspace_mode') == 'repository_write':\n            pass", 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('workspace_receipt_digest', 'placement.py', "if hashlib.sha256(raw).hexdigest() != saved.get('sha256'):\n        raise ValueError('workspace ownership receipt changed')", "if False:\n        raise ValueError('workspace ownership receipt changed')", 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('workspace_record_path_stability', 'placement.py', "if identity(before) != identity(after) or identity(before) != identity(current):\n            raise ValueError('record changed during read:", "if identity(before) != identity(after):\n            raise ValueError('record changed during read:", 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('workspace_handoff_fact_recheck', 'tasks.py', 'if workspace:\n                placement.verify_workspace_binding(root, task, Path.home())\n                workspace.setdefault', 'if workspace:\n                pass\n                workspace.setdefault', 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('workspace_handoff_transfer_hash', 'placement.py', "if digest != reference.get('sha256'):\n            raise ValueError('workspace transfer receipt changed')", "if False:\n            raise ValueError('workspace transfer receipt changed')", 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('workspace_handoff_selection_invalidation', 'tasks.py', "task.pop('quota_selection', None)\n            if workspace:", 'pass\n            if workspace:', 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('workspace_branch_recheck', 'placement.py', "receipt.get('branch') != facts['branch']", 'False', 'test_quota.NewTaskOriginTest.test_workspace_attach_binds_real_worktree_and_refuses_foreign_scope'),
    ('codex_dispatch_trust', 'tasks.py', "if args.kind == 'codex':\n            if args.route not in {'hc', 'herdr1'}:", "if False:\n            if args.route not in {'hc', 'herdr1'}:", 'test_quota.NewTaskOriginTest.test_codex_reserve_and_bind_recheck_trust_on_real_git_facts'),
    ('codex_dispatch_trust_drift', 'tasks.py', 'if frozen != codex_trust:', 'if False:', 'test_quota.NewTaskOriginTest.test_codex_reserve_and_bind_recheck_trust_on_real_git_facts'),
    ('allocator_late_dispatch_recheck', 'placement.py', "else:\n        backend = adapter(task['owner'], args)\n    backend.dispatch_recheck = lambda: recheck_dispatch(root, task, attempt, args)", "else:\n        backend = adapter(task['owner'], args)\n    backend.dispatch_recheck = None", 'test_worker_placement.PlacementTest.test_trust_drift_after_inventory_blocks_native_creation'),
    ('allocator_late_policy_hold', 'placement.py', 'stop = quota.dispatch_gate(current, kind, int(datetime.now(timezone.utc).timestamp()))', 'stop = None', 'test_worker_placement.PlacementTest.test_new_policy_hold_after_inventory_blocks_native_creation'),
    ('agy_launch_plan_recheck', 'tasks.py', 'agy.verify_frozen_plan(root, task, attempt, placement.owner_epoch(task))', 'None', 'test_agy_dispatch.AgyDispatchTest.test_launch_freezes_original_and_turn_prompt'),
    ('agy_launch_plan_scope', 'agy.py', 'or any(plan.get(key) != value for key, value in expected.items())', 'or False', 'test_agy_dispatch.AgyDispatchTest.test_launch_freezes_original_and_turn_prompt'),
    ('agy_launch_catalog_identity', 'agy.py', 'if any(plan.get(key) != value for key, value in evidence.items()):', 'if False:', 'test_agy_dispatch.AgyDispatchTest.test_launch_freezes_original_and_turn_prompt'),
    ('agy_resume_frozen_snapshot', 'tasks.py', "plan = json.loads(json.dumps(previous['default_launch_plan']))", 'plan = json.loads(agy.read_regular(Path(path), limit=1024 * 1024))', 'test_agy_dispatch.AgyDispatchTest.test_launch_freezes_original_and_turn_prompt'),
    ('agy_late_native_identity', 'placement.py', 'agy.verify_frozen_plan(root, current, actual, owner_epoch(current))', 'None', 'test_agy_dispatch.AgyDispatchTest.test_launch_freezes_original_and_turn_prompt'),
    ('agy_plan_boolean_types', 'agy.py', "or any(type(plan.get(key)) is not bool for key in\n                   ('profile_isolated', 'launch_ready', 'native_route_supported'))", 'or False', 'test_agy_dispatch.AgyDispatchTest.test_launch_freezes_original_and_turn_prompt'),
    ('native_process_argv', 'placement.py', "or first['argv'][1:] != expected_argv[1:]):", 'or False):', 'test_agy_dispatch.AgyDispatchTest.test_live_process_proof_brackets_exact_native_argv'),
    ('native_process_bracket', 'placement.py', 'if foreground() != first:', 'if False:', 'test_agy_dispatch.AgyDispatchTest.test_live_process_proof_brackets_exact_native_argv'),
    ('native_process_recipe_program', 'placement.py', 'or expected_path not in allowed_expected):', 'or False):', 'test_agy_dispatch.AgyDispatchTest.test_live_process_proof_brackets_exact_native_argv'),
    ('native_launcher_alias_kind', 'placement.py', "if launcher is not None and expected_program == 'codex':", 'if launcher is not None:', 'test_agy_dispatch.AgyDispatchTest.test_live_process_proof_brackets_exact_native_argv'),
    ('agy_allocation_recipe_argv', 'placement.py', "if (hc or recipe['argv'] != expected_argv or recipe.get('env_set') != expected_env", "if (hc or False or recipe.get('env_set') != expected_env", 'test_agy_dispatch.AgyDispatchTest.test_launch_freezes_original_and_turn_prompt'),
    ('agy_allocation_recipe_env', 'placement.py', "or recipe.get('env_unset') != expected_unset):", 'or False):', 'test_agy_dispatch.AgyDispatchTest.test_launch_freezes_original_and_turn_prompt'),
    ('agy_allocation_recipe_env_set', 'placement.py', "or recipe.get('env_set') != expected_env", 'or False', 'test_agy_dispatch.AgyDispatchTest.test_launch_freezes_original_and_turn_prompt'),
    ('unused_shell_foreground_cardinality', 'placement.py', 'or not isinstance(foreground, list) or len(foreground) != 1', 'or not isinstance(foreground, list) or False', 'test_agy_dispatch.AgyDispatchTest.test_unused_shell_binds_live_pid_start_and_sole_foreground'),
    ('unused_shell_executable', 'placement.py', 'or str(Path(shell).resolve(strict=True)) != executable):', 'or False):', 'test_agy_dispatch.AgyDispatchTest.test_unused_shell_binds_live_pid_start_and_sole_foreground'),
    ('unused_shell_capture_bracket', 'placement.py', 'if current() != first:', 'if False:', 'test_agy_dispatch.AgyDispatchTest.test_unused_shell_binds_live_pid_start_and_sole_foreground'),
    ('unused_shell_allocation_receipt', 'placement.py', "if task.get('quota_policy') == 'auto-v1' and isinstance(backend, Herdr):\n            member['unused_shell'] = capture_unused_shell(backend, member)", "if False:\n            member['unused_shell'] = capture_unused_shell(backend, member)", 'test_worker_placement.PlacementTest.test_auto_allocation_records_frozen_launch_and_unused_shell'),
    ('allocation_launch_binding_recheck', 'placement.py', "if member and task.get('quota_policy') == 'auto-v1' and member.get('launch_binding') != launch_binding:", 'if False:', 'test_worker_placement.PlacementTest.test_auto_allocation_records_frozen_launch_and_unused_shell'),
    ('managed_bind_requires_placement', 'tasks.py', "if managed and not attempt.get('placement'):", 'if False:', 'test_worker_placement.PlacementTest.test_auto_allocation_records_frozen_launch_and_unused_shell'),
    ('managed_bind_shell_identity', 'tasks.py', 'placement.verify_allocated_shell(root, task, attempt, args.pane, args.terminal_id)', 'None', 'test_worker_placement.PlacementTest.test_auto_allocation_records_frozen_launch_and_unused_shell'),
    ('managed_shell_not_running', 'tasks.py', "if (task.get('quota_policy') == 'auto-v1' and args.state in {'running', 'reviewing', 'accepted'}\n                and (task.get('attempts') or [{}])[-1].get('binding_state') == 'allocated_not_started'):", 'if False:', 'test_worker_placement.PlacementTest.test_auto_allocation_records_frozen_launch_and_unused_shell'),
    ('hc_start_verifier_before_create', 'placement.py', "if int(process['start_identity']) <= start['intent_boot_ticks']:\n        raise ValueError('pending hc process predates its start intent')", "if False:\n        raise ValueError('pending hc process predates its start intent')", 'test_worker_placement.PlacementTest.test_hc_start_refuses_process_predating_intent'),
    ('lineage_shell_receipt_digest', 'quota.py', "or allocated_shells[key].get('proof_sha256') != proof.get('proof_sha256')))", 'or False))', 'test_quota.LineageExecutionTest.test_verified_unused_shell_requires_matching_chained_allocation'),
    ('lineage_shell_allocation_identity', 'quota.py', "or (attempt.get('placement') or {}).get('allocation_id') != proof.get('allocation_id')", 'or False', 'test_quota.LineageExecutionTest.test_verified_unused_shell_requires_matching_chained_allocation'),
    ('native_start_recheck_after_wait', 'placement.py', 'recheck_dispatch(root, task, attempt, args)\n    ticks = int(time.clock_gettime', 'None\n    ticks = int(time.clock_gettime', 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('native_start_ambiguous_record', 'placement.py', "except (ValueError, OSError, KeyError, TypeError, subprocess.SubprocessError):\n        attempt['start_unknown'] = True", 'except (ValueError, OSError, KeyError, TypeError, subprocess.SubprocessError):\n        pass', 'test_worker_placement.PlacementTest.test_ambiguous_native_start_never_retries_or_falls_back'),
    ('native_start_receipt_hash', 'placement.py', "if digest != start.get('receipt_sha256'):\n        raise ValueError('native start receipt changed')", "if False:\n        raise ValueError('native start receipt changed')", 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('native_observation_revokes_lease', 'tasks.py', "attempt.pop('observed_agy_proof', None)\n        task.pop('quota_selection', None)\n        save_task(root, task)", "attempt.pop('observed_agy_proof', None)\n        pass\n        save_task(root, task)", 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('settlement_native_end', 'tasks.py', 'native_end = placement.verify_stopped_attempt(root, task, attempt)', 'native_end = None', 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('settlement_process_group', 'placement.py', "if not process_group_is_empty(process['process_group'], process['session'], {shell['pid']}):", 'if False:', 'test_worker_placement.PlacementTest.test_auto_worker_start_journals_intent_and_reads_native_process'),
    ('auto_ingress_selection_recheck', 'tasks.py', "if verifier is None or verifier(root, task, current, args) is not True:\n            raise ValueError('current quota selection verification is unavailable')", "if False:\n            raise ValueError('current quota selection verification is unavailable')", 'test_agy_dispatch.AgyDispatchTest.test_launch_freezes_original_and_turn_prompt'),
    ('attempt_frozen_cwd', 'tasks.py', "if context and context.get('execution_cwd') != task.get('cwd'):", 'if False:', 'test_quota.NewTaskOriginTest.test_attempt_execution_cwd_cannot_change_after_reservation'),
    ('historical_evidence_cwd', 'tasks.py', "return [attempt_execution_cwd(task, task['attempts'][-1]), task_path(root, task['id']).parent.resolve()]", "return [Path(task['cwd']).resolve(), task_path(root, task['id']).parent.resolve()]", 'test_quota.NewTaskOriginTest.test_historical_evidence_uses_attempt_cwd_not_current_workspace'),
    ('historical_observation_cwd', 'tasks.py', 'pairs, session = reader(args.transcript, attempt_execution_cwd(task, attempt),', 'pairs, session = reader(args.transcript, Path(task["cwd"]).resolve(),', 'test_observe_herdr.HerdrObserveTest.test_observation_uses_frozen_attempt_cwd_after_workspace_change'),
    ('codex_remote_bind_gate', 'tasks.py', "or getattr(args, 'remote_cwd', None) or remote_pane):", "or getattr(args, 'remote_cwd', None) or False):", 'test_observe_herdr.HerdrObserveTest.test_remote_codex_exact_cwd_allows_acceptance'),
    ('agy_process_resume_session', 'placement.py', "elif value == '--conversation' and re.fullmatch(r'[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}', argv[index+1]):", 'elif False:', 'test_agy_dispatch.AgyDispatchTest.test_resume_argv_cannot_use_positional_or_alias_prompt'),
    ('native_install_owner', 'placement.py', 'not expected_type or info.st_uid != uid or info.st_mode & 0o002', 'not expected_type or False or info.st_mode & 0o002', 'test_quota.NativeInstallTest.test_install_tree_requires_safe_owner_modes_and_private_group'),
    ('native_install_world_write', 'placement.py', 'not expected_type or info.st_uid != uid or info.st_mode & 0o002', 'not expected_type or info.st_uid != uid or False', 'test_quota.NativeInstallTest.test_install_tree_requires_safe_owner_modes_and_private_group'),
    ('native_install_primary_gid', 'placement.py', 'if info.st_gid == primary_gid:', 'if True:', 'test_quota.NativeInstallTest.test_install_tree_requires_safe_owner_modes_and_private_group'),
    ('native_install_group_name', 'placement.py', 'group.gr_name == username and not group.gr_mem', 'True and not group.gr_mem', 'test_quota.NativeInstallTest.test_install_tree_requires_safe_owner_modes_and_private_group'),
    ('native_install_group_members', 'placement.py', 'group.gr_name == username and not group.gr_mem', 'group.gr_name == username and True', 'test_quota.NativeInstallTest.test_install_tree_requires_safe_owner_modes_and_private_group'),
    ('native_install_parent_modes', 'placement.py', 'for index, path in enumerate(parts):\n        info = path.lstat()', 'for index, path in enumerate(parts):\n        if index < len(parts) - 1: continue\n        info = path.lstat()', 'test_quota.NativeInstallTest.test_install_tree_requires_safe_owner_modes_and_private_group'),
    ('native_install_caller_path', 'placement.py', "return inspect_installed_codex(Path.home())['native_executable'] == str(executable)", 'return bool(inspect_installed_codex(Path.home()))', 'test_quota.NativeInstallTest.test_installer_metadata_derives_native_binary_and_rejects_substitution'),
    ('native_install_package_name', 'placement.py', "native_package.get('name') != match.group(1)", 'False', 'test_quota.NativeInstallTest.test_installer_metadata_derives_native_binary_and_rejects_substitution'),
    ('native_install_package_version', 'placement.py', "native_package.get('version') != match.group(2)", 'False', 'test_quota.NativeInstallTest.test_installer_metadata_derives_native_binary_and_rejects_substitution'),
    ('native_install_version_suffix', 'placement.py', "not match.group(2).startswith(version + '-' + suffix)", 'False', 'test_quota.NativeInstallTest.test_installer_metadata_derives_native_binary_and_rejects_substitution'),
    ('native_install_missing_alias', 'placement.py', 'if isinstance(spec, str) else None\n        if not match', "if isinstance(spec, str) else re.fullmatch(r'npm:(@[^/]+/[^@]+)@([^@]+)', 'npm:@openai/codex@' + version + '-' + suffix)\n        if not match", 'test_quota.NativeInstallTest.test_installer_metadata_derives_native_binary_and_rejects_substitution'),
    ('native_install_non_alias', 'placement.py', "re.fullmatch(r'npm:(@[^/]+/[^@]+)@([^@]+)', spec) if isinstance(spec, str) else None", "re.fullmatch(r'npm:(@[^/]+/[^@]+)@([^@]+)', spec if spec.startswith('npm:') else 'npm:@openai/codex@' + version + '-' + suffix) if isinstance(spec, str) else None", 'test_quota.NativeInstallTest.test_installer_metadata_derives_native_binary_and_rejects_substitution'),
    ('native_install_deadline', 'placement.py', "if timeout <= 0:\n            raise ValueError('installed identity verification deadline exceeded')", "if False:\n            raise ValueError('installed identity verification deadline exceeded')", 'test_quota.NativeInstallTest.test_installer_metadata_derives_native_binary_and_rejects_substitution'),
    ('native_binary_digest_deadline', 'placement.py', "if deadline is not None and time.monotonic() >= deadline:\n                raise ValueError('native executable verification deadline exceeded')", "if False:\n                raise ValueError('native executable verification deadline exceeded')", 'test_quota.NativeInstallTest.test_installer_metadata_derives_native_binary_and_rejects_substitution'),
    ('claude_contradictory_outage', 'quota.py', "if denial in known_denials and reason == 'classifier:auto-mode:unavailable':", 'if False:', 'test_quota.NativePolicyTest.test_real_shaped_child_denial_and_nonpolicy_controls'),
    ('claude_contradictory_interrupt', 'quota.py', "if denial in benign_denials and verdict == 'reject' and source in {'user_reject', 'hook'}:", 'if False:', 'test_quota.NativePolicyTest.test_real_shaped_child_denial_and_nonpolicy_controls'),
    ('claude_quota_interval', 'quota.py', 'if observed < start:\n            continue\n        if observed.timestamp() > decision_at:', 'if False:\n            continue\n        if observed.timestamp() > decision_at:', 'test_quota.ClaudePolicyScanTest.test_bound_claude_quota_is_collected_without_inventing_policy'),
    ('claude_quota_scan_ingress', 'tasks.py', "'cwd': scan['cwd'],\n                                                      'quota_observations': scan['quota_observations']", "'cwd': scan['cwd'],\n                                                      'quota_observations': []", 'test_quota.ClaudePolicyScanTest.test_bound_claude_quota_is_collected_without_inventing_policy'),
    ('claude_quota_cwd', 'quota.py', "native_cwd = row.get('cwd')\n        if (row.get('sessionId')", "native_cwd = row.get('cwd') or cwd\n        if (row.get('sessionId')", 'test_quota.ClaudePolicyScanTest.test_bound_claude_quota_is_collected_without_inventing_policy'),
    ('policy_binding_result', 'tasks.py', 'if placement.verify_policy_binding(root, task, attempt, binding) is not True:', 'if False:', 'test_quota.ClaudePolicyScanTest.test_actual_policy_scan_uses_bound_child_and_persists_hold'),
    ('codex_policy_diagnostics', 'tasks.py', "'diagnostics': scan['diagnostics'],", "'diagnostics': [],", 'test_quota.ExclusionAuditTest.test_codex_diagnostics_preserve_native_settings_and_end_without_clearance'),
    ('codex_quota_turn_cwd', 'quota.py', 'and turn_cwd == cwd:', 'and True:', 'test_quota.ExclusionAuditTest.test_codex_diagnostics_preserve_native_settings_and_end_without_clearance'),
    ('codex_rollout_interruption_binding', 'tasks.py', "if verifier is None or verifier(root, task, attempt, binding) is not True:\n                raise ValueError('native rollout binding", "if False:\n                raise ValueError('native rollout binding", 'test_quota.NewTaskOriginTest.test_poststart_codex_rollout_interrupt_requires_bound_native_record'),
    ('codex_rollout_interruption_source', 'tasks.py', "item['source']['sha256'] == args.rollout_sha256", 'True', 'test_quota.NewTaskOriginTest.test_poststart_codex_rollout_interrupt_requires_bound_native_record'),
    ('codex_audit_path_stability', 'quota.py', "current.st_dev, current.st_ino, current.st_size, current.st_mtime_ns):\n            raise ValueError('Codex audit source path changed", "before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns):\n            raise ValueError('Codex audit source path changed", 'test_quota.ExclusionAuditTest.test_codex_stream_binds_session_interval_and_detects_native_item'),
    ('codex_prestart_lineage', 'tasks.py', "if not execution['no_prior_execution'] or execution['history_incomplete']:", 'if False:', 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('agy_incomplete_record', 'agy.py', "if not line.endswith(b'\\n'):", 'if False:', 'test_observe_agy.NativeEvidenceTest.test_transcript_limit_applies_per_record_and_hash_covers_all_bytes'),
    ('policy_screen_classification', 'tasks.py', "proof.get('classification') != 'policy_unclassified'", 'False', 'test_quota.NewTaskOriginTest.test_policy_screen_requires_bound_inspection_and_never_invents_quota'),
    ('policy_screen_nonce', 'tasks.py', "proof.get('nonce') != attempt.get('nonce')\n                or proof.get('host')", "False\n                or proof.get('host')", 'test_quota.NewTaskOriginTest.test_policy_screen_requires_bound_inspection_and_never_invents_quota'),
    ('policy_screen_session', 'tasks.py', "proof.get('session') != session\n                or not isinstance(session, str)", 'False\n                or not isinstance(session, str)', 'test_quota.NewTaskOriginTest.test_policy_screen_requires_bound_inspection_and_never_invents_quota'),
    ('agy_transcript_path_stability', 'agy.py', "current.st_dev, current.st_ino, current.st_size, current.st_mtime_ns):\n            raise ValueError('native transcript path changed", "before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns):\n            raise ValueError('native transcript path changed", 'test_observe_agy.NativeEvidenceTest.test_transcript_limit_applies_per_record_and_hash_covers_all_bytes'),
    ('agy_evidence_path_stability', 'agy.py', "current.st_dev, current.st_ino, current.st_size, current.st_mtime_ns):\n            raise ValueError('native evidence path changed", "before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns):\n            raise ValueError('native evidence path changed", 'test_observe_agy.NativeEvidenceTest.test_transcript_limit_applies_per_record_and_hash_covers_all_bytes'),
    ('quota_executable_path_stability', 'quota.py', "current.st_dev, current.st_ino, current.st_size, current.st_mtime_ns):\n            raise ValueError('prepared executable path changed", "before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns):\n            raise ValueError('prepared executable path changed", 'test_quota.StatusTransportTest.test_live_rpc_process_verifier_checks_own_executable_without_model_cli'),
    ('codex_prestart_proposal_ingress', 'tasks.py', "if evidence and evidence['signal'].get('status') == 'exhausted':", 'if False:', 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('codex_prestart_freshness', 'tasks.py', 'if at >= observed + 60:', 'if False:', 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('claude_untimed_unknown', 'quota.py', 'except (TypeError, ValueError):\n                incomplete = True\n                continue\n            if parent_time < start:', 'except (TypeError, ValueError):\n                incomplete = False\n                continue\n            if parent_time < start:', 'test_quota.ClaudePolicyScanTest.test_untimestamped_denial_requires_current_linked_tool_ancestry'),
    ('legacy_recipe_verified', 'placement.py', 'if verifier is None or verifier(root, task, attempt, recipe) is not True:', 'if False:', 'test_worker_placement.PlacementTest.test_hc_legacy_recipe_requires_native_verification'),
    ('auto_shell_helper', 'tasks.py', "getattr(args, 'kind', None) == 'shell'", 'False', 'test_quota.NewTaskOriginTest.test_auto_v1_rejects_shell_helpers_at_each_ingress'),
    ('worker_recipe_frozen_prompt', 'placement.py', "or recipe['argv'][len(prefix)] != turn['prompt']", 'or False', 'test_worker_placement.PlacementTest.test_hc_worker_recipe_cannot_change_frozen_prompt'),
    ('agy_observe_audit', 'tasks.py', "event(task, 'Observed ' + observed['model'] + ' / ' + observed['effort'], [str(args.transcript)])\n            audit = audit_attempt(root, task, attempt)", "event(task, 'Observed ' + observed['model'] + ' / ' + observed['effort'], [str(args.transcript)])\n            audit = 'not_required'", 'test_observe_agy.NativeEvidenceTest.test_unsupported_agy_audit_is_pending_after_observation'),
    ('audit_check_ingress', 'tasks.py', "audit = audit_attempt(root, task, attempt)\n        if audit != 'not_required':", "audit = 'not_required'\n        if audit != 'not_required':", 'test_quota.ClaudePolicyScanTest.test_claude_reissue_is_recorded_at_check_and_handoff'),
    ('audit_handoff_ingress', 'tasks.py', "if task.get('denied_operations') and task.get('attempts'):\n                audit = audit_attempt", 'if False:\n                audit = audit_attempt', 'test_quota.ClaudePolicyScanTest.test_claude_reissue_is_recorded_at_check_and_handoff'),
    ('native_suffix_block', 'tasks.py', "if harness != 'claude':\n        raise ValueError('Codex and agy launch suffixes must be empty')", 'if False:\n        pass', 'test_quota.NewTaskOriginTest.test_launch_suffix_refuses_bypass_and_requires_verified_floor'),
    ('claude_floor_verification', 'tasks.py', 'if verifier is None or verifier(root, task, options) is not True:', 'if False:', 'test_quota.NewTaskOriginTest.test_launch_suffix_refuses_bypass_and_requires_verified_floor'),
    ('resume_original_predecessor', 'tasks.py', "if item is not attempt and item.get('kind') == attempt.get('kind')", "if item.get('kind') == attempt.get('kind')", 'test_quota.NewTaskOriginTest.test_native_launch_freezes_first_and_resumed_turn_requests'),
    ('native_launch_freeze', 'tasks.py', 'freeze_launch_request(task, attempt, prompt)\n        argv = placement.prepared_worker_argv(plan, attempt)', 'pass\n        argv = placement.prepared_worker_argv(plan, attempt)', 'test_quota.NewTaskOriginTest.test_native_launch_freezes_first_and_resumed_turn_requests'),
    ('zero_execution_index_race', 'tasks.py', "if index['heads'][-1] != snapshot['index_head']:", 'if False:', 'test_quota.NewTaskOriginTest.test_zero_execution_refuses_index_change_during_reconciliation'),
    ('claude_manifest_device', 'quota.py', "(current.st_dev, current.st_ino, current.st_size, current.st_mtime_ns) != (record['device'], record['inode'], record['size'], record['mtime_ns'])", "(current.st_ino, current.st_size, current.st_mtime_ns) != (record['inode'], record['size'], record['mtime_ns'])", 'test_quota.ClaudePolicyScanTest.test_manifest_rejects_a_different_device_with_the_same_inode'),
    ('interruption_session', 'tasks.py', "proof.get('session') != native_session", 'False', 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('interruption_host', 'tasks.py', "proof.get('session') != native_session or proof.get('host') != socket_module.gethostname()", "proof.get('session') != native_session or False", 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('claude_acceptance_audit', 'tasks.py', "if attempt['kind'] == 'codex':\n            result = quota.audit_codex_stream", 'if True:\n            result = quota.audit_codex_stream', 'test_quota.ClaudePolicyScanTest.test_claude_acceptance_observes_reissue_and_allows_disjoint_work'),
    ('claude_audit_manifest', 'tasks.py', "complete = scan['audit_complete']", 'complete = True', 'test_quota.ClaudePolicyScanTest.test_claude_acceptance_observes_reissue_and_allows_disjoint_work'),
    ('claude_audit_native_tool', 'quota.py', "finding = audit_claude_tool(tool, exclusions, row.get('cwd') or cwd)", "finding = {'status': 'no_match', 'matches': []}", 'test_quota.ClaudePolicyScanTest.test_claude_native_interval_audits_reissued_tool_with_new_id'),
    ('claude_audit_file_match', 'quota.py', 'if actual == detail:', 'if False:', 'test_quota.ClaudePolicyScanTest.test_file_denial_captures_native_path_and_private_change_digest'),
    ('claude_file_denial_capture', 'quota.py', "elif use.get('name') in {'Edit', 'Write'}:", 'elif False:', 'test_quota.ClaudePolicyScanTest.test_file_denial_captures_native_path_and_private_change_digest'),
    ('lineage_settlement_stability', 'tasks.py', "identity['start_state'] = 'reserved' if state == 'reserved' else 'started_or_unknown'", "identity['start_state'] = state", 'test_quota.NewTaskOriginTest.test_lineage_digest_keeps_same_start_identity_after_settlement'),
    ('index_attempt_type', 'tasks.py', "type(event_item.get('attempt')) is not int or event_item['attempt'] < 1", 'False', 'test_quota.NewTaskOriginTest.test_lineage_index_tracks_reservation_and_rejects_truncation'),
    ('lineage_orphan_index', 'tasks.py', 'elif lineage_index_path(root, receipt).exists():', 'elif False:', 'test_quota.NewTaskOriginTest.test_new_action_refuses_a_journal_with_missing_task_history'),
    ('lineage_legacy_start_unknown', 'quota.py', "if task.get('quota_policy') != 'auto-v1':", 'if False:', 'test_quota.LineageExecutionTest.test_prior_execution_and_budget_survive_rerun'),
    ('rerun_journal_budget', 'tasks.py', "inherited_spent = prior_snapshot['spent'] + sum(", "inherited_spent = sum(len(item.get('attempts', [])) for item in same) + sum(", 'test_quota.NewTaskOriginTest.test_rerun_inherits_an_interrupted_index_reservation'),
    ('index_ghost_reservation', 'quota.py', "if task_id in known and not any(attempt.get('number') == number for attempt in known[task_id].get('attempts', [])):", 'if False:', 'test_quota.NewTaskOriginTest.test_lineage_index_tracks_reservation_and_rejects_truncation'),
    ('budget_journal_reservation', 'tasks.py', "spent.add((item['task_id'], item['attempt']))", 'pass', 'test_quota.NewTaskOriginTest.test_lineage_index_tracks_reservation_and_rejects_truncation'),
    ('zero_execution_whole_ledger', 'tasks.py', "all_tasks = [task if item.get('id') == task['id'] else item for item in ledger_tasks(root)]", 'all_tasks = [task]', 'test_quota.NewTaskOriginTest.test_zero_execution_reconciles_predecessor_across_reruns'),
    ('index_member_order', 'quota.py', "if kind != 'member' and entry['task_id'] not in member_ids:", 'if False:', 'test_quota.LineageExecutionTest.test_durable_index_requires_every_frozen_member_receipt'),
    ('index_duplicate_member', 'quota.py', "if entry['task_id'] in member_ids:", 'if False:', 'test_quota.LineageExecutionTest.test_durable_index_requires_every_frozen_member_receipt'),
    ('index_duplicate_reservation', 'quota.py', "if (entry['task_id'], number) in reserved:", 'if False:', 'test_quota.LineageExecutionTest.test_durable_index_requires_every_frozen_member_receipt'),
    ('lineage_append_race', 'tasks.py', 'if observed is not None and (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns) != (\n                observed.st_dev, observed.st_ino, observed.st_size, observed.st_mtime_ns):', 'if False:', 'test_quota.NewTaskOriginTest.test_lineage_index_refuses_change_between_read_and_append'),
    ('index_schema_required', 'quota.py', "index.get('schema') != 'lineage-execution-v1'", 'False', 'test_quota.LineageExecutionTest.test_durable_index_requires_every_frozen_member_receipt'),
    ('lineage_ambiguous_allocation', 'quota.py', "if attempt.get('placement'):\n                if (not isinstance(proof, dict) or not intent", 'if False:\n                if (not isinstance(proof, dict) or not intent', 'test_quota.LineageExecutionTest.test_prior_execution_and_budget_survive_rerun'),
    ('lineage_index_digest', 'tasks.py', "'execution': execution, 'index_head': index_head", "'execution': execution, 'index_head': None", 'test_quota.NewTaskOriginTest.test_lineage_index_tracks_reservation_and_rejects_truncation'),
    ('lineage_index_chain', 'tasks.py', "if type(row.get('sequence')) is not int or row != {**content, 'sha256': digest}:", 'if False:', 'test_quota.NewTaskOriginTest.test_lineage_index_tracks_reservation_and_rejects_truncation'),
    ('lineage_index_checkpoint', 'tasks.py', "if expected_head is not None and expected_head not in index['heads']:", 'if False:', 'test_quota.NewTaskOriginTest.test_lineage_index_tracks_reservation_and_rejects_truncation'),
    ('index_membership', 'quota.py', 'if task_id not in member_ids:', 'if False:', 'test_quota.LineageExecutionTest.test_durable_index_requires_every_frozen_member_receipt'),
    ('index_receipt_scope', 'quota.py', "origin.get('receipt_sha256') != entry['origin_receipt_sha256']", 'False', 'test_quota.LineageExecutionTest.test_durable_index_requires_every_frozen_member_receipt'),
    ('quota_question_size', 'tasks.py', 'if len(raw) > 1024 * 1024:', 'if False:', 'test_quota.NewTaskOriginTest.test_controller_inspected_screen_keeps_agy_quota_unknown'),
    ('interruption_screen_hash', 'tasks.py', 'if trigger_sha256 != args.screen_sha256:', 'if False:', 'test_quota.NewTaskOriginTest.test_controller_inspected_screen_keeps_agy_quota_unknown'),
    ('eligibility_security_stop', 'quota.py', "if status == 'technical_block':", 'if False:', 'test_quota.NativeQuotaTest.test_eligibility_skip_is_distinct_from_security_stop'),
    ('confirmed_reset_required', 'quota.py', '(not unverified and (reset is None or reset <= 0))', 'False', 'test_quota.QuotaDecisionTest.test_interruption_question_discloses_scope_and_is_not_consent'),
    ('clearance_exclusions', 'tasks.py', "or episode.get('exclusions_digest') != quota.exclusion_digest(task.get('denied_operations') or [])\n                or episode.get('hold_generation')", "or False\n                or episode.get('hold_generation')", 'test_quota.NewTaskOriginTest.test_controller_inspected_screen_keeps_agy_quota_unknown'),
    ('quota_clearance_proof', 'tasks.py', 'if verifier is None or verifier(root, task, episode, path, args.inspection_sha256) is not True:', 'if False:', 'test_quota.NewTaskOriginTest.test_controller_inspected_screen_keeps_agy_quota_unknown'),
    ('interruption_screen_confirmed', 'tasks.py', "(is_screen and proof.get('screen_confirmed') is not True)", 'False', 'test_quota.NewTaskOriginTest.test_controller_inspected_screen_keeps_agy_quota_unknown'),
    ('interruption_screen_unknown', 'tasks.py', "signal = quota.unknown('native_quota_interruption_unverified')", "signal = {'status': 'exhausted', 'reason': 'fabricated', 'reset': None}", 'test_quota.NewTaskOriginTest.test_controller_inspected_screen_keeps_agy_quota_unknown'),
    ('quota_decision_current_exclusions', 'tasks.py', "if (episode.get('exclusions_digest') != quota.exclusion_digest(task.get('denied_operations') or [])", 'if (False', 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),
    ('quota_decision_hold_generation', 'tasks.py', "or episode.get('hold_generation') != (task.get('policy_hold') or {}).get('generation')):\n            raise ValueError('quota episode exclusions or policy generation changed')", "or False):\n            raise ValueError('quota episode exclusions or policy generation changed')", 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),
    ('quota_stop_settlement', 'tasks.py', "if verifier is None or verifier(root, task) is not True:\n                    raise ValueError('quota stop", "if False:\n                    raise ValueError('quota stop", 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),
    ('quota_stop_disposition', 'tasks.py', "task['state'] = 'cancelled' if decision['choice'] == 'stop' else 'needs-user'", "task['state'] = 'needs-user'", 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),
    ('quota_question_request', 'quota.py', "doc['request'] != expected['request']", 'False', 'test_quota.QuotaDecisionTest.test_decision_binds_question_answer_episode_lineage_and_scope'),
    ('quota_question_request_hash', 'tasks.py', "if hashlib.sha256(request_bytes).hexdigest() != episode.get('request_sha256'):", 'if False:', 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),
    ('interruption_stopped', 'tasks.py', "proof.get('stopped') is not True", 'False', 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('interruption_timing', 'tasks.py', 'if not bound <= observed <= datetime.now(timezone.utc).timestamp() or at >= observed + 60:', 'if False:', 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('interruption_exhausted', 'tasks.py', "if signal.get('status') != 'exhausted':\n                raise ValueError('quota interruption", "if False:\n                raise ValueError('quota interruption", 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('interruption_front_pending', 'tasks.py', "episode = {'state': 'question_delivery_pending',", "episode = {'state': 'post_start_owner_pending',", 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('auto_agent_route', 'tasks.py', "if route not in {'hc', 'herdr1'}:", 'if False:', 'test_quota.NewTaskOriginTest.test_auto_v1_agent_route_is_not_dispatched'),
    ('remote_codex_block', 'tasks.py', "if harness == 'codex' or task.get('quota_policy') == 'auto-v1':", "if task.get('quota_policy') == 'auto-v1':", 'test_quota.NewTaskOriginTest.test_remote_codex_and_auto_v1_refuse_before_allocation'),
    ('remote_auto_block', 'tasks.py', "if harness == 'codex' or task.get('quota_policy') == 'auto-v1':", "if harness == 'codex':", 'test_quota.NewTaskOriginTest.test_remote_codex_and_auto_v1_refuse_before_allocation'),
    ('lineage_active_writer', 'tasks.py', "if verifier is None or verifier(root, prior_task) is not True:\n                    raise ValueError('another task", "if False:\n                    raise ValueError('another task", 'test_quota.NewTaskOriginTest.test_successor_cannot_overlap_running_lineage_writer'),
    ('lineage_retry_settlement', 'tasks.py', "if verifier is None or verifier(root, prior_task) is not True:\n                    raise ValueError('retry requires", "if False:\n                    raise ValueError('retry requires", 'test_quota.NewTaskOriginTest.test_retry_cannot_reuse_a_bound_unsettled_worker'),
    ('agy_interruption_unverified', 'quota.py', "(harness == 'agy' and not unverified)", 'False', 'test_quota.QuotaDecisionTest.test_interruption_question_discloses_scope_and_is_not_consent'),
    ('interruption_question_authority', 'quota.py', "'authority': 'question_intent_only'", "'authority': 'owner_approval'", 'test_quota.QuotaDecisionTest.test_interruption_question_discloses_scope_and_is_not_consent'),
    ('agy_ingress_route', 'tasks.py', "if route != 'herdr1' or getattr(args, 'machine', None) or getattr(args, 'remote_cwd', None):", 'if False:', 'test_agy_dispatch.AgyDispatchTest.test_bind_requires_local_route_and_managed_native_start'),
    ('agy_bind_start', 'tasks.py', "if managed and not attempt.get('placement'):", 'if False:', 'test_agy_dispatch.AgyDispatchTest.test_bind_requires_local_route_and_managed_native_start'),
    ('proposal_forged_duration', 'quota.py', "or proposal['expires_at'] > proposal['issued_at'] + 60", 'or False', 'test_quota.NativeQuotaTest.test_selection_proposal_expires_and_binds_context_and_native_signals'),
    ('proposal_recheck_native_deadline', 'quota.py', "return proposal['expires_at'] <= current['expires_at'] and all(", 'return all(', 'test_quota.NativeQuotaTest.test_selection_proposal_expires_and_binds_context_and_native_signals'),
    ('proposal_expiration', 'quota.py', "or not proposal['issued_at'] <= now < proposal['expires_at']):", 'or False):', 'test_quota.NativeQuotaTest.test_selection_proposal_expires_and_binds_context_and_native_signals'),
    ('proposal_context_binding', 'quota.py', "('authority', 'context_sha256', 'signals_sha256', 'candidates', 'outcome')", "('authority', 'signals_sha256', 'candidates', 'outcome')", 'test_quota.NativeQuotaTest.test_selection_proposal_expires_and_binds_context_and_native_signals'),
    ('proposal_signal_binding', 'quota.py', "('authority', 'context_sha256', 'signals_sha256', 'candidates', 'outcome')", "('authority', 'context_sha256', 'candidates', 'outcome')", 'test_quota.NativeQuotaTest.test_selection_proposal_expires_and_binds_context_and_native_signals'),
    ('proposal_native_validity', 'quota.py', 'bounds[name] = min(observed + 60, valid)', 'bounds[name] = now + 60', 'test_quota.NativeQuotaTest.test_selection_proposal_expires_and_binds_context_and_native_signals'),
    ('proposal_negative_reset', 'quota.py', "bounds[name] = signal['reset']", 'bounds[name] = now + 60', 'test_quota.NativeQuotaTest.test_selection_proposal_expires_and_binds_context_and_native_signals'),
    ('rpc_response_id', 'quota.py', "if type(message.get('id')) is not int or message['id'] not in {1, 2}:", 'if False:', 'test_quota.StatusTransportTest.test_unknown_or_boolean_response_id_cannot_authorize_status'),
    ('legacy_reroute_lineage', 'tasks.py', "prior_task = task if member['task'] == task['id'] else read_task(root, member['task'])", 'prior_task = task', 'test_quota.NewTaskOriginTest.test_legacy_reroute_checks_predecessor_not_just_current_task'),
    ('legacy_reroute_coverage', 'tasks.py', 'if verifier is None or verifier(root, prior_task, prior, args.kind) is not True:', 'if False:', 'test_quota.NewTaskOriginTest.test_legacy_reroute_refuses_uncorroborated_and_remote_coverage'),
    ('precutover_native_shape', 'quota.py', "(not task.get('origin') and not task.get('request_key'))", 'False', 'test_quota.LineageExecutionTest.test_pre_cutover_rerun_requires_validated_predecessor'),
    ('quota_plan_verification', 'tasks.py', 'if verifier(root, task, plan, args.plan_sha256, deadline=deadline - 2) is not True:', 'if False:', 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('registered_receipt', 'tasks.py', "if receipt not in task.get('quota_rpc_history', []):", 'if False:', 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('registered_scope', 'tasks.py', "receipt.get('host') != socket_module.gethostname() or receipt.get('codex_home') != str(codex_home)", "receipt.get('host') != socket_module.gethostname()", 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('registered_raw_hash', 'tasks.py', "if hashlib.sha256(raw).hexdigest() != receipt.get('sha256'):", 'if False:', 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('registered_positive_ttl', 'tasks.py', "if signal['status'] == 'available' and at >= timestamp + 60:", 'if False:', 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('lineage_ledger_shape', 'quota.py', "(task.get('origin') or task).get('request_key')", "task.get('request_key')", 'test_quota.LineageExecutionTest.test_index_recognizes_task_ledger_origin_shape'),
    ('agy_failed_check_override', 'quota.py', "if failed_check:\n        model = 'gemini-4-hydrogen-high'", "if False:\n        model = 'gemini-4-hydrogen-high'", 'test_quota.NativeQuotaTest.test_agy_cells_and_universal_failed_check_override'),
    ('lineage_start_digest', 'tasks.py', "json.dumps({'members': facts, 'execution': execution, 'index_head': index_head},", "json.dumps({'members': facts, 'index_head': index_head},", 'test_quota.NewTaskOriginTest.test_lineage_digest_changes_on_start_without_an_extra_attempt'),
    ('unanswered_delivery_reset', 'quota.py', "if harness == episode.get('harness') and (reset_elapsed or inspected_clear):", "if harness == episode.get('harness') and (reset_elapsed or inspected_clear) and episode.get('state') != 'question_delivery_pending':", 'test_quota.LineageGateTest.test_unanswered_episode_blocks_all_until_same_harness_reset'),
    ('review_separation', 'quota.py', 'if item != review_author]', 'if True]', 'test_quota.NativeQuotaTest.test_owner_candidate_order_and_review_author_separation'),
    ('agy_record_limit', 'agy.py', 'if len(line) > limit:', 'if False:', 'test_observe_agy.NativeEvidenceTest.test_transcript_limit_applies_per_record_and_hash_covers_all_bytes'),
    ('rpc_process_drift', 'quota.py', 'if final_proof != process_proof:', 'if False:', 'test_quota.StatusTransportTest.test_rpc_executable_identity_drift_rejects_response'),
    ('proposal_authority', 'quota.py', "{'authority': 'proposal_only', 'result': result}", "{'authority': 'registered', 'result': result}", 'test_quota.QuotaProposalCliTest.test_probe_and_selection_are_explicitly_non_authoritative'),
    ('proposal_duplicates', 'quota.py', "len(set(data['candidates'])) != len(data['candidates'])", 'False', 'test_quota.QuotaProposalCliTest.test_probe_and_selection_are_explicitly_non_authoritative'),
    ('native_release_contract', 'quota.py', "if not choice or doc.get('choice') != choice:", 'if False:', 'test_quota.ClaudePolicyScanTest.test_native_release_cannot_switch_contract'),
    ('native_release_preserve', 'tasks.py', "hold['state'] = 'released'", "hold['state'] = 'released'\n        task['denied_operations'] = []", 'test_quota.ClaudePolicyScanTest.test_owner_release_preserves_exclusion_and_new_denial_reholds'),
    ('native_release_fence', 'tasks.py', "released.get(quota.native_policy_key(attempt, item)) == 'released'", 'False', 'test_quota.ClaudePolicyScanTest.test_owner_release_preserves_exclusion_and_new_denial_reholds'),
    ('native_reject_rehold', 'quota.py', "if any(event.get('native_event_key') == key for event in events):", 'if False:', 'test_quota.ClaudePolicyScanTest.test_policy_event_holds_only_affected_task_and_deduplicates'),
    ('native_violation_priority', 'quota.py', "if not (previous.get('state') == 'active' and previous.get('source') == 'exclusion_violation'):", 'if True:', 'test_quota.ClaudePolicyScanTest.test_new_native_denial_cannot_replace_an_active_violation'),
    ('claude_child_membership', 'quota.py', '_claude_children(child_root) != children', 'False', 'test_quota.ClaudePolicyScanTest.test_clean_coverage_requires_stopped_and_stable_complete_children'),
    ('claude_child_link', 'quota.py', "item['child_id'] not in parent_links", 'False', 'test_quota.ClaudePolicyScanTest.test_clean_coverage_requires_stopped_and_stable_complete_children'),
    ('claude_nested_link', 'quota.py', 'parent is None or parent in parent_links', 'parent is None', 'test_quota.ClaudePolicyScanTest.test_nested_child_with_native_parent_link_can_use_distinct_cwd'),
    ('claude_child_session', 'quota.py', "if row.get('sessionId') not in (None, session):\n                        raise ValueError('Claude record belongs to another session')", "if False:\n                        raise ValueError('Claude record belongs to another session')", 'test_quota.ClaudePolicyScanTest.test_foreign_child_and_unresolved_denial_cannot_clear'),
    ('claude_tool_link', 'quota.py', "linked = assistants.get(row.get('sourceToolAssistantUUID'))", 'linked = None', 'test_quota.ClaudePolicyScanTest.test_child_only_denial_is_linked_and_not_a_clean_scan'),
    ('claude_stopped', 'quota.py', "'coverage_pending' if not settled else", "'coverage_pending' if False else", 'test_quota.ClaudePolicyScanTest.test_clean_coverage_requires_stopped_and_stable_complete_children'),
    ('violation_release_exclusions', 'tasks.py', "hold['state'] = 'released'", "hold['state'] = 'released'\n        task['denied_operations'] = []", 'test_quota.NewTaskOriginTest.test_violation_release_keeps_exclusions_and_never_reuses_worker'),
    ('violation_release_record', 'tasks.py', "hold['state'] = 'released'", "hold['state'] = 'released'\n        task['exclusion_violations'] = []", 'test_quota.NewTaskOriginTest.test_violation_release_keeps_exclusions_and_never_reuses_worker'),
    ('violation_reuse', 'tasks.py', "if args.reuse_agent and previous and (previous.get('reuse_forbidden') or any(", 'if args.reuse_agent and previous and (False or any(', 'test_quota.NewTaskOriginTest.test_violation_release_keeps_exclusions_and_never_reuses_worker'),
    ('violation_choice', 'quota.py', "choice not in {'release_to_auto_v1', 'cancel'}", 'False', 'test_quota.NewTaskOriginTest.test_violation_decision_rejects_unauthorized_and_stale_choices'),
    ('violation_stale', 'quota.py', "doc['violation_id'] != expected.get('violation_id')", 'False', 'test_quota.NewTaskOriginTest.test_violation_decision_rejects_unauthorized_and_stale_choices'),
    ('violation_grant_fields', 'quota.py', "or granted.get('resolution') != choice or granted.get('exclusions_digest') != exclusion_digest(exclusions)):\n        raise ValueError('violation decision cannot authorize an excluded operation')", "or granted.get('resolution') != choice or granted.get('exclusions_digest') != exclusion_digest(exclusions)) and False:\n        raise ValueError('violation decision cannot authorize an excluded operation')", 'test_quota.NewTaskOriginTest.test_violation_decision_rejects_unauthorized_and_stale_choices'),
    ('violation_operation_names', 'quota.py', 'any(value in field for value in forbidden for field in fields)', 'False', 'test_quota.NewTaskOriginTest.test_violation_decision_rejects_unauthorized_and_stale_choices'),
    ('audit_actual_acceptance', 'tasks.py', "if args.state == 'accepted' and task.get('denied_operations') and task.get('attempts'):", 'if False:', 'test_quota.ExclusionAuditTest.test_actual_acceptance_records_violation_before_refusal'),
    ('audit_stopped_proof', 'tasks.py', "if not isinstance(before, dict) or not before:\n            task['audit_pending'] = True\n            return 'audit_unverified'", "if not isinstance(before, dict) or not before:\n            before = {'forged': True}\n            verifier = lambda *args: before", 'test_quota.ExclusionAuditTest.test_actual_acceptance_rechecks_bound_audit_and_allows_nonoverlap'),
    ('audit_proof_stability', 'tasks.py', 'if end != before:', 'if False:', 'test_quota.ExclusionAuditTest.test_actual_acceptance_rechecks_bound_audit_and_allows_nonoverlap'),
    ('stream_session', 'quota.py', "payload.get('id') != session", 'False', 'test_quota.ExclusionAuditTest.test_codex_stream_binds_session_interval_and_detects_native_item'),
    ('stream_cwd', 'quota.py', "payload.get('cwd') != cwd", 'False', 'test_quota.ExclusionAuditTest.test_codex_stream_binds_session_interval_and_detects_native_item'),
    ('stream_interval', 'quota.py', "if agy.timestamp(record.get('timestamp')) <= reserved:\n                        continue\n                else:", 'if False:\n                        continue\n                else:', 'test_quota.ExclusionAuditTest.test_codex_stream_binds_session_interval_and_detects_native_item'),
    ('stream_opaque', 'quota.py', "findings.append({'status': 'audit_unverified', 'matches': [],\n                                         'source': {'path': str(path), 'line': number,\n                                                    'sha256': hashlib.sha256(line).hexdigest()}})", 'pass', 'test_quota.ExclusionAuditTest.test_codex_stream_does_not_ignore_unmodeled_tool_calls'),
    ('audit_hold_source', 'quota.py', "'state': 'active', 'source': 'exclusion_violation'", "'state': 'active', 'source': 'native_policy'", 'test_quota.ExclusionAuditTest.test_violation_creates_task_hold_and_invalidates_acceptance_once'),
    ('audit_needs_user', 'quota.py', "task.setdefault('policy_events', []).append(dict(task['policy_hold']))\n            task['state'] = 'needs-user'", "task.setdefault('policy_events', []).append(dict(task['policy_hold']))\n            pass", 'test_quota.ExclusionAuditTest.test_violation_creates_task_hold_and_invalidates_acceptance_once'),
    ('audit_clear_selection', 'quota.py', "task['state'] = 'needs-user'\n            task.pop('quota_selection', None)", "task['state'] = 'needs-user'\n            pass", 'test_quota.ExclusionAuditTest.test_violation_creates_task_hold_and_invalidates_acceptance_once'),
    ('audit_clear_grant', 'quota.py', "task['quota_episode'].pop('owner_grant', None)\n            attempt['observed_model']", "pass\n            attempt['observed_model']", 'test_quota.ExclusionAuditTest.test_violation_creates_task_hold_and_invalidates_acceptance_once'),
    ('audit_clear_observation', 'quota.py', "attempt['observed_model'] = attempt['observed_effort'] = None", 'pass', 'test_quota.ExclusionAuditTest.test_violation_creates_task_hold_and_invalidates_acceptance_once'),
    ('audit_unverified_acceptance', 'tasks.py', "if args.state == 'accepted' and task.get('audit_unverified'):", 'if False:', 'test_quota.ExclusionAuditTest.test_unverified_audit_blocks_actual_acceptance'),
    ('item_command', 'quota.py', "outcome = audit_command(exclusion['detail'], item.get('command'), item.get('cwd'))", "outcome = 'no_match'", 'test_quota.ExclusionAuditTest.test_codex_item_adapter_matches_real_host_shape_even_when_failed'),
    ('item_file', 'quota.py', "outcome = audit_file_changes(exclusion.get('detail'), item.get('changes'), frozen_cwd)", "outcome = 'no_match'", 'test_quota.ExclusionAuditTest.test_codex_file_change_adapter_uses_path_map'),
    ('item_cross_command_file', 'quota.py', "possible = bool(set(command['paths']) & targets) or command['unresolved']", 'possible = False', 'test_quota.ExclusionAuditTest.test_codex_file_change_adapter_uses_path_map'),
    ('item_cross_file_command', 'quota.py', "'audit_unverified' if paths & set(detail.get('paths', ())) else 'no_match'", "'no_match'", 'test_quota.ExclusionAuditTest.test_codex_file_change_adapter_uses_path_map'),
    ('file_exact', 'quota.py', 'if actual == exclusion:', 'if False:', 'test_quota.ExclusionAuditTest.test_file_action_requires_exact_kind_patch_and_lexical_path'),
    ('file_same_path', 'quota.py', "if ({actual['path'], actual['move_path']} - {None}) & excluded_paths:", 'if False:', 'test_quota.ExclusionAuditTest.test_file_action_requires_exact_kind_patch_and_lexical_path'),
    ('file_content_shape', 'quota.py', "content = action.get('unified_diff') if kind == 'update' else action.get('content')", "content = action.get('unified_diff')", 'test_quota.ExclusionAuditTest.test_file_action_requires_exact_kind_patch_and_lexical_path'),
    ('audit_equivalence', 'quota.py', "observed.get('digest') == exclusion.get('digest')", 'False', 'test_quota.ExclusionAuditTest.test_equivalent_static_commands_match_across_spelling_and_wrapper'),
    ('audit_opaque_overlap', 'quota.py', "if (observed['opaque'] or exclusion.get('opaque')) and (overlap or observed['unresolved'] or exclusion.get('unresolved')):", 'if False:', 'test_quota.ExclusionAuditTest.test_opaque_overlap_requires_review_but_nonoverlap_is_residual'),
    ('audit_opaque_nonoverlap', 'quota.py', "return 'residual_coverage'", "return 'audit_unverified'", 'test_quota.ExclusionAuditTest.test_opaque_overlap_requires_review_but_nonoverlap_is_residual'),
    ('audit_wrapper', 'quota.py', "executable in {'sh', 'bash', 'zsh', 'dash'} and len(argv) == 3", 'False', 'test_quota.ExclusionAuditTest.test_equivalent_static_commands_match_across_spelling_and_wrapper'),
    ('violation_ingress', 'tasks.py', 'stop = quota.dispatch_gate(task, harness, int(datetime.now(timezone.utc).timestamp()))', 'stop = None', 'test_quota.NewTaskOriginTest.test_exclusion_violation_blocks_real_attempt_and_helper_ingresses'),
    ('resolve_target', 'tasks.py', "'task': task['id'], 'target': 'claude'", "'task': task['id'], 'target': 'codex'", 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),
    ('resolve_exclusions', 'tasks.py', "'exclusions_digest': episode['exclusions_digest'], 'task': task['id'], 'target': 'claude'", "'exclusions_digest': 'changed', 'task': task['id'], 'target': 'claude'", 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),
    ('resolve_replay', 'tasks.py', "any(item.get('source', {}).get('sha256') == args.decision_sha256\n               for item in episode.get('decisions', []))", 'False', 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),
    ('resolve_wait_no_grant', 'tasks.py', "episode['state'] = 'quota_reset_wait'\n            episode.pop('owner_grant', None)", "episode['state'] = 'quota_reset_wait'\n            episode['owner_grant'] = {}", 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),
    ('budget_lineage', 'tasks.py', 'lineage[\'spent\'] >= task["max_attempts"]', 'len(task[\'attempts\']) >= task["max_attempts"]', 'test_quota.NewTaskOriginTest.test_rerun_spends_whole_lineage_budget'),
    ('budget_extension_hash', 'quota.py', "if hashlib.sha256(raw).hexdigest() != digest:\n        raise ValueError('extension decision digest changed')", "if False:\n        raise ValueError('extension decision digest changed')", 'test_quota.NewTaskOriginTest.test_lineage_budget_extension_uses_owner_decision_file'),
    ('budget_extension_inheritance', 'tasks.py', "task['max_attempts'] = max(task['max_attempts'], inherited['max_attempts'])", 'pass', 'test_quota.NewTaskOriginTest.test_lineage_budget_extension_uses_owner_decision_file'),
    ('new_budget_limit', 'tasks.py', 'if args.max_attempts > 3:', 'if False:', 'test_quota.NewTaskOriginTest.test_new_freezes_real_receipt_and_enforces_three_attempt_budget'),
    ('new_duplicate_hold', 'tasks.py', 'if held:', 'if False:', 'test_quota.NewTaskOriginTest.test_duplicate_active_hold_refuses_and_continuation_is_same_task'),
    ('new_lineage_spent', 'tasks.py', "sum(len(item.get('attempts', [])) for item in predecessors)", '0', 'test_quota.NewTaskOriginTest.test_pre_cutover_predecessor_can_match_linear_parent'),
    ('new_exclusions', 'tasks.py', '"denied_operations": denied,', '"denied_operations": [],', 'test_quota.NewTaskOriginTest.test_rerun_inherits_attempts_exclusions_and_episode'),
    ('new_episode', 'tasks.py', "task['quota_episode'] = active_episodes[0]", 'pass', 'test_quota.NewTaskOriginTest.test_rerun_inherits_attempts_exclusions_and_episode'),
    ('lineage_predecessor', 'quota.py', "if same_child and not any(task.get('id') == predecessor for task in same_child):", 'if False:', 'test_quota.LineageExecutionTest.test_pre_cutover_rerun_requires_validated_predecessor'),
    ('lineage_spent', 'quota.py', "reserved.add((entry['task_id'], number))", 'pass', 'test_quota.LineageExecutionTest.test_prior_execution_and_budget_survive_rerun'),
    ('lineage_execution', 'quota.py', "elif kind == 'start':\n            key = (entry['task_id'], entry.get('attempt'))\n            proof = verified_unstarted.get(key) or {}\n            prior = True", "elif kind == 'start':\n            key = (entry['task_id'], entry.get('attempt'))\n            proof = verified_unstarted.get(key) or {}\n            pass", 'test_quota.LineageExecutionTest.test_prior_execution_and_budget_survive_rerun'),
    ('lineage_allocation', 'quota.py', "if (key not in allocation_intents or key in allocated_shells\n                    or entry.get('allocation_id') != intent.get('allocation_id')\n                    or entry.get('nonce') != intent.get('nonce')):", 'if False:', 'test_quota.LineageExecutionTest.test_uncertain_allocations_never_prove_no_prior_execution'),
    ('origin_controller', 'quota.py', "receipt.get('controller_owner') != controller_owner", 'False', 'test_quota.OwnerRequestTest.test_origin_receipt_binds_source_and_excludes_tool_result'),
    ('origin_action', 'quota.py', "receipt.get('action_id') != action_id", 'False', 'test_quota.OwnerRequestTest.test_origin_receipt_binds_source_and_excludes_tool_result'),
    ('origin_source_hash', 'quota.py', 'hashlib.sha256(source).hexdigest() != source_digest', 'False', 'test_quota.OwnerRequestTest.test_origin_receipt_binds_source_and_excludes_tool_result'),
    ('origin_tool_result', 'quota.py', "item.get('type') == 'text'", 'True', 'test_quota.OwnerRequestTest.test_origin_receipt_binds_source_and_excludes_tool_result'),
    ('origin_question_pointer', 'quota.py', "not locator.endswith('/answer')", 'False', 'test_quota.OwnerRequestTest.test_origin_receipt_binds_source_and_excludes_tool_result'),
    ('decision_question', 'quota.py', "doc['question'] != expected.get('question') or doc['asked_by'] != expected.get('asked_by')):", "False or doc['asked_by'] != expected.get('asked_by')):", 'test_quota.QuotaDecisionTest.test_decision_binds_question_answer_episode_lineage_and_scope'),
    ('decision_controller', 'quota.py', "doc['question'] != expected.get('question') or doc['asked_by'] != expected.get('asked_by')):", "doc['question'] != expected.get('question') or False):", 'test_quota.QuotaDecisionTest.test_decision_binds_question_answer_episode_lineage_and_scope'),
    ('decision_kind', 'quota.py', "if not isinstance(doc, dict) or doc.get('kind') != 'owner decision via question tool':", 'if not isinstance(doc, dict) or False:', 'test_quota.QuotaDecisionTest.test_decision_binds_question_answer_episode_lineage_and_scope'),
    ('decision_hash', 'quota.py', "if hashlib.sha256(raw).hexdigest() != digest:\n        raise ValueError('decision digest changed')", "if False:\n        raise ValueError('decision digest changed')", 'test_quota.QuotaDecisionTest.test_decision_binds_question_answer_episode_lineage_and_scope'),
    ('decision_pointer', 'quota.py', "if _pointer(doc, pointer) != doc['answer']:", 'if False:', 'test_quota.QuotaDecisionTest.test_decision_binds_question_answer_episode_lineage_and_scope'),
    ('decision_answer', 'quota.py', "choices[choice] != doc['answer']", 'False', 'test_quota.QuotaDecisionTest.test_decision_binds_question_answer_episode_lineage_and_scope'),
    ('decision_scope', 'quota.py', 'actual != {k: expected[k] for k in required}', 'False', 'test_quota.QuotaDecisionTest.test_decision_binds_question_answer_episode_lineage_and_scope'),
    ('rpc_openai_key', 'quota.py', "env.pop('OPENAI_API_KEY', None)", 'pass', 'test_quota.StatusTransportTest.test_fixed_rpc_uses_neutral_cwd_and_returns_observed_bytes'),
    ('rpc_codex_key', 'quota.py', "env.pop('CODEX_API_KEY', None)", 'pass', 'test_quota.StatusTransportTest.test_fixed_rpc_uses_neutral_cwd_and_returns_observed_bytes'),
    ('rpc_total_deadline', 'quota.py', 'deadline = min(deadline, time.monotonic() + 15) if deadline is not None else time.monotonic() + 15', 'deadline = time.monotonic() + 30', 'test_quota.StatusTransportTest.test_timeout_terminates_and_reaps_owned_process_group'),
    ('rpc_cleanup_reserve', 'quota.py', 'selector.select(max(0, deadline - 2 - time.monotonic()))', 'selector.select(max(0, deadline - time.monotonic()))', 'test_quota.StatusTransportTest.test_timeout_terminates_and_reaps_owned_process_group'),
    ('rpc_method', 'quota.py', "'method': 'account/rateLimits/read'", "'method': 'turn/start'", 'test_quota.StatusTransportTest.test_fixed_rpc_uses_neutral_cwd_and_returns_observed_bytes'),
    ('rpc_command', 'quota.py', "['codex', 'app-server', '--stdio']", "['codex', 'exec', '--stdio']", 'test_quota.StatusTransportTest.test_fixed_rpc_uses_neutral_cwd_and_returns_observed_bytes'),
    ('rpc_unexpected_method', 'quota.py', "message.get('method') not in {'configWarning', 'remoteControl/status/changed'} or 'id' in message", 'False', 'test_quota.StatusTransportTest.test_unexpected_server_method_cannot_authorize_status'),
    ('rpc_ancestor_mode', 'quota.py', 'if info.st_mode & 0o022 and not (info.st_uid == 0 and info.st_mode & stat.S_ISVTX):', 'if False:', 'test_quota.StatusTransportTest.test_status_rpc_rejects_group_writable_ancestor'),
    ('coverage_unverified', 'quota.py', "return 'coverage_unverified' if started else 'coverage_pending'", "return 'coverage_clear' if started else 'coverage_pending'", 'test_quota.CoverageTest.test_codex_and_agy_completed_records_never_create_complete_coverage'),
    ('coverage_manifest', 'quota.py', 'not started or not manifest_complete or not settled', 'not started', 'test_quota.CoverageTest.test_claude_coverage_requires_settled_complete_manifest'),
    ('coverage_events', 'quota.py', "any(event != 'not_policy_event' for event in events)", 'False', 'test_quota.CoverageTest.test_claude_coverage_requires_settled_complete_manifest'),
    ('violation_stop', 'quota.py', "hold.get('source') == 'exclusion_violation'", 'False', 'test_quota.LineageGateTest.test_violation_blocks_every_harness_and_ordinary_hold_pins_only_its_harness'),
    ('episode_reset', 'quota.py', "harness == episode.get('harness') and (reset_elapsed or inspected_clear)", "harness == episode.get('harness')", 'test_quota.LineageGateTest.test_unanswered_episode_blocks_all_until_same_harness_reset'),
    ('episode_no_switch', 'quota.py', "harness == episode.get('harness') and (reset_elapsed or inspected_clear)", '(reset_elapsed or inspected_clear)', 'test_quota.LineageGateTest.test_unanswered_episode_blocks_all_until_same_harness_reset'),
    ('grant_generation', 'quota.py', "and grant.get('episode_generation') == episode.get('generation')", 'and True', 'test_quota.LineageGateTest.test_only_explicit_scoped_grant_allows_claude_remainder'),
    ('policy_kind', 'quota.py', "if denial in known_denials:\n        return 'policy_rejected'", "if False:\n        return 'policy_rejected'", 'test_quota.NativePolicyTest.test_real_shaped_child_denial_and_nonpolicy_controls'),
    ('invalid_input', 'quota.py', "if denial in benign_denials or source in {'invalid_input', 'user_abort'}:", "if denial in benign_denials or source in {'user_abort'}:", 'test_quota.NativePolicyTest.test_real_shaped_child_denial_and_nonpolicy_controls'),
    ('hook_denial', 'quota.py', "source == 'hook' and reason == 'hook:PreToolUse'", 'False', 'test_quota.NativePolicyTest.test_real_shaped_child_denial_and_nonpolicy_controls'),
    ('contradictory_denial', 'quota.py', "if denial in known_denials and (verdict == 'accept' or source in {'invalid_input', 'user_abort'}):", 'if False:', 'test_quota.NativePolicyTest.test_real_shaped_child_denial_and_nonpolicy_controls'),
    ('claude_error', 'quota.py', "record.get('error') != 'rate_limit'", 'False', 'test_quota.NativeQuotaTest.test_claude_native_discriminators_and_scope'),
    ('claude_overage', 'quota.py', 'if overage is not False:', 'if False:', 'test_quota.NativeQuotaTest.test_claude_native_discriminators_and_scope'),
    ('claude_scope', 'quota.py', "scope not in {'five_hour', 'seven_day'}", 'False', 'test_quota.NativeQuotaTest.test_claude_native_discriminators_and_scope'),
    ('claude_reset', 'quota.py', 'type(reset) is not int or reset <= now', 'type(reset) is not int', 'test_quota.NativeQuotaTest.test_claude_native_discriminators_and_scope'),
    ('codex_positive', 'quota.py', 'allowed is True and spend is False', 'allowed is not False and spend is not True', 'test_quota.NativeQuotaTest.test_codex_rpc_requires_explicit_ordinary_allowance'),
    ('preferred_unknown', 'quota.py', "if status not in {'available', 'exhausted', 'unknown'}:", "if status == 'unknown':", 'test_quota.NativeQuotaTest.test_unknown_preferred_starts_before_available_alternate'),
    ('native_prompt_flag', 'agy.py', "'--prompt-interactive', prompt", "'--print', prompt", 'test_observe_agy.NativeEvidenceTest.test_native_launch_argument_order_and_resume'),
    ('parent_no_follow', 'agy.py', 'os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory', 'os.O_RDONLY | os.O_DIRECTORY, dir_fd=directory', 'test_observe_agy.NativeEvidenceTest.test_parent_symlink_and_oversize_refuse'),
    ('uuid_layout', 'agy.py', 'not UUID.fullmatch(session) or ', '', 'test_observe_agy.NativeEvidenceTest.test_observe_requires_native_uuid_and_matching_cache_identity'),
    ('source_user', 'agy.py', "isinstance(row, dict) and row.get('source') == 'USER_EXPLICIT' and row.get('type') == 'USER_INPUT'", "isinstance(row, dict) and row.get('type') == 'USER_INPUT'", 'test_observe_agy.NativeEvidenceTest.test_observe_requires_exact_first_launch_prompt'),
    ('wrapper_count', 'agy.py', "content.count('<USER_REQUEST>') != 1 or content.count('</USER_REQUEST>') != 1", 'False', 'test_observe_agy.NativeEvidenceTest.test_observe_requires_exact_first_launch_prompt'),
    ('response_source', 'agy.py', "row.get('source') != 'MODEL' or ", '', 'test_observe_agy.NativeEvidenceTest.test_observe_counts_only_new_completed_model_responses'),
    ('response_type', 'agy.py', "row.get('type') != 'PLANNER_RESPONSE'", 'False', 'test_observe_agy.NativeEvidenceTest.test_observe_counts_only_new_completed_model_responses'),
    ('response_timestamp', 'agy.py', "if timestamp(row.get('created_at')) <= after:", 'if False:', 'test_observe_agy.NativeEvidenceTest.test_observe_counts_only_new_completed_model_responses'),
    ('turn_timestamp', 'agy.py', "max(timestamp(since), timestamp(identity['records'][identity['turn_index']].get('created_at')))", 'timestamp(since)', 'test_observe_agy.NativeEvidenceTest.test_agy_resume_requires_matching_current_turn_before_new_response'),
    ('cache_identity', 'agy.py', "if summary['ID'] != session:", 'if False:', 'test_observe_agy.NativeEvidenceTest.test_observe_requires_native_uuid_and_matching_cache_identity'),
    ('exact_prompt', 'agy.py', "request(inputs[0][1].get('content')) != original_prompt", 'False', 'test_observe_agy.NativeEvidenceTest.test_observe_requires_exact_first_launch_prompt'),
    ('completed_status', 'agy.py', "row.get('status') != 'DONE'", 'False', 'test_observe_agy.NativeEvidenceTest.test_observe_counts_only_new_completed_model_responses'),
    ('mixed_pair', 'agy.py', 'if pairs != {(model, effort)}:', 'if (model, effort) not in pairs:', 'test_observe_agy.NativeEvidenceTest.test_observe_refuses_no_generation_and_mixed_pairs'),
    ('local_uri', 'agy.py', "parsed.scheme != 'file' or parsed.netloc or parsed.query or parsed.fragment", 'False', 'test_observe_agy.NativeEvidenceTest.test_observe_requires_native_local_workspace_uri'),
    ('reuse_new_turn', 'agy.py', 'if not reuse:', 'if True:', 'test_observe_agy.NativeEvidenceTest.test_reuse_requires_a_new_turn_even_for_identical_prompt'),
    ('later_user_turn', 'agy.py', "if row.get('source') == 'USER_EXPLICIT' and row.get('type') == 'USER_INPUT':", 'if False:', 'test_observe_agy.NativeEvidenceTest.test_later_unrelated_turn_cannot_supply_completion'),
    ('contract', 'tasks.py', "task.get('contract') != 'envelope-v1' or ", '', 'test_quota.AgyContractTest.test_agy_requires_auto_v1_and_envelope_v1_at_every_ingress'),
    ('quota_policy', 'tasks.py', "if task.get('contract') != 'envelope-v1' or task.get('quota_policy') != 'auto-v1':", "if task.get('contract') != 'envelope-v1':", 'test_quota.AgyContractTest.test_agy_requires_auto_v1_and_envelope_v1_at_every_ingress'),
    ('existing_attempt_ingress', 'tasks.py', "or (task.get('attempts') and task['attempts'][-1].get('kind') == 'agy')", 'or False', 'test_quota.AgyContractTest.test_agy_requires_auto_v1_and_envelope_v1_at_every_ingress'),
    ('frozen_prompt', 'tasks.py', 'args.launch_prompt != turn', 'False', 'test_observe_agy.NativeEvidenceTest.test_agy_observe_expected_prompt_is_frozen_not_cli_argument'),
    ('agy_rebind', 'tasks.py', "for h in task['history'] if 'rebind' in h", "for h in task['history'] if False", 'test_observe_agy.NativeEvidenceTest.test_rebind_invalidated_session_cannot_be_observed'),
    ('clear_prior_model', 'tasks.py', "attempt['observed_model'] = attempt['observed_effort'] = None\n            attempt.pop('observed_agy_proof', None)", "pass\n            attempt.pop('observed_agy_proof', None)", 'test_observe_agy.NativeEvidenceTest.test_every_reobserve_failure_revokes_previous_model_effort'),
    ('turn_prompt_freeze', 'tasks.py', "turn is not None and turn.get('prompt') != prompt", 'False', 'test_agy_dispatch.AgyDispatchTest.test_launch_freezes_original_and_turn_prompt'),
    ('d01_deploy_quota_module', 'cookbooks/claude-code/chief-of-staff-skill.rb', ' scripts/quota.py ', ' ', 'test_agy_dispatch.DeploymentContractTest.test_new_quota_modules_are_deployed_without_policy_resources'),
    ('d01_deploy_agy_module', 'cookbooks/claude-code/chief-of-staff-skill.rb', ' scripts/agy.py ', ' ', 'test_agy_dispatch.DeploymentContractTest.test_new_quota_modules_are_deployed_without_policy_resources'),
    ('d01_hook_resource', 'cookbooks/claude-code/chief-of-staff-skill.rb', 'agents_skill_link "chief-of-staff"\n', 'agents_skill_link "chief-of-staff"\nremote_file "hooks/extra" do\nend\n', 'test_agy_dispatch.DeploymentContractTest.test_new_quota_modules_are_deployed_without_policy_resources'),
    ('d01_distribution_list', 'bin/test-claude-distribution', 'scripts/agy.py scripts/board.rb', 'scripts/board.rb', 'test_agy_dispatch.DeploymentContractTest.test_new_quota_modules_are_deployed_without_policy_resources'),
    ('d02_quota_runner', '.github/workflows/test-setup.yml', '        python3 cookbooks/claude-code/files/skills/chief-of-staff/scripts/test_mutate_quota_agy.py --output "$evidence/quota-agy-mutations"\n', '', 'test_agy_dispatch.DeploymentContractTest.test_ci_runs_quota_agy_mutations_without_replacing_placement_suite'),
    ('d02_placement_runner', '.github/workflows/test-setup.yml', 'test_mutate_worker_placement.py --output "$evidence/mutations"', 'test_mutate_worker_placement.py --help', 'test_agy_dispatch.DeploymentContractTest.test_ci_runs_quota_agy_mutations_without_replacing_placement_suite'),
    ('d02_action_pin', '.github/workflows/test-setup.yml', 'uses: aws-actions/configure-aws-credentials@e1253824e5c10ff9df46874f81ed3ec929e19cfd', 'uses: aws-actions/configure-aws-credentials@v6', 'test_agy_dispatch.DeploymentContractTest.test_ci_runs_quota_agy_mutations_without_replacing_placement_suite'),
    ('d03_agy_cell', 'cookbooks/claude-code/files/skills/chief-of-staff/references/dispatch.md', '| Documents, PRDs | Claude | opus / high | none | gemini-4-neon-high / high |', '| Documents, PRDs | Claude | opus / high | none | gemini-4-hydrogen-high / high |', 'test_agy_dispatch.DeploymentContractTest.test_dispatch_cells_match_owner_and_f7fe2ec'),
    ('d03_original_cell', 'cookbooks/claude-code/files/skills/chief-of-staff/references/dispatch.md', '| Implementation, exacting | Codex | opus / high (xhigh over 30 min) | gpt-6.1-sol / max |', '| Implementation, exacting | Codex | opus / high (xhigh over 30 min) | gpt-6.1-sol / high |', 'test_agy_dispatch.DeploymentContractTest.test_dispatch_cells_match_owner_and_f7fe2ec'),
    ('d03_default_cell', 'cookbooks/claude-code/files/skills/chief-of-staff/references/dispatch.md', '| Daily admin (mail, calendar) | Claude |', '| Daily admin (mail, calendar) | either |', 'test_agy_dispatch.DeploymentContractTest.test_dispatch_cells_match_owner_and_f7fe2ec'),
    ('d03_cos_unused', 'cookbooks/claude-code/files/skills/chief-of-staff/references/dispatch.md', '| none | none (not used) |', '| none | none |', 'test_agy_dispatch.DeploymentContractTest.test_dispatch_cells_match_owner_and_f7fe2ec'),
    ('d03_failed_check_override', 'quota.py', "    if failed_check:\n        model = 'gemini-4-hydrogen-high'", "    if False:\n        model = 'gemini-4-hydrogen-high'", 'test_agy_dispatch.DeploymentContractTest.test_dispatch_cells_match_owner_and_f7fe2ec'),
    ('d03_row_effort', 'quota.py', "'Implementation, exacting': 'gemini-4-neon-xhigh',", "'Implementation, exacting': 'gemini-4-neon-high',", 'test_agy_dispatch.DeploymentContractTest.test_dispatch_cells_match_owner_and_f7fe2ec'),
    ('a06_no_counted_response', 'agy.py', 'if pairs != {(model, effort)}:', 'if pairs and pairs != {(model, effort)}:', 'test_observe_agy.NativeEvidenceTest.test_observe_refuses_no_generation_and_mixed_pairs'),
    ('a06_second_pair', 'agy.py', 'if pairs != {(model, effort)}:', 'if (model, effort) not in pairs:', 'test_observe_agy.NativeEvidenceTest.test_observe_refuses_no_generation_and_mixed_pairs'),
    ('a06_pending_response', 'agy.py', "if row.get('status') != 'DONE':\n            raise ValueError('native model response is not complete')", "if row.get('status') != 'DONE':\n            continue", 'test_observe_agy.NativeEvidenceTest.test_observe_refuses_no_generation_and_mixed_pairs'),
    ('a08_envelope_complete', 'tasks.py', 'if not args.waived_by_owner and (envelope.get("status") != "done" or not all(', 'if not args.waived_by_owner and False and (envelope.get("status") != "done" or not all(', 'test_observe_agy.NativeEvidenceTest.test_accept_requires_matching_observation_envelope_and_check'),
    ('a08_observed_model', 'tasks.py', 'if (not model_matches(attempt.get("requested_model"), attempt.get("observed_model"))\n                    or attempt.get("observed_effort") != attempt.get("effort")):', 'if (False\n                    or attempt.get("observed_effort") != attempt.get("effort")):', 'test_observe_agy.NativeEvidenceTest.test_accept_requires_matching_observation_envelope_and_check'),
    ('a08_observed_effort', 'tasks.py', 'or attempt.get("observed_effort") != attempt.get("effort")):', 'or False):', 'test_observe_agy.NativeEvidenceTest.test_accept_requires_matching_observation_envelope_and_check'),
    ('a08_check_receipt', 'tasks.py', 'if not receipt or latest.get("envelope_receipt") != receipt:', 'if not receipt:', 'test_observe_agy.NativeEvidenceTest.test_accept_requires_matching_observation_envelope_and_check'),
    ('a08_check_exit', 'tasks.py', 'if latest["exit_status"] != 0:', 'if False:', 'test_observe_agy.NativeEvidenceTest.test_accept_requires_matching_observation_envelope_and_check'),
    ('a09_rebind', 'tasks.py', "for h in task['history'] if 'rebind' in h):", "for h in task['history'] if False):", 'test_observe_agy.NativeEvidenceTest.test_rebind_and_resume_keep_native_session_and_fresh_turn'),
    ('a09_resume_session', 'tasks.py', "if attempt.get('resume_session') and attempt['resume_session'] != identity['session']:", 'if False:', 'test_observe_agy.NativeEvidenceTest.test_rebind_and_resume_keep_native_session_and_fresh_turn'),
    ('a09_fresh_turn', 'tasks.py', "attempt['created_at'], reuse=attempt.get('reuse', False))", "attempt['created_at'], reuse=False)", 'test_observe_agy.NativeEvidenceTest.test_rebind_and_resume_keep_native_session_and_fresh_turn'),
    ('a11_variant_guard', 'agy.py', 'if VARIANTS.get(model) != effort or model not in VARIANTS:', 'if False:', 'test_observe_agy.NativeEvidenceTest.test_only_five_owner_variants_can_be_observed'),
    ('a11_extra_variant', 'agy.py', "    'gemini-4-neon-xhigh': 'xhigh',\n}", "    'gemini-4-neon-xhigh': 'xhigh',\n    'gemini-4-hydrogen-xhigh': 'xhigh',\n}", 'test_observe_agy.NativeEvidenceTest.test_only_five_owner_variants_can_be_observed'),
    ('a12_expected_source', 'tasks.py', "            original = first['prompt']\n            turn = attempt['turn_launch_request']['prompt']\n            if args.launch_prompt is not None and args.launch_prompt != turn:", "            original = turn = args.launch_prompt if args.launch_prompt is not None else first['prompt']\n            if False:", 'test_observe_agy.NativeEvidenceTest.test_agy_observe_expected_prompt_is_frozen_not_cli_argument'),
    ('a12_first_overwrite', 'tasks.py', "            original = first['prompt']\n            turn = attempt['turn_launch_request']['prompt']", "            original = first['prompt'] = args.launch_prompt or first['prompt']\n            turn = attempt['turn_launch_request']['prompt']", 'test_observe_agy.NativeEvidenceTest.test_agy_observe_expected_prompt_is_frozen_not_cli_argument'),
    ('a05_missing_model', 'agy.py', "found = row.get('model')", "found = row.get('model') or model", 'test_observe_agy.NativeEvidenceTest.test_observe_requires_model_and_validated_variant_effort'),
    ('a10_regular_file', 'agy.py', 'if not stat.S_ISREG(before.st_mode) or before.st_size > limit:', 'if before.st_size > limit:', 'test_observe_agy.NativeEvidenceTest.test_native_transcript_and_metadata_file_guards'),
    ('a13_settle_identity', 'tasks.py', "            identity = agy.native_identity(transcript, metadata,\n                attempt['execution_context']['execution_cwd'], first['prompt'],\n                attempt['turn_launch_request']['prompt'], attempt['created_at'],\n                reuse=attempt.get('reuse', False))\n            attempt['native_session'] = session", "            identity = {'session': session}\n            attempt['native_session'] = session", 'test_observe_agy.NativeEvidenceTest.test_settle_uuid_requires_native_identity_before_reuse'),
    ('a14_turn_match', 'agy.py', "if request(row.get('content')) == turn_prompt and timestamp(row.get('created_at')) >= after]", "if timestamp(row.get('created_at')) >= after]", 'test_observe_agy.NativeEvidenceTest.test_agy_resume_requires_matching_current_turn_before_new_response'),
    ('a10_transcript_regular', 'agy.py', "        if not stat.S_ISREG(os.fstat(fd).st_mode):\n            raise ValueError('native transcript must be a regular file')\n    except BaseException:", '        pass\n    except BaseException:', 'test_observe_agy.NativeEvidenceTest.test_native_transcript_and_metadata_file_guards'),
    ('l08_recipe_agy_branch', 'placement.py', "        if attempt.get('kind') == 'agy':\n            import agy\n            if recipe.get('source') is not None", "        if False:\n            import agy\n            if recipe.get('source') is not None", 'test_worker_placement.PlacementTest.test_placement_agy_default_recipe_exact_first_and_resume_argv'),
    ('l08_recipe_argv', 'placement.py', "if (hc or recipe['argv'] != expected_argv or recipe.get('env_set') != expected_env", "if (hc or recipe.get('env_set') != expected_env", 'test_worker_placement.PlacementTest.test_placement_agy_default_recipe_exact_first_and_resume_argv'),
    ('l08_recipe_uuid', 'placement.py', "                                            turn.get('prompt'), attempt.get('resume_session'))", "                                            turn.get('prompt'), None)", 'test_worker_placement.PlacementTest.test_placement_agy_default_recipe_exact_first_and_resume_argv'),
    ('l08_recipe_prompt_self', 'placement.py', "                                            turn.get('prompt'), attempt.get('resume_session'))", "                                            recipe['argv'][-1], attempt.get('resume_session'))", 'test_worker_placement.PlacementTest.test_placement_agy_default_recipe_exact_first_and_resume_argv'),
    ('l08_recipe_log', 'placement.py', "expected_argv = agy.launch_argv(plan['argv'][0], attempt['model'], attempt['effort'], log,", "expected_argv = agy.launch_argv(plan['argv'][0], attempt['model'], attempt['effort'], recipe['argv'][recipe['argv'].index('--log-file') + 1] if '--log-file' in recipe['argv'] else log,", 'test_worker_placement.PlacementTest.test_placement_agy_default_recipe_exact_first_and_resume_argv'),
    ('l08_launch_command_branch', 'tasks.py', "        if attempt.get('kind') == 'agy':\n            plan = attempt.get('default_launch_plan')\n            if not plan or plan.get('harness') != 'agy':", "        if False:\n            plan = attempt.get('default_launch_plan')\n            if not plan or plan.get('harness') != 'agy':", 'test_worker_placement.PlacementTest.test_placement_agy_default_recipe_exact_first_and_resume_argv'),
    ('l08_launch_command_freeze', 'tasks.py', '            agy.verify_frozen_plan(root, task, attempt, placement.owner_epoch(task))\n            freeze_launch_request(task, attempt, args.prompt)', '            agy.verify_frozen_plan(root, task, attempt, placement.owner_epoch(task))', 'test_worker_placement.PlacementTest.test_placement_agy_default_recipe_exact_first_and_resume_argv'),
    ('l09_conversation_branch', 'placement.py', "        elif value == '--conversation' and re.fullmatch(", '        elif False and re.fullmatch(', 'test_worker_placement.PlacementTest.test_process_facts_records_agy_conversation_uuid'),
    ('l09_conversation_canonical', 'placement.py', "re.fullmatch(r'[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}', argv[index+1]):", "re.fullmatch(r'[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}', argv[index+1]):", 'test_worker_placement.PlacementTest.test_process_facts_records_agy_conversation_uuid'),
    ('l11_live_argv', 'placement.py', "            or first['argv'][1:] != expected_argv[1:]):", '            or False):', 'test_worker_placement.PlacementTest.test_live_started_argv_must_equal_frozen_recipe'),
    ('l12_placement_required', 'tasks.py', "        if managed and not attempt.get('placement'):\n            raise ValueError('managed bind requires a receipted allocation')", "        if False:\n            raise ValueError('managed bind requires a receipted allocation')", 'test_worker_placement.PlacementTest.test_bind_requires_allocator_placement_and_native_start_receipt'),
    ('l12_observe_pending_shell', 'tasks.py', "        if task.get('quota_policy') == 'auto-v1' and attempt.get('binding_state') == 'allocated_not_started':\n            raise ValueError('allocated shell has not started a native worker')\n        if task.get('quota_policy') == 'auto-v1' and attempt.get('kind') != 'agy':", "        if False:\n            raise ValueError('allocated shell has not started a native worker')\n        if task.get('quota_policy') == 'auto-v1' and attempt.get('kind') != 'agy':", 'test_worker_placement.PlacementTest.test_bind_requires_allocator_placement_and_native_start_receipt'),
    ('l12_update_pending_shell', 'tasks.py', "                and (task.get('attempts') or [{}])[-1].get('binding_state') == 'allocated_not_started'):", '                and False):', 'test_worker_placement.PlacementTest.test_bind_requires_allocator_placement_and_native_start_receipt'),
    ('l16_start_proof_compare', 'placement.py', "    if proof != document.get('process') or int(proof['start_identity']) <= int(start.get('intent_boot_ticks') or 0):", "    if int(proof['start_identity']) <= int(start.get('intent_boot_ticks') or 0):", 'test_worker_placement.PlacementTest.test_agy_running_executable_drift_revokes_observation'),
    ('l16_catalog_recheck', 'agy.py', '    if any(plan.get(key) != value for key, value in evidence.items()):', '    if False:', 'test_worker_placement.PlacementTest.test_agy_running_executable_drift_revokes_observation'),
    ('l02_profile_isolated', 'bin/worker-profile', 'profile_isolated=False, profile_file=None,', 'profile_isolated=True, profile_file=None,', 'script:bin/test-worker-profiles:ProfileTest.test_agy_has_no_unverified_profile_or_credential_home'),
    ('l02_launch_ready', 'bin/worker-profile', 'native_route_supported=True, launch_ready=False,', 'native_route_supported=True, launch_ready=True,', 'script:bin/test-worker-profiles:ProfileTest.test_agy_has_no_unverified_profile_or_credential_home'),
    ('l02_profile_home', 'bin/worker-profile', 'profile_isolated=False, profile_file=None, instruction_bytes=None,', "profile_isolated=False, profile_file=str(Path.home() / '.agents/profiles/agy.md'), instruction_bytes=None,", 'script:bin/test-worker-profiles:ProfileTest.test_agy_has_no_unverified_profile_or_credential_home'),
    ('l06_updater_knob', 'bin/worker-profile', "env_set={'AGY_CLI_DISABLE_AUTO_UPDATE': 'true'}, env_unset=['CLAUDE_CODE_EFFORT_LEVEL'],", "env_set={}, env_unset=['CLAUDE_CODE_EFFORT_LEVEL'],", 'script:bin/test-worker-profiles:ProfileTest.test_agy_launch_disables_builtin_updater_without_config_write'),
    ('l06_binary_hash', 'cookbooks/claude-code/files/skills/chief-of-staff/scripts/agy.py', "    if binary_hash != doc['executable_sha256']:", '    if False:', 'script:bin/test-worker-profiles:ProfileTest.test_agy_launch_disables_builtin_updater_without_config_write'),
    ('l06_frozen_knob', 'cookbooks/claude-code/files/skills/chief-of-staff/scripts/agy.py', "                'env_set': {'AGY_CLI_DISABLE_AUTO_UPDATE': 'true'},\n", '', 'script:bin/test-worker-profiles:ProfileTest.test_agy_launch_disables_builtin_updater_without_config_write'),
    ('l06_config_write', 'bin/worker-profile', "    args.directory.mkdir(mode=0o700)\n    plan_file = args.directory / 'launch-plan.json'", "    args.directory.mkdir(mode=0o700)\n    (Path.home() / '.gemini/antigravity-cli/settings.json').write_text('{}')\n    plan_file = args.directory / 'launch-plan.json'", 'script:bin/test-worker-profiles:ProfileTest.test_agy_launch_disables_builtin_updater_without_config_write'),
    ('l03_interactive_flag', 'agy.py', "                 '--prompt-interactive', prompt])", '                 prompt])', 'test_agy_dispatch.AgyDispatchTest.test_agy_prompt_and_resume_use_native_flags_once'),
    ('l03_conversation_flag', 'agy.py', "        argv.extend(['--conversation', session])", "        argv.extend(['resume', session])", 'test_agy_dispatch.AgyDispatchTest.test_agy_prompt_and_resume_use_native_flags_once'),
    ('l03_session_uuid', 'agy.py', '    if session is not None and (not isinstance(session, str) or not UUID.fullmatch(session)):', '    if False:', 'test_agy_dispatch.AgyDispatchTest.test_agy_prompt_and_resume_use_native_flags_once'),
    ('l03_prompt_required', 'agy.py', '    if not isinstance(prompt, str) or not prompt or not Path(log_path).is_absolute():', '    if not Path(log_path).is_absolute():', 'test_agy_dispatch.AgyDispatchTest.test_agy_prompt_and_resume_use_native_flags_once'),
    ('l04_suffix_empty', 'tasks.py', "    if harness != 'claude':\n        raise ValueError('Codex and agy launch suffixes must be empty')", "    if harness not in {'claude', 'agy'}:\n        raise ValueError('Codex and agy launch suffixes must be empty')", 'test_agy_dispatch.AgyDispatchTest.test_agy_inherits_policy_and_refuses_extra_options'),
    ('l04_frozen_argv', 'agy.py', "            or plan.get('argv') != ['agy', '--model', attempt.get('model'), '--effort', attempt.get('effort')]):", '            ):', 'test_agy_dispatch.AgyDispatchTest.test_agy_inherits_policy_and_refuses_extra_options'),
    ('l05_snapshot_reuse', 'tasks.py', "        plan = json.loads(json.dumps(previous['default_launch_plan']))", '        plan = json.loads(agy.read_regular(Path(path), limit=1024 * 1024))', 'test_agy_dispatch.AgyDispatchTest.test_agy_reuse_uses_snapshot_and_same_owner_route_profile'),
    ('l05_path_change', 'tasks.py', '        if args.default_plan and args.default_plan != path:', '        if False:', 'test_agy_dispatch.AgyDispatchTest.test_agy_reuse_uses_snapshot_and_same_owner_route_profile'),
    ('l05_owner_epoch', 'agy.py', "                'owner_epoch': owner_epoch, 'origin_receipt_sha256': origin.get('receipt_sha256'),", "                'origin_receipt_sha256': origin.get('receipt_sha256'),", 'test_agy_dispatch.AgyDispatchTest.test_agy_reuse_uses_snapshot_and_same_owner_route_profile'),
    ('l01_selection_profile', 'tasks.py', "                    or args.profile != selection_document['profile'] or requested_path != reference.get('path')", "                    or requested_path != reference.get('path')", 'test_worker_placement.PlacementTest.test_agy_plan_and_route_must_match_selected_attempt'),
    ('l01_selection_path', 'tasks.py', "                    or args.profile != selection_document['profile'] or requested_path != reference.get('path')", "                    or args.profile != selection_document['profile']", 'test_worker_placement.PlacementTest.test_agy_plan_and_route_must_match_selected_attempt'),
    ('l01_selection_model', 'tasks.py', "or not isinstance(cell, dict) or args.model != cell.get('model') or args.effort != cell.get('effort')):", "or not isinstance(cell, dict) or args.effort != cell.get('effort')):", 'test_worker_placement.PlacementTest.test_agy_plan_and_route_must_match_selected_attempt'),
    ('l01_selection_effort', 'tasks.py', "or not isinstance(cell, dict) or args.model != cell.get('model') or args.effort != cell.get('effort')):", "or not isinstance(cell, dict) or args.model != cell.get('model')):", 'test_worker_placement.PlacementTest.test_agy_plan_and_route_must_match_selected_attempt'),
    ('l01_frozen_cwd', 'agy.py', "'route': 'herdr1', 'cwd': task.get('cwd'),", "'route': 'herdr1',", 'test_worker_placement.PlacementTest.test_agy_plan_and_route_must_match_selected_attempt'),
    ('l01_frozen_profile', 'agy.py', "                'profile': attempt.get('profile'), 'model': attempt.get('model'),", "                'model': attempt.get('model'),", 'test_worker_placement.PlacementTest.test_agy_plan_and_route_must_match_selected_attempt'),
    ('l01_frozen_model', 'agy.py', "                'profile': attempt.get('profile'), 'model': attempt.get('model'),", "                'profile': attempt.get('profile'),", 'test_worker_placement.PlacementTest.test_agy_plan_and_route_must_match_selected_attempt'),
    ('l01_frozen_effort', 'agy.py', "                'effort': attempt.get('effort'), 'task_id': task.get('id'),", "                'task_id': task.get('id'),", 'test_worker_placement.PlacementTest.test_agy_plan_and_route_must_match_selected_attempt'),
    ('l01_frozen_task', 'agy.py', "                'effort': attempt.get('effort'), 'task_id': task.get('id'),", "                'effort': attempt.get('effort'),", 'test_worker_placement.PlacementTest.test_agy_plan_and_route_must_match_selected_attempt'),
    ('l01_frozen_kind', 'agy.py', "attempt.get('kind', 'agy') != 'agy' or ", '', 'test_worker_placement.PlacementTest.test_agy_plan_and_route_must_match_selected_attempt'),
    ('l01_frozen_route', 'agy.py', "or attempt.get('route') != 'herdr1' or not origin.get('receipt_sha256')", "or not origin.get('receipt_sha256')", 'test_worker_placement.PlacementTest.test_agy_plan_and_route_must_match_selected_attempt'),
    ('l10_rebind_immutable', 'tasks.py', "        if attempt.get('placement') and args.rebind:", '        if False:', 'test_worker_placement.PlacementTest.test_agy_allocation_recovery_never_creates_a_second_writer'),
    ('l14_legacy_native', 'placement.py', "            if recipe.get('source') is not None or 'fallback_reason' in recipe:", '            if False:', 'test_worker_placement.PlacementTest.test_agy_alias_and_legacy_native_refuse_before_mutation'),
    ('l14_route_alias', 'tasks.py', "        if route != 'herdr1' or getattr(args, 'machine', None) or getattr(args, 'remote_cwd', None):", "        if route not in {'herdr1', 'herdr'} or getattr(args, 'machine', None) or getattr(args, 'remote_cwd', None):", 'test_worker_placement.PlacementTest.test_agy_alias_and_legacy_native_refuse_before_mutation'),
    ('legacy_reuse_class', 'placement.py', "                    or evidence[-1].get('evidence_class') != SETTLEMENT_EVIDENCE_CLASS", '                    or False', 'test_quota.LineageExecutionTest.test_legacy_settlement_never_satisfies_managed_reuse_or_zero_execution'),
    ('legacy_zero_policy', 'quota.py', "            if task.get('quota_policy') != 'auto-v1':\n                missing = True", '            if False:\n                missing = True', 'test_quota.LineageExecutionTest.test_legacy_settlement_never_satisfies_managed_reuse_or_zero_execution'),
    ('legacy_settle_label', 'tasks.py', '                                                     evidence_class=placement.LEGACY_SETTLEMENT_CLASS)', '                                                     )', 'test_quota.LineageExecutionTest.test_legacy_settlement_never_satisfies_managed_reuse_or_zero_execution'),
    ('legacy_retry_contract', 'tasks.py', "            prior_managed = (task.get('quota_policy') == 'auto-v1'\n                             or any(attempt.get('native_started') for attempt in prior_task.get('attempts', [])))", '            prior_managed = True', 'test_tasks.TasksTest.test_each_attempt_gets_its_own_nonce'),
    ('legacy_settle_contract', 'tasks.py', '        if not managed_settle:', '        if False:', 'test_quota.LineageExecutionTest.test_legacy_settlement_never_satisfies_managed_reuse_or_zero_execution'),
    ('legacy_reconcile', 'placement.py', "        and event['settlement'].get('no_background_work') is True\n        and re.fullmatch(r'[0-9a-f-]{36}',event['settlement'].get('native_session') or '') for event in task.get('history',[]))", "        and event['settlement'].get('evidence_class') != LEGACY_SETTLEMENT_CLASS\n        and re.fullmatch(r'[0-9a-f-]{36}',event['settlement'].get('native_session') or '') for event in task.get('history',[]))", 'test_worker_placement.PlacementTest.test_ledger_reconciled_accepts_labeled_legacy_settlement'),
]


REPO = SOURCE.parents[5]
SCRIPTS = Path('cookbooks/claude-code/files/skills/chief-of-staff/scripts')
# Repository files the focused tests read besides the scripts directory; each
# mutant gets a private mirror so doc/recipe/workflow gates can be mutated too.
MIRROR = [
    'cookbooks/claude-code/files/skills/chief-of-staff/scripts',
    'cookbooks/claude-code/files/skills/chief-of-staff/references',
    'cookbooks/claude-code/files/skills/chief-of-staff/agents',
    'cookbooks/claude-code/files/skills/chief-of-staff/SKILL.md',
    'cookbooks/claude-code/files/skills/chief-of-staff/evals/build-fixtures.sh',
    'cookbooks/claude-code/files/skills/chief-of-staff/evals/blocked-on-dialog/files/state/9911feddbe744168/task.json',
    'cookbooks/claude-code/files/hooks/cos-worker-state.rb',
    'cookbooks/claude-code/chief-of-staff-skill.rb',
    'bin/test-claude-distribution',
    '.github/workflows/test-setup.yml',
    'bin/worker-profile',
    'bin/instruction-usage',
    'bin/test-worker-profiles',
    'cookbooks/claude-code/files/instructions/generated',
    'cookbooks/claude-code/worker-profiles.rb',
    'cookbooks/codex-cli/files/generate_config.sh',
]


def run_tests(root, targets):
    """Run unittest module targets in the scripts directory, or one `script:PATH[:TEST]` target."""
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE='1', TMPDIR=str(root))
    if len(targets) == 1 and targets[0].startswith('script:'):
        _, path, *names = targets[0].split(':')
        command, cwd = [sys.executable, str(root / path), *names], root
    else:
        if any(target.startswith('script:') for target in targets):
            raise ValueError('script targets run one at a time')
        command, cwd = [sys.executable, '-m', 'unittest', *targets], root / SCRIPTS
    result = subprocess.run(command, cwd=cwd, env=env, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    match = re.search(r'Ran (\d+) tests? in ', result.stdout)
    return result.returncode, int(match.group(1)) if match else 0, result.stdout


def killed(code, count, text):
    """A kill is a behavioral assertion failure after a nonzero-test run.

    Import, syntax, environment and missing-target errors surface as ERROR and
    never count; a zero-test run or a passing run is a survivor.
    """
    return code != 0 and count > 0 and 'FAIL:' in text and 'ERROR:' not in text


def targets(rows):
    """Every distinct target, so the baseline proves each one passes unmutated."""
    seen = []
    for row in rows:
        if row[4] not in seen:
            seen.append(row[4])
    return seen


def private(root):
    for directory, _, _ in os.walk(root):
        os.chmod(directory, 0o700)


def build_baseline(output):
    baseline = output / 'baseline'
    for item in MIRROR:
        source, target = REPO / item, baseline / item
        target.parent.mkdir(parents=True, exist_ok=True)
        if source.is_dir():
            shutil.copytree(source, target, ignore=shutil.ignore_patterns('__pycache__'))
        else:
            shutil.copy2(source, target)
    private(baseline)
    return baseline


def mutate(output, baseline, row):
    name, filename, old, new, module = row
    directory = output / name
    shutil.copytree(baseline, directory, ignore=shutil.ignore_patterns('__pycache__'))
    private(directory)
    target = directory / (filename if '/' in filename else SCRIPTS / filename)
    original = target.read_text()
    if original.count(old) != 1:
        raise ValueError('mutation anchor not unique: ' + name)
    changed = original.replace(old, new)
    target.write_text(changed)
    (output / (name + '.diff')).write_text(''.join(difflib.unified_diff(
        original.splitlines(keepends=True), changed.splitlines(keepends=True),
        fromfile=filename, tofile=filename)))
    code, count, text = run_tests(directory, [module])
    (output / (name + '.log')).write_text(text)
    failure = next((line for line in text.splitlines() if line.startswith(('FAIL:', 'ERROR:'))), None)
    result = {'name': name, 'file': filename, 'module': module, 'tests_run': count,
              'exit_status': code, 'failure': failure, 'killed': bool(killed(code, count, text))}
    shutil.rmtree(directory)
    return result


def run(output, rows, jobs):
    if len({row[0] for row in rows}) != len(rows):
        raise ValueError('mutation names must be unique')
    output = output.resolve()
    if output.exists() and any(output.iterdir()):
        raise ValueError('mutation output must be empty')
    output.mkdir(parents=True, exist_ok=True, mode=0o700)
    output.chmod(0o700)
    baseline = build_baseline(output)
    modules = [target for target in targets(rows) if not target.startswith('script:')]
    runs = ([run_tests(baseline, modules)] if modules else []) + [
        run_tests(baseline, [target]) for target in targets(rows) if target.startswith('script:')]
    (output / 'baseline.log').write_text('\n'.join(text for _, _, text in runs))
    count = sum(run[1] for run in runs)
    if any(code or tests == 0 or 'OK' not in text for code, tests, text in runs):
        raise ValueError('baseline failed or ran no tests')
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        results = list(pool.map(lambda row: mutate(output, baseline, row), rows))
    (output / 'results.json').write_text(json.dumps(results, indent=2) + '\n')
    summary = {'baseline_tests': count, 'mutants': len(results),
               'killed': sum(row['killed'] for row in results)}
    if not all(row['killed'] for row in results):
        summary['survivors'] = [row['name'] for row in results if not row['killed']]
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--jobs', type=int, default=min(8, os.cpu_count() or 1))
    parser.add_argument('--only', action='append', default=[],
                        help='run only the named mutants (development aid; CI runs all)')
    args = parser.parse_args()
    if args.jobs < 1:
        raise ValueError('--jobs must be positive')
    rows = MUTATIONS
    if args.only:
        unknown = sorted(set(args.only) - {row[0] for row in MUTATIONS})
        if unknown:
            raise ValueError('unknown mutation: ' + ', '.join(unknown))
        rows = [row for row in MUTATIONS if row[0] in args.only]
    summary = run(args.output, rows, args.jobs)
    print(json.dumps(summary))
    if summary['killed'] != summary['mutants']:
        raise ValueError('one or more focused mutants survived or failed outside an assertion')


if __name__ == '__main__':
    main()
