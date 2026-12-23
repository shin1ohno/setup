#!/usr/bin/env bash
# Execute the documented native watches and startup block against private receivers.
set -uo pipefail
DOC="${1:?path to references/herdr1-route.md}"
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
pass=0; fail=0
check() {
  if [ "$2" = 0 ]; then pass=$((pass+1)); printf 'ok   %s\n' "$1"
  else fail=$((fail+1)); printf 'FAIL %s :: %s\n' "$1" "${3:-}"; fi
}
N=0
new_ws() { N=$((N+1)); WS="$D/ws$N"; mkdir "$WS"; }

python3 - "$DOC" "$D" <<'WATCH'
import concurrent.futures, itertools, json, os, pathlib, re, shutil, subprocess, sys, threading, time
source, directory = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
bin_dir = directory/'watch-bin'; bin_dir.mkdir()
fake = r"""#!/usr/bin/env python3
import json, os, pathlib, sys, time
root = pathlib.Path(os.environ['WS'])
route = pathlib.Path(sys.argv[0]).name
args = sys.argv[3:] if route == 'herdr' else sys.argv[1:]
with (root/'calls').open('a') as out:
    out.write(json.dumps(dict(route=route, args=args, namespace=os.environ.get('HC_SESSION')))+'\n')
status = (root/'status').read_text().strip()
if (route == 'herdr' and args[:2] == ['agent','get']) or (route == 'hc' and args[:2] == ['get','--json']):
    if status in ['gone','transport']:
        key = 'code' if route == 'herdr' else 'kind'
        word = ('agent_not_found' if route == 'herdr' else 'not_found') if status == 'gone' else 'unreachable'
        print(json.dumps({'error': {key: word}})); sys.exit(1)
    if route == 'herdr': print(json.dumps({'result': {'agent': {'agent_status':status}}}))
    else: print(json.dumps({'state':'live','status':{'state':status}}))
    sys.exit(0)
if (route == 'herdr' and args[:2] == ['agent','wait']) or (route == 'hc' and args[:2] == ['wait','--json']):
    budget = int(args[args.index('--timeout')+1]) if '--timeout' in args else 1000000
    milliseconds = budget if route == 'herdr' else budget*1000
    with (root/'waits').open('a') as out: out.write(str(milliseconds)+'\n')
    time.sleep(.12)
    if route == 'herdr': print(json.dumps({'error':{'code':'timeout'}})); sys.exit(1)
    print(json.dumps({'reason':'timeout'})); sys.exit(0)
with (root/'terminal-input').open('a') as out: out.write(' '.join(args))
sys.exit(2)
"""
for name in ['herdr','hc']:
    path=bin_dir/name; path.write_text(fake); path.chmod(0o700)
blocks = {}
for route, path in [('herdr1',source), ('hc',source.with_name('hc-route.md'))]:
    matches = [b for b in re.findall(r'```bash\n(.*?)```',path.read_text(),re.S)
               if b.startswith('# watch-route: '+route+'\n')]
    assert len(matches)==1, (route,'watch block must be unique')
    block=matches[0]
    assert 'SECONDS+600' in block, 'outer ten-minute bound is required'
    # Only the outer time and idle sampling clock are accelerated in fixtures.
    blocks[route]=block.replace('SECONDS+600','SECONDS+3').replace('SECONDS+30','SECONDS+1')
