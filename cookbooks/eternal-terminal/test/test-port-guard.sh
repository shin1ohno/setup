#!/usr/bin/env bash
# Behaviour of the et-port-guard ruleset that cookbooks/eternal-terminal/lib/
# port_guard.rb renders (linux.rb installs it as /etc/et-port-guard.nft) and of
# the unit that loads it (files/et-port-guard.service).
#
# Each suite runs in a throwaway network namespace owned by an unprivileged
# user namespace (`unshare -r -n`), so no firewall of the host is touched. A
# peer namespace, joined to it by a veth pair, connects to a listener on TCP
# 2022, TCP 2023 and UDP 2022, binding one source address per case:
#   1. before the ruleset loads, disallowed sources reach TCP 2022 (negative
#      control: the harness can see an open port)
#   2. loopback, tailnet (v4 and v6), home LAN (v4 and ULA) and ITM-site
#      sources reach TCP 2022
#   3. every other source times out on TCP 2022 and still reaches TCP 2023 and
#      UDP 2022 (no other port or protocol is touched)
#   4. a table created by someone else is unchanged, and the only table added
#      is inet et_port_guard
#   5. a second load gives the same table, and an element an older version of
#      the file added is gone once the current file loads
#   6. a changed setting changes the rule set: the file rendered with an office
#      site (two overlapping v4 prefixes and a v6 one) and without the LAN lets
#      the office in and keeps 192.168.1.50 out; the default file reverses both
#   7. a file nft refuses (a prefix the renderer would never write) fails both
#      the recipe's `nft -c -f` gate and a plain `nft -f`, and the loaded table
#      and its behaviour stay exactly as they were
#   8. boot order: loaded after a `flush ruleset` config (nftables.service),
#      as the unit orders it, the table survives; loaded before it, the table
#      is gone (negative control for After=nftables.service)
# Then static checks of the unit, and a mutation check: the suite runs against
# files rendered by broken copies of lib/port_guard.rb, and every copy must
# fail. (test-port-guard-render.rb covers the renderer's own checks and the
# refused settings; test-version-guards.sh covers a converge with a bad one.)
#
# Needs: nft, ip, nsenter, python3, ruby and unprivileged user namespaces.
# Usage: test-port-guard.sh [LIB]   (KEEP=1 keeps the work directory)
# Exit status: 0 when the real renderer passes and every mutant fails, 1 otherwise.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
cookbook=$(cd "$here/.." && pwd)
self="$here/$(basename "$0")"
NFT=$(command -v nft || echo /usr/sbin/nft)
PY=/usr/bin/python3
[ -x "$PY" ] || PY=$(command -v python3)
TIMEOUT=1

