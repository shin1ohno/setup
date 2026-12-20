#!/bin/bash
# Hermetic scenarios for cookbooks/mac-block-tracker/files/mac-block-tracker.sh.
# Runs the PRODUCTION script unmodified with dig / ip / aws / ssh / sftp /
# sleep replaced by stand-ins on PATH that read fixtures from a throwaway
# tmpdir. No network, no router, no AWS.
#
# The ssh stand-in is a small RTX: it prints "> " in user mode and "# " in
# admin mode, asks "Password: " after `administrator` and only enters admin
# mode for the right password, accepts `ethernet filter` lines only in admin
# mode, keeps a running and a saved config (`save` copies one to the other),
# asks "(Y/N)" when leaving admin mode with unsaved changes, and prints the
# DHCP table fixture. The sftp stand-in serves the saved config.
#
# MBT_SCRIPT points the harness at another copy of the script (made
# executable) — the positive control: against a copy whose hardware-MAC
# refusal is removed, the sleep-proxy scenario MUST fail. MBT_RECIPE does the
# same for default.rb, whose psi.env gate and generator run in scenario 34.
#
# Exit 0 when every assertion passes. One PASS/FAIL line per assertion.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="${MBT_SCRIPT:-$HERE/../files/mac-block-tracker.sh}"
RECIPE="${MBT_RECIPE:-$HERE/../default.rb}"

T=$(mktemp -d "${TMPDIR:-/tmp}/mac-block-tracker-test.XXXXXX")
trap 'rm -rf "$T"' EXIT

pass=0; fail=0
ok()  { pass=$((pass+1)); echo "PASS  $*"; }
bad() { fail=$((fail+1)); echo "FAIL  $*"; }
assert_eq()       { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi; }
assert_contains() { if grep -qF -- "$2" "$3" 2>/dev/null; then ok "$1"; else bad "$1 ('$2' not in $(basename "$3"))"; fi; }
assert_absent()   { if grep -qF -- "$2" "$3" 2>/dev/null; then bad "$1 ('$2' found in $(basename "$3"))"; else ok "$1"; fi; }
assert_no_file()  { if [[ -s "$2" ]]; then bad "$1 ($(basename "$2") is not empty)"; else ok "$1"; fi; }
assert_no_key()   { if find "$T/run" "$T/tmp" -name 'rtx-key*' 2>/dev/null | grep -q .; then bad "$1 (router key left behind)"; else ok "$1"; fi; }

# Invented identifiers. The real psi is private (SSM /mac-block-tracker/psi) and
# must never be copied into this public repository.
PSI_ANN=0A1B2C3D-1111-4222-8333-ABCDEF012345
PSI_OTHER=FFFFFFFF-0000-4000-8000-000000000000
# pi is not per-device: several Macs of one household return the same value
PI_SHARED=422abf2b-9844-4e5a-a113-18c5a484d5e7
OLD=46:6c:01:c1:7a:81
NEW=2a:11:22:33:44:55
PW='s3cret?admin-pw'

# --- stand-ins ----------------------------------------------------------------
BIN=$T/bin
mkdir -p "$BIN"

# sleep returns at once; when the scenario staged a later LAN state in
# $FIX/mdns-after-sleep, it appears now (the rescan after a 0-host pass)
cat >"$BIN/sleep" <<'EOF'
#!/bin/bash
if [[ -d "$FIX/mdns-after-sleep" ]]; then
  cp "$FIX/mdns-after-sleep/"* "$FIX/mdns/" 2>/dev/null
  rm -rf "$FIX/mdns-after-sleep"
fi
exit 0
EOF

# date +%s runs FAKE_NOW_OFFSET seconds ahead, so a scenario can let hours pass
cat >"$BIN/date" <<'EOF'
#!/bin/bash
if [[ "$*" == "+%s" ]]; then
  echo $(( $(/bin/date +%s) + ${FAKE_NOW_OFFSET:-0} ))
else
  exec /bin/date "$@"
fi
EOF

cat >"$BIN/dig" <<'EOF'
#!/bin/bash
# dig +... -p 5353 @IP -q NAME -t TYPE
echo "dig $*" >>"$T/dig.log"
ip=""; type=""
while (($#)); do
  case "$1" in
    @*) ip=${1#@} ;;
    -t) type=$2; shift ;;
    -q|-p) shift ;;
  esac
  shift
done
f="$FIX/mdns/$ip"
[[ -f "$f.psi" ]] || { echo ";; communications error to $ip#5353: timed out"; exit 9; }
if [[ "$type" == PTR ]]; then
  if [[ -f "$f.ptr" ]]; then cat "$f.ptr"; else echo "Test\\032Mac._airplay._tcp.local."; fi
else
  # an empty .psi fixture is a host whose record has no psi key
  psi=$(cat "$f.psi")
  printf '"deviceid=AA:BB:CC:DD:EE:FF" "model=%s" "pi=%s"%s "gid=%s"\n' \
    "$(cat "$f.model")" "$(cat "$f.pi")" "${psi:+ \"psi=$psi\"}" "$(cat "$f.pi")"
fi
EOF

# argv is world-readable in /proc, so record what the script passes to awk
cat >"$BIN/awk" <<'EOF'
#!/bin/bash
printf 'awk %s\n' "$*" >>"$T/awk.log"
exec /usr/bin/awk "$@"
EOF

cat >"$BIN/ip" <<'EOF'
#!/bin/bash
# ip neigh show IP | ip -4 neigh show
# The state comes from $FIX/neigh-state/IP. The kernel usually prints no lladdr
# for FAILED; this keeps it, so that the state alone decides.
[[ "$1" == -4 ]] && shift
entry() {
  [[ -f "$FIX/neigh/$1" ]] || return 0
  printf '%s dev eth0 lladdr %s %s \n' "$1" "$(cat "$FIX/neigh/$1")" \
    "$(cat "$FIX/neigh-state/$1" 2>/dev/null || echo REACHABLE)"
}
if [[ -n "${3:-}" ]]; then entry "$3"; else for f in "$FIX/neigh/"*; do entry "$(basename "$f")"; done; fi
exit 0
EOF

