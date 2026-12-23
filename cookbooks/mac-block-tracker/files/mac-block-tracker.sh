#!/bin/bash
# mac-block-tracker — keep ann's Mac inside the rtx-hnd MAC block when macOS
# rotates its Private Wi-Fi Address.
#
# The block (home-monitor rtx-hnd.tf, block_mac) matches MAC addresses, and the
# Mac changes its MAC without any error on the router: the old filters simply
# stop matching. One pass of this script, run every 5 minutes by
# mac-block-tracker.timer:
#
#   1. ask every address in the DHCP pools for its AirPlay record over unicast
#      mDNS (dig -p 5353 @<ip>) and pick the host whose `psi` is ann's
#   2. read that host's MAC from the neighbour table; only a locally
#      administered (private) MAC is ever acted on
#   3. compare it with the SSM slot that home-monitor builds filters 17/18 from
#   4. when it differs on two consecutive runs: in one admin session, confirm
#      the ip/MAC pair in the router's DHCP table, confirm 17/18 currently are
#      a reject, reject-log or reject-nolog pair for a single MAC, rewrite
#      them with the action they already have, read them back and save;
#      then confirm the saved config over SFTP, store the MAC in the slot and
#      mail home-monitoring-alerts
#   5. when it is unchanged, once an hour read the saved config over SFTP and
#      put 17/18 back on the slot MAC if something else moved them
#
# Guard rails: at most MAX_MOVES_PER_DAY rewrites a day; when the psi does not
# answer, a host with the same model is only reported, never written; a pass
# that sees no AirPlay host at all fails instead of looking like "Mac away".
#
# Transient failures (the slot read, a scan with no AirPlay host after one
# rescan) fail the run but are mailed only once TRANSIENT_ALERT_RUNS runs in a
# row ended that way: each of the first four failure mails (2026-10-13 to
# 11-28) was a single run that the next run did not repeat. The AWS CLI
# retries its own calls (standard retry mode) before a run counts as failed.
#
# Secrets: the router key lives in the runtime directory for one run. The
# admin password is held in a shell variable and written to the ssh coprocess
# by the printf builtin, and only after the router has printed "Password:".
# The router host key is pinned (StrictHostKeyChecking=yes). Router output is
# never logged wholesale; failures name the step and show only filter lines.
#
# Usage: mac-block-tracker.sh            one pass
#        DRY_RUN=1 mac-block-tracker.sh  find and compare; no router, no SSM write, no mail
#        mac-block-tracker.sh --probe IP (internal) print "ip<TAB>pi<TAB>model<TAB>psi"
set -euo pipefail

TRACKER_MODEL="${TRACKER_MODEL:-Mac15,12}"
SLOT_PARAM="${SLOT_PARAM:-/home-monitor/mac-blocks/ann/slot}"
FILTER_SRC="${FILTER_SRC:-17}"
FILTER_DST="${FILTER_DST:-18}"
RTX_HOST="${RTX_HOST:-192.168.1.253}"
RTX_KEY_PARAM="${RTX_KEY_PARAM:-/rtx-routers/hnd/ssh/private_key}"
RTX_USER_PARAM="${RTX_USER_PARAM:-/rtx-routers/hnd/sftp/username}"
RTX_ADMIN_PARAM="${RTX_ADMIN_PARAM:-/rtx-routers/hnd/admin_password}"
RTX_SAVED_CONFIG="${RTX_SAVED_CONFIG:-/system/config0}"
RTX_STEP_TIMEOUT="${RTX_STEP_TIMEOUT:-20}"
RTX_READ_WAIT="${RTX_READ_WAIT:-0.5}" # how long one read waits for more output; the tests shorten it
RTX_SAVE_TIMEOUT="${RTX_SAVE_TIMEOUT:-60}"
KNOWN_HOSTS="${KNOWN_HOSTS:-/etc/mac-block-tracker/known_hosts}"
SCAN_PREFIX="${SCAN_PREFIX:-192.168.1}"
SCAN_RANGES="${SCAN_RANGES:-20-99 150-199}"
SCAN_PARALLEL="${SCAN_PARALLEL:-32}"
SNS_TOPIC_NAME="${SNS_TOPIC_NAME:-home-monitoring-alerts}"
STATE_DIR="${STATE_DIR:-/var/lib/mac-block-tracker}"
MAX_MOVES_PER_DAY="${MAX_MOVES_PER_DAY:-3}"
VERIFY_INTERVAL="${VERIFY_INTERVAL:-3600}"
UNSEEN_ALERT_SECS="${UNSEEN_ALERT_SECS:-86400}"
UNSEEN_REPEAT_SECS="${UNSEEN_REPEAT_SECS:-604800}"
IDENTITY_ALERT_RUNS="${IDENTITY_ALERT_RUNS:-2}"
IDENTITY_REPEAT_SECS="${IDENTITY_REPEAT_SECS:-86400}"
NOTIFY_REPEAT_SECS="${NOTIFY_REPEAT_SECS:-21600}"
TRANSIENT_ALERT_RUNS="${TRANSIENT_ALERT_RUNS:-3}"
RESCAN_DELAY="${RESCAN_DELAY:-30}"
DRY_RUN="${DRY_RUN:-0}"
export AWS_REGION="${AWS_REGION:-ap-northeast-1}"
export AWS_PAGER=""
export AWS_RETRY_MODE="${AWS_RETRY_MODE:-standard}"
export AWS_MAX_ATTEMPTS="${AWS_MAX_ATTEMPTS:-5}"
# The tracked Mac's AirPlay psi. It comes from /etc/mac-block-tracker/psi.env
# and is private: never log it, mail it or pass it as an argument (argv is
# world-readable in /proc). Exported so awk can read it from the environment.
export TRACKER_PSI="${TRACKER_PSI:-}"
TRACKER_PSI=${TRACKER_PSI^^}
PSI_PARAM="${PSI_PARAM:-/mac-block-tracker/psi}"