# ---------------------------------------------------------------------------
# One suite, run inside `unshare -r -n`: suite RULESET CUSTOM WORKDIR FAIL_FAST
# RULESET is the file rendered from the default setting, CUSTOM the one rendered
# from $custom_setting below.
suite() {
  local rules=$1 custom=$2 work=$3 failfast=$4
  local fails=0
  peer='' listener=''
  check() { # check NAME EXPECTED ACTUAL
    if [ "$2" = "$3" ]; then
      printf 'ok   %s\n' "$1"
    else
      printf 'FAIL %s: expected %s, got %s\n' "$1" "$2" "$3"
      fails=$((fails + 1))
      if [ "$failfast" = 1 ]; then exit 1; fi
    fi
  }
  P() { nsenter --net="/proc/$peer/ns/net" -- "$@"; }
  probe() { "$PY" -I "$work/probe.py" "$@" "$TIMEOUT"; }       # from this namespace
  pprobe() { P "$PY" -I "$work/probe.py" "$@" "$TIMEOUT"; }    # from the peer

  ip link set lo up
  unshare -n sleep 600 &
  peer=$!
  trap 'kill ${peer:+"$peer"} ${listener:+"$listener"} 2>/dev/null' EXIT
  local i
  for i in $(seq 100); do
    [ "$(readlink "/proc/$peer/ns/net")" != "$(readlink /proc/self/ns/net)" ] && break
    sleep 0.05
  done
  ip link add vs type veth peer name vc netns "$peer" || { echo "FAIL veth setup"; exit 1; }

  local server4=192.168.1.64 server6=fd97:b085:767d::64
  ip addr add "$server4/32" dev vs
  ip -6 addr add "$server6/128" dev vs nodad
  ip -6 addr add fe80::64/64 dev vs nodad
  ip link set vs up
  ip route add default dev vs
  ip -6 route add default dev vs

  # Sources: tailnet edges, the home LAN (192.168.1.254, .200 and .230 are the
  # ITM router, its DHCP range and its remote-VPN pool), and their nearest
  # neighbours outside. office4/office6 are used by step 6.
  local allowed4="192.168.1.50 192.168.1.254 192.168.1.200 192.168.1.230 100.64.0.1 100.127.255.254"
  local denied4="100.63.255.254 100.128.0.1 192.168.2.5 192.168.0.50 10.9.9.9 172.17.0.2"
  local allowed6="fd97:b085:767d::50 fd7a:115c:a1e0::50 fd7a:115c:a1e0:ffff::50"
  local denied6="fd97:b085:767d:1::50 fd7a:115c:a1e1::50 2001:db8::50 fd55:62bd:6564:4733::50 fd62:bd65:64a3:4733::50 fe80::c1%vc"
  local office4="10.20.5.9 10.20.200.1" outside4="10.21.0.5" office6="2001:db8:20::50"
  P ip link set lo up
  local a
  for a in $allowed4 $denied4 $office4 $outside4; do P ip addr add "$a/32" dev vc; done
  for a in $allowed6 $denied6 $office6; do
    case $a in fe80::*) P ip -6 addr add "${a%\%*}/64" dev vc nodad ;; *) P ip -6 addr add "$a/128" dev vc nodad ;; esac
  done
  P ip link set vc up
  P ip route add "$server4/32" dev vc
  P ip -6 route add "$server6/128" dev vc

  "$PY" -I "$work/listener.py" "$work/ready.$$" &
  listener=$!
  for i in $(seq 100); do [ -f "$work/ready.$$" ] && break; sleep 0.05; done
  [ -f "$work/ready.$$" ] || { echo "FAIL listener did not start"; exit 1; }

  dst() { case $1 in fe80::*) echo "fe80::64%vc" ;; *:*) echo "$server6" ;; *) echo "$server4" ;; esac; }

  # 1. Negative control: before the ruleset loads, disallowed sources get in.
  check "before load: 10.9.9.9 reaches tcp/2022" open "$(pprobe tcp 10.9.9.9 "$server4" 2022)"
  check "before load: 2001:db8::50 reaches tcp/2022" open "$(pprobe tcp 2001:db8::50 "$server6" 2022)"

  # A table that belongs to someone else, listed before and after.
  "$NFT" -f - <<'NFT'
