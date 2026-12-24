#!/bin/bash
# Black-box tests for files/render-alertmanager.sh. Runs unprivileged: the
# RENDER_UID / RENDER_CREDS seams point the script at the caller's uid and a
# scratch credentials file, and stub aws / htpasswd binaries stand in for the
# network and apache2-utils.
#
#   bash cookbooks/lxc-monitoring/test/test-render-alertmanager.sh
#
# When docker is available, the rendered alertmanager.yml is also checked
# with the pinned image's amtool: check-config and the routes of the alerts
# that must mail the owner (amtool config routes test).
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script="$here/../files/render-alertmanager.sh"
srcdir="$here/../files/alertmanager"
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
ng() { fail=$((fail + 1)); echo "FAIL $1"; }

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/deploy/alertmanager-src" "$T/aws"
cp "$srcdir/alertmanager.yml.tmpl" "$srcdir/email.tmpl" "$T/deploy/alertmanager-src/"

cat > "$T/bin/aws" <<'EOF'
#!/bin/bash
# stub: only sts get-caller-identity, answering STUB_ACCOUNT
case "$*" in *"sts get-caller-identity"*) printf '%s\n' "${STUB_ACCOUNT:-123456789012}" ;; *) exit 1 ;; esac
EOF
cat > "$T/bin/htpasswd" <<'EOF'
#!/bin/bash
# stub: htpasswd -niB <user> reads the password from stdin
IFS= read -r pw
printf '%s:$2y$05$stub%s\n' "${@: -1}" "${#pw}"
EOF
chmod +x "$T/bin/aws" "$T/bin/htpasswd"

export PATH="$T/bin:$PATH" RENDER_UID=$(id -u) RENDER_CREDS="$T/aws/credentials"
D=$T/deploy
run() { bash "$script" "$1" "$D" ap-northeast-1 2>"$T/stderr"; }
mode_of() { stat -c '%a' "$1"; }

# 1. Nothing rendered yet, no profile.
run check; [ $? = 1 ] && ok "fresh check wants changes" || ng "fresh check wants changes"
printf '[default]\naws_access_key_id = AKIADEFAULT00000000\naws_secret_access_key = defaultsecret\n' > "$RENDER_CREDS"
run apply; rc=$?
[ $rc = 0 ] && grep -q "no \[alertmanager\] profile" "$T/stderr" && ok "apply without profile warns, exits 0" || ng "apply without profile warns, exits 0 (rc=$rc)"
[ -s "$D/alertmanager-client/password" ] && [ "$(mode_of "$D/alertmanager-client/password")" = 400 ] && ok "password 0400" || ng "password 0400"
[ "$(mode_of "$D/alertmanager/web.yml")" = 400 ] && grep -q '^basic_auth_users:' "$D/alertmanager/web.yml" && ok "web.yml 0400" || ng "web.yml 0400"
[ "$(mode_of "$D/alertmanager")" = 750 ] && ok "output dir 0750" || ng "output dir 0750"
[ ! -e "$D/alertmanager/aws-credentials" ] && [ ! -e "$D/alertmanager/alertmanager.yml" ] && ok "no SNS files without profile" || ng "no SNS files without profile"
run check; [ $? = 3 ] && ok "check without profile exits 3" || ng "check without profile exits 3"

# 2. Re-running keeps the password and the hash (salted bcrypt is not rewritten).
before=$(cat "$D/alertmanager/web.yml")
run apply
[ "$(cat "$D/alertmanager/web.yml")" = "$before" ] && ok "web.yml stable across applies" || ng "web.yml stable across applies"

# 3. The operator places the profile next to others.
printf '[alertmanager]\naws_access_key_id = AKIAALERTMANAGER000\naws_secret_access_key = amsecret\n[other]\naws_access_key_id = AKIAOTHER0000000000\naws_secret_access_key = othersecret\n' >> "$RENDER_CREDS"
run check; [ $? = 1 ] && ok "check with new profile wants changes" || ng "check with new profile wants changes"
run apply; [ $? = 0 ] && ok "apply with profile" || ng "apply with profile"
c="$D/alertmanager/aws-credentials"
grep -q '^\[alertmanager\]$' "$c" && ! grep -qE 'default|other|DEFAULT|OTHER' "$c" && ok "credentials hold only [alertmanager]" || ng "credentials hold only [alertmanager]"
[ "$(mode_of "$c")" = 400 ] && ok "credentials 0400" || ng "credentials 0400"
y="$D/alertmanager/alertmanager.yml"
grep -q 'arn:aws:sns:ap-northeast-1:123456789012:home-monitoring-alerts' "$y" && ! grep -q '@@' "$y" && ok "ARNs rendered" || ng "ARNs rendered"
! grep -qE 'amsecret|AKIAALERTMANAGER' "$y" && ok "config holds no credential" || ng "config holds no credential"
[ -s "$D/alertmanager/email.tmpl" ] && ok "email.tmpl copied" || ng "email.tmpl copied"
run check; [ $? = 0 ] && ok "check after apply is current" || ng "check after apply is current"

# 4. A template change is detected.
echo "# changed" >> "$D/alertmanager-src/alertmanager.yml.tmpl"
run check; [ $? = 1 ] && ok "template change detected" || ng "template change detected"
run apply >/dev/null

