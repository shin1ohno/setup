#!/bin/bash
# Scenario test for bin/check-comment-only-diff: fixtures committed in scratch
# git repositories, edited, and checked with the production verifier. Each case
# asserts the exit code and the check id of the FAIL line, so a FAIL for the
# wrong reason (or a missing tool) fails the case.
#
# Mutants at the end remove one check each (sh-canon, K3, K4); each must make
# the cases named next to it fail.
#
#   bash test/bin/check-comment-only-diff.sh            # every case, then the mutants
#   bash test/bin/check-comment-only-diff.sh <case>...  # only these cases, no mutants
#
# The scratch directory is kept under ${TMPDIR:-/tmp}; its path is printed last.
# shellcheck disable=SC2016 # the fixtures are literal script text
set -uo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
V="$repo/bin/check-comment-only-diff"
T=$(mktemp -d "${TMPDIR:-/tmp}/check-comment-only-diff-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@x GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@x
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
CORPUS_LIMIT_SECONDS=120

# Comment-only and trailing counts of every bin/ file at a4677caf (plan section
# 2), keyed by the blob it had there: blob, comment-only, trailing, path.
COUNT_TABLE=$(cat <<'TABLE'
5a5d9eb3e329a98b1098725324be3e2b665a5ab5 2 0 bin/ai-memory-checkout
b194b71c0c6b80d538d3f792a49d7ffead91b9cd 44 1 bin/apply-pve-lxcs
85545c609480f013a302817340036cc5814a21ac 127 4 bin/audit-cookbook-reachability
932767424be25e754e432ddd5025012d6e3eb518 4 5 bin/bench-session-search
5bc00cc47168fbb802dfe216afabd28f397b5f38 79 2 bin/bootstrap-lxc-creds
a6364d61eaaf791816733b9e01e585c841c5c032 156 3 bin/build-instructions
07ad0d942054438445cea04cff64826ee8597984 1 0 bin/bump-session-search
292df350feecd09f59b5d78fd2a46ca1f9f7c53e 29 0 bin/check-ai-memory-pin
ec384996e87faf3a37822731bdfb2901cb63db19 23 0 bin/check-host-configs
28e31b7973a48e87e40511442b26ac2128160bab 70 1 bin/check-memory-v2-manifest
abee334e8812ff53ceb0222b6f6b02e4a90d18dc 23 0 bin/converge
7115abb782775b39fc23b8923fe5fc5e9c93158a 0 0 bin/cookbook
1d8c704f8cefd775957f426fb716d2c85de5d3ff 0 0 bin/cos-controller
81609057146ef6572c2428b9d59cd0b4f9f3f961 50 0 bin/doctor
9deadb9aa06a0a73af66f6991dc1ae4b4f14be46 52 0 bin/fleet-apply
cb4b3f7718082860c4e879c4672ed31067ecef00 89 0 bin/fleet-catalog
0a544afbf1021987b2a527b7c1d4aa6473bce2bc 108 0 bin/fleet-pin
b16744745af2bf1d110c6a180a5463454f162273 100 2 bin/fleet-plan
9f61c367a9ea8720b892982539561a2a7eacb5ae 11 0 bin/fleet-self
ca4e46834193e856526cd82d1f80bc1e75292955 33 1 bin/fleet-verify
4dbc4795c18995d7d45d9d7c138c724ae19c0574 4 0 bin/instruction-usage
aea38fc83892582f899cf030e9935a8f5ef1d198 36 0 bin/issue-apm-api-keys.sh
c7ce947f11e87605f62d58bfaca2100f59f9fe25 2 0 bin/kit-canary
56a0a4dccb562e5ae36f6915d66377abbd0770d2 2 1 bin/lib/session-search-artifact.sh
60f358beef9e328908d846de13499558159d0381 0 0 bin/lib/session-search-conformance.py
890c80cbf37af78253925ad7abe765c3edcf6ed7 2 0 bin/lib/session-search-era.sh
23096a4a9ec1fdc0411af8ce0152f6d54e506fc0 2 0 bin/lint-claude-config
cc3372aa5b574a5456ef6599f33a4922a33b5718 435 18 bin/lint-cookbooks
0484801b6598a9572e23cd4c12fcc7c8c91407bb 18 0 bin/migrate-gpg-to-ssm.sh
e051978fcc7c3c7f428ae0e976f2f589c42c1587 1 0 bin/prepare-git-instruction-canary
60de4ad3592ae6a1c9d0ecc3c5c1eccc966a3115 39 0 bin/register-mcp-prober
59261f3a0e0ff70018fd428eec8d5b6ef596f063 56 1 bin/register-memory-mirror
860e8db2eea2bd1f40da50c65a31bf1b96bb5710 52 1 bin/register-session-search
25acb2e5b3507b4ba40cd896746f8a847ded2399 0 0 bin/setup
e2feeb38702e60f4bf1ed29fd05b7bf0e9e72c07 1 0 bin/setup-claude-cloud
0d37746d7b852788d89252980c204871738baa0f 3 0 bin/skill-usage
33444a7ec16deb60d27648ebd3174be57af9c91d 37 0 bin/test-build-instructions
342957b925c585e63bed41db1b65f0c47030f1ed 6 0 bin/test-claude-container-reach
4c4dcd6ba20af5342fdedc68220e8ce1e78be3cd 47 0 bin/test-claude-distribution
75757ae2b0ea5f493fd7331749d156e280c8cde1 0 0 bin/test-cloud-setup
be629c1730e3997defa55b2ebf28e473b4214cc3 0 1 bin/test-git-instruction-canary
00d7d69ed74775012ec70483d84a8e2519d7f8bc 3 0 bin/test-instruction-usage
63a22b1370b41dbae1abb6a92b861f19a27255b5 1 0 bin/test-kit-canary
23cfbc3393ea174d88fbc936347c61b71102dcae 5 0 bin/test-shell-completion
ff8422e9447dc7c921fa965e5995397e4c0c7bd4 0 1 bin/test-skill-usage
04662e51968e8751ee5cd3a8757d53783f1a61b7 36 0 bin/test-worker-floor-guard
f78f2357276403668765ebf2dd0ed31430ae27cc 22 1 bin/test-worker-profiles
b193ca62436283759921dee7d7d07b0b9f341619 8 1 bin/test-worker-profiles-recipe
daf06721931472d4767d955794c8b8390ba26e6e 27 0 bin/worker-profile
TABLE
)

new_repo() {
  local d
  d=$(mktemp -d "$T/$1.XXXXXX")
  git -C "$d" init -q
  mkdir -p "$d/bin"
  echo "$d"
}

commit_base() {
  git -C "$1" add -A && git -C "$1" commit -qm base && git -C "$1" tag base
}

edit() {
  python3 - "$@" <<'PY'
import sys
path, old, new = sys.argv[1:4]
with open(path, encoding="utf-8", newline="") as f:
    text = f.read()
if old not in text:
    sys.exit(f"edit does not apply: {old!r} is not in {path}")
with open(path, "w", encoding="utf-8", newline="") as f:
    f.write(text.replace(old, new, 1))
PY
}

drop_line() { edit "$1" $'\n'"$2"$'\n' $'\n'; }

run_v() {
  local d=$1
  shift
  (cd "$d" && "$V" "$@") > "$d.out" 2>&1
  echo $? > "$d.rc"
}

show() { echo "  got rc=$(< "$1.rc"):"; sed 's/^/    /' "$1.out"; }

expect_ok() {
  local d=$1 path=$2 removed=$3
  shift 3
  run_v "$d" --base base "$@"
  if [[ $(< "$d.rc") == 0 ]] && grep -qE "^OK $path lang=[a-z]+ comment_lines before=[0-9]+ after=[0-9]+ removed=$removed\$" "$d.out"; then
    return 0
  fi
  echo "  expected: OK $path ... removed=$removed"
  show "$d"
  return 1
}

expect_fail() {
  local d=$1 path=$2 id=$3
  shift 3
  run_v "$d" --base base "$@"
  if [[ $(< "$d.rc") == 1 ]] && grep -q "^FAIL $path $id: " "$d.out"; then
    return 0
  fi
  echo "  expected: FAIL $path $id"
  show "$d"
  return 1
}

# ---- fixtures ----------------------------------------------------------------
py_fixture() {
  cat > "$1/bin/sample-py" <<'EOF'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Sample tool."""
import sys

# full-line comment
def main():
    """Return zero."""
    value = "a"  # trailing comment
    return 0


sys.exit(main())
EOF
  commit_base "$1"
}

rb_fixture() {
  cat > "$1/bin/sample-rb" <<'EOF'
#!/usr/bin/env ruby
# frozen_string_literal: true

# full-line comment
=begin
block comment
=end
NAME = "x" # trailing
text = <<~EOS
  line one
  # not a comment
EOS
puts NAME, text
exit 1
EOF
  commit_base "$1"
}

sh_fixture() {
  cat > "$1/bin/sample-sh" <<'EOF'
#!/bin/bash
# full-line comment
set -euo pipefail
name="$1" # trailing
cat <<'TXT'
# inside heredoc
TXT
printf '%s\n' "$name" one \
# c
two
exit 2
EOF
  commit_base "$1"
}

# ---- cases -------------------------------------------------------------------
case_py_ok() {
  local d; d=$(new_repo py-ok); py_fixture "$d"
  drop_line "$d/bin/sample-py" "# full-line comment"
  edit "$d/bin/sample-py" "  # trailing comment" ""
  expect_ok "$d" bin/sample-py 2
}
case_py_neg() {
  local d; d=$(new_repo py-neg); py_fixture "$d"
  edit "$d/bin/sample-py" "return 0" "return 1"
  expect_fail "$d" bin/sample-py py-tokens
}
case_py_quote() {
  local d; d=$(new_repo py-quote); py_fixture "$d"
  edit "$d/bin/sample-py" '"a"' "'a'"
  expect_fail "$d" bin/sample-py py-tokens
}
case_py_doc() {
  local d; d=$(new_repo py-doc); py_fixture "$d"
  drop_line "$d/bin/sample-py" '    """Return zero."""'
  expect_fail "$d" bin/sample-py py-tokens
}
case_py_cookie() {
  local d; d=$(new_repo py-cookie); py_fixture "$d"
  drop_line "$d/bin/sample-py" "# -*- coding: utf-8 -*-"
  expect_fail "$d" bin/sample-py K2
}
case_rb_ok() {
  local d; d=$(new_repo rb-ok); rb_fixture "$d"
  drop_line "$d/bin/sample-rb" "# full-line comment"
  edit "$d/bin/sample-rb" $'=begin\nblock comment\n=end\n' ""
  edit "$d/bin/sample-rb" ' # trailing' ""
  expect_ok "$d" bin/sample-rb 5
}
case_rb_neg() {
  local d; d=$(new_repo rb-neg); rb_fixture "$d"
  edit "$d/bin/sample-rb" "exit 1" "exit 2"
  expect_fail "$d" bin/sample-rb rb-tokens
}
case_rb_magic() {
  local d; d=$(new_repo rb-magic); rb_fixture "$d"
  drop_line "$d/bin/sample-rb" "# frozen_string_literal: true"
  expect_fail "$d" bin/sample-rb K2
}
case_rb_heredoc() {
  local d; d=$(new_repo rb-heredoc); rb_fixture "$d"
  drop_line "$d/bin/sample-rb" "  # not a comment"
  expect_fail "$d" bin/sample-rb rb-tokens
}
case_rb_end() {
  local d; d=$(new_repo rb-end)
  printf '#!/usr/bin/env ruby\n# comment\nputs 1\n__END__\ndata\n' > "$d/bin/sample-rb"
  commit_base "$d"
  drop_line "$d/bin/sample-rb" "# comment"
  expect_fail "$d" bin/sample-rb rb-end
}
case_sh_ok() {
  local d; d=$(new_repo sh-ok); sh_fixture "$d"
  drop_line "$d/bin/sample-sh" "# full-line comment"
  edit "$d/bin/sample-sh" ' # trailing' ""
  expect_ok "$d" bin/sample-sh 2
}
case_sh_neg() {
  local d; d=$(new_repo sh-neg); sh_fixture "$d"
  edit "$d/bin/sample-sh" "exit 2" "exit 3"
  expect_fail "$d" bin/sample-sh sh-canon
}
case_sh_quote() {
  local d; d=$(new_repo sh-quote); sh_fixture "$d"
  edit "$d/bin/sample-sh" '"$1"' '$1'
  expect_fail "$d" bin/sample-sh sh-canon
}
case_sh_heredoc() {
  local d; d=$(new_repo sh-heredoc); sh_fixture "$d"
  drop_line "$d/bin/sample-sh" "# inside heredoc"
  expect_fail "$d" bin/sample-sh sh-canon
}
case_sh_continuation() {
  local d; d=$(new_repo sh-continuation); sh_fixture "$d"
  drop_line "$d/bin/sample-sh" "# c"
  expect_fail "$d" bin/sample-sh sh-canon
}
case_sh_shebang() {
  local d; d=$(new_repo sh-shebang); sh_fixture "$d"
  edit "$d/bin/sample-sh" "#!/bin/bash" "#!/usr/bin/env bash"
  expect_fail "$d" bin/sample-sh K1
}

usage_fixture() {
  cat > "$1/bin/sample-usage" <<'EOF'
#!/usr/bin/env bash
# sample-usage prints this header as its usage.
#
# Usage: sample-usage [--help]

usage() { sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
# a comment after the header
[ "${1:-}" = --help ] && usage
exit 0
EOF
  commit_base "$1"
}
case_self_read() {
  local d e; d=$(new_repo self-read); usage_fixture "$d"
  drop_line "$d/bin/sample-usage" "#"
  expect_fail "$d" bin/sample-usage K3 || return 1
  e=$(new_repo self-read-after); usage_fixture "$e"
  drop_line "$e/bin/sample-usage" "# a comment after the header"
  expect_ok "$e" bin/sample-usage 1
}
case_self_read_other() {
  local d; d=$(new_repo self-read-other)
  printf '#!/bin/bash\n# prints itself\n# extra comment\ncat "$0"\n' > "$d/bin/sample-cat"
  commit_base "$d"
  drop_line "$d/bin/sample-cat" "# extra comment"
  expect_fail "$d" bin/sample-cat K3
}
case_directive() {
  local d; d=$(new_repo directive)
  printf '#!/bin/bash\nhost=$1\n# shellcheck disable=SC2029\nssh "$host" "echo $host"\n' > "$d/bin/sample-ssh"
  commit_base "$d"
  drop_line "$d/bin/sample-ssh" "# shellcheck disable=SC2029"
  expect_fail "$d" bin/sample-ssh K4 || return 1
  expect_ok "$d" bin/sample-ssh 1 --allow-directive 'bin/sample-ssh:SC2029'
}
protected_fixture() {
  local i
  {
    printf '#!/usr/bin/env ruby\n# frozen_string_literal: true\n#\n'
    for i in 4 5 6 7 8 9 10 11 12; do printf '# check %s: rule text\n' "$i"; done
    printf '\nrequire "json"\n# body comment\nputs JSON.generate([1])\n'
  } > "$1/bin/lint-cookbooks"
  commit_base "$1"
}
case_protected() {
  local d e
  d=$(new_repo protected); protected_fixture "$d"
  edit "$d/bin/lint-cookbooks" "# check 10: rule text" "# check 10: other text"
  expect_fail "$d" bin/lint-cookbooks K5 || return 1
  e=$(new_repo protected-after); protected_fixture "$e"
  drop_line "$e/bin/lint-cookbooks" "# body comment"
  expect_ok "$e" bin/lint-cookbooks 1
}
case_status() {
  local d f
  d=$(new_repo status)
  for f in gone moved modechange; do printf '#!/bin/bash\n# %s\necho %s\n' "$f" "$f" > "$d/bin/$f"; done
  commit_base "$d"
  mv "$d/bin/gone" "$T/status-gone.$$"
  git -C "$d" mv bin/moved bin/renamed
  chmod 755 "$d/bin/modechange"
  printf '#!/bin/bash\necho new\n' > "$d/bin/added"
  git -C "$d" add -A
  run_v "$d" --base base
  local bad=0
  [[ $(< "$d.rc") == 1 ]] || bad=1
  for f in "bin/gone status" "bin/renamed status" "bin/modechange mode" "bin/added status"; do
    grep -q "^FAIL $f: " "$d.out" || { echo "  expected: FAIL $f"; bad=1; }
  done
  grep -q '^files=4 ok=0 fail=4 ' "$d.out" || bad=1
  [[ $bad == 0 ]] || show "$d"
  return $bad
}
case_clean() {
  local d; d=$(new_repo clean); sh_fixture "$d"
  run_v "$d" --base HEAD
  [[ $(< "$d.rc") == 0 ]] && grep -qx 'files=0 ok=0 fail=0 removed=0' "$d.out" && return 0
  show "$d"; return 1
}

head_count() {
  [[ -s $T/head-count.txt ]] && return 0
  local files
  mapfile -t files < <(git -C "$repo" ls-files bin)
  (cd "$repo" && "$V" --count "${files[@]}") > "$T/head-count.txt" 2>&1 || { sed 's/^/    /' "$T/head-count.txt"; return 1; }
}

case_count() {
  local d skipped=0 compared=0 bad=0 sha co tr f row got_co got_tr
  d=$(new_repo count)
  while read -r sha co tr f; do
    if git -C "$repo" cat-file -e "$sha" 2>/dev/null; then
      mkdir -p "$d/$(dirname "$f")"
      git -C "$repo" cat-file blob "$sha" > "$d/$f"
    else
      echo "  SKIP $f: its a4677caf blob $sha is not in this clone"
      skipped=$((skipped + 1))
    fi
  done <<< "$COUNT_TABLE"
  commit_base "$d"
  (cd "$d" && "$V" --count bin) > "$d.count" 2>&1 || { echo "  --count failed"; sed 's/^/    /' "$d.count"; return 1; }
  while read -r sha co tr f; do
    [[ -e $d/$f ]] || continue
    row=$(grep "^$f " "$d.count")
    got_co=$(sed -nE 's/.* comment_only=([0-9]+) .*/\1/p' <<< "$row")
    got_tr=$(sed -nE 's/.* trailing=([0-9]+) .*/\1/p' <<< "$row")
    compared=$((compared + 1))
    if [[ $got_co != "$co" || $got_tr != "$tr" ]]; then
      echo "  MISMATCH $f: section 2 comment_only=$co trailing=$tr, verifier comment_only=$got_co trailing=$got_tr"
      bad=$((bad + 1))
    fi
  done <<< "$COUNT_TABLE"
  echo "  count: compared=$compared skipped=$skipped mismatches=$bad"
  [[ $bad == 0 && $compared -gt 0 && $((compared + skipped)) == 49 ]]
}

case_self_read_facts() {
  head_count || return 1
  local sed_files closed
  sed_files=$(awk '/ self_read=sed /{print $1}' "$T/head-count.txt" | sort | tr '\n' ' ')
  closed=$(awk '/ self_read=closed /{print $1}' "$T/head-count.txt" | tr '\n' ' ')
  echo "  self_read=sed: $sed_files"
  echo "  self_read=closed: ${closed:-none}"
  [[ $sed_files == "bin/apply-pve-lxcs bin/bootstrap-lxc-creds bin/converge bin/fleet-apply " && -z $closed ]]
}

strip_comments() {
  python3 - "$@" <<'PY'
import sys
from pathlib import Path
root, rows_file, *wanted = sys.argv[1:]
wanted = set(wanted)
changed = 0
for row in Path(rows_file).read_text().splitlines():
    parts = row.split()
    if not parts or parts[0] not in wanted:
        continue
    kv = dict(p.split("=", 1) for p in parts[1:] if "=" in p)
    items = lambda v: [] if v == "-" else v.split(",")
    keep = {int(x) for x in items(kv["keep_at"])}
    drop = {int(x) for x in items(kv["comment_only_at"])} - keep
    cut = {int(l): int(c) for l, c in (x.split(":") for x in items(kv["trailing_at"])) if int(l) not in keep}
    path = Path(root) / parts[0]
    with open(path, encoding="utf-8", newline="") as f:
        text = f.read()
    out = []
    for i, line in enumerate(text.split("\n"), 1):
        if i in drop:
            continue
        out.append(line[: cut[i]].rstrip() if i in cut else line)
    new = "\n".join(out)
    if new != text:
        with open(path, "w", encoding="utf-8", newline="") as f:
            f.write(new)
        changed += 1
print(changed)
PY
}

case_corpus_pos() {
  head_count || return 1
  local d f files=() changed start end ms
  d=$(new_repo corpus-pos)
  while read -r _ co tr f; do
    (( co + tr > 0 )) || continue
    [[ -e $repo/$f ]] || continue
    files+=("$f")
    mkdir -p "$d/$(dirname "$f")"
    cp -p "$repo/$f" "$d/$f"
  done <<< "$COUNT_TABLE"
  commit_base "$d"
  changed=$(strip_comments "$d" "$T/head-count.txt" "${files[@]}") || return 1
  start=${EPOCHREALTIME/./}
  if [[ -x /usr/bin/time ]] && /usr/bin/time -v true > /dev/null 2>&1; then
    (cd "$d" && /usr/bin/time -v -o "$d.time" "$V" --base base) > "$d.out" 2>&1
  else
    (cd "$d" && "$V" --base base) > "$d.out" 2>&1
  fi
  echo $? > "$d.rc"
  end=${EPOCHREALTIME/./}
  ms=$(( (end - start) / 1000 ))
  [[ -s $d.time ]] && grep -E 'Elapsed \(wall clock\)|Maximum resident' "$d.time" | sed 's/^[[:space:]]*/  time -v: /'
  echo "  corpus-pos: in-scope files=${#files[@]} stripped=$changed wall=${ms} ms (limit ${CORPUS_LIMIT_SECONDS} s)"
  tail -1 "$d.out" | sed 's/^/  /'
  if [[ $(< "$d.rc") == 0 ]] && grep -qx "files=$changed ok=$changed fail=0 removed=[0-9]*" "$d.out" \
     && (( changed > 0 && ms < CORPUS_LIMIT_SECONDS * 1000 )); then
    return 0
  fi
  grep -v '^OK ' "$d.out" | sed 's/^/    /'
  return 1
}

case_corpus_neg() {
  local d bad=0
  d=$(new_repo corpus-neg)
  for f in bin/fleet-pin bin/fleet-apply bin/worker-profile; do cp -p "$repo/$f" "$d/$f"; done
  commit_base "$d"
  edit "$d/bin/fleet-pin" "exit 1" "exit 2" || return 1
  edit "$d/bin/fleet-apply" "exit 2" "exit 3" || return 1
  edit "$d/bin/worker-profile" "return 0" "return 1" || return 1
  run_v "$d" --base base
  [[ $(< "$d.rc") == 1 ]] || bad=1
  for f in "bin/fleet-pin rb-tokens" "bin/fleet-apply sh-canon" "bin/worker-profile py-tokens"; do
    grep -q "^FAIL $f: " "$d.out" || { echo "  expected: FAIL $f"; bad=1; }
  done
  [[ $bad == 0 ]] || show "$d"
  return $bad
}

CASES=(py-ok py-neg py-quote py-doc py-cookie rb-ok rb-neg rb-magic rb-heredoc rb-end
       sh-ok sh-neg sh-quote sh-heredoc sh-continuation sh-shebang self-read self-read-other
       directive protected status clean count self-read-facts corpus-pos corpus-neg)

failures=0
run_case() {
  local fn="case_${1//-/_}"
  if ! declare -F "$fn" > /dev/null; then echo "FAIL $1: no such case"; failures=$((failures + 1)); return; fi
  if "$fn"; then echo "PASS $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi
}

mutant() {
  local name=$1 def=$2 m
  shift 2
  m="$T/mutant-$name/check-comment-only-diff"
  mkdir -p "${m%/*}"
  cp "$repo/bin/check-comment-only-diff" "$m"
  if ! edit "$m" "$def"$'\n' "$def"$'\n'"    return None"$'\n'; then
    echo "FAIL mutant $name: does not apply"; failures=$((failures + 1)); return
  fi
  local c
  for c in "$@"; do
    if (V=$m; "case_${c//-/_}") > "$T/mutant-$name/$c.log" 2>&1; then
      echo "FAIL mutant $name survived $c"; failures=$((failures + 1))
    else
      echo "PASS mutant $name killed by $c ($(grep -m1 -oE '(OK|FAIL) bin/[^ ]+ [^ ]+' "$T/mutant-$name/$c.log" || echo 'see log'))"
    fi
  done
}

if (( $# )); then
  for c in "$@"; do run_case "$c"; done
else
  for c in "${CASES[@]}"; do run_case "$c"; done
  mutant sh-canon 'def compare_bash(before, after):' sh-neg sh-quote sh-heredoc sh-continuation
  mutant K3 'def check_self_read(lang, before, after):' self-read self-read-other
  mutant K4 'def check_directives(rel, before, after, allowed):' directive
fi

if (( failures )); then echo "check-comment-only-diff test: $failures failure(s)"; exit 1; fi
echo "check-comment-only-diff test: all passed"