MAC_RE='^([0-9a-f]{2}:){5}[0-9a-f]{2}$'
UUID_RE='^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$'
USER_PROMPT='> ?$'
ADMIN_PROMPT='# ?$'
PASSWORD_PROMPT='[Pp]assword: ?$'

log() { printf 'mac-block-tracker: %s\n' "$*"; }

# --- mDNS ---------------------------------------------------------------------

# Print "ip<TAB>pi<TAB>model<TAB>psi" for a host that answers _airplay._tcp,
# nothing otherwise. Only the psi identifies a device: several Macs of one
# household return the same pi, and it changes (2026-10 to 2026-12).
# The PTR answer comes from the LAN, so it must look like an instance name
# before it is passed on, and goes to dig as -q, never as a bare argument dig
# could read as an option.
probe_one() {
  local ip=$1 inst txt pi model psi
  inst=$(dig +time=1 +tries=1 +short -p 5353 "@$ip" -q _airplay._tcp.local -t PTR 2>/dev/null \
    | grep -v '^;' | head -n 1) || true
  [[ "$inst" =~ ^[^-+@[:space:]][^[:space:]]*\._airplay\._tcp\.local\.$ ]] || return 0
  txt=$(dig +time=1 +tries=1 +short -p 5353 "@$ip" -q "$inst" -t TXT 2>/dev/null | grep -v '^;') || true
  pi=$(grep -o '"pi=[^"]*"' <<<"$txt" | head -n 1 | sed -e 's/^"pi=//' -e 's/"$//') || true
  model=$(grep -o '"model=[^"]*"' <<<"$txt" | head -n 1 | sed -e 's/^"model=//' -e 's/"$//') || true
  psi=$(grep -o '"psi=[^"]*"' <<<"$txt" | head -n 1 | sed -e 's/^"psi=//' -e 's/"$//') || true
  printf '%s\t%s\t%s\t%s\n' "$ip" "$pi" "$model" "${psi^^}"
}

if [[ "${1:-}" == "--probe" ]]; then
  probe_one "$2"
  exit 0
fi

[[ "$FILTER_SRC" =~ ^[0-9]+$ && "$FILTER_DST" =~ ^[0-9]+$ ]] || { log "FILTER_SRC/FILTER_DST must be numbers"; exit 2; }

