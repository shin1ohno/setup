#!/usr/bin/env python3
"""Run focused quota/agy mutations in private copies and retain their evidence."""
import argparse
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
    ('registered_receipt', 'tasks.py', "if receipt not in task.get('quota_rpc_history', []):", 'if False:', 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('registered_scope', 'tasks.py', "receipt.get('host') != socket_module.gethostname() or receipt.get('codex_home') != str(codex_home)", "receipt.get('host') != socket_module.gethostname()", 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('registered_raw_hash', 'tasks.py', "if hashlib.sha256(raw).hexdigest() != receipt.get('sha256'):", 'if False:', 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('registered_positive_ttl', 'tasks.py', "if signal['status'] == 'available' and at >= timestamp + 60:", 'if False:', 'test_quota.NewTaskOriginTest.test_quota_command_acquires_and_registers_native_rpc_under_lock'),
    ('lineage_ledger_shape', 'quota.py', "(task.get('origin') or task).get('request_key')", "task.get('request_key')", 'test_quota.LineageExecutionTest.test_index_recognizes_task_ledger_origin_shape'),
    ('agy_failed_check_override', 'quota.py', "if failed_check:\n        model = 'gemini-4-hydrogen-high'", "if False:\n        model = 'gemini-4-hydrogen-high'", 'test_quota.NativeQuotaTest.test_agy_cells_and_universal_failed_check_override'),
    ('lineage_start_digest', 'tasks.py', "json.dumps({'members': facts, 'execution': execution},", "json.dumps({'members': facts},", 'test_quota.NewTaskOriginTest.test_lineage_digest_changes_on_start_without_an_extra_attempt'),
    ('unanswered_delivery_reset', 'quota.py', "if harness == episode.get('harness') and (reset_elapsed or inspected_clear):", "if harness == episode.get('harness') and (reset_elapsed or inspected_clear) and episode.get('state') != 'question_delivery_pending':", 'test_quota.LineageGateTest.test_unanswered_episode_blocks_all_until_same_harness_reset'),
    ('review_separation', 'quota.py', "if item != review_author]", 'if True]', 'test_quota.NativeQuotaTest.test_owner_candidate_order_and_review_author_separation'),
    ('lineage_index_member', 'quota.py', "if entry['task_id'] not in known:", 'if False:', 'test_quota.LineageExecutionTest.test_pruned_index_member_never_proves_zero_execution'),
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
    ('claude_child_session', 'quota.py', "row.get('sessionId') not in (None, session)", 'False', 'test_quota.ClaudePolicyScanTest.test_foreign_child_and_unresolved_denial_cannot_clear'),
    ('claude_tool_link', 'quota.py', "assistant = assistants.get(row.get('sourceToolAssistantUUID'))", 'assistant = None', 'test_quota.ClaudePolicyScanTest.test_child_only_denial_is_linked_and_not_a_clean_scan'),
    ('claude_stopped', 'quota.py', "'coverage_pending' if not settled else", "'coverage_pending' if False else", 'test_quota.ClaudePolicyScanTest.test_clean_coverage_requires_stopped_and_stable_complete_children'),

    ('violation_release_exclusions', 'tasks.py', "hold['state'] = 'released'", "hold['state'] = 'released'\n        task['denied_operations'] = []", 'test_quota.NewTaskOriginTest.test_violation_release_keeps_exclusions_and_never_reuses_worker'),
    ('violation_release_record', 'tasks.py', "hold['state'] = 'released'", "hold['state'] = 'released'\n        task['exclusion_violations'] = []", 'test_quota.NewTaskOriginTest.test_violation_release_keeps_exclusions_and_never_reuses_worker'),
    ('violation_reuse', 'tasks.py', "if args.reuse_agent and previous and (previous.get('reuse_forbidden') or any(", "if args.reuse_agent and previous and (False or any(", 'test_quota.NewTaskOriginTest.test_violation_release_keeps_exclusions_and_never_reuses_worker'),
    ('violation_choice', 'quota.py', "choice not in {'release_to_auto_v1', 'cancel'}", 'False', 'test_quota.NewTaskOriginTest.test_violation_decision_rejects_unauthorized_and_stale_choices'),
    ('violation_stale', 'quota.py', "doc['violation_id'] != expected.get('violation_id')", 'False', 'test_quota.NewTaskOriginTest.test_violation_decision_rejects_unauthorized_and_stale_choices'),
    ('violation_grant_fields', 'quota.py', "or granted.get('resolution') != choice or granted.get('exclusions_digest') != exclusion_digest(exclusions)):\n        raise ValueError('violation decision cannot authorize an excluded operation')", "or granted.get('resolution') != choice or granted.get('exclusions_digest') != exclusion_digest(exclusions)) and False:\n        raise ValueError('violation decision cannot authorize an excluded operation')", 'test_quota.NewTaskOriginTest.test_violation_decision_rejects_unauthorized_and_stale_choices'),
    ('violation_operation_names', 'quota.py', 'any(value in field for value in forbidden for field in fields)', 'False', 'test_quota.NewTaskOriginTest.test_violation_decision_rejects_unauthorized_and_stale_choices'),

    ('audit_actual_acceptance', 'tasks.py', "if args.state == 'accepted' and task.get('denied_operations') and task.get('attempts'):", 'if False:', 'test_quota.ExclusionAuditTest.test_actual_acceptance_records_violation_before_refusal'),
    ('audit_stopped_proof', 'tasks.py', "if verifier is None or before is None:\n            task['audit_pending'] = True\n            return 'audit_unverified'", "if verifier is None or before is None:\n            before = {'forged': True}\n            verifier = lambda *args: before", 'test_quota.ExclusionAuditTest.test_actual_acceptance_rechecks_bound_audit_and_allows_nonoverlap'),
    ('audit_proof_stability', 'tasks.py', 'if end != before:', 'if False:', 'test_quota.ExclusionAuditTest.test_actual_acceptance_rechecks_bound_audit_and_allows_nonoverlap'),

    ('stream_session', 'quota.py', "payload.get('id') != session", 'False', 'test_quota.ExclusionAuditTest.test_codex_stream_binds_session_interval_and_detects_native_item'),
    ('stream_cwd', 'quota.py', "payload.get('cwd') != cwd", 'False', 'test_quota.ExclusionAuditTest.test_codex_stream_binds_session_interval_and_detects_native_item'),
    ('stream_interval', 'quota.py', "if agy.timestamp(record.get('timestamp')) <= reserved:\n                        continue\n                else:", "if False:\n                        continue\n                else:", 'test_quota.ExclusionAuditTest.test_codex_stream_binds_session_interval_and_detects_native_item'),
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

    ('violation_ingress', 'tasks.py', "stop = quota.dispatch_gate(task, harness, int(datetime.now(timezone.utc).timestamp()))", 'stop = None', 'test_quota.NewTaskOriginTest.test_exclusion_violation_blocks_real_attempt_and_helper_ingresses'),

    ('resolve_target', 'tasks.py', "'task': task['id'], 'target': 'claude'", "'task': task['id'], 'target': 'codex'", 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),
    ('resolve_exclusions', 'tasks.py', "'exclusions_digest': episode['exclusions_digest'], 'task': task['id'], 'target': 'claude'", "'exclusions_digest': 'changed', 'task': task['id'], 'target': 'claude'", 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),

    ('resolve_replay', 'tasks.py', "any(item.get('source', {}).get('sha256') == args.decision_sha256\n               for item in episode.get('decisions', []))", 'False', 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),
    ('resolve_wait_no_grant', 'tasks.py', "episode['state'] = 'quota_reset_wait'\n            episode.pop('owner_grant', None)", "episode['state'] = 'quota_reset_wait'\n            episode['owner_grant'] = {}", 'test_quota.NewTaskOriginTest.test_quota_resolve_wait_answer_never_grants_claude'),

    ('budget_lineage', 'tasks.py', "lineage['spent'] >= task[\"max_attempts\"]", "len(task['attempts']) >= task[\"max_attempts\"]", 'test_quota.NewTaskOriginTest.test_rerun_spends_whole_lineage_budget'),
    ('budget_extension_hash', 'quota.py', "if hashlib.sha256(raw).hexdigest() != digest:\n        raise ValueError('extension decision digest changed')", "if False:\n        raise ValueError('extension decision digest changed')", 'test_quota.NewTaskOriginTest.test_lineage_budget_extension_uses_owner_decision_file'),
    ('budget_extension_inheritance', 'tasks.py', "task['max_attempts'] = max(task['max_attempts'], inherited['max_attempts'])", 'pass', 'test_quota.NewTaskOriginTest.test_lineage_budget_extension_uses_owner_decision_file'),

    ('new_budget_limit', 'tasks.py', 'if args.max_attempts > 3:', 'if False:', 'test_quota.NewTaskOriginTest.test_new_freezes_real_receipt_and_enforces_three_attempt_budget'),
    ('new_duplicate_hold', 'tasks.py', 'if held:', 'if False:', 'test_quota.NewTaskOriginTest.test_duplicate_active_hold_refuses_and_continuation_is_same_task'),
    ('new_lineage_spent', 'tasks.py', "sum(len(item.get('attempts', [])) for item in predecessors)", '0', 'test_quota.NewTaskOriginTest.test_rerun_inherits_attempts_exclusions_and_episode'),
    ('new_exclusions', 'tasks.py', '"denied_operations": denied,', '"denied_operations": [],', 'test_quota.NewTaskOriginTest.test_rerun_inherits_attempts_exclusions_and_episode'),
    ('new_episode', 'tasks.py', "task['quota_episode'] = active_episodes[0]", 'pass', 'test_quota.NewTaskOriginTest.test_rerun_inherits_attempts_exclusions_and_episode'),

    ('lineage_predecessor', 'quota.py', "if same_child and not any(task.get('id') == predecessor for task in same_child):", 'if False:', 'test_quota.LineageExecutionTest.test_pre_cutover_rerun_requires_validated_predecessor'),
    ('lineage_spent', 'quota.py', "reserved.add((entry['task_id'], number))", 'pass', 'test_quota.LineageExecutionTest.test_prior_execution_and_budget_survive_rerun'),
    ('lineage_execution', 'quota.py', "elif kind in {'start', 'helper_start', 'ambiguous_start'}:\n            prior = True", "elif kind in {'start', 'helper_start', 'ambiguous_start'}:\n            pass", 'test_quota.LineageExecutionTest.test_prior_execution_and_budget_survive_rerun'),
    ('lineage_allocation', 'quota.py', "entry.get('unused_verified') is not True", 'False', 'test_quota.LineageExecutionTest.test_uncertain_allocations_never_prove_no_prior_execution'),

    ('origin_controller', 'quota.py', "receipt.get('controller_owner') != controller_owner", 'False', 'test_quota.OwnerRequestTest.test_origin_receipt_binds_source_and_excludes_tool_result'),
    ('origin_action', 'quota.py', "receipt.get('action_id') != action_id", 'False', 'test_quota.OwnerRequestTest.test_origin_receipt_binds_source_and_excludes_tool_result'),
    ('origin_source_hash', 'quota.py', 'hashlib.sha256(source).hexdigest() != source_digest', 'False', 'test_quota.OwnerRequestTest.test_origin_receipt_binds_source_and_excludes_tool_result'),
    ('origin_tool_result', 'quota.py', "item.get('type') == 'text'", 'True', 'test_quota.OwnerRequestTest.test_origin_receipt_binds_source_and_excludes_tool_result'),
    ('origin_question_pointer', 'quota.py', "not locator.endswith('/answer')", 'False', 'test_quota.OwnerRequestTest.test_origin_receipt_binds_source_and_excludes_tool_result'),

    ('decision_question', 'quota.py', "if doc['question'] != expected.get('question') or doc['asked_by'] != expected.get('asked_by'):", "if False or doc['asked_by'] != expected.get('asked_by'):", 'test_quota.QuotaDecisionTest.test_decision_binds_question_answer_episode_lineage_and_scope'),
    ('decision_controller', 'quota.py', "if doc['question'] != expected.get('question') or doc['asked_by'] != expected.get('asked_by'):", "if doc['question'] != expected.get('question') or False:", 'test_quota.QuotaDecisionTest.test_decision_binds_question_answer_episode_lineage_and_scope'),

    ('decision_kind', 'quota.py', "if not isinstance(doc, dict) or doc.get('kind') != 'owner decision via question tool':", "if not isinstance(doc, dict) or False:", 'test_quota.QuotaDecisionTest.test_decision_binds_question_answer_episode_lineage_and_scope'),
    ('decision_hash', 'quota.py', "if hashlib.sha256(raw).hexdigest() != digest:\n        raise ValueError('decision digest changed')", "if False:\n        raise ValueError('decision digest changed')", 'test_quota.QuotaDecisionTest.test_decision_binds_question_answer_episode_lineage_and_scope'),
    ('decision_pointer', 'quota.py', "if _pointer(doc, pointer) != doc['answer']:", 'if False:', 'test_quota.QuotaDecisionTest.test_decision_binds_question_answer_episode_lineage_and_scope'),
    ('decision_answer', 'quota.py', "choices[choice] != doc['answer']", 'False', 'test_quota.QuotaDecisionTest.test_decision_binds_question_answer_episode_lineage_and_scope'),
    ('decision_scope', 'quota.py', "actual != {k: expected[k] for k in required}", 'False', 'test_quota.QuotaDecisionTest.test_decision_binds_question_answer_episode_lineage_and_scope'),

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

    ('native_prompt_flag', 'agy.py', "'--prompt-interactive', prompt", "'--print', prompt", 'test_observe_agy'),
    ('parent_no_follow', 'agy.py', 'os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory', 'os.O_RDONLY | os.O_DIRECTORY, dir_fd=directory', 'test_observe_agy'),
    ('uuid_layout', 'agy.py', 'not UUID.fullmatch(session) or ', '', 'test_observe_agy'),
    ('source_user', 'agy.py', "isinstance(row, dict) and row.get('source') == 'USER_EXPLICIT' and row.get('type') == 'USER_INPUT'", "isinstance(row, dict) and row.get('type') == 'USER_INPUT'", 'test_observe_agy'),
    ('wrapper_count', 'agy.py', "content.count('<USER_REQUEST>') != 1 or content.count('</USER_REQUEST>') != 1", 'False', 'test_observe_agy'),
    ('response_source', 'agy.py', "row.get('source') != 'MODEL' or ", '', 'test_observe_agy'),
    ('response_type', 'agy.py', "row.get('type') != 'PLANNER_RESPONSE'", 'False', 'test_observe_agy'),
    ('response_timestamp', 'agy.py', "if timestamp(row.get('created_at')) <= after:", 'if False:', 'test_observe_agy'),
    ('turn_timestamp', 'agy.py', "max(timestamp(since), timestamp(identity['records'][identity['turn_index']].get('created_at')))", 'timestamp(since)', 'test_observe_agy'),
    ('cache_identity', 'agy.py', "if summary['ID'] != session:", 'if False:', 'test_observe_agy'),
    ('exact_prompt', 'agy.py', "request(inputs[0][1].get('content')) != original_prompt", 'False', 'test_observe_agy'),
    ('completed_status', 'agy.py', "row.get('status') != 'DONE'", 'False', 'test_observe_agy'),
    ('mixed_pair', 'agy.py', 'if pairs != {(model, effort)}:', 'if (model, effort) not in pairs:', 'test_observe_agy'),
    ('local_uri', 'agy.py', "parsed.scheme != 'file' or parsed.netloc or parsed.query or parsed.fragment", 'False', 'test_observe_agy'),
    ('reuse_new_turn', 'agy.py', 'if not reuse:', 'if True:', 'test_observe_agy.NativeEvidenceTest.test_reuse_requires_a_new_turn_even_for_identical_prompt'),
    ('later_user_turn', 'agy.py', "if row.get('source') == 'USER_EXPLICIT' and row.get('type') == 'USER_INPUT':", 'if False:', 'test_observe_agy'),
    ('contract', 'tasks.py', "task.get('contract') != 'envelope-v1' or ", '', 'test_quota'),
    ('quota_policy', 'tasks.py', " or task.get('quota_policy') != 'auto-v1'", '', 'test_quota'),
    ('existing_attempt_ingress', 'tasks.py', "or (task.get('attempts') and task['attempts'][-1].get('kind') == 'agy')", 'or False', 'test_quota'),
    ('frozen_prompt', 'tasks.py', 'args.launch_prompt != turn', 'False', 'test_observe_agy'),
    ('agy_rebind', 'tasks.py', "for h in task['history'] if 'rebind' in h", "for h in task['history'] if False", 'test_observe_agy.NativeEvidenceTest.test_rebind_invalidated_session_cannot_be_observed'),
    ('clear_prior_model', 'tasks.py', "attempt['observed_model'] = attempt['observed_effort'] = None", 'pass', 'test_observe_agy'),
    ('turn_prompt_freeze', 'tasks.py', "turn is not None and turn.get('prompt') != args.prompt", 'False', 'test_agy_dispatch'),
]


def run_tests(directory, modules):
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE='1', TMPDIR=str(directory))
    result = subprocess.run([sys.executable, '-m', 'unittest', *modules], cwd=directory,
                            env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    match = re.search(r'Ran (\d+) tests? in ', result.stdout)
    return result.returncode, int(match.group(1)) if match else 0, result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    output = args.output.resolve()
    if output.exists() and any(output.iterdir()):
        raise ValueError('mutation output must be empty')
    output.mkdir(parents=True, exist_ok=True, mode=0o700)
    output.chmod(0o700)
    baseline = output / 'baseline'
    shutil.copytree(SOURCE, baseline, ignore=shutil.ignore_patterns('__pycache__'))
    baseline.chmod(0o700)
    code, count, text = run_tests(baseline, ['test_quota', 'test_observe_agy', 'test_agy_dispatch'])
    (output / 'baseline.log').write_text(text)
    if code or count == 0 or 'OK' not in text:
        raise ValueError('baseline failed or ran no tests')
    baseline_count = count
    results = []
    for name, filename, old, new, module in MUTATIONS:
        directory = output / name
        shutil.copytree(baseline, directory, ignore=shutil.ignore_patterns('__pycache__'))
        directory.chmod(0o700)
        target = directory / filename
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
        killed = code != 0 and count > 0 and 'FAIL:' in text and 'ERROR:' not in text
        results.append({'name': name, 'module': module, 'tests_run': count,
                        'exit_status': code, 'killed': bool(killed)})
    (output / 'results.json').write_text(json.dumps(results, indent=2) + '\n')
    print(json.dumps({'baseline_tests': baseline_count, 'mutants': len(results),
                      'killed': sum(row['killed'] for row in results)}))
    if not all(row['killed'] for row in results):
        raise ValueError('one or more focused mutants survived or failed outside an assertion')


if __name__ == '__main__':
    main()