failures=[]
sequence=itertools.count(1)
message='1-1732345678901234567-0123456789abcdef.json'
def run(route, status='idle', initial=None, arrival=None, expect='timeout', reuse=None):
    root=reuse or directory/('watch-'+str(next(sequence))); root.mkdir(exist_ok=True)
    (root/'status').write_text(status)
    script=root/'loop.sh'
    script.write_text(blocks[route].replace('SECONDS+3','SECONDS+5') if expect=='idle' else blocks[route])
    if initial: initial(root)
    timer = threading.Timer(.3, lambda: arrival(root)) if arrival else None
    env=dict(os.environ, WS=str(root), s='fixture', worker='worker', envelope=str(root/'envelope-1.json'),
             PATH=str(bin_dir)+os.pathsep+os.environ['PATH'])
    started=time.monotonic()
    process=subprocess.Popen(['bash',str(script)],env=env,text=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
    armed=process.pid
    if timer: timer.start()
    try:
        out, error=process.communicate(timeout=8)
    finally:
        if timer: timer.join()
        if process.poll() is None: process.kill(); process.wait()
    assert armed>0 and process.returncode==0, (armed, process.returncode,error)
    assert out.strip()=='reason='+expect, (route,status,out,error)
    assert not (root/'terminal-input').exists(), 'watch sent terminal input'
    waits=[int(v) for v in (root/'waits').read_text().splitlines()] if (root/'waits').exists() else []
    assert all(v<=15000 for v in waits), ('receiving native wait exceeded file-wake budget',waits)
    calls=[json.loads(v) for v in (root/'calls').read_text().splitlines()] if (root/'calls').exists() else []
    assert all(c['namespace']=='fixture' for c in calls if c['route']=='hc'), calls
    if arrival and expect in ['inbox','envelope']:
        assert time.monotonic()-started<2.8, 'file did not wake an unchanged idle worker'
    return root

def envelope(root): (root/'envelope-1.json').write_text('{}')
def inbox(root):
    (root/'inbox').mkdir(exist_ok=True); (root/'inbox'/message).write_text('{}')
def junk(root):
    (root/'inbox').mkdir(); (root/'inbox'/'notes.json').write_text('{}')
    (root/'inbox'/'2-3-0123456789abcdef.json').symlink_to(root/'status')
    os.mkfifo(root/'inbox'/'3-4-0123456789abcdef.json')
def rearm(route):
    root=run(route,initial=inbox,expect='inbox')
    (root/'inbox'/'read').mkdir(); (root/'inbox'/message).rename(root/'inbox'/'read'/message)
    run(route,status='working',expect='timeout',reuse=root)
    run(route,arrival=envelope,expect='envelope',reuse=root)
# Each case waits in a directory of its own, so four run at a time.
pool=concurrent.futures.ThreadPoolExecutor(4)
started=[]
for route in blocks:
    cases=[('present envelope',dict(initial=envelope,expect='envelope')),
           ('idle envelope arrival',dict(arrival=envelope,expect='envelope')),
           ('idle inbox arrival',dict(arrival=inbox,expect='inbox')),
           ('blocked',dict(status='blocked',expect='blocked')),
           ('gone',dict(status='gone',expect='gone')),
           ('transport',dict(status='transport',expect='transport')),
           ('silent idle',dict(expect='idle')),
           ('working outer bound',dict(status='working')),
           ('done background work',dict(status='done')),
           ('junk/fifo/symlink',dict(status='working',initial=junk)),
           ('envelope priority',dict(initial=lambda root:(inbox(root),envelope(root)),expect='envelope'))]
    if route=='hc': cases.append(('reported error',dict(status='error',expect='error')))
    started+=[(route,label,pool.submit(run,route,**kwargs)) for label, kwargs in cases]
    started.append((route,'ack and rearm',pool.submit(rearm,route)))
for route, label, case in started:
    try:
        case.result(); print('ok  ',route,label)
    except AssertionError as error:
        failures.append((route,label,str(error))); print('FAIL',route,label,str(error))
assert not failures, failures
WATCH
check "both file-aware watch receivers" $?

# --- the Codex start step -----------------------------------------------------

awk '
  /^```bash$/ { buf = ""; inblock = 1; next }
  /^```$/ { if (inblock && buf ~ /agent rename/) { printf "%s", buf; exit } inblock = 0; next }
  inblock { buf = buf $0 "\n" }
' "$DOC" > "$D/start.sh"
sed 's/seq 1 30/seq 1 3/' "$D/start.sh" > "$D/start-short.sh"

mkdir "$D/cbin"
cat > "$D/cbin/herdr" <<'FAKE'
#!/bin/bash
# Files in $WS: named (the name resolves), renamable (rename restores it),
# start-err (agent start fails with its content), waits (one result per wait).
printf '%s\n' "$*" >> "$WS/calls"
args=" $* "
case "$args" in
  *" pane read "*)
    n=$(( $(cat "$WS/pn" 2>/dev/null || echo 0) + 1 )); echo $n > "$WS/pn"
    [ -e "$WS/pane" ] && sed -n "${n}p" "$WS/pane"; exit 0 ;;
  *" agent start "*)
    if [ -e "$WS/busy" ]; then
      k=$(( $(cat "$WS/bn" 2>/dev/null || echo 0) + 1 )); echo $k > "$WS/bn"
      [ "$k" -le "$(cat "$WS/busy")" ] && { echo '{"error":{"code":"agent_pane_busy"}}' >&2; exit 1; }
    fi
    [ -e "$WS/start-err" ] && { cat "$WS/start-err" >&2; exit 1; }; touch "$WS/named"; exit 0 ;;
  *" agent get "*) [ -e "$WS/named" ] ;;
  *" agent rename "*) [ -e "$WS/renamable" ] && { touch "$WS/named"; exit 0; }; exit 1 ;;
  *" agent wait "*)
    n=$(( $(cat "$WS/n" 2>/dev/null || echo 0) + 1 )); echo $n > "$WS/n"
    case "$(sed -n "${n}p" "$WS/waits")" in
      working) echo '{"result":{"agent":{"agent_status":"working"}}}' ;;
      blocked) echo '{"result":{"agent":{"agent_status":"blocked"}}}' ;;
      not_found) rm -f "$WS/named"; echo '{"error":{"code":"agent_not_found"}}' >&2; exit 1 ;;
      timeout) echo '{"error":{"code":"timeout"}}' >&2; exit 1 ;;
      *) exit 9 ;;
    esac ;;
  *) exit 2 ;;
