"""Read bounded Antigravity native evidence; never execute transcript content."""

from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import stat
from urllib.parse import unquote, urlsplit

VARIANTS = {
    'gemini-4-hydrogen-low': 'low',
    'gemini-4-hydrogen-medium': 'medium',
    'gemini-4-hydrogen-high': 'high',
    'gemini-4-neon-high': 'high',
    'gemini-4-neon-xhigh': 'xhigh',
}
UUID = re.compile(r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\Z')
LIMIT = 16 * 1024 * 1024


def executable_digest(path):
    """Hash a direct native binary without executing a model or its wrapper."""
    fd = _open_regular(path)
    try:
        before = os.fstat(fd)
        if not stat.S_ISREG(before.st_mode) or not before.st_mode & 0o111:
            raise ValueError('native executable must be a regular executable')
        digest = hashlib.sha256()
        while True:
            chunk = os.read(fd, 1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
        after = os.fstat(fd)
        current = os.stat(path, follow_symlinks=False)
        identity = lambda item: (item.st_dev, item.st_ino, item.st_size, item.st_mtime_ns)
        if identity(before) != identity(after) or identity(before) != identity(current):
            raise ValueError('native executable changed during hashing')
        return digest.hexdigest()
    finally:
        os.close(fd)


def catalog(path, model, effort):
    """Validate a saved native models projection and its executable identity."""
    variant(model, effort)
    raw = read_regular(path, limit=1024 * 1024)
    try:
        doc = json.loads(raw)
    except (ValueError, UnicodeDecodeError) as error:
        raise ValueError('agy catalog is not valid JSON') from error
    if (not isinstance(doc, dict) or set(doc) != {'schema', 'executable', 'executable_sha256', 'models'}
            or doc['schema'] != 'agy-catalog-v1' or not isinstance(doc['executable'], str)
            or not Path(doc['executable']).is_absolute() or not isinstance(doc['models'], list)):
        raise ValueError('agy catalog metadata is invalid')
    expected_label = 'Gemini 4 ' + ('Hydrogen' if 'hydrogen' in model else 'Neon') + ' (' + (
        'XHigh' if effort == 'xhigh' else effort.capitalize()) + ')'
    matches = [row for row in doc['models'] if isinstance(row, dict) and row.get('id') == model]
    if len(matches) != 1 or matches[0].get('label') != expected_label:
        raise ValueError('agy model or label is not in the saved native catalog')
    binary_hash = executable_digest(doc['executable'])
    if binary_hash != doc['executable_sha256']:
        raise ValueError('agy catalog executable digest changed')
    return {'catalog_path': str(path), 'catalog_sha256': hashlib.sha256(raw).hexdigest(),
            'native_executable': doc['executable'], 'native_executable_sha256': binary_hash}


def verify_frozen_plan(root, task, attempt, owner_epoch):
    """Recheck the task-bound native catalog and executable without launching agy."""
    plan = attempt.get('default_launch_plan')
    origin = task.get('origin') or {}
    if not isinstance(plan, dict):
        raise ValueError('agy requires a frozen native-default plan')
    expected = {'harness': 'agy', 'route': 'herdr1', 'cwd': task.get('cwd'),
                'profile': attempt.get('profile'), 'model': attempt.get('model'),
                'effort': attempt.get('effort'), 'task_id': task.get('id'),
                'owner_epoch': owner_epoch, 'origin_receipt_sha256': origin.get('receipt_sha256'),
                'profile_isolated': False, 'launch_ready': False, 'native_route_supported': True,
                'profile_file': None, 'instruction_bytes': None, 'instruction_sha256': None,
                'env_set': {'AGY_CLI_DISABLE_AUTO_UPDATE': 'true'},
                'env_unset': ['CLAUDE_CODE_EFFORT_LEVEL']}
    if (attempt.get('kind', 'agy') != 'agy' or attempt.get('route') != 'herdr1' or not origin.get('receipt_sha256')
            or any(type(plan.get(key)) is not bool for key in
                   ('profile_isolated', 'launch_ready', 'native_route_supported'))
            or any(plan.get(key) != value for key, value in expected.items())
            or not isinstance(plan.get('reason'), str) or not plan['reason'].strip()
            or plan.get('argv') != ['agy', '--model', attempt.get('model'), '--effort', attempt.get('effort')]):
        raise ValueError('agy frozen plan differs from task, attempt or native-default scope')
    path = Path(plan.get('catalog_path') or '')
    task_dir = Path(root) / task['id']
    if not path.is_absolute() or not path.is_relative_to(task_dir):
        raise ValueError('agy catalog must be inside this task directory')
    evidence = catalog(path, attempt['model'], attempt['effort'])
    if any(plan.get(key) != value for key, value in evidence.items()):
        raise ValueError('agy catalog or native executable changed since preparation')
    return evidence


def variant(model, effort):
    if VARIANTS.get(model) != effort or model not in VARIANTS:
        raise ValueError('unsupported agy model or effort')
    return model, effort


def launch_argv(executable, model, effort, log_path, prompt, session=None):
    variant(model, effort)
    if not isinstance(prompt, str) or not prompt or not Path(log_path).is_absolute():
        raise ValueError('agy launch requires a prompt and an absolute log path')
    if session is not None and (not isinstance(session, str) or not UUID.fullmatch(session)):
        raise ValueError('agy resume requires a verified canonical UUID')
    argv = [str(executable)]
    if session is not None:
        argv.extend(['--conversation', session])
    argv.extend(['--model', model, '--effort', effort, '--log-file', str(log_path),
                 '--prompt-interactive', prompt])
    return argv


def _open_regular(path):
    path = Path(path)
    if not path.is_absolute() or '..' in path.parts:
        raise ValueError('native evidence path must be absolute without traversal')
    directory = os.open('/', os.O_RDONLY | os.O_DIRECTORY)
    try:
        for part in path.parts[1:-1]:
            child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
            os.close(directory)
            directory = child
        fd = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    finally:
        os.close(directory)
    return fd


def read_regular(path, limit=LIMIT):
    fd = _open_regular(path)
    try:
        before = os.fstat(fd)
        if not stat.S_ISREG(before.st_mode) or before.st_size > limit:
            raise ValueError('native evidence must be a bounded regular file')
        chunks = []
        remaining = limit + 1
        while remaining:
            part = os.read(fd, min(remaining, 65536))
            if not part:
                break
            chunks.append(part)
            remaining -= len(part)
        data = b''.join(chunks)
        after = os.fstat(fd)
        if len(data) > limit or (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns) != (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns):
            raise ValueError('native evidence changed or exceeds the limit')
        current = os.stat(path, follow_symlinks=False)
        if (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns) != (
                current.st_dev, current.st_ino, current.st_size, current.st_mtime_ns):
            raise ValueError('native evidence path changed during read')
        return data
    finally:
        os.close(fd)


def read_json_lines(path, limit=LIMIT):
    """Read a stable transcript with a per-record, not per-session, limit."""
    fd = _open_regular(path)
    try:
        # Check before fdopen: FileIO raises IsADirectoryError, an uncontrolled refusal.
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError('native transcript must be a regular file')
    except BaseException:
        os.close(fd)
        raise
    with os.fdopen(fd, 'rb') as stream:
        before = os.fstat(stream.fileno())
        records, digest = [], hashlib.sha256()
        while True:
            line = stream.readline(limit + 1)
            if not line:
                break
            if len(line) > limit:
                raise ValueError('native transcript record exceeds the limit')
            if not line.endswith(b'\n'):
                raise ValueError('native transcript has an incomplete record')
            digest.update(line)
            if line.strip():
                records.append(json.loads(line))
        after = os.fstat(stream.fileno())
        if (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns) != (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns):
            raise ValueError('native transcript changed during read')
        current = os.stat(path, follow_symlinks=False)
        if (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns) != (
                current.st_dev, current.st_ino, current.st_size, current.st_mtime_ns):
            raise ValueError('native transcript path changed during read')
    return records, digest.hexdigest()


def timestamp(value):
    try:
        result = datetime.fromisoformat(value.replace('Z', '+00:00'))
    except (AttributeError, TypeError, ValueError) as error:
        raise ValueError('native timestamp must be an ISO timestamp') from error
    if result.tzinfo is None or result.utcoffset() is None:
        raise ValueError('native timestamp must have a timezone')
    return result


def request(content):
    if not isinstance(content, str) or content.count('<USER_REQUEST>') != 1 or content.count('</USER_REQUEST>') != 1:
        raise ValueError('native user input must have exactly one request wrapper')
    start = content.index('<USER_REQUEST>') + len('<USER_REQUEST>')
    end = content.index('</USER_REQUEST>')
    body = content[start:end]
    if end < start or not body.startswith('\n') or not body.endswith('\n'):
        raise ValueError('invalid native request wrapper boundaries')
    return body[1:-1]


def workspace(uri, cwd):
    if not isinstance(uri, str):
        raise ValueError('workspace URI missing')
    parsed = urlsplit(uri)
    if parsed.scheme != 'file' or parsed.netloc or parsed.query or parsed.fragment:
        raise ValueError('workspace must be a local file URI')
    decoded = unquote(parsed.path, errors='strict')
    path = Path(decoded)
    if not path.is_absolute() or '..' in path.parts or str(path) != decoded:
        raise ValueError('workspace path must be canonical and absolute')
    resolved = path.resolve(strict=True)
    if str(resolved) != decoded or not resolved.is_relative_to(Path(cwd).resolve(strict=True)):
        raise ValueError('workspace path is outside the execution cwd')
    return str(resolved)


def native_identity(transcript, metadata, cwd, original_prompt, turn_prompt, since, *, reuse=False):
    transcript = Path(transcript)
    if transcript.name != 'transcript.jsonl' or transcript.parent.name != 'logs' or transcript.parent.parent.name != '.system_generated':
        raise ValueError('invalid native transcript layout')
    session = transcript.parent.parent.parent.name
    if not UUID.fullmatch(session) or transcript.parent.parent.parent.parent.name != 'brain':
        raise ValueError('invalid native session path')
    expected_metadata = transcript.parent.parent.parent.parent.parent / 'cache' / 'conversation_metadata.json'
    if Path(metadata) != expected_metadata:
        raise ValueError('metadata does not belong to native transcript root')
    metadata_bytes = read_regular(metadata)
    try:
        records, transcript_digest = read_json_lines(transcript)
        cache = json.loads(metadata_bytes)
        summary = cache['conversations'][session]['summary']
        if summary['ID'] != session:
            raise ValueError('cache session mismatch')
        native_cwd = workspace(summary['WorkspaceURIs'][0], cwd)
    except (KeyError, IndexError, TypeError, json.JSONDecodeError) as error:
        raise ValueError('invalid native evidence schema') from error
    inputs = [(i, row) for i, row in enumerate(records) if isinstance(row, dict) and row.get('source') == 'USER_EXPLICIT' and row.get('type') == 'USER_INPUT']
    if not inputs or request(inputs[0][1].get('content')) != original_prompt:
        raise ValueError('original native request mismatch')
    after = timestamp(since)
    if not reuse:
        if turn_prompt != original_prompt or timestamp(inputs[0][1].get('created_at')) < after:
            raise ValueError('initial native turn predates reservation or differs from request')
        turn_index = inputs[0][0]
    else:
        turns = [(i, row) for i, row in inputs[1:] if request(row.get('content')) == turn_prompt and timestamp(row.get('created_at')) >= after]
        if len(turns) != 1:
            raise ValueError('current native turn mismatch')
        turn_index = turns[0][0]
    return {'session': session, 'cwd': native_cwd, 'records': records, 'turn_index': turn_index,
            'transcript_sha256': transcript_digest,
            'metadata_sha256': hashlib.sha256(metadata_bytes).hexdigest()}


def completed(identity, since, model, effort):
    variant(model, effort)
    after = max(timestamp(since), timestamp(identity['records'][identity['turn_index']].get('created_at')))
    pairs = set()
    indexes = []
    for i, row in enumerate(identity['records']):
        if i <= identity['turn_index'] or not isinstance(row, dict):
            continue
        if row.get('source') == 'USER_EXPLICIT' and row.get('type') == 'USER_INPUT':
            break
        if row.get('source') != 'MODEL' or row.get('type') != 'PLANNER_RESPONSE':
            continue
        if timestamp(row.get('created_at')) <= after:
            continue
        if row.get('status') != 'DONE':
            raise ValueError('native model response is not complete')
        found = row.get('model')
        if found not in VARIANTS:
            raise ValueError('native response has unsupported model')
        pairs.add((found, VARIANTS[found]))
        indexes.append(i)
    if pairs != {(model, effort)}:
        raise ValueError('native completed model does not match the request')
    return {'model': model, 'effort': effort, 'response_indexes': indexes}
