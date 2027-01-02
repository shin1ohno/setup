#!/bin/sh
# Daily backup of this machine. Exits non-zero, and keeps the last success
# time unchanged, unless a complete snapshot of non-empty sources was stored.
set -eu
. "${RESTIC_BACKUP_ENV:-/etc/restic-backup/config}"

textfile=${TEXTFILE_DIR:-/var/lib/node_exporter/textfile}
prom="$textfile/restic-backup.prom"
success=$(sed -n 's/^restic_backup_last_success_timestamp_seconds{[^}]*} //p' "$prom" 2>/dev/null || true)

report() { # exit status
  [ -d "$textfile" ] || return 0
  {
    echo "restic_backup_last_exit_status{machine=\"$MACHINE\"} $1"
    echo "restic_backup_last_success_timestamp_seconds{machine=\"$MACHINE\"} ${success:-0}"
  } >"$prom.tmp"
  mv "$prom.tmp" "$prom"
}
clones=
trap 'rc=$?; [ -z "$clones" ] || rm -f "$clones"; [ "$rc" = 0 ] && success=$(date +%s); report "$rc"; exit "$rc"' EXIT
trap 'exit 1' INT TERM

# This machine's own key and nothing else, whatever the caller's environment holds.
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
export HOME=/root AWS_PROFILE=pve-bootstrap-ssm AWS_REGION=ap-northeast-1 AWS_DEFAULT_REGION=ap-northeast-1
export AWS_SHARED_CREDENTIALS_FILE=/root/.aws/credentials AWS_CONFIG_FILE=/root/.aws/config
export PATH="/usr/local/bin:$PATH"

arn=$(aws sts get-caller-identity --query Arn --output text)
case "$arn" in
  *":user/fleet/$MACHINE") ;;
  *) echo "restic-backup: $arn is not fleet/$MACHINE" >&2; exit 1 ;;
esac

# A source is a directory or a non-empty file. restic stores a symlink as a link,
# so a linked source would look like a good backup that holds nothing.
for src in $SOURCES; do
  while [ "${src%/}" != "$src" ]; do src=${src%/}; done
  [ ! -L "$src" ] || { echo "restic-backup: $src is a symlink" >&2; exit 1; }
  [ -d "$src" ] || { [ -f "$src" ] && [ -s "$src" ]; } ||
    { echo "restic-backup: $src is missing or empty" >&2; exit 1; }
done
# For sources that rarely change, where FRESH would fail a healthy machine.
for dir in ${NONEMPTY:-}; do
  [ -n "$(find "$dir" -type f -print -quit)" ] ||
    { echo "restic-backup: no file under $dir" >&2; exit 1; }
done
# An unmounted or abandoned source looks like a small or old one.
for dir in $FRESH; do
  [ -n "$(find "$dir" -type f -mtime -3 -print -quit)" ] ||
    { echo "restic-backup: nothing newer than three days under $dir" >&2; exit 1; }
done

RESTIC_REPOSITORY=$(aws ssm get-parameter --name "/backup/$MACHINE/repository" \
  --query Parameter.Value --output text)
export RESTIC_REPOSITORY
export RESTIC_PASSWORD_COMMAND="aws ssm get-parameter --name /backup/$MACHINE/restic-password --with-decryption --query Parameter.Value --output text"
export RESTIC_CACHE_DIR=/var/cache/restic-backup

# 10 is restic's exit status for "the repository does not exist".
rc=0
restic cat config >/dev/null || rc=$?
case $rc in
  0) ;;
  10) restic init ;;
  *) exit "$rc" ;;
esac

# Git clones that workers leave under the ledger are rebuilt from their remotes;
# the records beside them are kept (owner, 2026-12-24).
# Anyone who can write under the root names these directories, and each name
# becomes a restic pattern: a name with a newline or outer whitespace is not
# listed (so it is backed up), and pattern characters are escaped.
nl='
'
clones=$(mktemp)
for root in ${CLONE_ROOTS:-/home/*/.local/state/deskstack/ledger}; do
  [ -d "$root" ] || continue
  LC_ALL=C find "$root" -mindepth 1 \( -name "*$nl*" -o -name '*[[:space:]]' \) -prune \
    -o \( -name .git -path "$root/*/*" -prune -printf '%h\n' \) \
    -o \( -type d -name '*.git' -prune -print \)
done | LC_ALL=C sed -e 's/[][*?\\]/\\&/g' -e 's/\$/$$/g' >"$clones"

restic unlock
# shellcheck disable=SC2086
restic backup --retry-lock 10m --exclude-caches --exclude-file /etc/restic-backup/excludes \
  --exclude-file "$clones" $SOURCES
restic forget --retry-lock 10m --keep-daily 7 --keep-weekly 5 --keep-monthly 6 --prune
if [ "$(date +%u)" = 7 ]; then
  restic check --retry-lock 10m --read-data-subset=2%
fi
