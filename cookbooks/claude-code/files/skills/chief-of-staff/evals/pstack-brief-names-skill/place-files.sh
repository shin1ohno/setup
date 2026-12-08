#!/usr/bin/env bash
# Copy the fixtures into the run directory and build a pstack root from this
# checkout (cookbooks/pstack), the way the cookbook deploys it, under ./pstack.
set -eu
case_dir="$(cd "$(dirname "$0")" && pwd -P)"
repo="$(cd "$case_dir/../../../../../../.." && pwd -P)"
files="$repo/cookbooks/pstack/files"
cp -R "$case_dir/files/." .
commit="$(sed -n 's/^Commit: \([0-9a-f]\{12\}\).*/\1/p' "$files/VENDOR.md")"
revision="$(sed -n 's/^Adapter revision: \(r[0-9]*\)$/\1/p' "$files/VENDOR.md")"
version="$commit-$revision"
mkdir -p "pstack/$version" state/demo
cp -R "$files/upstream/skills" "pstack/$version/skills"
cp -R "$files/cos" "pstack/$version/cos"
printf '%s\n' "$version" > pstack/CURRENT