# 5. A lost password yields a new password and a new hash.
old_hash=$(cat "$D/alertmanager/web.yml")
rm -f "$D/alertmanager-client/password"
run apply
[ "$(cat "$D/alertmanager/web.yml")" != "$old_hash" ] && ok "new password rehashes web.yml" || ng "new password rehashes web.yml"

# 6. STS failure stops before writing the config.
STUB_ACCOUNT=garbage run apply; [ $? = 4 ] && ok "sts failure exits 4" || ng "sts failure exits 4"

# 7. Nothing secret on stdout.
out=$(bash "$script" apply "$D" ap-northeast-1 2>/dev/null)
[ -z "$out" ] && ok "apply prints nothing on stdout" || ng "apply prints nothing on stdout"

# 8. amtool accepts the rendered config (needs docker).
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  sed -i '$d' "$D/alertmanager-src/alertmanager.yml.tmpl"  # drop the "# changed" line
  run apply >/dev/null
  chk=$(mktemp -d) && chmod 0755 "$chk"
  cp "$D/alertmanager/alertmanager.yml" "$D/alertmanager/email.tmpl" "$chk/" && chmod 0644 "$chk"/*
  if docker run --rm --entrypoint amtool -v "$chk:/etc/alertmanager:ro" prom/alertmanager:v0.29.0 \
       check-config /etc/alertmanager/alertmanager.yml >"$T/amtool" 2>&1; then
    ok "amtool check-config"
  else
    ng "amtool check-config"; cat "$T/amtool"
  fi
  # 9. Routing: the alerts that must mail the owner reach the email receiver
  # only with notify="email"; anything else goes to null. amtool exits
  # non-zero when the route's receiver differs from --verify.receivers.
  route() { # <config dir> <expected receiver> <label=value>...
    local dir=$1 want=$2; shift 2
    docker run --rm --entrypoint amtool -v "$dir:/etc/alertmanager:ro" prom/alertmanager:v0.29.0 \
      config routes test --config.file=/etc/alertmanager/alertmanager.yml --verify.receivers="$want" "$@" \
      >"$T/route" 2>&1
  }
  for a in FleetSdRenderFailed FleetSdPushSetUnscraped \
    FleetPinUnusable FleetInventoryUnavailable FleetInventoryDigestMismatch FleetInventorySchemaUnsupported FleetIdentityMismatch \
    AptUnattendedUpgradeFailed AptUnattendedUpgradeStuck AptUnattendedUpgradeNotRun AptDpkgBroken \
    AptSecurityUpdatesPendingOld AptListsStale AptUpgradeMetricsStale AptUpgradesKillSwitchOn \
    AptPveSecurityPendingOld AptManualUpdatesPendingOld MacBlockTrackerStopped \
    UnboundResolverDown UnboundForwardPathDown McpAuthFailing McpInitializeFailing McpUnusable \
    McpExternalEdgeUnreachable AutoMitamaeOrchestratorStuck AutoMitamaeCanaryFailing NodeExporterDown \
    AutoMitamaeMetricMissing PveHostCpuUsageCritical PveExporterDown PveHostNodeExporterDown; do
    route "$chk" email alertname=$a notify=email severity=critical && ok "route $a -> email" || { ng "route $a -> email"; cat "$T/route"; }
    route "$chk" null alertname=$a severity=critical && ok "route $a without notify -> null" || { ng "route $a without notify -> null"; cat "$T/route"; }
  done
  route "$chk" null alertname=NotOnTheAllowlist notify=email severity=critical && ok "route unlisted alert -> null" || ng "route unlisted alert -> null"
  route "$chk" heartbeat alertname=AlertPathHeartbeat severity=none && ok "route heartbeat" || ng "route heartbeat"
  # Positive control: the allowlist without FleetSdRenderFailed must fail the
  # email case, or the cases above cannot see the regex.
  mut=$(mktemp -d) && chmod 0755 "$mut"
  sed 's/|FleetSdRenderFailed//' "$chk/alertmanager.yml" > "$mut/alertmanager.yml"
  cp "$chk/email.tmpl" "$mut/" && chmod 0644 "$mut"/*
  if ! grep -q 'FleetSdRenderFailed' "$mut/alertmanager.yml" && ! route "$mut" email alertname=FleetSdRenderFailed notify=email severity=critical; then
    ok "mutant allowlist without FleetSdRenderFailed is caught"
  else
    ng "mutant allowlist without FleetSdRenderFailed is caught"
  fi
  # The same for the apt-upgrades names (cookbooks/apt-upgrades, plan T8).
  mut2=$(mktemp -d) && chmod 0755 "$mut2"
  sed 's/|AptUnattendedUpgradeFailed//' "$chk/alertmanager.yml" > "$mut2/alertmanager.yml"
  cp "$chk/email.tmpl" "$mut2/" && chmod 0644 "$mut2"/*
  if ! grep -q 'AptUnattendedUpgradeFailed' "$mut2/alertmanager.yml" && ! route "$mut2" email alertname=AptUnattendedUpgradeFailed notify=email severity=critical; then
    ok "mutant allowlist without AptUnattendedUpgradeFailed is caught"
  else
    ng "mutant allowlist without AptUnattendedUpgradeFailed is caught"
  fi
  rm -rf "$chk" "$mut" "$mut2"
else
  echo "skip amtool check-config (no docker)"
fi

echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