cat >"$BIN/aws" <<'EOF'
#!/bin/bash
echo "aws $*" >>"$T/aws.log"
case "$1 $2" in
  "ssm get-parameter")
    name=""; while (($#)); do [[ "$1" == --name ]] && name=$2; shift; done
    f="$FIX/ssm/${name//\//_}"
    [[ -f "$f" ]] || { echo "ParameterNotFound" >&2; exit 254; }
    cat "$f"; echo ;;
  "ssm put-parameter")
    name=""; value=""
    while (($#)); do
      case "$1" in --name) name=$2 ;; --value) value=$2 ;; esac; shift
    done
    printf '%s' "$value" >"$FIX/ssm/${name//\//_}" ;;
  "sts get-caller-identity") echo 123456789012 ;;
  "sns publish")
    subject=""; message=""
    while (($#)); do
      case "$1" in --subject) subject=$2 ;; --message) message=$2 ;; esac; shift
    done
    [[ -n "${SNS_DOWN:-}" ]] && exit 1
    echo "$subject" >>"$T/sns.log"
    printf '%s\n' "$message" >>"$T/sns-body.log" ;;
  *) echo "unexpected aws call: $*" >&2; exit 1 ;;
esac
EOF

cat >"$BIN/ssh" <<'EOF'
#!/bin/bash
# A small RTX on stdin/stdout.
echo "ssh $*" >>"$T/ssh-calls.log"
run=$T/router-running; saved=$T/router-saved
mode=user; want_pw=0; want_yn=0
prompt() { if [[ $mode == admin ]]; then printf '# '; else printf '> '; fi; }
printf 'RTX1210 Rev.14.01.42\r\n'
prompt
while IFS= read -r -d $'\r' line; do
  printf '%s\n' "$line" >>"$T/ssh-input.log"
  if ((want_pw)); then
    want_pw=0
    printf '\r\n'
    if [[ "$line" == "$ROUTER_PW" ]]; then mode=admin; else printf 'Password incorrect\r\n'; fi
    prompt; continue
  fi
  printf '%s\r\n' "$line"
  if ((want_yn)); then
    want_yn=0; mode=user
    [[ "$line" == Y ]] && cp "$run" "$saved"
    prompt; continue
  fi
  case "$line" in
    administrator)
      if [[ -n "${ROUTER_NO_PW_PROMPT:-}" ]]; then prompt; continue; fi
      printf 'Password: '; want_pw=1; continue ;;
    "ethernet filter "*)
      if [[ $mode != admin ]]; then printf 'Error: Permission denied\r\n'
      elif [[ "${ROUTER_MODE:-accept}" == accept ]]; then
        n=$(cut -d' ' -f3 <<<"$line")
        grep -v "^ethernet filter $n " "$run" >"$run.new"; mv "$run.new" "$run"
        # rtx-hnd prints a wildcard MAC as *:*:*:*:*:* (observed in
        # /system/config0, 2026-10-03), whatever form was typed
        sed -E 's/(^| )\*( |$)/\1*:*:*:*:*:*\2/g; s/(^| )\*( |$)/\1*:*:*:*:*:*\2/g; s/$/ /' <<<"$line" >>"$run"
      fi ;;
    "show config | grep"*)
      [[ $mode == admin ]] && grep '^ethernet filter' "$run" | sed 's/$/\r/' ;;
    "show status dhcp summary") sed 's/$/\r/' "$FIX/dhcp-summary" ;;
    save)
      if [[ $mode == admin ]]; then
        [[ -z "${ROUTER_SAVE_BROKEN:-}" ]] && cp "$run" "$saved"
        printf 'Saving ... CONFIG0 Done\r\n'
      fi ;;
    exit)
      if [[ $mode == admin ]]; then
        if ! cmp -s "$run" "$saved"; then printf 'Save new configuration ? (Y/N) '; want_yn=1; continue; fi
        mode=user
      else
        exit 0
      fi ;;
  esac
  prompt
done
exit 0
EOF

