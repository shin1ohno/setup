#!/bin/bash
# render-alertmanager.sh — write Alertmanager's runtime files on CT 111.
# Run as root by cookbooks/lxc-monitoring:
#
#   render-alertmanager.sh check|apply <deploy_dir> <region>
#
# check exits 0 when every output is current, 1 when apply would change
# something, 3 when the outputs that need no AWS key are current but the
# operator has not placed the [alertmanager] profile, and 4 when STS could not
# name the account. apply exits 0 (with a warning when the profile is absent)
# or 4.
#
# Outputs, owned by uid 65534 (the user the prometheus and alertmanager images
# run as), mode 0400:
#   alertmanager-client/password   basic-auth password Prometheus sends
#   alertmanager/web.yml           its bcrypt hash, for Alertmanager
#   alertmanager/aws-credentials   only the [alertmanager] profile
#   alertmanager/alertmanager.yml  the template with account and region
#   alertmanager/email.tmpl
#
# The key reaches /root/.aws/credentials once, from an operator:
#   aws ssm get-parameter ... | bin/bootstrap-lxc-creds --profile alertmanager --stdin 111
# The account id comes from sts get-caller-identity, which needs no grant, so
# neither the repo nor SSM has to hold the topic ARNs. Secrets never appear in
# argv or on stdout.
set -euo pipefail
umask 077

mode=${1:-} deploy=${2:-} region=${3:-}
case "$mode" in check|apply) ;; *) echo "usage: $0 check|apply <deploy_dir> <region>" >&2; exit 2 ;; esac
[[ "$deploy" == /* && -d "$deploy" ]] || { echo "deploy dir missing" >&2; exit 2; }
[[ "$region" =~ ^[a-z]{2}-[a-z]+-[0-9]$ ]] || { echo "bad region" >&2; exit 2; }

src=$deploy/alertmanager-src
am=$deploy/alertmanager
cl=$deploy/alertmanager-client
# RENDER_CREDS and RENDER_UID exist for test-render-alertmanager.sh only.
creds=${RENDER_CREDS:-/root/.aws/credentials}
uid=${RENDER_UID:-65534}

ensure_dir() {
  local d=$1
  if [ -d "$d" ] && [ "$(stat -c '%u %a' "$d")" = "$uid 750" ]; then return 0; fi
  [ "$mode" = check ] && exit 1
  install -d -m 0750 -o "$uid" -g "$uid" "$d"
}

# install_stdin <dest>: write stdin to dest (uid, 0400) when it differs.
install_stdin() {
  local dest=$1 tmp
  tmp=$(mktemp "$(dirname "$dest")/.render.XXXXXX")
  cat > "$tmp"
  if [ -f "$dest" ] && cmp -s "$tmp" "$dest" && [ "$(stat -c '%u %a' "$dest")" = "$uid 400" ]; then
    rm -f "$tmp"
    return 0
  fi
  if [ "$mode" = check ]; then rm -f "$tmp"; exit 1; fi
  chown "$uid:$uid" "$tmp"
  chmod 0400 "$tmp"
  mv -f "$tmp" "$dest"
}

ensure_dir "$am"
ensure_dir "$cl"

# 1. Basic auth between Prometheus and Alertmanager. The password is made
# here once and kept; web.yml records a digest of it so a check can tell
# whether the bcrypt hash (salted, so never byte-identical) is current.
if [ ! -s "$cl/password" ]; then
  [ "$mode" = check ] && exit 1
  openssl rand -hex 24 | install_stdin "$cl/password"
fi
digest=$(sha256sum < "$cl/password" | cut -d' ' -f1)
if ! grep -qx "# password-sha256: $digest" "$am/web.yml" 2>/dev/null; then
  [ "$mode" = check ] && exit 1
  hash=$(htpasswd -niB prometheus < "$cl/password" | cut -d: -f2-)
  printf '# password-sha256: %s\nbasic_auth_users:\n  prometheus: %s\n' "$digest" "$hash" \
    | install_stdin "$am/web.yml"
fi

# 2. SNS: only after the operator placed the [alertmanager] profile.
section=$(awk 'BEGIN { p = 0 } /^\[/ { p = ($0 == "[alertmanager]") } p' "$creds" 2>/dev/null || true)
if ! grep -q '^aws_secret_access_key' <<<"$section"; then
  [ "$mode" = check ] && exit 3
  echo "render-alertmanager: WARN no [alertmanager] profile in $creds; Alertmanager stays off" >&2
  exit 0
fi
printf '%s\n' "$section" | install_stdin "$am/aws-credentials"

account=$(AWS_SHARED_CREDENTIALS_FILE=$creds aws sts get-caller-identity \
  --profile alertmanager --region "$region" --query Account --output text 2>/dev/null || true)
[[ "$account" =~ ^[0-9]{12}$ ]] || { echo "render-alertmanager: sts get-caller-identity failed" >&2; exit 4; }

sed -e "s/@@ACCOUNT@@/$account/g" -e "s/@@REGION@@/$region/g" "$src/alertmanager.yml.tmpl" \
  | install_stdin "$am/alertmanager.yml"
install_stdin "$am/email.tmpl" < "$src/email.tmpl"
exit 0