table inet bystander {
	set blocked { type ipv4_addr; elements = { 203.0.113.7 } }
	chain c { type filter hook input priority 10; policy accept; tcp dport 9999 drop; }
}
table ip filter {
	chain INPUT { type filter hook input priority 0; policy accept; }
}
NFT
  local bystander_before filter_before
  bystander_before=$("$NFT" list table inet bystander)
  filter_before=$("$NFT" list table ip filter)

  if ! "$NFT" -f "$rules"; then
    check "the ruleset loads" ok failed
    exit 1
  fi

  # 2. Allowed sources.
  check "loopback 127.0.0.1 reaches tcp/2022" open "$(probe tcp 127.0.0.1 127.0.0.1 2022)"
  check "loopback ::1 reaches tcp/2022" open "$(probe tcp ::1 ::1 2022)"
  check "the host's own LAN address via lo reaches tcp/2022" open "$(probe tcp "$server4" "$server4" 2022)"
  for a in $allowed4 $allowed6; do
    check "allowed $a reaches tcp/2022" open "$(pprobe tcp "$a" "$(dst "$a")" 2022)"
  done

  # 3. Disallowed sources: dropped on tcp/2022 only.
  for a in $denied4 $denied6; do
    check "denied $a times out on tcp/2022" timeout "$(pprobe tcp "$a" "$(dst "$a")" 2022)"
    check "denied $a still reaches tcp/2023" open "$(pprobe tcp "$a" "$(dst "$a")" 2023)"
    check "denied $a still reaches udp/2022" open "$(pprobe udp "$a" "$(dst "$a")" 2022)"
  done

  # 4. No other table touched, none but ours added.
  check "inet bystander is unchanged" same "$([ "$("$NFT" list table inet bystander)" = "$bystander_before" ] && echo same || echo changed)"
  check "ip filter is unchanged" same "$([ "$("$NFT" list table ip filter)" = "$filter_before" ] && echo same || echo changed)"
  check "tables after load" "inet bystander|inet et_port_guard|ip filter" \
    "$("$NFT" list tables | sed 's/^table //' | sort | paste -sd'|')"

  # 5. Idempotent replace.
  local first second stale
  first=$("$NFT" list table inet et_port_guard)
  "$NFT" -f "$rules"
  second=$("$NFT" list table inet et_port_guard)
  check "a second load gives the same table" same "$([ "$first" = "$second" ] && echo same || echo changed)"
  stale="$work/stale.$$.nft"
  sed 's#elements = { 127\.0\.0\.0/8,#elements = { 10.9.9.0/24, 127.0.0.0/8,#' "$rules" > "$stale"
  if cmp -s "$rules" "$stale"; then
    check "build an older file with an extra element" built "not built"
  else
    "$NFT" -f "$stale"
    check "older file: 10.9.9.9 reaches tcp/2022" open "$(pprobe tcp 10.9.9.9 "$server4" 2022)"
    "$NFT" -f "$rules"
    check "current file drops the older element: 10.9.9.9 times out" timeout "$(pprobe tcp 10.9.9.9 "$server4" 2022)"
    check "table after the replace equals the first load" same \
      "$([ "$("$NFT" list table inet et_port_guard)" = "$first" ] && echo same || echo changed)"
  fi

  # 6. A changed setting changes the rule set.
  if ! "$NFT" -f "$custom"; then
    check "the file rendered from the changed setting loads" ok failed
  else
    for a in $office4 $office6; do
      check "changed setting: office $a reaches tcp/2022" open "$(pprobe tcp "$a" "$(dst "$a")" 2022)"
    done
    check "changed setting: 10.21.0.5 (outside the office) times out" timeout "$(pprobe tcp 10.21.0.5 "$server4" 2022)"
    check "changed setting: 192.168.1.50 (LAN removed) times out" timeout "$(pprobe tcp 192.168.1.50 "$server4" 2022)"
    check "changed setting: tailnet 100.64.0.1 still reaches tcp/2022" open "$(pprobe tcp 100.64.0.1 "$server4" 2022)"
    check "changed setting: loopback still reaches tcp/2022" open "$(probe tcp 127.0.0.1 127.0.0.1 2022)"
  fi
  "$NFT" -f "$rules"
  check "default again: 192.168.1.50 reaches tcp/2022" open "$(pprobe tcp 192.168.1.50 "$server4" 2022)"
  check "default again: office 10.20.5.9 times out" timeout "$(pprobe tcp 10.20.5.9 "$server4" 2022)"
  check "default again: table equals the first load" same \
    "$([ "$("$NFT" list table inet et_port_guard)" = "$first" ] && echo same || echo changed)"

  # 7. A file nft refuses changes nothing, through the recipe's gate or a plain load.
  local bad="$work/bad.$$.nft"
  sed 's#elements = { 127\.0\.0\.0/8,#elements = { 10.30.0.0/33, 127.0.0.0/8,#' "$rules" > "$bad"
  if cmp -s "$rules" "$bad"; then
    check "build a file with a prefix nft refuses" built "not built"
  else
    check "refused file: nft -c -f fails (the recipe installs nothing)" failed \
      "$("$NFT" -c -f "$bad" >/dev/null 2>&1 && echo passed || echo failed)"
    check "refused file: nft -f fails too" failed "$("$NFT" -f "$bad" >/dev/null 2>&1 && echo passed || echo failed)"
    check "refused file: the loaded table is unchanged" same \
      "$([ "$("$NFT" list table inet et_port_guard)" = "$first" ] && echo same || echo changed)"
    check "refused file: 192.168.1.50 still reaches tcp/2022" open "$(pprobe tcp 192.168.1.50 "$server4" 2022)"
    check "refused file: 10.9.9.9 still times out" timeout "$(pprobe tcp 10.9.9.9 "$server4" 2022)"
  fi

  # 8. Boot order against nftables.service's `flush ruleset`.
  "$NFT" flush ruleset
  "$NFT" -f "$work/nftables.conf" && "$NFT" -f "$rules"
  check "nftables.conf then the guard: table present" present \
    "$("$NFT" list table inet et_port_guard >/dev/null 2>&1 && echo present || echo absent)"
  check "nftables.conf then the guard: 10.9.9.9 times out" timeout "$(pprobe tcp 10.9.9.9 "$server4" 2022)"
  "$NFT" flush ruleset
  "$NFT" -f "$rules" && "$NFT" -f "$work/nftables.conf"
  check "control, guard then nftables.conf: table gone" absent \
    "$("$NFT" list table inet et_port_guard >/dev/null 2>&1 && echo present || echo absent)"
  check "control, guard then nftables.conf: 10.9.9.9 reaches tcp/2022" open "$(pprobe tcp 10.9.9.9 "$server4" 2022)"

  [ "$fails" -eq 0 ]
}