cat >"$BIN/sftp" <<'EOF'
#!/bin/bash
echo "sftp $*" >>"$T/sftp-calls.log"
[[ -n "${SFTP_DOWN:-}" ]] && exit 1
batch=""; while (($#)); do [[ "$1" == -b ]] && batch=$2; shift; done
read -r _ src dst <"$batch"
[[ "$src" == /system/config0 ]] || exit 1
cp "$T/router-saved" "$dst"
EOF
# Only the recipe uses the two below: sudo runs the command as the caller with
# /etc/mac-block-tracker moved into the tmpdir and without changing the owner.
cat >"$BIN/hostname" <<'EOF'
#!/bin/bash
echo pro-dev
EOF

cat >"$BIN/sudo" <<'EOF'
#!/bin/bash
echo "sudo $*" >>"$T/sudo.log"
[[ "$1" == -n ]] && shift
cmd=$1; shift
args=()
while (($#)); do
  if [[ "$cmd" == install && "$1" =~ ^-[og]$ ]]; then shift 2; continue; fi
  args+=("${1/#\/etc\/mac-block-tracker/$T/etc}"); shift
done
exec "$cmd" "${args[@]}"
EOF
chmod +x "$BIN"/*

# default.rb with mitamae's methods replaced: it runs the psi gate the way
# require_external_auth does without a TTY, and then the psi.env generator.
# Every other resource is ignored.
cat >"$T/recipe.rb" <<'EOF'
require "logger"
module MItamae; def self.logger; @logger ||= Logger.new($stdout); end; end
Result = Struct.new(:stdout, :exit_status)
def run_command(cmd, error: true)
  out = IO.popen(["/bin/sh", "-c", cmd], err: [:child, :out], &:read)
  raise "failed: #{cmd}" if error && !$?.success?
  Result.new(out, $?.exitstatus)
end
def node; { setup: { root: "/nonexistent", user: "u", group: "g" } }; end
%i[install_package directory remote_file systemd_unit].each { |m| define_method(m) { |*, &_b| nil } }
def command(cmd); $command = cmd; end
def not_if(*); end
def execute(name)
  return unless name.include?("psi.env")
  yield
  print run_command($command).stdout
  puts "generated"
end
def require_external_auth(tool_name:, check_command:, instructions:, skip_if: nil)
  return unless tool_name.include?("/mac-block-tracker/psi")
  return puts("gate satisfied") if skip_if&.call
  return puts("gate skipped") unless run_command(check_command, error: false).exit_status.zero?
  yield
end
load ARGV.fetch(0)
EOF

# --- scenario plumbing --------------------------------------------------------
router_config() { # mac-for-17/18 [action, default reject-log] -> both running and saved
  {
    echo "ethernet filter 1 reject-log bc:5c:17:05:59:3a *:*:*:*:*:* "
    echo "ethernet filter 15 reject-log $OLD *:*:*:*:*:* "
    echo "ethernet filter 16 reject-log *:*:*:*:*:* $OLD "
    echo "ethernet filter 17 ${2:-reject-log} $1 *:*:*:*:*:* "
    echo "ethernet filter 18 ${2:-reject-log} *:*:*:*:*:* $1 "
    echo "ethernet filter 100 pass-nolog *:*:*:*:*:* *:*:*:*:*:* "
  } >"$T/router-running"
  cp "$T/router-running" "$T/router-saved"
}

reset_fixture() {
  rm -rf "$T/fix" "$T"/*.log "$T/state" "$T/run" "$T/tmp" "$T/etc" "$T"/router-*
  FIX=$T/fix
  mkdir -p "$FIX/mdns" "$FIX/neigh" "$FIX/neigh-state" "$FIX/ssm" "$T/state" "$T/run" "$T/tmp" "$T/etc"
  printf '%s' "$OLD" >"$FIX/ssm/_home-monitor_mac-blocks_ann_slot"
  printf '%s' "$PW" >"$FIX/ssm/_rtx-routers_hnd_admin_password"
  printf '%s' "shin1ohno" >"$FIX/ssm/_rtx-routers_hnd_sftp_username"
  printf '%s\n' "-----BEGIN KEY-----" "x" "-----END KEY-----" >"$FIX/ssm/_rtx-routers_hnd_ssh_private_key"
  : >"$FIX/dhcp-summary"
  router_config "$OLD"
  # an always-on AirPlay host, so "nobody answered" is not the default
  host 192.168.1.61 "d1e4d961-adad-4961-a725-d4aaa3b2b68f" AudioAccessory5,1 "58:d3:49:35:21:7d"
  date +%s >"$T/state/last-verify"
  export FIX
}

host() { # ip psi model [mac] [pi]
  printf '%s' "$2" >"$FIX/mdns/$1.psi"
  printf '%s' "${5:-$PI_SHARED}" >"$FIX/mdns/$1.pi"
  printf '%s' "$3" >"$FIX/mdns/$1.model"
  [[ -n "${4:-}" ]] && printf '%s' "$4" >"$FIX/neigh/$1"
  return 0
}

neigh() { # ip mac state: in the neighbour table without answering AirPlay
  printf '%s' "$2" >"$FIX/neigh/$1"
  printf '%s' "$3" >"$FIX/neigh-state/$1"
}

mails() { cat "$T/sns.log" 2>/dev/null | grep -cF -- "$1" || true; } # subject -> count
SUBJ_CHANGED="answers with another psi"
SUBJ_UNREADABLE="has no readable psi"
SUBJ_SILENT="on the LAN but cannot be identified"
SUBJ_ABSENT="not seen, following has stopped"
SUBJ_REFUSED="answers, but not from a private MAC"
PSI_WARNING="cannot read /mac-block-tracker/psi from SSM"

dhcp() { printf '  %d:      %s:  %s%s\n' "$RANDOM" "$1" "$2" "${3:+, $3}" >>"$FIX/dhcp-summary"; }

run() { # env assignments...
  env PATH="$BIN:$PATH" T="$T" FIX="$FIX" TRACKER_PSI="$PSI_ANN" ROUTER_PW="$PW" \
    SCAN_PREFIX=192.168.1 SCAN_RANGES="60-70" SCAN_PARALLEL=4 \
    STATE_DIR="$T/state" RUNTIME_DIRECTORY="$T/run" TMPDIR="$T/tmp" KNOWN_HOSTS="$T/known_hosts" \
    RTX_STEP_TIMEOUT=5 RTX_SAVE_TIMEOUT=5 \
    "$@" bash "$SCRIPT" >"$T/out" 2>&1
  rc=$?
}

apply_recipe() {
  env PATH="$BIN:$PATH" T="$T" FIX="$FIX" TMPDIR="$T/tmp" ruby "$T/recipe.rb" "$RECIPE" >"$T/out" 2>&1
  rc=$?
}

slot() { cat "$FIX/ssm/_home-monitor_mac-blocks_ann_slot"; }
saved_17() { grep '^ethernet filter 17 ' "$T/router-saved" | sed -e 's/[[:space:]]*$//' -e 's/\*:\*:\*:\*:\*:\*/*/g'; }

# --- scenarios ----------------------------------------------------------------

echo "== 1. MAC unchanged, verification not due: no router contact"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$OLD"
run
assert_eq "exit 0" 0 "$rc"
assert_contains "logs unchanged" "unchanged" "$T/out"
assert_no_file "no ssh" "$T/ssh-calls.log"
assert_no_file "no sftp" "$T/sftp-calls.log"
assert_no_file "no mail" "$T/sns.log"

echo "== 2. MAC unchanged, hourly verification: router agrees over SFTP"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$OLD"
echo 0 >"$T/state/last-verify"
run
assert_eq "exit 0" 0 "$rc"
assert_contains "reads the saved config" "sftp" "$T/sftp-calls.log"
assert_no_file "no ssh" "$T/ssh-calls.log"
assert_contains "logs agreement" "agree" "$T/out"
assert_no_key "key removed"

echo "== 3. Drift: the router holds another MAC on 17/18, the slot wins"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$OLD"
router_config "2a:00:00:00:00:01"
echo 0 >"$T/state/last-verify"
run
assert_eq "exit 0" 0 "$rc"
assert_eq "saved config back on the slot" "ethernet filter 17 reject-log $OLD *" "$(saved_17)"
assert_contains "mail says restored" "restored" "$T/sns.log"
assert_no_key "key removed"

echo "== 4. Rotation: first sighting only records it"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
dhcp 192.168.1.68 "$NEW"
run
assert_eq "exit 0" 0 "$rc"
assert_contains "logs first sighting" "first sighting" "$T/out"
assert_no_file "no ssh" "$T/ssh-calls.log"
assert_eq "slot unchanged" "$OLD" "$(slot)"

echo "== 5. Rotation: second sighting rewrites, saves, verifies and mails"
run
assert_eq "exit 0" 0 "$rc"
assert_eq "saved config has the new MAC" "ethernet filter 17 reject-log $NEW *" "$(saved_17)"
assert_eq "slot holds the new MAC" "$NEW" "$(slot)"
assert_contains "mail names the new MAC" "$NEW" "$T/sns.log"
assert_contains "host key is pinned" "StrictHostKeyChecking=yes" "$T/ssh-calls.log"
assert_contains "pinned known_hosts file" "UserKnownHostsFile=$T/known_hosts" "$T/ssh-calls.log"
assert_eq "administrator precedes the password, which precedes filter lines" \
  "administrator|$PW|ethernet filter 17 reject-log $NEW *|ethernet filter 18 reject-log * $NEW" \
  "$(grep -xF -e administrator -e "$PW" -e "ethernet filter 17 reject-log $NEW *" -e "ethernet filter 18 reject-log * $NEW" "$T/ssh-input.log" | paste -sd'|')"
assert_absent "password not in output" "$PW" "$T/out"
assert_absent "password fragment not in output" "s3cret" "$T/out"
assert_no_key "key removed"

echo "== 6. Router never asks for the password: it is not sent"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
dhcp 192.168.1.68 "$NEW"
printf '%s' "$NEW" >"$T/state/pending"
run ROUTER_NO_PW_PROMPT=1
assert_eq "exit 1" 1 "$rc"
assert_absent "password never typed" "$PW" "$T/ssh-input.log"
assert_absent "no filter line typed" "ethernet filter" "$T/ssh-input.log"
assert_eq "slot unchanged" "$OLD" "$(slot)"
assert_eq "one failure mail" 1 "$(grep -c failed "$T/sns.log")"
run ROUTER_NO_PW_PROMPT=1
assert_eq "the same failure is not mailed again" 1 "$(grep -c failed "$T/sns.log")"

echo "== 7. Router ignores the filter lines: read-back fails, nothing saved"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
dhcp 192.168.1.68 "$NEW"
printf '%s' "$NEW" >"$T/state/pending"
run ROUTER_MODE=ignore
assert_eq "exit 1" 1 "$rc"
assert_contains "names the read-back" "読み戻しが一致しません" "$T/out"
assert_eq "slot unchanged" "$OLD" "$(slot)"
assert_no_key "key removed"

echo "== 8. save does not persist: caught by the SFTP check"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
dhcp 192.168.1.68 "$NEW"
printf '%s' "$NEW" >"$T/state/pending"
run ROUTER_SAVE_BROKEN=1
assert_eq "exit 1" 1 "$rc"
assert_contains "names the saved config" "保存済み設定に反映されていません" "$T/out"
assert_eq "slot unchanged" "$OLD" "$(slot)"

echo "== 9. DHCP table does not show the ip/MAC pair: no write"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
dhcp 192.168.1.68 "2a:99:99:99:99:99"
printf '%s' "$NEW" >"$T/state/pending"
run
assert_eq "exit 1" 1 "$rc"
assert_absent "no filter line typed" "ethernet filter 1" "$T/ssh-input.log"
assert_eq "router untouched" "ethernet filter 17 reject-log $OLD *" "$(saved_17)"

echo "== 10. 17/18 are not a reject pair (numbers reused): no overwrite"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
dhcp 192.168.1.68 "$NEW"
printf '%s' "$NEW" >"$T/state/pending"
sed -i 's/^ethernet filter 17 .*/ethernet filter 17 pass-log *:*:*:*:*:* *:*:*:*:*:* /' "$T/router-running" "$T/router-saved"
run
assert_eq "exit 1" 1 "$rc"
assert_absent "no filter line typed" "ethernet filter 17 reject-log $NEW" "$T/ssh-input.log"

echo "== 11. Sleep proxy answers with a hardware MAC: refused"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "58:d3:49:35:21:7d"
# already seen once and present in the DHCP table, so only the refusal
# itself stands between this MAC and the router
dhcp 192.168.1.68 "58:d3:49:35:21:7d"
printf '%s' "58:d3:49:35:21:7d" >"$T/state/pending"
run
assert_eq "exit 0" 0 "$rc"
assert_contains "logs the refusal" "hardware MAC" "$T/out"
assert_no_file "no ssh" "$T/ssh-calls.log"
assert_eq "slot unchanged" "$OLD" "$(slot)"

echo "== 12. A decoy claims the psi while the real Mac moved: refused, mailed"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
host 192.168.1.69 "$PSI_ANN" Mac15,12 "$OLD"
run
assert_eq "exit 1" 1 "$rc"
assert_contains "names the impersonation" "なりすまし" "$T/out"
assert_no_file "no ssh" "$T/ssh-calls.log"
assert_contains "mailed" "failed" "$T/sns.log"

echo "== 13. Same model, other psi: reported, never written (no router contact)"
reset_fixture
host 192.168.1.68 "$PSI_OTHER" Mac15,12 "$NEW"
TMP_RUN=1
run RUNTIME_DIRECTORY=
assert_eq "exit 0" 0 "$rc"
assert_contains "mail reports the host" "unknown Mac15,12" "$T/sns.log"
assert_no_file "no ssh" "$T/ssh-calls.log"
assert_eq "slot unchanged" "$OLD" "$(slot)"
assert_eq "own work directory removed" "" "$(ls -A "$T/tmp")"

echo "== 14. Nobody answers mDNS: a failure, not 'Mac away'; mailed on the 3rd run in a row"
reset_fixture
rm -f "$FIX/mdns/"*
run
assert_eq "exit 1" 1 "$rc"
assert_contains "names the scan" "0 台" "$T/out"
assert_contains "scanned again before failing" "scanning again" "$T/out"
assert_no_file "1st run: not mailed" "$T/sns.log"
run
assert_eq "2nd run: exit 1" 1 "$rc"
assert_no_file "2nd run: not mailed" "$T/sns.log"
run
assert_eq "3rd run: exit 1" 1 "$rc"
assert_eq "3rd run: one failure mail" 1 "$(grep -c failed "$T/sns.log")"
run
assert_eq "4th run: the same failure is not mailed again" 1 "$(grep -c failed "$T/sns.log")"

echo "== 15. Daily move limit"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
dhcp 192.168.1.68 "$NEW"
printf '%s' "$NEW" >"$T/state/pending"
for _ in 1 2 3; do date +%s >>"$T/state/moves"; done
run
assert_eq "exit 1" 1 "$rc"
assert_no_file "no ssh" "$T/ssh-calls.log"

echo "== 16. A PTR answer shaped like a dig option is not followed"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
echo "-f/etc/passwd._airplay._tcp.local." >"$FIX/mdns/192.168.1.68.ptr"
run
assert_eq "exit 0" 0 "$rc"
assert_contains "treated as absent" "not on the network" "$T/out"

echo "== 17. A malformed slot value fails loudly"
reset_fixture
printf 'FF:FF:FF:FF:FF:FF' >"$FIX/ssm/_home-monitor_mac-blocks_ann_slot"
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$OLD"
run
assert_eq "exit 1" 1 "$rc"
assert_contains "names the slot" "MAC ではありません" "$T/out"

echo "== 18. SNS down: the failure is mailed once SNS is back"
reset_fixture
rm -f "$FIX/mdns/"*
run SNS_DOWN=1 TRANSIENT_ALERT_RUNS=1
assert_eq "exit 1" 1 "$rc"
run TRANSIENT_ALERT_RUNS=1
assert_eq "mailed after recovery" 1 "$(grep -c failed "$T/sns.log")"

echo "== 19. DRY_RUN: no router, no SSM write, no mail"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
dhcp 192.168.1.68 "$NEW"
printf '%s' "$NEW" >"$T/state/pending"
run DRY_RUN=1
assert_eq "exit 0" 0 "$rc"
assert_contains "reports the planned move" "DRY_RUN: would move" "$T/out"
assert_no_file "no ssh" "$T/ssh-calls.log"
assert_no_file "no mail" "$T/sns.log"
assert_eq "slot unchanged" "$OLD" "$(slot)"

echo "== 20. A reject (no log) pair is followed and rewritten as reject"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
dhcp 192.168.1.68 "$NEW"
printf '%s' "$NEW" >"$T/state/pending"
router_config "$OLD" reject
run
assert_eq "exit 0" 0 "$rc"
assert_eq "saved config has the new MAC with reject" "ethernet filter 17 reject $NEW *" "$(saved_17)"
assert_eq "filter 18 is reject too" "ethernet filter 18 reject * $NEW" "$(grep '^ethernet filter 18 ' "$T/router-saved" | sed -e 's/[[:space:]]*$//' -e 's/\*:\*:\*:\*:\*:\*/*/g')"
assert_absent "reject-log never typed" "reject-log" "$T/ssh-input.log"
assert_eq "slot holds the new MAC" "$NEW" "$(slot)"

echo "== 20b. A reject-nolog pair is followed and rewritten as reject-nolog"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
dhcp 192.168.1.68 "$NEW"
printf '%s' "$NEW" >"$T/state/pending"
router_config "$OLD" reject-nolog
run
assert_eq "exit 0" 0 "$rc"
assert_eq "saved config has the new MAC with reject-nolog" "ethernet filter 17 reject-nolog $NEW *" "$(saved_17)"
assert_eq "filter 18 is reject-nolog too" "ethernet filter 18 reject-nolog * $NEW" "$(grep '^ethernet filter 18 ' "$T/router-saved" | sed -e 's/[[:space:]]*$//' -e 's/\*:\*:\*:\*:\*:\*/*/g')"
assert_absent "reject-log never typed" "reject-log" "$T/ssh-input.log"
assert_eq "slot holds the new MAC" "$NEW" "$(slot)"

echo "== 20c. Hourly check accepts a reject-nolog pair on the slot"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$OLD"
router_config "$OLD" reject-nolog
echo 0 >"$T/state/last-verify"
run
assert_eq "exit 0" 0 "$rc"
assert_contains "router filters agree" "router filters 17/18 agree" "$T/out"
assert_absent "no filter line typed" "ethernet filter 17" "$T/ssh-input.log"

echo "== 21. A reject-log pair keeps reject-log on rotation"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
dhcp 192.168.1.68 "$NEW"
printf '%s' "$NEW" >"$T/state/pending"
run
assert_eq "exit 0" 0 "$rc"
assert_eq "saved config keeps reject-log" "ethernet filter 17 reject-log $NEW *" "$(saved_17)"

echo "== 22. Hourly restore of a drifted reject pair writes reject"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$OLD"
router_config "2a:00:00:00:00:01" reject
echo 0 >"$T/state/last-verify"
run
assert_eq "exit 0" 0 "$rc"
assert_eq "saved config back on the slot as reject" "ethernet filter 17 reject $OLD *" "$(saved_17)"
assert_absent "reject-log never typed" "reject-log" "$T/ssh-input.log"

echo "== 23. Mixed actions on 17/18: refused, nothing typed"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
dhcp 192.168.1.68 "$NEW"
printf '%s' "$NEW" >"$T/state/pending"
sed -i 's/^ethernet filter 18 reject-log /ethernet filter 18 reject /' "$T/router-running" "$T/router-saved"
run
assert_eq "exit 1" 1 "$rc"
assert_absent "no filter line typed" "ethernet filter 17" "$T/ssh-input.log"
assert_eq "router untouched" "ethernet filter 17 reject-log $OLD *" "$(saved_17)"

echo "== 24. Mixed actions found by the hourly check: refused, nothing typed"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$OLD"
sed -i 's/^ethernet filter 17 reject-log /ethernet filter 17 reject /' "$T/router-running" "$T/router-saved"
echo 0 >"$T/state/last-verify"
run
assert_eq "exit 1" 1 "$rc"
assert_no_file "no ssh" "$T/ssh-calls.log"

echo "== 25. Two different MACs on 17/18 (same action): refused"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
dhcp 192.168.1.68 "$NEW"
printf '%s' "$NEW" >"$T/state/pending"
sed -i 's/^ethernet filter 18 reject-log \*:\*:\*:\*:\*:\*  *[0-9a-f:]* /ethernet filter 18 reject-log *:*:*:*:*:* 2a:00:00:00:00:09 /' "$T/router-running" "$T/router-saved"
run
assert_eq "exit 1" 1 "$rc"
assert_absent "no filter line typed" "ethernet filter 17" "$T/ssh-input.log"

echo "== 26. Slot read fails: mailed only on the 3rd run in a row; a good run resets the count"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$OLD"
mv "$FIX/ssm/_home-monitor_mac-blocks_ann_slot" "$T/slot.bak"
run
assert_eq "1st run: exit 1" 1 "$rc"
assert_contains "names the slot read" "を読めませんでした" "$T/out"
assert_contains "AWS CLI retries in standard mode" "AWS_RETRY_MODE" "$SCRIPT"
run
assert_no_file "2nd run: not mailed" "$T/sns.log"
mv "$T/slot.bak" "$FIX/ssm/_home-monitor_mac-blocks_ann_slot"
run
assert_eq "recovered run: exit 0" 0 "$rc"
assert_eq "streak cleared" "" "$(cat "$T/state/transient-streak" 2>/dev/null)"
mv "$FIX/ssm/_home-monitor_mac-blocks_ann_slot" "$T/slot.bak"
run; run
assert_no_file "two more failures after a good run: still not mailed" "$T/sns.log"
run
assert_eq "3rd failure in a row: exit 1" 1 "$rc"
assert_eq "3rd failure in a row: one failure mail" 1 "$(grep -c failed "$T/sns.log")"
assert_contains "mail names the slot read" "を読めませんでした" "$T/sns-body.log"

echo "== 27. Nobody answers, then the rescan does: a normal pass"
reset_fixture
rm -f "$FIX/mdns/"*
mkdir -p "$FIX/mdns-after-sleep"
printf '%s' "d1e4d961-adad-4961-a725-d4aaa3b2b68f" >"$FIX/mdns-after-sleep/192.168.1.61.psi"
printf '%s' "$PI_SHARED" >"$FIX/mdns-after-sleep/192.168.1.61.pi"
printf '%s' AudioAccessory5,1 >"$FIX/mdns-after-sleep/192.168.1.61.model"
printf '%s' "$PSI_ANN" >"$FIX/mdns-after-sleep/192.168.1.68.psi"
printf '%s' "$PI_SHARED" >"$FIX/mdns-after-sleep/192.168.1.68.pi"
printf '%s' Mac15,12 >"$FIX/mdns-after-sleep/192.168.1.68.model"
printf '%s' "$OLD" >"$FIX/neigh/192.168.1.68"
run
assert_eq "exit 0" 0 "$rc"
assert_contains "scanned again" "scanning again" "$T/out"
assert_contains "found the Mac on the rescan" "unchanged" "$T/out"
assert_no_file "no mail" "$T/sns.log"

echo "== 28. Mac unseen for days: the mail text does not change by the hour"
reset_fixture
echo $(( $(date +%s) - 90000 )) >"$T/state/last-seen"
run
assert_eq "exit 0" 0 "$rc"
assert_eq "first unseen mail" 1 "$(grep -c "not seen" "$T/sns.log")"
assert_absent "no hour count in the text" "時間見ていません" "$T/sns-body.log"
assert_contains "names when it was last seen" "最後の確認は $(date -d "@$(cat "$T/state/last-seen")" '+%Y-%m-%d %H:%M')" "$T/sns-body.log"
run FAKE_NOW_OFFSET=3600
assert_eq "an hour later: not mailed again" 1 "$(grep -c "not seen" "$T/sns.log")"
run FAKE_NOW_OFFSET=518400
assert_eq "six days later: still one mail" 1 "$(grep -c "not seen" "$T/sns.log")"
run FAKE_NOW_OFFSET=604900
assert_eq "after UNSEEN_REPEAT_SECS: mailed again" 2 "$(grep -c "not seen" "$T/sns.log")"

echo "== 29. Same psi, new pi and new MAC: followed on the second run"
reset_fixture
# the host answers in lower case, the configured value is upper case
host 192.168.1.68 "${PSI_ANN,,}" Mac15,12 "$NEW" 11111111-2222-4333-8444-555555555555
dhcp 192.168.1.68 "$NEW"
run
assert_eq "1st run: slot unchanged" "$OLD" "$(slot)"
run
assert_eq "exit 0" 0 "$rc"
assert_eq "filter 17 has the new MAC" "ethernet filter 17 reject-log $NEW *" "$(saved_17)"
assert_eq "slot holds the new MAC" "$NEW" "$(slot)"
assert_contains "mail says the old MAC left the filters" "旧 MAC: $OLD（フィルタ 17/18 から外れました）" "$T/sns-body.log"

echo "== 30. A lower-case configured psi matches an upper-case answer"
reset_fixture
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$OLD"
run TRACKER_PSI="${PSI_ANN,,}"
assert_eq "exit 0" 0 "$rc"
assert_contains "found the Mac" "unchanged: 192.168.1.68 has $OLD" "$T/out"

echo "== 31. A host with ann's former pi and another psi is not the Mac"
reset_fixture
host 192.168.1.68 "$PSI_OTHER" Mac17,5 "$NEW" "$PI_SHARED"
# already seen once and present in the DHCP table, so only the psi itself
# stands between this MAC and the router
dhcp 192.168.1.68 "$NEW"
printf '%s' "$NEW" >"$T/state/pending"
run
assert_eq "exit 0" 0 "$rc"
assert_no_file "no ssh" "$T/ssh-calls.log"
assert_eq "slot unchanged" "$OLD" "$(slot)"
assert_eq "router untouched" "ethernet filter 17 reject-log $OLD *" "$(saved_17)"

for bad_psi in "" "not-a-uuid-s3cr3t" "${PSI_ANN}0"; do
  echo "== 32. TRACKER_PSI '$bad_psi' is not a UUID: one mail, nothing else is contacted"
  reset_fixture
  host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
  dhcp 192.168.1.68 "$NEW"
  printf '%s' "$NEW" >"$T/state/pending"
  run TRACKER_PSI="$bad_psi"
  assert_eq "exit 1" 1 "$rc"
  assert_eq "one failure mail" 1 "$(grep -c failed "$T/sns.log" 2>/dev/null)"
  assert_contains "mail names the setting" "TRACKER_PSI" "$T/sns-body.log"
  assert_no_file "no mDNS query" "$T/dig.log"
  assert_no_file "no ssh" "$T/ssh-calls.log"
  assert_absent "no SSM call" "aws ssm" "$T/aws.log"
  if [[ -n "$bad_psi" ]]; then
    assert_absent "value not in the log" "$bad_psi" "$T/out"
    assert_absent "value not in the mail" "$bad_psi" "$T/sns-body.log"
  fi
  run TRACKER_PSI="$bad_psi"
  assert_eq "the same failure is not mailed again" 1 "$(grep -c failed "$T/sns.log" 2>/dev/null)"
done

echo "== 33. The configured psi stays out of the log, the mails and argv"
reset_fixture
echo $(( $(date +%s) - 90000 )) >"$T/state/last-seen"
run
assert_eq "absence mail went out" 1 "$(grep -c "not seen" "$T/sns.log")"
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$NEW"
host 192.168.1.69 "$PSI_ANN" Mac15,12 "$OLD"
run
assert_eq "impersonation mail went out" 1 "$(grep -c failed "$T/sns.log")"
assert_absent "not in the log" "$PSI_ANN" "$T/out"
assert_absent "not in a mail" "$PSI_ANN" "$T/sns-body.log"
assert_absent "not in awk's arguments" "$PSI_ANN" "$T/awk.log"

echo "== 34. The recipe delivers psi.env and never damages the one in place"
reset_fixture
PSI_FIXTURE=$FIX/ssm/_mac-block-tracker_psi
printf '%s' "$PSI_ANN" >"$PSI_FIXTURE"
apply_recipe
assert_eq "new file: exit 0" 0 "$rc"
assert_eq "new file: holds the psi" "TRACKER_PSI=$PSI_ANN" "$(cat "$T/etc/psi.env" 2>/dev/null)"
assert_eq "new file: mode 0640" 640 "$(stat -c %a "$T/etc/psi.env" 2>/dev/null)"
assert_contains "new file: owned by root, readable by the tracker's group" \
  "sudo install -m 0640 -o root -g mac-block-tracker " "$T/sudo.log"
apply_recipe
assert_contains "same value: nothing to do" "gate satisfied" "$T/out"
assert_absent "same value: no warning" "$PSI_WARNING" "$T/out"
printf '%s' "$PSI_OTHER" >"$PSI_FIXTURE"
apply_recipe
assert_eq "changed in SSM: updated" "TRACKER_PSI=$PSI_OTHER" "$(cat "$T/etc/psi.env")"
mv "$PSI_FIXTURE" "$T/psi.bak"
apply_recipe
assert_eq "no grant: exit 0" 0 "$rc"
assert_contains "no grant, file in place: gate satisfied" "gate satisfied" "$T/out"
assert_eq "no grant: file unchanged" "TRACKER_PSI=$PSI_OTHER" "$(cat "$T/etc/psi.env")"
assert_contains "no grant: warns that the file was not updated" "$PSI_WARNING" "$T/out"
printf 'not-a-uuid-s3cr3t' >"$PSI_FIXTURE"
apply_recipe
assert_eq "malformed in SSM: the apply fails" 1 "$rc"
assert_eq "malformed in SSM: file unchanged" "TRACKER_PSI=$PSI_OTHER" "$(cat "$T/etc/psi.env")"
assert_absent "value not in sudo's arguments" "$PSI_ANN" "$T/sudo.log"
reset_fixture
apply_recipe
assert_eq "no grant, no file: exit 0" 0 "$rc"
assert_eq "no grant, no file: nothing written" "" "$(ls -A "$T/etc")"

echo "== 35. The blocked MAC answers with another psi: one mail, on the second run"
reset_fixture
host 192.168.1.68 "$PSI_OTHER" Mac15,12 "$OLD"
run
assert_eq "1st run: exit 0" 0 "$rc"
assert_no_file "1st run: no mail" "$T/sns.log"
run
assert_eq "2nd run: one mail" 1 "$(mails "$SUBJ_CHANGED")"
assert_contains "mail has the new psi" "$PSI_OTHER" "$T/sns-body.log"
assert_contains "mail has the address and the model" "192.168.1.68、機種 Mac15,12" "$T/sns-body.log"
assert_eq "the check of the Mac comes before the command" "確かめてから|put-parameter --name /mac-block-tracker/psi" \
  "$(grep -oF -e "確かめてから" -e "put-parameter --name /mac-block-tracker/psi" "$T/sns-body.log" | paste -sd'|')"
assert_absent "the new psi is not in the log" "$PSI_OTHER" "$T/out"
run
assert_eq "3rd run: not mailed again" 1 "$(mails "$SUBJ_CHANGED")"
host 192.168.1.68 "EEEEEEEE-0000-4000-8000-000000000000" Mac15,12 "$OLD"
run
assert_eq "yet another psi within a day: not mailed again" 1 "$(mails "$SUBJ_CHANGED")"
assert_eq "no other mail" 1 "$(wc -l <"$T/sns.log")"
assert_no_file "no ssh" "$T/ssh-calls.log"
assert_eq "slot unchanged" "$OLD" "$(slot)"
run FAKE_NOW_OFFSET=90000
assert_eq "a day later: mailed again" 2 "$(mails "$SUBJ_CHANGED")"

echo "== 36. Another psi, ann's psi, another psi: no mail"
reset_fixture
host 192.168.1.68 "$PSI_OTHER" Mac15,12 "$OLD"
run
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$OLD"
run
host 192.168.1.68 "$PSI_OTHER" Mac15,12 "$OLD"
run
assert_no_file "no mail" "$T/sns.log"

echo "== 37. Another psi, off the LAN, another psi: no mail"
reset_fixture
host 192.168.1.68 "$PSI_OTHER" Mac15,12 "$OLD"
run
mv "$FIX/mdns/192.168.1.68.psi" "$T/psi.bak"
neigh 192.168.1.68 "$OLD" FAILED
run
mv "$T/psi.bak" "$FIX/mdns/192.168.1.68.psi"
neigh 192.168.1.68 "$OLD" REACHABLE
run
assert_no_file "no mail" "$T/sns.log"

echo "== 38. An unrelated host with another psi is not ann's Mac"
reset_fixture
host 192.168.1.69 "$PSI_OTHER" Mac17,5 "2a:77:77:77:77:77"
run; run
assert_contains "ann's Mac counts as absent" "not on the network" "$T/out"
assert_no_file "no mail" "$T/sns.log"

for state in STALE DELAY; do
  echo "== 39. The blocked MAC is $state in the neighbour table and silent for a day: 'on the LAN' mail"
  reset_fixture
  echo $(( $(date +%s) - 90000 )) >"$T/state/last-seen"
  neigh 192.168.1.68 "$OLD" "$state"
  run
  assert_eq "exit 0" 0 "$rc"
  assert_no_file "just appeared: no mail yet" "$T/sns.log"
  run FAKE_NOW_OFFSET=90000
  assert_eq "a day later: one mail" 1 "$(mails "$SUBJ_SILENT")"
  assert_contains "says it is on the LAN" "LAN にいます" "$T/sns-body.log"
  assert_eq "no absence mail" 0 "$(mails "$SUBJ_ABSENT")"
done

for state in FAILED INCOMPLETE; do
  echo "== 40. The blocked MAC is $state in the neighbour table: absence mail"
  reset_fixture
  echo $(( $(date +%s) - 90000 )) >"$T/state/last-seen"
  neigh 192.168.1.68 "$OLD" "$state"
  run
  assert_eq "one absence mail" 1 "$(mails "$SUBJ_ABSENT")"
  assert_absent "does not say it is on the LAN" "LAN にいます" "$T/sns-body.log"
done

echo "== 41. A leftover neighbour entry outside the scanned pools does not count as on the LAN"
reset_fixture
echo $(( $(date +%s) - 90000 )) >"$T/state/last-seen"
neigh 192.168.1.200 "$OLD" STALE
run
assert_eq "one absence mail" 1 "$(mails "$SUBJ_ABSENT")"

echo "== 42. The Mac is here under a new MAC and does not answer AirPlay: the mail does not reassure"
reset_fixture
echo $(( $(date +%s) - 90000 )) >"$T/state/last-seen"
neigh 192.168.1.68 "$NEW" REACHABLE
run
assert_eq "one absence mail" 1 "$(mails "$SUBJ_ABSENT")"
assert_contains "says following has stopped" "追従は止まっています" "$T/sns-body.log"
assert_contains "says the Mac may be outside the block" "遮断の外にいる可能性" "$T/sns-body.log"
assert_contains "names the address to compare" "$OLD と違えば" "$T/sns-body.log"
assert_absent "never says it is fine" "問題ありません" "$T/sns-body.log"

for bad in "odd-psi-x9" ""; do
  echo "== 43. The blocked MAC answers with the psi '$bad': one mail without the value"
  reset_fixture
  host 192.168.1.68 "$bad" "Mac<odd-model>" "$OLD"
  run
  assert_no_file "1st run: no mail" "$T/sns.log"
  run
  assert_eq "2nd run: one mail" 1 "$(mails "$SUBJ_UNREADABLE")"
  assert_eq "no 'another psi' mail" 0 "$(mails "$SUBJ_CHANGED")"
  # the script upper-cases what it reads, so look for both forms
  for v in odd-psi-x9 ODD-PSI-X9 odd-model; do
    assert_absent "$v not in the mail" "$v" "$T/sns-body.log"
    assert_absent "$v not in the log" "$v" "$T/out"
  done
done

echo "== 44. On and off the LAN in turn, 12 times: at most one mail per state"
reset_fixture
echo $(( $(date +%s) - 90000 )) >"$T/state/last-seen"
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
  if ((i % 2)); then neigh 192.168.1.68 "$OLD" STALE; else neigh 192.168.1.68 "$OLD" FAILED; fi
  run FAKE_NOW_OFFSET=$((i * 300))
done
assert_eq "one absence mail" 1 "$(mails "$SUBJ_ABSENT")"
assert_eq "no 'on the LAN' mail" 0 "$(mails "$SUBJ_SILENT")"

echo "== 45. Leaving the LAN, or ann's psi, restarts the silent day"
for between in left answered; do
  reset_fixture
  neigh 192.168.1.68 "$OLD" STALE
  run
  if [[ "$between" == left ]]; then neigh 192.168.1.68 "$OLD" FAILED; else host 192.168.1.68 "$PSI_ANN" Mac15,12 "$OLD"; fi
  run FAKE_NOW_OFFSET=43200
  mv "$FIX/mdns/192.168.1.68.psi" "$T/psi.bak" 2>/dev/null
  neigh 192.168.1.68 "$OLD" STALE
  run FAKE_NOW_OFFSET=90000
  assert_eq "$between at noon: no 'on the LAN' mail yet" 0 "$(mails "$SUBJ_SILENT")"
done

echo "== 46. A second absence is mailed although the week is not over"
reset_fixture
echo $(( $(date +%s) - 90000 )) >"$T/state/last-seen"
run
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$OLD"
run
mv "$FIX/mdns/192.168.1.68.psi" "$T/psi.bak"
neigh 192.168.1.68 "$OLD" FAILED
run FAKE_NOW_OFFSET=90000
assert_eq "two absence mails" 2 "$(mails "$SUBJ_ABSENT")"

echo "== 47. The slot holds a hardware MAC that answers with ann's psi: nothing has changed"
reset_fixture
printf '%s' "58:d3:49:35:21:7e" >"$FIX/ssm/_home-monitor_mac-blocks_ann_slot"
host 192.168.1.68 "$PSI_ANN" Mac15,12 "58:d3:49:35:21:7e"
run; run
assert_contains "logs the hardware MAC" "hardware MAC" "$T/out"
assert_no_file "no mail" "$T/sns.log"

echo "== 48. Absence mail: none in DRY_RUN, and one that SNS refused goes out on the next run"
reset_fixture
echo $(( $(date +%s) - 90000 )) >"$T/state/last-seen"
run DRY_RUN=1
assert_no_file "DRY_RUN: no mail" "$T/sns.log"
run SNS_DOWN=1
assert_eq "SNS down: exit 0" 0 "$rc"
run
assert_eq "SNS back: one mail" 1 "$(mails "$SUBJ_ABSENT")"

echo "== 49. Another psi and silence in turn: mailed at the second odd answer, then once a day"
reset_fixture
for i in 0 1 2 3 4; do
  if ((i % 2)); then
    mv "$FIX/mdns/192.168.1.68.psi" "$T/psi.bak"
    neigh 192.168.1.68 "$OLD" STALE
  else
    host 192.168.1.68 "$PSI_OTHER" Mac15,12 "$OLD"
  fi
  run FAKE_NOW_OFFSET=$((i * 7200))
  ((i == 1)) && assert_no_file "one odd answer and silence: no mail" "$T/sns.log"
  ((i == 2)) && assert_eq "second odd answer: one mail" 1 "$(mails "$SUBJ_CHANGED")"
done
assert_eq "third odd answer on the same day: still one mail" 1 "$(wc -l <"$T/sns.log")"

echo "== 50. Only a hardware MAC answers with ann's psi for a day: the mail says so"
reset_fixture
HW=58:d3:49:35:21:7e
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$HW"
run
assert_no_file "just started: no mail" "$T/sns.log"
assert_absent "the log does not call the Mac absent" "not on the network" "$T/out"
run FAKE_NOW_OFFSET=90000
assert_eq "a day later: one mail" 1 "$(mails "$SUBJ_REFUSED")"
assert_eq "no other mail" 1 "$(wc -l <"$T/sns.log")"
assert_contains "names the address and the MAC" "192.168.1.68 から返っていますが、その端末の MAC（$HW）" "$T/sns-body.log"
assert_absent "does not offer a slot update" "put-parameter" "$T/sns-body.log"
assert_absent "the psi is not in the mail" "$PSI_ANN" "$T/sns-body.log"
assert_no_file "no ssh" "$T/ssh-calls.log"
assert_eq "slot unchanged" "$OLD" "$(slot)"
run FAKE_NOW_OFFSET=518400
assert_eq "within the week: not mailed again" 1 "$(mails "$SUBJ_REFUSED")"
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$OLD"
run FAKE_NOW_OFFSET=518700
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$HW"
run FAKE_NOW_OFFSET=608400
assert_eq "a day after the Mac was seen again: a second mail" 2 "$(mails "$SUBJ_REFUSED")"

echo "== 51. ann's psi answers but the MAC cannot be read for a day: the mail does not blame a hardware MAC"
reset_fixture
echo $(( $(date +%s) - 90000 )) >"$T/state/last-seen"
host 192.168.1.68 "$PSI_ANN" Mac15,12
run
assert_eq "one mail" 1 "$(mails "$SUBJ_REFUSED")"
assert_eq "no other mail" 1 "$(wc -l <"$T/sns.log")"
assert_contains "says how to look it up" "ip neigh show 192.168.1.68" "$T/sns-body.log"
assert_absent "no hardware MAC claim" "ハードウェア MAC" "$T/sns-body.log"
assert_absent "the log does not call the Mac absent" "not on the network" "$T/out"

echo "== 52. Another psi, ann's psi from a sleep proxy, another psi: no mail"
reset_fixture
host 192.168.1.68 "$PSI_OTHER" Mac15,12 "$OLD"
run
host 192.168.1.68 "$PSI_ANN" Mac15,12 "$HW"
run
host 192.168.1.68 "$PSI_OTHER" Mac15,12 "$OLD"
run
assert_no_file "no mail" "$T/sns.log"

echo
echo "passed=$pass failed=$fail"
((fail == 0))
