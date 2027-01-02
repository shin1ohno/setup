#!/usr/bin/env bash
# Runs restic-backup.sh against stub aws and restic and checks that only a
# complete run of fresh sources by the right identity records a success.
set -euo pipefail
script=$(cd "$(dirname "$0")/.." && pwd)/files/restic-backup.sh
tmp=$(mktemp -d)
mkdir -p "$tmp/bin" "$tmp/src" "$tmp/textfile"
echo data >"$tmp/src/file"
mkdir -p "$tmp/ledger/task/clone/.git" "$tmp/ledger/task/bare.git" "$tmp/ledger/task/records" "$tmp/ledger/task/[a]*/.git"
# A directory name that would inject the line "$tmp/src" into the patterns.
mkdir -p "$tmp/ledger/task/x
$tmp/src
y/.git"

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
if [ "$1" = backup ]; then
  prev=
  for a; do
    [ "$prev" != --exclude-file ] || [ ! -f "$a" ] || cat "$a" >>"$STUB_LOG.excluded"
    prev=$a
  done
fi
[ "$1" != backup ] || exit "${STUB_BACKUP_RC:-0}"
STUB
chmod +x "$tmp/bin/aws" "$tmp/bin/restic"
config() { # sources fresh nonempty
  printf 'MACHINE="m1"\nSOURCES="%s"\nFRESH="%s"\nNONEMPTY="%s"\n' "$1" "$2" "$3" >"$tmp/env"
}
config "$tmp/src" "$tmp/src" ""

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

export CLONE_ROOTS="$tmp/ledger"
run || fail "a good run failed"
for kept_out in clone bare.git; do
  grep -qx "$tmp/ledger/task/$kept_out" "$tmp/log.excluded" || fail "$kept_out is not left out"
done
! grep -qxF "$tmp/src" "$tmp/log.excluded" || fail "a directory name injected a pattern"
grep -qxF "$tmp/ledger/task/\[a\]\*" "$tmp/log.excluded" || fail "pattern characters are not escaped"
! grep -qE '/(task|records)$' "$tmp/log.excluded" || fail "ledger records are left out"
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

mkdir -p "$tmp/empty"
: >"$tmp/empty-file"
ln -s src "$tmp/link"
ln -s src/file "$tmp/file-link"
config "$tmp/src $tmp/src/file $tmp/empty" "" "$tmp/src"
run || fail "a file source, or an empty directory not in NONEMPTY, failed the run"
grep -qx backup "$tmp/log" || fail "a file source was not backed up"
printf 'MACHINE="m1"\nSOURCES="%s"\nFRESH=""\n' "$tmp/src" >"$tmp/env"
run || fail "a config without NONEMPTY failed the run"

refuse() { # description, message, sources, nonempty
  config "$3" "" "$4"
  if run; then fail "$1 passed"; fi
  grep -qF "restic-backup: $2" "$tmp/out" || fail "$1 failed for another reason"
  [ ! -s "$tmp/log" ] || fail "$1 reached restic"
}
refuse "an empty file" "$tmp/empty-file is missing or empty" "$tmp/empty-file" ""
refuse "a missing source" "$tmp/none is missing or empty" "$tmp/src $tmp/none" ""
refuse "a linked directory" "$tmp/link is a symlink" "$tmp/link" ""
refuse "a linked directory with trailing slashes" "$tmp/link is a symlink" "$tmp/link//" ""
refuse "a linked file" "$tmp/file-link is a symlink" "$tmp/file-link" ""
refuse "an empty NONEMPTY directory" "no file under $tmp/empty" "$tmp/empty" "$tmp/empty"
refuse "a missing NONEMPTY directory" "no file under $tmp/none" "$tmp/src" "$tmp/none"

echo "ok: restic-backup records success only for a complete, fresh run"
