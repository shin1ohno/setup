"""Conservative quota classifiers; records are evidence, never tool instructions."""

import json
import math
import os
from pathlib import Path
import selectors
import signal
import stat
import subprocess
import tempfile
import time


def unknown(reason):
    return {'status': 'unknown', 'reason': reason, 'reset': None}


def claude_quota(record, now):
    if not isinstance(record, dict):
        return unknown('invalid_record')
    if (record.get('type') != 'assistant' or record.get('isApiErrorMessage') is not True
            or record.get('error') != 'rate_limit' or record.get('apiErrorStatus') != 429):
        return unknown('not_interactive_quota')
    quota = record.get('quotaLimits')
    if not isinstance(quota, dict) or quota.get('status') != 'rejected':
        return unknown('missing_rejection')
    scope = quota.get('rateLimitType')
    if scope not in {'five_hour', 'seven_day'}:
        return {'status': 'adapter_block', 'reason': 'unsupported_claude_scope', 'reset': None}
    overage = quota.get('isUsingOverage')
    if overage is not False:
        return {'status': 'adapter_block', 'reason': 'unsupported_overage_state', 'reset': None}
    reset = quota.get('resetsAt')
    if type(reset) is not int or reset <= now:
        return unknown('missing_or_expired_reset')
    params = record.get('apiErrorParams')
    if params is not None and not isinstance(params, dict):
        return {'status': 'adapter_block', 'reason': 'invalid_api_error_params', 'reset': None}
    other = (params or {}).get('rate_limit_info')
    if other is not None:
        if not isinstance(other, dict):
            return {'status': 'adapter_block', 'reason': 'contradictory_rate_limit_info', 'reset': None}
        for field in ('status', 'resetsAt', 'rateLimitType', 'isUsingOverage'):
            if field in other and other[field] != quota.get(field):
                return {'status': 'adapter_block', 'reason': 'contradictory_rate_limit_info', 'reset': None}
    return {'status': 'exhausted', 'reason': scope, 'reset': reset}


def codex_rpc(result, now):
    if not isinstance(result, dict):
        return unknown('invalid_rpc_result')
    rate = result.get('rateLimits')
    if not isinstance(rate, dict) or not isinstance(rate.get('limitId'), str) or not rate['limitId']:
        return unknown('missing_scope')
    windows = [rate.get('primary'), rate.get('secondary')]
    present = [window for window in windows if window is not None]
    if not present:
        return unknown('missing_windows')
    reached = []
    for window in present:
        if not isinstance(window, dict):
            return unknown('invalid_window')
        used, reset = window.get('usedPercent'), window.get('resetsAt')
        if type(used) not in (int, float) or not math.isfinite(used) or used < 0 or type(reset) is not int:
            return unknown('invalid_window')
        if reset <= now:
            return unknown('expired_reset')
        if used >= 100:
            reached.append(reset)
    allowed = result.get('ordinaryUsageAllowed')
    spend = rate.get('spendControlReached')
    if reached:
        if allowed is True:
            return unknown('contradictory_allowance')
        return {'status': 'exhausted', 'reason': 'ordinary_window_reached', 'reset': min(reached)}
    if allowed is True and spend is False:
        return {'status': 'available', 'reason': 'ordinary_usage_allowed', 'reset': None}
    return unknown('unconfirmed_allowance')


def codex_rollout(record, now):
    if not isinstance(record, dict) or record.get('type') != 'event_msg':
        return unknown('not_token_count')
    payload = record.get('payload')
    if not isinstance(payload, dict) or payload.get('type') != 'token_count':
        return unknown('not_token_count')
    limits = payload.get('rate_limits')
    if not isinstance(limits, dict) or not limits.get('limit_id'):
        return unknown('missing_scope')
    reached = []
    for window in (limits.get('primary'), limits.get('secondary')):
        if window is None:
            continue
        if not isinstance(window, dict):
            return unknown('invalid_window')
        used, reset = window.get('used_percent'), window.get('resets_at')
        if type(used) not in (int, float) or not math.isfinite(used) or used < 0 or type(reset) is not int:
            return unknown('invalid_window')
        if reset <= now:
            return unknown('expired_reset')
        if used >= 100:
            reached.append(reset)
    if reached:
        return {'status': 'exhausted', 'reason': 'ordinary_window_reached', 'reset': min(reached)}
    return unknown('rollout_does_not_prove_available')