esac
FAKE
chmod +x "$D/cbin/herdr"

start() { # start <file> <name> <want-exit> <want-status|-> <want-renames>
  local f=$1 name=$2 want=$3 status=$4 renames=$5 got out n
  out=$(WS=$WS s=test-session worker=cx pane=w1:pB kind=${TEST_KIND:-codex} unset_cmd=${UNSET:-} TMPDIR=$WS model=m effort=low launch_prompt=go \
    PATH="$D/cbin:$PATH" timeout 20 bash "$f" 2>/dev/null)
  got=$?
  n=$(grep -c ' agent rename w1:pB cx$' "$WS/calls")
  if [ "$got" = "$want" ] && [ "$n" = "$renames" ] &&
     { [ "$status" = - ] || printf '%s' "$out" | grep -q "\"agent_status\":\"$status\""; }; then
    check "$name" 0
  else
    check "$name" 1 "exit=$got renames=$n out=$out calls=$(tr '\n' ';' < "$WS/calls")"
  fi
}

new_ws; printf '%s\n' working > "$WS/waits"
start "$D/start.sh" "start succeeds: working observed, no rename" 0 working 0

new_ws; printf '%s\n' blocked > "$WS/waits"
start "$D/start.sh" "start succeeds: blocked observed" 0 blocked 0

new_ws; echo timeout > "$WS/start-err"; touch "$WS/named"; printf '%s\n' working > "$WS/waits"
start "$D/start.sh" "start times out, the name holds, working observed" 0 working 0

new_ws; echo agent_name_not_found > "$WS/start-err"; touch "$WS/renamable"; printf '%s\n' working > "$WS/waits"
start "$D/start.sh" "start loses the name: restored through the pane" 0 working 1

new_ws; touch "$WS/named" "$WS/renamable"; printf '%s\n' not_found working > "$WS/waits"
start "$D/start.sh" "the wait returns agent_not_found: renamed and re-checked" 0 working 1

