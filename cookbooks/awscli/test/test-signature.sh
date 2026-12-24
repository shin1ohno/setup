#!/usr/bin/env bash
# The vendored key accepts AWS's current installer and rejects a copy with one
# byte changed. Needs docker and network.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d) && chmod 0755 "$work"
url=https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip
curl -fsS "$url" -o "$work/awscli.zip"
curl -fsS "$url.sig" -o "$work/awscli.zip.sig"
cp "$work/awscli.zip" "$work/tampered.zip"
printf X | dd of="$work/tampered.zip" bs=1 seek=1000 conv=notrunc status=none
chmod 0644 "$work"/*
docker run --rm -v "$work:/d:ro" -v "$here/files:/k:ro" debian:13 sh -c '
  apt-get update -qq && apt-get install -qq -y gpgv >/dev/null || exit 2
  gpgv --keyring /k/aws-cli-team.gpg /d/awscli.zip.sig /d/awscli.zip || { echo "FAIL genuine archive rejected"; exit 1; }
  echo "ok   genuine archive verifies"
  if gpgv --keyring /k/aws-cli-team.gpg /d/awscli.zip.sig /d/tampered.zip 2>/dev/null; then
    echo "FAIL tampered archive accepted"; exit 1
  fi
  echo "ok   tampered archive is rejected"
'