def select(candidates, signals, now):
    """Choose only by structured status; callers must enforce policy and lineage."""
    skipped = []
    for candidate in candidates:
        signal = signals.get(candidate) or unknown('not_probed')
        status = signal.get('status')
        if status not in {'available', 'exhausted', 'unknown'}:
            return {'status': 'technical_block', 'selected': None, 'reason': signal.get('reason')}
        if status == 'exhausted' and type(signal.get('reset')) is int and signal['reset'] > now:
            skipped.append(candidate)
            continue
        basis = 'positive' if status == 'available' else 'preferred_unknown'
        return {'status': 'selected', 'selected': candidate, 'launch_basis': basis, 'skipped': skipped}
    return {'status': 'needs_owner', 'selected': None, 'skipped': skipped}


def claude_policy(record):
    """Classify a bound user tool-result; coverage is a separate operation."""
    if not isinstance(record, dict) or record.get('type') != 'user':
        return 'not_policy_event'
    message = record.get('message')
    if not isinstance(message, dict) or not isinstance(message.get('content'), list):
        return 'coverage_unverified'
    results = [item for item in message['content'] if isinstance(item, dict)
               and item.get('type') == 'tool_result']
    if not results:
        return 'not_policy_event'
    denial = record.get('toolDenialKind')
    decision = record.get('permissionDecision')
    if decision is not None and not isinstance(decision, dict):
        return 'policy_unclassified'
    decision = decision or {}
    verdict, source = decision.get('decision'), decision.get('source')
    reason = decision.get('reasonCode')
    known_denials = {'user-rejected', 'permission-rule', 'automode-blocked'}
    benign_denials = {'interrupted', 'cancelled', 'automode-unavailable'}
    if denial not in known_denials | benign_denials | {None}:
        return 'policy_unclassified'
    if verdict not in {'accept', 'reject', None}:
        return 'policy_unclassified'
    if denial in known_denials and (verdict == 'accept' or source in {'invalid_input', 'user_abort'}):
        return 'policy_unclassified'
    if denial in benign_denials or source in {'invalid_input', 'user_abort'}:
        return 'technical_outcome' if denial == 'automode-unavailable' or source == 'invalid_input' else 'interrupted'
    if reason == 'classifier:auto-mode:unavailable':
        return 'technical_outcome'
    if denial in known_denials:
        return 'policy_rejected'
    if verdict == 'accept':
        return 'not_policy_event'
    if verdict == 'reject':
        if source == 'user_reject':
            return 'policy_rejected'
        if source == 'hook' and reason == 'hook:PreToolUse':
            return 'policy_rejected'
        if source == 'config' and (reason or decision.get('reasonType')) in {'rule', 'safety', 'classifier', 'permission-rule'}:
            return 'policy_rejected'
        return 'policy_unclassified'
    if source is not None or reason is not None:
        return 'policy_unclassified'
    return 'not_policy_event'


def dispatch_gate(task, harness, now):
    """Apply task-local holds and unresolved post-start episodes before selection."""
    hold = task.get('policy_hold')
    if hold and hold.get('state') == 'active':
        if hold.get('source') == 'exclusion_violation':
            return 'exclusion_violation_needs_owner'
        if hold.get('harness') != harness:
            return 'policy_hold'
    episode = task.get('quota_episode')
    if not episode or episode.get('state') in {'completed', 'cancelled'}:
        return None
    if episode.get('state') == 'claude_remainder_pending':
        grant = episode.get('owner_grant') or {}
        if (harness == 'claude' and grant.get('resolution') == 'authorize_claude_remainder'
                and grant.get('episode_generation') == episode.get('generation')
                and isinstance(grant.get('decision_sha256'), str)
                and len(grant['decision_sha256']) == 64
                and grant.get('lineage_digest') == episode.get('lineage_digest')
                and isinstance(episode.get('lineage_digest'), str)):
            return None
        return 'quota_episode_pending'
    if episode.get('state') in {'post_start_owner_pending', 'question_delivery_pending', 'quota_reset_wait'}:
        reset = episode.get('reset')
        reset_elapsed = type(reset) is int and reset <= now
        inspected_clear = episode.get('inspection_cleared') is True
        if (harness == episode.get('harness') and (reset_elapsed or inspected_clear)
                and episode.get('state') != 'question_delivery_pending'):
            return None
    return 'quota_episode_pending'


def coverage_for(harness, *, started, manifest_complete=False, settled=False, events=()):
    """Coverage is independent from quota; unsupported adapters never infer clear."""
    if harness not in {'claude', 'codex', 'agy'}:
        return 'coverage_unverified'
    if harness in {'codex', 'agy'}:
        return 'coverage_unverified' if started else 'coverage_pending'
    if not started or not manifest_complete or not settled:
        return 'coverage_pending'
    if any(event != 'not_policy_event' for event in events):
        return 'coverage_unverified'
    return 'coverage_clear'


