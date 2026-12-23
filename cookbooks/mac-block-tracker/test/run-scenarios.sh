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
# same for default.rb (its directory must also hold uninstall.rb and files/).
# Scenarios 34 and 53 to 60 run the recipes with every path moved into the
# tmpdir.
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
[[ -n "${AWSCLI_ON_PATH:-}" ]] || { echo "aws: not found" >&2; exit 127; }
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
# Only the recipes use the ones below. sudo runs the command as the caller,
# without changing the owner, and refuses a path outside the tmpdir.
cat >"$BIN/hostname" <<'EOF'
#!/bin/bash
printf '%s\n' "$FAKE_HOSTNAME"
EOF

cat >"$BIN/sudo" <<'EOF'
#!/bin/bash
echo "sudo $*" >>"$T/sudo.log"
[[ "$1" == -n ]] && shift
cmd=$1; shift
args=()
while (($#)); do
  if [[ "$cmd" == install && "$1" =~ ^-[og]$ ]]; then shift 2; continue; fi
  if [[ "$cmd" != useradd && "$1" == /* && "$1" != "$T"/* ]]; then echo "sudo stand-in: $1 is outside the tmpdir" >&2; exit 99; fi
  args+=("$1"); shift
done
exec "$cmd" "${args[@]}"
EOF

# The service's ActiveState is the next line of $FIX/active-state (the last one
# repeats); without the file it is inactive, with an empty one it is unreadable.
cat >"$BIN/systemctl" <<'EOF'
#!/bin/bash
echo "systemctl $*" >>"$T/systemctl.log"
[[ "$1" == show ]] || exit 0
f=$FIX/active-state
[[ -f "$f" ]] || { echo inactive; exit 0; }
[[ -s "$f" ]] || { echo "Failed to connect to bus" >&2; exit 1; }
head -n 1 "$f"
(($(wc -l <"$f") > 1)) && sed -i 1d "$f"
exit 0
EOF

for c in id useradd userdel; do
  cat >"$BIN/$c" <<'EOF'
#!/bin/bash
case "$(basename "$0")" in
  id) [[ -f "$T/tracker-user" ]] ;;
  useradd) touch "$T/tracker-user" ;;
  userdel) rm "$T/tracker-user" ;;
esac
EOF
done
chmod +x "$BIN"/*

# The recipes with mitamae's methods replaced. Every path a recipe names is
# moved into $T/root, guards and commands run at once and in order, and the auth
# gate is the real one, taken from cookbooks/functions. The last lines name the
# outcome each gate recorded.
cat >"$T/recipe.rb" <<'EOF'
require "fileutils"
require "json"
require "logger"
module MItamae; def self.logger; @logger ||= Logger.new($stdout); end; end
RECIPE = File.expand_path(ARGV.fetch(0))
ROOT = "#{ENV.fetch("T")}/root"
def moved(text) = text.gsub(%r{(?<![\w/.*])/(?=(etc|home|usr/local/libexec|var/lib)/)}) { "#{ROOT}/" }
class << Dir
  alias_method :real_glob, :glob
  def glob(pattern) = real_glob(moved(pattern)).map { |f| f.delete_prefix(ROOT) }
end

Result = Struct.new(:stdout, :exit_status)
def run_command(cmd, error: true)
  out = IO.popen(["/bin/sh", "-c", moved(cmd)], err: [:child, :out], &:read)
  raise "failed: #{out}" if error && !$?.success?
  Result.new(out, $?.exitstatus)
end
def node = { setup: { root: "/home/op/.setup_test", user: "u", group: "g" } }

class Resource < BasicObject
  def initialize(&block) = (@attrs = {}; instance_eval(&block) if block)
  def method_missing(name, *args) = args.empty? ? @attrs[name] : @attrs[name] = args.first
  def respond_to_missing?(*) = true
  def node = ::Object.new.send(:node)
end
def install_package(*, &_b) = nil
def directory(path, &_b) = FileUtils.mkdir_p(moved(path))
def remote_file(path, &block)
  r = Resource.new(&block)
  FileUtils.install("#{File.dirname(RECIPE)}/#{r.source}", moved(path), mode: r.mode.to_i(8))
end
def execute(name, &block)
  r = Resource.new(&block)
  return if r.only_if && run_command(r.only_if, error: false).exit_status != 0
  return if r.not_if && run_command(r.not_if, error: false).exit_status == 0
  puts "execute #{name}"
  print run_command(r.command).stdout
end
def systemd_unit(name, &block)
  FileUtils.mkdir_p("#{ROOT}/etc/systemd/system")
  FileUtils.cp(moved(Resource.new(&block).staging_path), "#{ROOT}/etc/systemd/system/#{name}")
end
def include_cookbook(name) = name == "awscli::linux" ? ENV["AWSCLI_ON_PATH"] = "1" : raise("unexpected cookbook #{name}")
def include_recipe(name) = load("#{File.dirname(RECIPE)}/#{name}.rb")

functions = File.read(ENV.fetch("FUNCTIONS"), encoding: "UTF-8")
%w[record_gate_event require_external_auth].each { |m| eval(functions[/^  def #{m}\(.*?^  end$/m]) }
at_exit { ($gate_events || []).each { |e| puts "gate #{e[:reason]}: #{e[:tool]}" } }
load RECIPE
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
  rm -rf "$T/fix" "$T"/*.log "$T/state" "$T/run" "$T/tmp" "$T/root" "$T/tracker-user" "$T"/router-*
  FIX=$T/fix
  mkdir -p "$FIX/mdns" "$FIX/neigh" "$FIX/neigh-state" "$FIX/ssm" "$T/state" "$T/run" "$T/tmp" "$T/root"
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

dhcp() { printf '  %d:      %s:  %s%s\n' "$RANDOM" "$1" "$2" "${3:+, $3}" >>"$FIX/dhcp-summary"; }

run() { # env assignments...
  env PATH="$BIN:$PATH" T="$T" FIX="$FIX" AWSCLI_ON_PATH=1 TRACKER_PSI="$PSI_ANN" ROUTER_PW="$PW" \
    SCAN_PREFIX=192.168.1 SCAN_RANGES="60-70" SCAN_PARALLEL=4 \
    STATE_DIR="$T/state" RUNTIME_DIRECTORY="$T/run" TMPDIR="$T/tmp" KNOWN_HOSTS="$T/known_hosts" \
    RTX_STEP_TIMEOUT=5 RTX_SAVE_TIMEOUT=5 RTX_READ_WAIT="${READ_WAIT-0.05}" \
    "$@" bash "$SCRIPT" >"$T/out" 2>&1
  rc=$?
}

ETC=$T/root/etc/mac-block-tracker
FUNCTIONS=$HERE/../../functions/default.rb
PSI_GATE="/mac-block-tracker/psi "
KEY_GATE="/mac-block-tracker/access-key-id and "
apply_recipe() { # [hostname]: what one converge of that machine does
  env PATH="$BIN:$PATH" T="$T" FIX="$FIX" TMPDIR="$T/tmp" FUNCTIONS="$FUNCTIONS" FAKE_HOSTNAME="${1-housekeeping}" \
    ruby -W0 "$T/recipe.rb" "$RECIPE" >"$T/out" 2>&1 </dev/null
  rc=$?
}
ssm() { # parameter below /mac-block-tracker/ [value]; without a value it becomes unreadable
  local f="$FIX/ssm/_mac-block-tracker_$1"
  if (($# == 2)); then printf '%s' "$2" >"$f"; else mv "$f" "$T/tmp/"; fi
}
KEY_ID=AKIAEXAMPLE00000001 KEY_SECRET='abc/DEF+example1='
all_secrets() { ssm psi "$PSI_ANN"; ssm access-key-id "$KEY_ID"; ssm secret-access-key "$KEY_SECRET"; }
gate() { grep -F "AWS SSM access for $1" "$T/out" | sed -n 's/^gate \([a-z_]*\): .*/\1/p'; } # its recorded outcome
# what the tracker has on the machine; relative paths, as $T has its name too
left_over() { (cd "$T/root" && find . -path '*mac-block-tracker*' -prune -print) | sort; [[ ! -f "$T/tracker-user" ]] || echo user; }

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
READ_WAIT="" run # the script's own default wait, as on the host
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
all_secrets
apply_recipe
assert_eq "new file: exit 0" 0 "$rc"
assert_eq "new file: holds the psi" "TRACKER_PSI=$PSI_ANN" "$(cat "$ETC/psi.env" 2>/dev/null)"
assert_eq "new file: mode 0640" 640 "$(stat -c %a "$ETC/psi.env" 2>/dev/null)"
assert_eq "new file: owned by root, readable by the tracker's group" 1 \
  "$(grep -c "^sudo install -m 0640 -o root -g mac-block-tracker .*/psi.env$" "$T/sudo.log")"
apply_recipe
assert_eq "same value: satisfied" satisfied "$(gate "$PSI_GATE")"
assert_absent "same value: not written again" "execute generate" "$T/out"
ssm psi "$PSI_OTHER"
apply_recipe
assert_eq "changed in SSM: updated" "TRACKER_PSI=$PSI_OTHER" "$(cat "$ETC/psi.env")"
ssm psi
apply_recipe
assert_eq "SSM unreadable: exit 0" 0 "$rc"
assert_eq "SSM unreadable: file unchanged" "TRACKER_PSI=$PSI_OTHER" "$(cat "$ETC/psi.env")"
assert_eq "SSM unreadable: recorded as auth_unavailable" auth_unavailable "$(gate "$PSI_GATE")"
assert_eq "SSM unreadable: the key's gate is not affected" satisfied "$(gate "$KEY_GATE")"
for v in "not-a-uuid-s3cr3t" "$PSI_ANN"$'\n'"EXTRA=1"; do
  ssm psi "$v"
  apply_recipe
  assert_eq "malformed in SSM: the apply fails" 1 "$rc"
  assert_eq "malformed in SSM: file unchanged" "TRACKER_PSI=$PSI_OTHER" "$(cat "$ETC/psi.env")"
done
for f in sudo.log out; do
  for v in "$PSI_ANN" "$PSI_OTHER" s3cr3t "$KEY_ID" "$KEY_SECRET"; do assert_absent "$v not in $f" "$v" "$T/$f"; done
done
reset_fixture
apply_recipe
assert_eq "SSM unreadable, no file: exit 0" 0 "$rc"
assert_eq "SSM unreadable, no file: both gates say so" "auth_unavailable auth_unavailable" "$(gate "$PSI_GATE") $(gate "$KEY_GATE")"
assert_eq "SSM unreadable, no file: no file written" "" "$(find "$ETC" -name '*.env')"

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

echo "== 53. The recipe delivers aws.env and replaces a key that was created again"
reset_fixture
all_secrets
key_file() { printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s' "$1" "$2"; }
apply_recipe
assert_eq "new file: holds the key" "$(key_file "$KEY_ID" "$KEY_SECRET")" "$(cat "$ETC/aws.env" 2>/dev/null)"
assert_eq "new file: mode 0640" 640 "$(stat -c %a "$ETC/aws.env" 2>/dev/null)"
assert_contains "read with the fleet profile" "--profile pve-bootstrap-ssm" "$T/aws.log"
assert_eq "read with no other profile" 0 "$(grep -cv -- "--profile pve-bootstrap-ssm" "$T/aws.log")"
apply_recipe
assert_eq "same key: satisfied" satisfied "$(gate "$KEY_GATE")"
NEW_ID=AKIAEXAMPLE00000002 NEW_SECRET='xyz/DEF+example2='
ssm access-key-id "$NEW_ID"
ssm secret-access-key "$NEW_SECRET"
apply_recipe
assert_eq "new key: written" "$(key_file "$NEW_ID" "$NEW_SECRET")" "$(cat "$ETC/aws.env")"
ssm secret-access-key 'xyz/DEF+example3='
apply_recipe
assert_eq "only the secret differs: written" "$(key_file "$NEW_ID" 'xyz/DEF+example3=')" "$(cat "$ETC/aws.env")"
ssm access-key-id "$KEY_ID"
ssm secret-access-key
apply_recipe
assert_eq "half of the key unreadable: exit 0" 0 "$rc"
assert_eq "half of the key unreadable: file unchanged" "$(key_file "$NEW_ID" 'xyz/DEF+example3=')" "$(cat "$ETC/aws.env")"
assert_eq "half of the key unreadable: recorded as auth_unavailable" auth_unavailable "$(gate "$KEY_GATE")"
ssm secret-access-key "$KEY_SECRET"
ssm access-key-id 'AKIA"; EXTRA=1'
apply_recipe
assert_eq "malformed in SSM: the apply fails" 1 "$rc"
assert_eq "malformed in SSM: file unchanged" "$(key_file "$NEW_ID" 'xyz/DEF+example3=')" "$(cat "$ETC/aws.env")"
ssm access-key-id
: >"$ETC/aws.env"
apply_recipe
assert_eq "an empty file and no SSM: not taken as current" auth_unavailable "$(gate "$KEY_GATE")"

echo "== 54. On any other machine the recipe installs nothing and removes what was there"
reset_fixture
all_secrets
apply_recipe pro-dev
assert_eq "nothing there: exit 0" 0 "$rc"
assert_eq "nothing there: nothing installed" "" "$(left_over)"
assert_no_file "nothing there: SSM not read" "$T/aws.log"
assert_no_file "nothing there: nothing run as root" "$T/sudo.log"
apply_recipe
mkdir -p "$T/root/var/lib/mac-block-tracker" "$T/root/home/other/.setup_test/mac-block-tracker" "$T/root/var/lib/node_exporter/textfile"
touch "$T/root/var/lib/mac-block-tracker/lock" "$T/root/var/lib/node_exporter/textfile/"{mac-block-tracker,other}.prom "$T/root/etc/systemd/system/other.timer"
assert_eq "installed before: every place is in use" 9 "$(left_over | wc -l)"
rm -f "$T/sudo.log" "$T/systemctl.log"
apply_recipe pro-dev
assert_eq "installed before: exit 0" 0 "$rc"
assert_eq "installed before: nothing left" "" "$(left_over)"
assert_eq "other software's files stay" 2 "$(find "$T/root" -name 'other.*' | wc -l)"
assert_eq "the timer stops first, then the run is awaited, then the credentials go" "disable|show|credentials" \
  "$(grep -oE 'execute (stop|wait)|execute remove /etc/mac-block-tracker$' "$T/out" | sed -e 's/execute stop/disable/' -e 's/execute wait/show/' -e 's/execute remove.*/credentials/' | paste -sd'|')"
assert_contains "the timer is stopped and disabled" "systemctl disable --now mac-block-tracker.timer" "$T/systemctl.log"
apply_recipe pro-dev
assert_eq "again: exit 0" 0 "$rc"
assert_absent "again: nothing to do" "execute" "$T/out"

echo "== 55. Uninstall waits for a run in progress and never stops it"
reset_fixture
all_secrets
apply_recipe
printf '%s\n' activating activating deactivating inactive >"$FIX/active-state"
rm -f "$T/systemctl.log"
apply_recipe pro-dev
assert_eq "exit 0" 0 "$rc"
assert_eq "asked until the run was over" 4 "$(grep -c '^systemctl show' "$T/systemctl.log")"
assert_eq "nothing left" "" "$(left_over)"
assert_eq "no command stops the service" 0 "$(grep -cE 'systemctl (stop|kill|.*--now .*service)' "$T/systemctl.log")"

for state in activating ""; do
  echo "== 56. Uninstall with the run's state '${state:-unreadable}': the converge fails and removes nothing"
  reset_fixture
  all_secrets
  apply_recipe
  before=$(left_over)
  printf '%s' "$state" >"$FIX/active-state"
  apply_recipe pro-dev
  assert_eq "the converge fails" 1 "$rc"
  assert_eq "nothing removed" "$before" "$(left_over)"
  assert_eq "the credentials are in place for the run" 2 "$(find "$ETC" -name '*.env' | wc -l)"
  assert_contains "no new run starts" "systemctl disable --now mac-block-tracker.timer" "$T/systemctl.log"
  rm -f "$FIX/active-state"
  apply_recipe pro-dev
  assert_eq "the next converge finishes: exit 0" 0 "$rc"
  assert_eq "the next converge finishes: nothing left" "" "$(left_over)"
done

echo "== 57. A converge that stopped between two steps is finished by the next one"
for gone in "$ETC" "$T/root/etc/systemd/system/mac-block-tracker.timer" "$T/root/usr/local/libexec/mac-block-tracker" "$T/tracker-user"; do
  reset_fixture
  all_secrets
  apply_recipe
  rm -rf "$gone"
  apply_recipe pro-dev
  assert_eq "without $(basename "$gone"): nothing left" "0 " "$rc $(left_over)"
done

echo "== 58. No hostname: the recipe fails before it installs or removes anything"
reset_fixture
all_secrets
apply_recipe
before=$(left_over)
apply_recipe ""
assert_eq "the converge fails" 1 "$rc"
assert_eq "nothing removed" "$before" "$(left_over)"

echo "== 59. The holder gets an executable for each Exec line of the unit"
for key in ExecStart ExecStartPost; do
  exe=$(sed -n "s/^$key=+\{0,1\}//p" "$T/root/etc/systemd/system/mac-block-tracker.service")
  assert_eq "$key is installed and executable" yes "$([[ -n "$exe" && -x "$T/root$exe" ]] && echo yes)"
done
assert_eq "the textfile directory exists before the first run" yes "$([[ -d "$T/root/var/lib/node_exporter/textfile" ]] && echo yes)"

echo "== 60. success-metric.sh writes the time of the run for node_exporter"
reset_fixture
metric() { env PATH="$BIN:$PATH" TEXTFILE_DIR="$T/tmp" "$@" "$HERE/../files/success-metric.sh"; }
prom=$T/tmp/mac-block-tracker.prom
metric; rc=$?
assert_eq "exit 0" 0 "$rc"
assert_eq "readable by node_exporter" 644 "$(stat -c %a "$prom")"
first=$(sed -n 's/^mac_block_tracker_last_success_timestamp_seconds //p' "$prom")
assert_eq "holds the current time" yes "$([[ $(( $(date +%s) - first )) -le 60 ]] && echo yes)"
metric FAKE_NOW_OFFSET=300
second=$(sed -n 's/^mac_block_tracker_last_success_timestamp_seconds //p' "$prom")
assert_eq "a later run moves it" yes "$((( second - first >= 300 )) && echo yes)"
assert_eq "no temporary file left" 1 "$(find "$T/tmp" -type f | wc -l)"
metric TEXTFILE_DIR="$T/none" 2>/dev/null; rc=$?
assert_eq "no directory: fails, so the unit does" 1 "$rc"

echo
echo "passed=$pass failed=$fail"
((fail == 0))