if [ "${1:-}" = "--suite" ]; then
  suite "$2" "$3" "$4" "$5"
  exit $?
fi

# ---------------------------------------------------------------------------
# Driver
lib=${1:-$cookbook/lib/port_guard.rb}
unit=$cookbook/files/et-port-guard.service
# The changed setting of step 6: an office with overlapping v4 prefixes (they
# need the sets' auto-merge) and a v6 one, and the LAN taken out of both sites.
custom_setting='{"office": ["10.20.0.0/16", "10.20.5.0/24", "2001:db8:20::/48"], "home_lan": ["fd97:b085:767d::/64"], "itm_site": []}'
[ -x "$NFT" ] || { echo "FAIL nft not found"; exit 1; }
command -v ruby >/dev/null || { echo "FAIL ruby not found"; exit 1; }
[ -x "${PY:-}" ] || { echo "FAIL python3 not found"; exit 1; }
command -v nsenter >/dev/null || { echo "FAIL nsenter not found"; exit 1; }
unshare -r -n "$NFT" list ruleset >/dev/null 2>&1 ||
  { echo "FAIL cannot run nft in a user + network namespace (unshare -r -n)"; exit 1; }

work=$(mktemp -d "${TMPDIR:-/tmp}/et-port-guard.XXXXXX")
if [ -n "${KEEP:-}" ]; then echo "work dir kept: $work"; else trap 'rm -rf "$work"' EXIT; fi

cat > "$work/probe.py" <<'PY'
# probe.py PROTO SRC DST PORT TIMEOUT -> open | timeout | refused | error:<errno>
import socket, sys
proto, src, dst, port, timeout = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), float(sys.argv[5])
kind = socket.SOCK_STREAM if proto == "tcp" else socket.SOCK_DGRAM
fam = socket.AF_INET6 if ":" in dst else socket.AF_INET
s = socket.socket(fam, kind)
s.settimeout(timeout)
try:
    s.bind(socket.getaddrinfo(src, 0, fam, kind)[0][4])
    target = socket.getaddrinfo(dst, port, fam, kind)[0][4]
    if proto == "tcp":
        s.connect(target)
    else:
        s.sendto(b"x", target)
        s.recvfrom(16)
    print("open")
except socket.timeout:
    print("timeout")
except ConnectionRefusedError:
    print("refused")
except OSError as e:
    print("error:%s" % e.errno)
PY

cat > "$work/listener.py" <<'PY'
# listener.py READY_FILE: accept-and-close on TCP 2022 and 2023, echo on UDP 2022
import selectors, socket, sys
sel = selectors.DefaultSelector()
for port, kind in ((2022, socket.SOCK_STREAM), (2023, socket.SOCK_STREAM), (2022, socket.SOCK_DGRAM)):
    s = socket.socket(socket.AF_INET6, kind)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    s.bind(("::", port))
    if kind == socket.SOCK_STREAM:
        s.listen(64)
    s.setblocking(False)
    sel.register(s, selectors.EVENT_READ, kind)
open(sys.argv[1], "w").close()
while True:
    for key, _ in sel.select():
        if key.data == socket.SOCK_STREAM:
            conn, _ = key.fileobj.accept()
            conn.close()
        else:
            data, peer = key.fileobj.recvfrom(2048)
            key.fileobj.sendto(data, peer)
PY

# Debian 13's and Ubuntu's stock /etc/nftables.conf, which nftables.service loads.
cat > "$work/nftables.conf" <<'NFT'
#!/usr/sbin/nft -f

flush ruleset

table inet filter {
	chain input {
		type filter hook input priority filter;
	}
	chain forward {
		type filter hook forward priority filter;
	}
	chain output {
		type filter hook output priority filter;
	}
}
NFT

fails=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }

# render LIB SETTING_JSON OUT: the file LIB renders from its defaults with the
# sites in SETTING_JSON replaced, as node.reverse_merge! merges them in linux.rb.
render() {
  ruby -rjson -e 'eval(File.read(ARGV[0]))
    setting = EtPortGuard.defaults.merge(JSON.parse(ARGV[1]))
    File.write(ARGV[2], EtPortGuard.render(EtPortGuard.config(setting)))' "$1" "$2" "$3"
}
rules=$work/default.nft
custom=$work/custom.nft
if ! render "$lib" '{}' "$rules" || ! render "$lib" "$custom_setting" "$custom"; then
  echo "FAIL $lib does not render"
  exit 1
fi

