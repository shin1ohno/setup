#!/usr/bin/env bash
# Runs restic-backup.sh against stub aws and restic and checks that only a
# complete run of fresh sources by the right identity records a success.
set -euo pipefail
script=$(cd "$(dirname "$0")/.." && pwd)/files/restic-backup.sh
tmp=$(mktemp -d)
mkdir -p "$tmp/bin" "$tmp/src" "$tmp/textfile"
echo data >"$tmp/src/file"

cat >"$tmp/bin/aws" <<'STUB'
#!/bin/sh
case "$*" in
  *get-caller-identity*) echo "arn:aws:iam::1:user/fleet/${STUB_IDENTITY:-m1}" ;;
  *) echo stub ;;
esac
STUB
cat >"$tmp/bin/restic" <<'STUB'
#!/bin/sh
echo "$1" >>"$STUB_LOG"
[ "$1" != backup ] || exit "${STUB_BACKUP_RC:-0}"
STUB
chmod +x "$tmp/bin/aws" "$tmp/bin/restic"
printf 'MACHINE="m1"\nSOURCES="%s"\nFRESH="%s"\n' "$tmp/src" "$tmp/src" >"$tmp/env"

# The script prepends /usr/local/bin, so the stubs are injected ahead of it.
sed "s|^export PATH=.*|export PATH=\"$tmp/bin:\$PATH\"|" "$script" >"$tmp/run.sh"
run() {
  : >"$tmp/log"
  env RESTIC_BACKUP_ENV="$tmp/env" TEXTFILE_DIR="$tmp/textfile" STUB_LOG="$tmp/log" "$@" \
    sh "$tmp/run.sh" >"$tmp/out" 2>&1
}
stamp() { sed -n 's/^restic_backup_last_success_timestamp_seconds{[^}]*} //p' "$tmp/textfile/restic-backup.prom"; }
status() { sed -n 's/^restic_backup_last_exit_status{[^}]*} //p' "$tmp/textfile/restic-backup.prom"; }
fail() { echo "FAIL: $*"; cat "$tmp/out"; exit 1; }

run || fail "a good run failed"
first=$(stamp)
[ "$(status)" = 0 ] && [ "$first" -gt 0 ] && grep -qx forget "$tmp/log" || fail "a good run is not recorded"

if run STUB_IDENTITY=other; then fail "another identity was accepted"; fi
[ ! -s "$tmp/log" ] || fail "another identity reached restic"

if run STUB_BACKUP_RC=3; then fail "an incomplete snapshot passed"; fi
[ "$(status)" = 3 ] && [ "$(stamp)" = "$first" ] || fail "a failed run moved the success time"
! grep -qx forget "$tmp/log" || fail "forget ran after a failed backup"

touch -d '10 days ago' "$tmp/src/file"
if run; then fail "a stale source passed"; fi
! grep -qx backup "$tmp/log" || fail "a stale source was backed up"

echo "ok: restic-backup records success only for a complete, fresh run"