def _private_parent(path):
    path = Path(path)
    if not path.is_absolute() or path.is_symlink() or not path.is_dir():
        raise ValueError('evidence root must be a real absolute directory')
    for component in (path, *path.parents):
        info = component.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid not in (0, os.getuid()):
            raise ValueError('evidence ancestor must be a trusted directory')
        if info.st_mode & 0o022 and not (info.st_uid == 0 and info.st_mode & stat.S_ISVTX):
            raise ValueError('evidence ancestor must not be group/world writable')
    if path.stat().st_uid != os.getuid() or stat.S_IMODE(path.stat().st_mode) & 0o077:
        raise ValueError('evidence root must be owner-only')
    return path


def codex_status_rpc(evidence_root, codex_home):
    """Run the one fixed no-generation RPC; acquisition alone grants no authority."""
    root = _private_parent(evidence_root)
    home = Path(codex_home)
    if not home.is_absolute() or not home.is_dir() or home.is_symlink():
        raise ValueError('prepared CODEX_HOME must be an absolute real directory')
    requests = [
        {'id': 1, 'method': 'initialize', 'params': {'clientInfo': {'name': 'chief-of-staff', 'version': '1'}}},
        {'method': 'initialized', 'params': {}},
        {'id': 2, 'method': 'account/rateLimits/read', 'params': {}},
    ]
    payload = b''.join(json.dumps(item, separators=(',', ':')).encode() + b'\n' for item in requests)
    deadline = time.monotonic() + 15
    process = None
    result = unknown('rpc_failed')
    raw = None
    with tempfile.TemporaryDirectory(prefix='codex-status-', dir=root) as cwd:
        try:
            env = dict(os.environ, CODEX_HOME=str(home))
            env.pop('OPENAI_API_KEY', None)
            env.pop('CODEX_API_KEY', None)
            process = subprocess.Popen(['codex', 'app-server', '--stdio'], cwd=cwd, env=env,
                                       stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                       start_new_session=True)
            process.stdin.write(payload)
            process.stdin.close()
            os.set_blocking(process.stdout.fileno(), False)
            buffer = bytearray()
            initialized = False
            with selectors.DefaultSelector() as selector:
                selector.register(process.stdout, selectors.EVENT_READ)
                while time.monotonic() < deadline - 2:
                    events = selector.select(max(0, deadline - 2 - time.monotonic()))
                    if not events:
                        break
                    part = os.read(process.stdout.fileno(), 65536)
                    if not part:
                        break
                    buffer.extend(part)
                    if len(buffer) > 1024 * 1024:
                        result = unknown('rpc_response_too_large')
                        break
                    while b'\n' in buffer:
                        line, _, rest = buffer.partition(b'\n')
                        buffer = bytearray(rest)
                        try:
                            message = json.loads(line)
                        except (ValueError, UnicodeDecodeError):
                            result = unknown('rpc_invalid_json')
                            break
                        if not isinstance(message, dict):
                            result = unknown('rpc_invalid_message')
                            break
                        if 'method' in message:
                            if message.get('method') not in {'configWarning', 'remoteControl/status/changed'} or 'id' in message:
                                result = unknown('rpc_unexpected_method')
                                break
                            continue
                        if message.get('id') == 1:
                            if initialized or not isinstance(message.get('result'), dict):
                                result = unknown('rpc_invalid_initialize')
                                break
                            initialized = True
                        if message.get('id') == 2:
                            if not initialized or not isinstance(message.get('result'), dict):
                                result = unknown('rpc_invalid_response')
                            else:
                                raw = line
                                result = {'status': 'received', 'reason': 'registered_transport_required', 'reset': None}
                            break
                    if raw is not None or result['reason'] != 'rpc_failed':
                        break
            if raw is None and result['reason'] == 'rpc_failed':
                result = unknown('rpc_timeout_or_closed')
        except (OSError, ValueError, BrokenPipeError):
            result = unknown('rpc_transport_error')
        finally:
            if process is not None:
                if process.poll() is None:
                    try:
                        os.killpg(process.pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
                    try:
                        process.wait(timeout=max(0, min(1, deadline - time.monotonic())))
                    except subprocess.TimeoutExpired:
                        try:
                            os.killpg(process.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                try:
                    process.wait(timeout=max(0, deadline - time.monotonic()))
                except subprocess.TimeoutExpired:
                    result = unknown('rpc_cleanup_failed')
                    raw = None
                if process.stdout is not None:
                    process.stdout.close()
    return result, raw