# Static checks of the unit and of the paths linux.rb installs.
for line in 'After=nftables.service' 'PartOf=nftables.service' 'ReloadPropagatedFrom=nftables.service' \
  'ExecStart=/usr/sbin/nft -f /etc/et-port-guard.nft' 'ExecReload=/usr/sbin/nft -f /etc/et-port-guard.nft' \
  'ExecStop=-/usr/sbin/nft delete table inet et_port_guard' 'WantedBy=multi-user.target'; do
  if grep -qxF "$line" "$unit"; then pass "unit has $line"; else fail "unit lacks $line"; fi
done
if grep -qF 'guard_rules = "/etc/et-port-guard.nft"' "$cookbook/linux.rb" &&
  grep -qF 'guard_unit = "et-port-guard.service"' "$cookbook/linux.rb"; then
  pass "linux.rb installs the rules and the unit at the paths the unit uses"
else
  fail "linux.rb paths differ from the unit's"
fi
if grep -qF 'EtPortGuard.render(EtPortGuard.config(node[:eternal_terminal][:port_guard][:allowed_sources]))' "$cookbook/linux.rb" &&
  grep -qF 'content guard_rules_text' "$cookbook/linux.rb"; then
  pass "linux.rb stages the file rendered from the node attribute"
else
  fail "linux.rb does not stage the rendered file"
fi
if command -v systemd-analyze >/dev/null; then
  mkdir -p "$work/unit" && cp "$unit" "$work/unit/"
  # verify also loads the host's units that this one names (et.service and
  # what it pulls in); only findings about this unit count.
  out=$(systemd-analyze verify "$work/unit/et-port-guard.service" 2>&1 | grep -F et-port-guard)
  if [ -z "$out" ]; then
    pass "systemd-analyze verify reports nothing about the unit"
  else
    fail "systemd-analyze verify: $out"
  fi
fi

# Mutants of the renderer: each must fail the suite.
declare -A mutants=(
  [no-final-drop]='/tcp dport 2022 drop$/d'
  [unscoped-drop]='s/tcp dport 2022 drop$/drop/'
  [policy-drop]='s/policy accept;/policy drop;/'
  [lan-slash-16]='s#192\.168\.1\.0/24#192.168.0.0/16#g'
  [no-delete-before-recreate]='/^ *delete table inet et_port_guard$/d'
  [no-lan-ula]='s#, "fd97:b085:767d::/64"##'
  [no-tailnet-v4]='s#\["100\.64\.0\.0/10", #[#'
  [no-auto-merge]='/auto-merge$/d'
  [flush-ruleset]='s/^\( *\)add table inet et_port_guard$/\1flush ruleset\n\1add table inet et_port_guard/'
)
mkdir -p "$work/mutants"
declare -A rendered
for m in "${!mutants[@]}"; do
  sed "${mutants[$m]}" "$lib" > "$work/mutants/$m.rb"
  if render "$work/mutants/$m.rb" '{}' "$work/mutants/$m.nft" 2>"$work/mutants/$m.render" &&
    render "$work/mutants/$m.rb" "$custom_setting" "$work/mutants/$m.custom.nft" 2>>"$work/mutants/$m.render"; then
    rendered[$m]=1
  fi
done

# Run the real suite and every mutant at once; each has its own namespaces.
unshare -r -n "$self" --suite "$rules" "$custom" "$work" 0 > "$work/real.log" 2>&1 &
real_pid=$!
declare -A pids
for m in "${!rendered[@]}"; do
  unshare -r -n "$self" --suite "$work/mutants/$m.nft" "$work/mutants/$m.custom.nft" "$work" 1 \
    > "$work/mutants/$m.log" 2>&1 &
  pids[$m]=$!
done

wait "$real_pid"
real_rc=$?
cat "$work/real.log"
[ "$real_rc" -eq 0 ] || fail "the suite fails on the files $lib renders"

for m in $(printf '%s\n' "${!mutants[@]}" | sort); do
  if cmp -s "$lib" "$work/mutants/$m.rb"; then
    fail "mutant $m: the edit did not apply"
  elif [ -z "${rendered[$m]:-}" ]; then
    fail "mutant $m does not render (log: $work/mutants/$m.render)"
  elif wait "${pids[$m]}"; then
    fail "mutant $m passes the suite (log: $work/mutants/$m.log)"
  else
    pass "mutant $m is caught: $(grep -m1 '^FAIL' "$work/mutants/$m.log" | cut -c6-)"
  fi
done

if [ "$fails" -eq 0 ]; then
  echo "PASS et-port-guard: rendered ruleset, unit and mutants"
  exit 0
fi
echo "FAIL $fails check(s)"
exit 1