scan_targets() {
  local range lo hi i
  for range in $SCAN_RANGES; do
    lo=${range%-*}
    hi=${range#*-}
    for ((i = lo; i <= hi; i++)); do
      printf '%s.%d\n' "$SCAN_PREFIX" "$i"
    done
  done
}

# --- helpers ------------------------------------------------------------------

lower() { tr '[:upper:]' '[:lower:]'; }
now() { date +%s; }

valid_mac() {
  [[ "$1" =~ $MAC_RE ]] || return 1
  # reject multicast/broadcast: least significant bit of the first octet
  (( (16#${1:0:2} & 1) == 0 ))
}

locally_administered() { (( (16#${1:0:2} & 2) != 0 )); }

mac_of() {
  ip neigh show "$1" 2>/dev/null \
    | awk '{for (i = 1; i < NF; i++) if ($i == "lladdr") { print $(i + 1); exit }}' \
    | lower
}

ssm_get() { aws ssm get-parameter --name "$1" --query Parameter.Value --output text; }
ssm_get_secret() { aws ssm get-parameter --name "$1" --with-decryption --query Parameter.Value --output text; }

notify() { # subject body
  local account
  account=$(aws sts get-caller-identity --query Account --output text) || return 1
  aws sns publish --topic-arn "arn:aws:sns:$AWS_REGION:$account:$SNS_TOPIC_NAME" \
    --subject "$1" --message "$2" >/dev/null
}

# Mail once per distinct message per NOTIFY_REPEAT_SECS. The record is written
# only after SNS accepted the message, so an SNS outage does not swallow it.
notify_once() { # key subject body
  local f="$STATE_DIR/notified-$1" sig osig ots
  sig=$(printf '%s\n%s' "$2" "$3" | sha256sum | cut -c1-16)
  if [[ -f "$f" ]] && read -r osig ots <"$f" \
    && [[ "$osig" == "$sig" ]] && (( $(now) - ots < NOTIFY_REPEAT_SECS )); then
    return 0
  fi
  notify "$2" "$3" || return 1
  printf '%s %s\n' "$sig" "$(now)" >"$f"
}

# Mail at most once per key per $2 seconds, whatever the text says. For the
# states of a Mac that cannot be followed: they alternate as it naps and wakes,
# and notify_once would mail at every change of text.
notify_every() { # key seconds subject body
  local f="$STATE_DIR/notified-$1"
  [[ "$DRY_RUN" != 1 ]] || return 0
  (( $(now) - $(read_num "$f") >= $2 )) || return 0
  if notify "$3" "$4"; then now >"$f"; else log "notify failed"; fi
}

# The number a state file holds; 0 when it is missing or not a number.
read_num() {
  local n
  n=$(cat "$1" 2>/dev/null) || true
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  printf '%s' "$n"
}

HANDLED=0
fail() {
  log "FAIL: $1"
  HANDLED=1
  if [[ "$DRY_RUN" != 1 ]]; then
    notify_once failure "mac-block-tracker: failed" "mac-block-tracker が失敗しました（ann の Mac の遮断が今の MAC に追従していない可能性があります）。

$1

ログ: housekeeping で journalctl -u mac-block-tracker.service" || log "notify failed"
  fi
  exit 1
}

# A failure that usually clears by itself (an AWS API or LAN blip). The run
# still exits 1, so the unit shows failed in the journal, but the mail waits
# until TRANSIENT_ALERT_RUNS runs in a row have failed this way. The mailed
# text carries no run count, so notify_once still holds repeats to one per
# NOTIFY_REPEAT_SECS while the failure lasts.
fail_transient() {
  local f="$STATE_DIR/transient-streak" n
  n=$(cat "$f" 2>/dev/null || echo 0)
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  n=$((n + 1))
  printf '%s\n' "$n" >"$f"
  if ((n < TRANSIENT_ALERT_RUNS)); then
    log "FAIL (run $n of $TRANSIENT_ALERT_RUNS in a row; not mailed yet): $1"
    HANDLED=1
    exit 1
  fi
  fail "$1（$TRANSIENT_ALERT_RUNS 回以上連続）"
}

WORK=""
OWN_WORK=0
on_exit() {
  local rc=$?
  [[ -n "$WORK" && -f "$WORK/rtx-key" ]] && rm -f "$WORK/rtx-key"
  ((OWN_WORK == 1)) && rm -rf "$WORK"
  if ((rc != 0 && HANDLED == 0)) && [[ "$DRY_RUN" != 1 ]]; then
    notify_once failure "mac-block-tracker: failed" "mac-block-tracker が想定外の終了をしました（exit $rc）。ログ: housekeeping で journalctl -u mac-block-tracker.service" || true
  fi
  return "$rc"
}
trap on_exit EXIT

# --- router -------------------------------------------------------------------

RTX_USER=""
# Fetch the router user and key into the private work directory. Called in the
# main shell so the EXIT trap sees the key file.
ensure_rtx_access() {
  [[ -n "$RTX_USER" ]] && return 0
  RTX_USER=$(ssm_get_secret "$RTX_USER_PARAM") || return 1
  [[ "$RTX_USER" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || { log "unexpected router user name"; return 1; }
  ( umask 077 && ssm_get_secret "$RTX_KEY_PARAM" >"$WORK/rtx-key" ) || return 1
}

SSH_OPTS=(-i "" -o BatchMode=yes -o ConnectTimeout=10
  -o StrictHostKeyChecking=yes -o GlobalKnownHostsFile=/dev/null
  -o PubkeyAcceptedKeyTypes=+ssh-rsa -o HostKeyAlgorithms=+ssh-rsa)
ssh_opts() { SSH_OPTS[1]="$WORK/rtx-key"; printf '%s\0' "${SSH_OPTS[@]}" -o "UserKnownHostsFile=$KNOWN_HOSTS"; }

RTX_LAST=""
rtx_open() {
  local opts
  mapfile -d '' -t opts < <(ssh_opts)
  coproc RTX { exec ssh -tt "${opts[@]}" -l "$RTX_USER" -- "$RTX_HOST" 2>&1; }
  # bash unsets RTX_PID as soon as the coprocess exits; keep our own copy.
  RTX_CHILD=$RTX_PID
  RTX_LAST=""
  rtx_expect "$USER_PROMPT" "$RTX_STEP_TIMEOUT" || return 1
  # The router can drop the first line typed after the banner; a blank line
  # takes that slot and must come back as a fresh prompt.
  rtx_cmd "" "$USER_PROMPT"
}

# Read router output into RTX_LAST until it matches $1 or $2 seconds pass.
rtx_expect() {
  local re=$1 limit=$2 start=$SECONDS chunk rc
  while ((SECONDS - start < limit)); do
    [[ -n "${RTX[0]:-}" ]] || return 1
    chunk="" rc=0
    IFS= read -r -t "$RTX_READ_WAIT" -N 4096 -u "${RTX[0]}" chunk || rc=$?
    RTX_LAST+=${chunk//$'\r'/}
    [[ "$RTX_LAST" =~ $re ]] && return 0
    ((rc == 0 || rc > 128)) || return 1 # EOF: the session ended
  done
  return 1
}

rtx_send() {
  [[ -n "${RTX[1]:-}" ]] || return 1 # the session already ended
  printf '%s\r' "$1" >&"${RTX[1]}"
}

rtx_cmd() { # line expect-regex [timeout]
  RTX_LAST=""
  rtx_send "$1"
  rtx_expect "$2" "${3:-$RTX_STEP_TIMEOUT}"
}

# What a command printed: drop the echoed command line and the final prompt.
rtx_body() { sed -e '1d' -e '$d' <<<"$RTX_LAST" | sed -e 's/[[:space:]]*$//' | grep -v '^$' || true; }

RTX_CHILD=""
rtx_close() {
  if [[ -n "$RTX_CHILD" ]]; then
    { [[ -n "${RTX[1]:-}" ]] && rtx_send "exit"; } 2>/dev/null || true
    sleep 1
    kill "$RTX_CHILD" 2>/dev/null || true
    wait "$RTX_CHILD" 2>/dev/null || true
    RTX_CHILD=""
  fi
  return 0
}

# Leave admin mode without saving anything that was not already saved.
rtx_leave_admin() {
  rtx_cmd "exit" "($USER_PROMPT|\\(Y/N\\) ?$)" || return 0
  if [[ "$RTX_LAST" =~ \(Y/N\)\ ?$ ]]; then rtx_cmd "N" "$USER_PROMPT" || true; fi
}

# text n -> the "ethernet filter n ..." line, trailing space trimmed and the
# router's wildcard spelling *:*:*:*:*:* folded to the * this script types
# (rtx-hnd writes the long form into its config, observed 2026-10-03).
filter_line() {
  sed -e 's/[[:space:]]*$//' -e 's/\*:\*:\*:\*:\*:\*/*/g' <<<"$1" \
    | grep -E "^ethernet filter $2 " | head -n 1 || true
}

# 17/18 must currently be "A M *" / "A * M" for one MAC M and one action A,
# where A is reject, reject-log or reject-nolog (home-monitor chooses which):
# anything else (mixed actions, two MACs, another action) means the numbers
# were reused and must not be overwritten.
# Prints "A M" or nothing.
reject_pair() { # text -> "action mac", or nothing
  local s d as ad ms md
  local mac='(([0-9a-f]{2}:){5}[0-9a-f]{2})'
  s=$(filter_line "$1" "$FILTER_SRC")
  d=$(filter_line "$1" "$FILTER_DST")
  [[ "$s" =~ ^ethernet\ filter\ $FILTER_SRC\ (reject|reject-log|reject-nolog)\ $mac\ \*$ ]] || return 0
  as=${BASH_REMATCH[1]}
  ms=${BASH_REMATCH[2]}
  [[ "$d" =~ ^ethernet\ filter\ $FILTER_DST\ (reject|reject-log|reject-nolog)\ \*\ $mac$ ]] || return 0
  ad=${BASH_REMATCH[1]}
  md=${BASH_REMATCH[2]}
  [[ "$ms" == "$md" && "$as" == "$ad" ]] && printf '%s %s' "$as" "$ms"
  return 0
}
reject_pair_mac() { local p; p=$(reject_pair "$1"); printf '%s' "${p#* }"; }

saved_config() { # -> contents of the saved config over SFTP
  local opts
  mapfile -d '' -t opts < <(ssh_opts)
  rm -f "$WORK/saved-config"
  printf 'get %s %s\n' "$RTX_SAVED_CONFIG" "$WORK/saved-config" >"$WORK/sftp-batch"
  sftp -q -b "$WORK/sftp-batch" "${opts[@]}" "$RTX_USER@$RTX_HOST" >/dev/null 2>&1 || return 1
  cat "$WORK/saved-config"
}

WF_ERR=""
# Rewrite 17/18 to $1. $2 (optional) is the IP the MAC was seen at; when set,
# the router's DHCP table must show that pair. Sets WF_ERR on failure.
write_filters() {
  local mac=$1 ip=${2:-} pw src dst current action saved
  ensure_rtx_access || { WF_ERR="SSM からルーターの接続情報を取れませんでした"; return 1; }
  pw=$(ssm_get_secret "$RTX_ADMIN_PARAM") || { WF_ERR="SSM から管理者パスワードを取れませんでした"; return 1; }
  rtx_open || { pw=""; WF_ERR="ルーターに SSH できませんでした（ホスト鍵の不一致を含む）"; rtx_close; return 1; }
  rtx_cmd "console lines infinity" "$USER_PROMPT" \
    || { pw=""; WF_ERR="console lines infinity が通りませんでした"; rtx_close; return 1; }
  rtx_cmd "administrator" "$PASSWORD_PROMPT" \
    || { pw=""; WF_ERR="administrator の後に Password: が出ませんでした（パスワードは送っていません）"; rtx_close; return 1; }
  RTX_LAST=""
  rtx_send "$pw"
  pw=""
  rtx_expect "$ADMIN_PROMPT" "$RTX_STEP_TIMEOUT" \
    || { WF_ERR="管理者モードに入れませんでした"; rtx_close; return 1; }

  if [[ -n "$ip" ]]; then
    rtx_cmd "show status dhcp summary" "$ADMIN_PROMPT" \
      || { WF_ERR="DHCP 表を読めませんでした"; rtx_leave_admin; rtx_close; return 1; }
    if ! rtx_body | grep -F "$ip:" | grep -qF "$mac"; then
      WF_ERR="ルーターの DHCP 表に $ip / $mac の組がありません（ARP の偽装を含め、近隣表の値を信用しません）"
      rtx_leave_admin; rtx_close; return 1
    fi
  fi

  rtx_cmd 'show config | grep "ethernet filter"' "$ADMIN_PROMPT" \
    || { WF_ERR="現在のフィルタを読めませんでした"; rtx_leave_admin; rtx_close; return 1; }
  current=$(reject_pair "$(rtx_body)")
  if [[ -z "$current" ]]; then
    WF_ERR="フィルタ $FILTER_SRC/$FILTER_DST が 1 つの MAC の reject / reject-log / reject-nolog 対になっていないため書き換えません: $(filter_line "$(rtx_body)" "$FILTER_SRC") / $(filter_line "$(rtx_body)" "$FILTER_DST")"
    rtx_leave_admin; rtx_close; return 1
  fi
  # keep the action the router already has (home-monitor decides it)
  action=${current%% *}
  src="ethernet filter $FILTER_SRC $action $mac *"
  dst="ethernet filter $FILTER_DST $action * $mac"

  local line
  for line in "$src" "$dst"; do
    rtx_cmd "$line" "$ADMIN_PROMPT" && [[ -z "$(rtx_body)" ]] \
      || { WF_ERR="ルーターが '$line' を受け付けませんでした: $(rtx_body | head -n 3)"; rtx_leave_admin; rtx_close; return 1; }
  done

  rtx_cmd 'show config | grep "ethernet filter"' "$ADMIN_PROMPT" \
    || { WF_ERR="書き換え後のフィルタを読めませんでした"; rtx_leave_admin; rtx_close; return 1; }
  if [[ "$(filter_line "$(rtx_body)" "$FILTER_SRC")" != "$src" || "$(filter_line "$(rtx_body)" "$FILTER_DST")" != "$dst" ]]; then
    WF_ERR="読み戻しが一致しません: $(filter_line "$(rtx_body)" "$FILTER_SRC") / $(filter_line "$(rtx_body)" "$FILTER_DST")"
    rtx_leave_admin; rtx_close; return 1
  fi

  rtx_cmd "save" "$ADMIN_PROMPT" "$RTX_SAVE_TIMEOUT" \
    || { WF_ERR="save が終わりませんでした"; rtx_leave_admin; rtx_close; return 1; }
  rtx_leave_admin
  rtx_close

  saved=$(saved_config) || { WF_ERR="保存済み設定（$RTX_SAVED_CONFIG）を SFTP で読めませんでした"; return 1; }
  if [[ "$(filter_line "$saved" "$FILTER_SRC")" != "$src" || "$(filter_line "$saved" "$FILTER_DST")" != "$dst" ]]; then
    WF_ERR="稼働中の設定は書き換わりましたが、保存済み設定に反映されていません"
    return 1
  fi
  return 0
}

# --- main ---------------------------------------------------------------------

mkdir -p "$STATE_DIR"
exec 9>"$STATE_DIR/lock"
flock -n 9 || { log "another run holds the lock; skipping"; exit 0; }

if [[ -n "${RUNTIME_DIRECTORY:-}" ]]; then
  WORK=$RUNTIME_DIRECTORY
else
  WORK=$(mktemp -d)
  OWN_WORK=1
fi

# Checked here, not at the top, because fail can only mail once the EXIT trap
# and the state directory exist. Nothing has been contacted yet.
[[ "$TRACKER_PSI" =~ $UUID_RE ]] \
  || fail "TRACKER_PSI が未設定か、UUID の形ではありません。housekeeping の /etc/mac-block-tracker/psi.env（元は SSM $PSI_PARAM）を確認してください。"

slot=$(ssm_get "$SLOT_PARAM") || fail_transient "SSM $SLOT_PARAM を読めませんでした"
valid_mac "$slot" || fail "SSM $SLOT_PARAM の値が MAC ではありません: '$slot'（home-monitor の plan も precondition で止まります）"

self=$(readlink -f "$0")
scan_all() { scan_targets | xargs -P "$SCAN_PARALLEL" -n 1 "$self" --probe; }
scan=$(scan_all)
hosts=$(grep -c . <<<"$scan" || true)
# Each host gets one 1-second query, so a short LAN blip can empty a whole
# pass; look once more before calling it a failure.
if ((hosts == 0)); then
  log "no AirPlay host answered; scanning again in ${RESCAN_DELAY}s"
  sleep "$RESCAN_DELAY"
  scan=$(scan_all)
  hosts=$(grep -c . <<<"$scan" || true)
fi
((hosts > 0)) || fail_transient "mDNS に応答した AirPlay 端末が 0 台でした（${RESCAN_DELAY} 秒後の再スキャンでも 0 台。LAN か dig の不具合。ann の Mac が不在なだけなら HomePod などは応答します）"
rm -f "$STATE_DIR/transient-streak"

mapfile -t hits < <(awk -F'\t' '$4 == ENVIRON["TRACKER_PSI"] { print $1 }' <<<"$scan")

# A hardware MAC under the psi is a Bonjour Sleep Proxy answering for the
# sleeping Mac (or private addressing turned off — ann's hardware MAC is
# blocked statically in home-monitor). Neither is written.
candidates=()
refused_ip="" refused_mac=""
for ip in "${hits[@]}"; do
  mac=$(mac_of "$ip")
  if ! valid_mac "$mac"; then
    log "psi matched at $ip but its MAC is unknown"
    refused_ip=${refused_ip:-$ip}
    continue
  fi
  if ! locally_administered "$mac"; then
    refused_ip=$ip refused_mac=$mac
    log "psi matched at $ip but $mac is a hardware MAC (sleep proxy or private address off); ignoring"
    continue
  fi
  candidates+=("$ip $mac")
done

# Is the slot MAC on the LAN, going by the neighbour table? Only addresses of
# this scan count: the scan has just made the kernel check them again, while an
# entry nobody talks to can stay STALE long after its host has left.
slot_on_lan() {
  ip -4 neigh show 2>/dev/null | awk -v mac="$slot" '
    NR == FNR { scanned[$1] = 1; next }
    ($1 in scanned) && !/ (FAILED|INCOMPLETE)( |$)/ {
      for (i = 2; i < NF; i++) if ($i == "lladdr" && tolower($(i + 1)) == mac) found = 1
    }
    END { exit !found }' <(scan_targets) -
}

# Why there is no candidate. The tracked psi answered:
#   refused     but only from a hardware MAC or a MAC that cannot be read
# It did not answer, and the device that holds the slot MAC:
#   changed     it answers AirPlay with another psi
#   unreadable  it answers AirPlay, but its psi is missing or not a UUID
#   silent      it is on the LAN and does not answer AirPlay
#   absent      it is not on the LAN; the Mac is off, away, or here under a new
#               MAC that nothing blocks
slot_state=absent slot_ip="" slot_model="" slot_psi=""
observe_slot() {
  local row ip psi rest
  while IFS= read -r row; do
    ip=${row%%$'\t'*}
    [[ "$(mac_of "$ip")" == "$slot" ]] || continue
    psi=${row##*$'\t'}
    rest=${row%$'\t'*}
    slot_ip=$ip
    slot_model=${rest##*$'\t'}
    # LAN input that goes into a mail: show it only in the expected form
    [[ "$slot_model" =~ ^[A-Za-z]+[0-9]+,[0-9]+$ ]] || slot_model="不明"
    if [[ "$psi" =~ $UUID_RE ]]; then
      slot_state=changed slot_psi=$psi
      return 0
    fi
    slot_state=unreadable
  done <<<"$scan"
  if [[ "$slot_state" == absent ]] && slot_on_lan; then slot_state=silent; fi
}

if ((${#candidates[@]} == 0)); then
  last_seen=$(cat "$STATE_DIR/last-seen" 2>/dev/null || now)
  [[ -f "$STATE_DIR/last-seen" ]] || now >"$STATE_DIR/last-seen"
  if ((${#hits[@]} > 0)); then slot_state=refused; else observe_slot; fi

  # Each state counts only while it lasts: leaving it clears its record. The
  # exception is silence between two odd answers. It is no sign that the old
  # psi is back, and a Mac that naps would otherwise never be reported.
  [[ "$slot_state" == silent ]] || rm -f "$STATE_DIR/silent-since"
  case "$slot_state" in
    changed | unreadable | silent) ;;
    *) rm -f "$STATE_DIR/identity-streak" ;;
  esac

  case "$slot_state" in
    refused)
      if (( $(now) - last_seen > UNSEEN_ALERT_SECS )); then
        if [[ -n "$refused_mac" ]]; then
          refused_why="その端末の MAC（$refused_mac）はハードウェア MAC です。トラッカーはハードウェア MAC を遮断対象に入れないので、追従は止まっています。

次のどちらかです。
- Mac が眠っていて、HomePod などが代わりに答えている。Mac が起きると追従は再開します
- Mac の Wi-Fi 設定でプライベートアドレスが切られている。オンに戻すと追従は再開します

ann の Mac のハードウェア MAC は、home-monitor の固定のフィルタで遮断しています。スロットにハードウェア MAC を入れる必要はありません。"
        else
          refused_why="その端末の MAC を近隣テーブルから読めないので、追従は止まっています。housekeeping で次を実行し、MAC が出るか確認してください:
ip neigh show $refused_ip"
        fi
        notify_every refused "$UNSEEN_REPEAT_SECS" "mac-block-tracker: ann's Mac answers, but not from a private MAC" "ann の Mac の識別子（AirPlay の psi）は $refused_ip から返っていますが、$refused_why

プライベート MAC での最後の確認: $(date -d "@$last_seen" '+%Y-%m-%d %H:%M %Z')"
      fi ;;
    changed | unreadable)
      streak=$(( $(read_num "$STATE_DIR/identity-streak") + 1 ))
      printf '%s\n' "$streak" >"$STATE_DIR/identity-streak"
      if ((streak < IDENTITY_ALERT_RUNS)); then
        : # one odd answer is not a change
      elif [[ "$slot_state" == changed ]]; then
        notify_every changed "$IDENTITY_REPEAT_SECS" "mac-block-tracker: ann's Mac answers with another psi" "遮断中の MAC（$slot）の端末が、登録と違う識別子（AirPlay の psi）を返しています。この MAC の遮断は続いていますが、MAC が次に変わると追従できません。

端末: $slot_ip、機種 $slot_model
返ってきた psi: $slot_psi

MAC は他の端末も名乗れるので、登録を変える前に確かめてください。
1. ann の Mac 本体の Wi-Fi 設定に出るアドレスが $slot と同じことを確かめてから、2 に進む。違う場合は別の端末なので、登録は変えない
2. aws ssm put-parameter --name $PSI_PARAM --value $slot_psi --overwrite --profile sh1admn --region $AWS_REGION
3. housekeeping の次の converge で psi.env が新しい値になる（1〜2 時間以内）"
      else
        notify_every unreadable "$IDENTITY_REPEAT_SECS" "mac-block-tracker: ann's Mac has no readable psi" "遮断中の MAC（$slot）の端末が、識別子（AirPlay の psi）を読めない形で返しています（項目が無いか、UUID の形ではありません。値はここに載せません）。この MAC の遮断は続いていますが、MAC が次に変わると追従できません。

端末: $slot_ip、機種 $slot_model

macOS の更新で形式が変わった可能性があります。housekeeping で次を実行し、4 列目を確認してください:
/usr/local/libexec/mac-block-tracker/mac-block-tracker.sh --probe $slot_ip"
      fi ;;
    silent)
      [[ -f "$STATE_DIR/silent-since" ]] || now >"$STATE_DIR/silent-since"
      silent_since=$(read_num "$STATE_DIR/silent-since")
      # a sleeping Mac may not answer AirPlay either, so wait
      if (( $(now) - silent_since > UNSEEN_ALERT_SECS )); then
        notify_every silent "$UNSEEN_REPEAT_SECS" "mac-block-tracker: ann's Mac is on the LAN but cannot be identified" "遮断中の MAC（$slot）は LAN にいますが、$(date -d "@$silent_since" '+%Y-%m-%d %H:%M %Z') から識別子（AirPlay の psi）を読めません。AirPlay 受信が切られた可能性があります。

この MAC の遮断は続いていますが、MAC が次に変わると追従できません。ann の Mac の AirPlay 受信の設定を確認してください。"
      fi ;;
    absent)
      if (( $(now) - last_seen > UNSEEN_ALERT_SECS )); then
        notify_every unseen "$UNSEEN_REPEAT_SECS" "mac-block-tracker: ann's Mac not seen, following has stopped" "ann の Mac を $((UNSEEN_ALERT_SECS / 3600)) 時間以上確認できず、追従は止まっています（最後の確認は $(date -d "@$last_seen" '+%Y-%m-%d %H:%M %Z')）。

Mac を使っているなら、新しい MAC で遮断の外にいる可能性があります。Mac の Wi-Fi 設定に出るアドレスを確認してください。$slot と違えば、スロットの更新が必要です:
aws ssm put-parameter --name $SLOT_PARAM --value <Mac の今のアドレス> --overwrite --profile sh1admn --region $AWS_REGION
の後に home-monitor で block_mac を targeted apply します。"
      fi ;;
  esac

  # No private MAC answered with the psi. A host with the same model and a
  # private MAC is reported, never written: a guest's MacBook Air would look
  # the same.
  mapfile -t model_hits < <(awk -F'\t' -v m="$TRACKER_MODEL" '$3 == m { print $1 }' <<<"$scan")
  for ip in "${model_hits[@]}"; do
    mac=$(mac_of "$ip")
    valid_mac "$mac" && locally_administered "$mac" && [[ "$mac" != "$slot" ]] || continue
    log "psi not seen at a private MAC, but $ip ($mac) is a $TRACKER_MODEL with a private MAC; reporting only"
    [[ "$DRY_RUN" == 1 ]] || notify_once "model-$mac" "mac-block-tracker: unknown $TRACKER_MODEL at $ip" "ann の Mac の psi はプライベート MAC の端末からは見えませんでしたが、同じ機種（$TRACKER_MODEL）の端末が $ip（$mac）にいます。ann の Mac なら手で遮断してください:
aws ssm put-parameter --name $SLOT_PARAM --value $mac --overwrite --profile sh1admn --region $AWS_REGION
の後に home-monitor で block_mac を targeted apply します。" || log "notify failed"
  done
  case "$slot_state" in
    refused) log "ann's psi answered, but from no private MAC; the slot stays at $slot" ;;
    changed) log "no psi match; $slot at $slot_ip answers with another psi (seen $streak times; the value is only in the mail)" ;;
    unreadable) log "no psi match; $slot at $slot_ip answers without a readable psi (seen $streak times)" ;;
    silent) log "no psi match; $slot is on the LAN but does not answer AirPlay" ;;
    absent) log "ann's Mac is not on the network (no psi match among $hosts AirPlay hosts)" ;;
  esac
  exit 0
fi

now >"$STATE_DIR/last-seen"
rm -f "$STATE_DIR/notified-unseen" "$STATE_DIR/notified-silent" "$STATE_DIR/notified-refused" "$STATE_DIR/silent-since" "$STATE_DIR/identity-streak"

# More than one private MAC for the psi is someone else claiming it: refuse,
# even when one of them already holds the slot.
((${#candidates[@]} == 1)) \
  || fail "ann の psi が複数の端末から返っています（なりすましの可能性）: ${candidates[*]}"

ip=${candidates[0]% *}
mac=${candidates[0]#* }

if [[ "$mac" == "$slot" ]]; then
  rm -f "$STATE_DIR/pending"
  last_verify=$(cat "$STATE_DIR/last-verify" 2>/dev/null || echo 0)
  if [[ "$DRY_RUN" == 1 ]] || (( $(now) - last_verify < VERIFY_INTERVAL )); then
    log "unchanged: $ip has $slot"
    exit 0
  fi
  ensure_rtx_access || fail "SSM からルーターの接続情報を取れませんでした"
  saved=$(saved_config) || fail "保存済み設定（$RTX_SAVED_CONFIG）を SFTP で読めませんでした"
  on_router=$(reject_pair_mac "$saved")
  if [[ "$on_router" == "$slot" ]]; then
    now >"$STATE_DIR/last-verify"
    rm -f "$STATE_DIR/notified-failure"
    log "unchanged: $ip has $slot; router filters $FILTER_SRC/$FILTER_DST agree"
    exit 0
  fi
  [[ -n "$on_router" ]] || fail "ルーターのフィルタ $FILTER_SRC/$FILTER_DST が reject / reject-log / reject-nolog 対になっていません（home-monitor の apply 前か、番号が別用途）"
  log "drift: router filters hold $on_router but the slot holds $slot — putting the slot back"
  write_filters "$slot" || fail "ずれの修正に失敗しました: $WF_ERR"
  now >"$STATE_DIR/last-verify"
  notify "mac-block-tracker: router filters restored to $slot" "ルーターのフィルタ $FILTER_SRC/$FILTER_DST が $on_router になっていたため、スロットの値 $slot に戻しました（terraform apply の競合、手動変更、未保存のまま再起動などで起きます）。" \
    || { HANDLED=1; log "notify failed"; exit 1; }
  exit 0
fi

# A new private MAC: act only when the same MAC is seen on two consecutive
# runs, so a one-off answer does not move the block.
pending=$(cat "$STATE_DIR/pending" 2>/dev/null || true)
if [[ "$pending" != "$mac" ]]; then
  printf '%s' "$mac" >"$STATE_DIR/pending"
  log "first sighting of $mac at $ip (slot holds $slot); confirming on the next run"
  exit 0
fi

touch "$STATE_DIR/moves"
moves=$(awk -v cut=$(( $(now) - 86400 )) '$1 > cut' "$STATE_DIR/moves" | wc -l)
((moves < MAX_MOVES_PER_DAY)) \
  || fail "24 時間で $moves 回書き換えたため止めています（上限 $MAX_MOVES_PER_DAY）。最新の候補は $ip / $mac です"

if [[ "$DRY_RUN" == 1 ]]; then
  log "DRY_RUN: would move filters $FILTER_SRC/$FILTER_DST from $slot to $mac ($ip)"
  exit 0
fi

log "ann's Mac is at $ip with $mac; slot holds $slot — rewriting filters $FILTER_SRC/$FILTER_DST"
write_filters "$mac" "$ip" || fail "RTX のフィルタ $FILTER_SRC/$FILTER_DST を $mac に書き換えられませんでした: $WF_ERR（スロットは $slot のまま）"
now >>"$STATE_DIR/moves"
aws ssm put-parameter --name "$SLOT_PARAM" --value "$mac" --overwrite >/dev/null \
  || fail "RTX は $mac に書き換えましたが、SSM $SLOT_PARAM を更新できませんでした。次の terraform apply で $slot に戻ります"
rm -f "$STATE_DIR/pending" "$STATE_DIR/notified-failure"
now >"$STATE_DIR/last-verify"

notify "mac-block-tracker: ann's Mac moved to $mac" "ann の Mac の MAC が変わったため、遮断対象を更新しました。

旧 MAC: $slot（フィルタ $FILTER_SRC/$FILTER_DST から外れました）
新 MAC: $mac（$ip、5 分おき 2 回の観測で一致）
RTX: ethernet filter $FILTER_SRC / $FILTER_DST を書き換えて save 済み（稼働中と保存済みの両方を読み戻して一致を確認）
SSM: $SLOT_PARAM を更新済み

別の端末だった場合の戻し方:
1. housekeeping の root で止める: systemctl disable --now mac-block-tracker.timer
2. スロットを戻す: aws ssm put-parameter --name $SLOT_PARAM --value $slot --overwrite --profile sh1admn --region $AWS_REGION
3. home-monitor で block_mac を targeted apply してフィルタ $FILTER_SRC/$FILTER_DST を戻す" \
  || { HANDLED=1; log "notify failed (the block itself is in place)"; exit 1; }

log "done: filters $FILTER_SRC/$FILTER_DST and $SLOT_PARAM now hold $mac"