new_ws; echo timeout > "$WS/start-err"; touch "$WS/named"; printf '%s\n' timeout > "$WS/waits"
start "$D/start.sh" "the wait times out: non-zero even though start was tolerated" 1 - 0
[ "$(cat "$WS/n")" = 1 ]; check "a wait timeout is not retried" $? "waits=$(cat "$WS/n")"

new_ws; echo agent_name_not_found > "$WS/start-err"; : > "$WS/waits"
start "$D/start-short.sh" "the name never returns: bounded, non-zero" 1 - 3

# The pane prompt wait and the agent_pane_busy retry (2026-11-14).
starts() { grep -c ' agent start ' "$WS/calls"; }
reads() { grep -c ' pane read ' "$WS/calls"; }

new_ws; printf '%s\n' '$ unset FOO' '$ unset FOO' 'prompt >' > "$WS/pane"; printf '%s\n' working > "$WS/waits"
UNSET='unset FOO' start "$D/start.sh" "start waits until a prompt follows the unset line" 0 working 0
[ "$(reads)" = 3 ]; check "the pane was read until the prompt returned" $? "reads=$(reads)"
grep -n ' pane read ' "$WS/calls" | tail -1 | cut -d: -f1 > "$WS/lr"
[ "$(grep -n ' agent start ' "$WS/calls" | head -1 | cut -d: -f1)" -gt "$(cat "$WS/lr")" ]; check "agent start comes after the prompt" $?

new_ws; printf '%s\n' working > "$WS/waits"
start "$D/start.sh" "without unset_cmd the pane is not read" 0 working 0
[ "$(reads)" = 0 ]; check "no pane read without unset_cmd" $? "reads=$(reads)"

new_ws; echo 1 > "$WS/busy"; printf '%s\n' working > "$WS/waits"
start "$D/start.sh" "agent_pane_busy once: retried and started" 0 working 0
[ "$(starts)" = 2 ]; check "start was retried exactly once" $? "starts=$(starts)"

new_ws; echo 5 > "$WS/busy"; : > "$WS/waits"
start "$D/start-short.sh" "agent_pane_busy twice: no third start" 1 - 3
[ "$(starts)" = 2 ]; check "busy start is retried only once" $? "starts=$(starts)"

new_ws; echo timeout > "$WS/start-err"; touch "$WS/named"; printf '%s\n' working > "$WS/waits"
start "$D/start.sh" "another start error is not retried" 0 working 0
[ "$(starts)" = 1 ]; check "only agent_pane_busy is retried" $? "starts=$(starts)"

# The same receiver answers as in "agent_pane_busy once" above, which starts.
sed 's/agent_pane_busy/never_matches/' "$D/start-short.sh" > "$D/start-mut.sh"
new_ws; echo 1 > "$WS/busy"; printf '%s\n' working > "$WS/waits"
start "$D/start-mut.sh" "without the busy retry the start fails" 1 - 3

# --- agy watch and the scan-before-quota failure path (plan W01/W06) -----------
# The Python tests extract the same document's blocks and run them against fakes.
# CI passes a relative document path; resolve it before changing directory.
doc_abs="$(cd "$(dirname "$DOC")" && pwd)/$(basename "$DOC")"
scripts="$(cd "$(dirname "$DOC")/../scripts" && pwd)"
out=$(cd "$scripts" && COS_DISPATCH_DOC="$doc_abs" PYTHONDONTWRITEBYTECODE=1 TMPDIR="$D" python3 -m unittest \
  test_agy_dispatch.DocumentedWatchTest.test_agy_envelope_inbox_blocked_wait_and_recovery \
  test_agy_dispatch.DocumentedWatchTest.test_watch_scans_bound_main_and_sidechains_before_quota_fallback 2>&1)
check "agy watch and scan-before-quota documented blocks" $? "$out"

printf '\npassed=%s failed=%s\n' "$pass" "$fail"
[ "$fail" = 0 ]
