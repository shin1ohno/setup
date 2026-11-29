#!/usr/bin/env bash

# Black-box tests for hooks/warn-loop-repo-shared-tree.rb (PreToolUse Bash,
# warn-only). Each case pipes a Bash tool payload to the hook the way ruby-shim
# runs it (ruby -E UTF-8) under a throwaway HOME with a scratch loop-repo
# registry (LOOP_REPOS_FILE), and asserts exit 0 plus either the warning naming
# the loop repo on stdout or an empty stdout.
#
# Warned: a literal -C or cd into the loop repo; a plain mutation in its cwd;
# -C through a variable the command assigns (`d=<loop>; git -C $d commit`) and
# its quoted form; the ~/ form; a mutation whose -C cannot be resolved while
# the command names the loop repo, or while the cwd is the loop repo; the
# committing wrapper bin/bump-* by absolute path and relative to the cwd.
# Silent: worktree paths (-C and wrapper); another repo named by -C even from
# the loop repo's cwd; an unresolvable -C from another cwd; non-mutations
# (log, status, worktree add); git text inside data (`echo "git commit"`); no
# registry; an empty command or invalid JSON.
# Fallback: without hooks/git-command.rb beside it the hook still warns on a
# literal -C through the old regex resolution.
#
# Usage: test-warn-loop-repo-shared-tree.sh [hooks-dir]   (exit 1 on failure)

set -uo pipefail
case "${1:-}" in
  "") HOOKS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) ;;
  /*) HOOKS="$1" ;;
  *) HOOKS="$PWD/$1" ;;
esac
HOOK="$HOOKS/warn-loop-repo-shared-tree.rb"
# Resolve the real interpreter once: a version-manager shim on PATH can fail
# once HOME points at a throwaway directory.
RUBY="${RUBY:-$(ruby -e 'print RbConfig.ruby')}"
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
mkdir -p "$D/home/loop/bin" "$D/home/loop/.claude/worktrees/w/bin" "$D/home/other" "$D/nolib"
L="$D/home/loop"
O="$D/home/other"
printf '{"repos": ["~/loop"]}\n' > "$D/loop-repos.json"
cp "$HOOK" "$D/nolib/warn-loop-repo-shared-tree.rb"
pass=0; fail=0
ok() { pass=$((pass+1)); printf 'ok   %-62s %s\n' "$1" "$2"; }
bad() { fail=$((fail+1)); printf 'FAIL %-62s %s\n' "$1" "$2"; }

# fill <template>: @L@ -> loop repo, @O@ -> other repo
fill() { local s="$1"; s="${s//@L@/$L}"; printf '%s' "${s//@O@/$O}"; }

# run <hook> <command> <cwd> [registry]: sets rc and out.
run() {
  local json
  json=$("$RUBY" -rjson -e 'print JSON.generate("session_id" => "t", "tool_name" => "Bash",
    "tool_input" => { "command" => ARGV[0] }, "cwd" => ARGV[1])' "$2" "$3")
  out=$(cd "$3" && printf '%s' "$json" | HOME="$D/home" LOOP_REPOS_FILE="${4:-$D/loop-repos.json}" \
    "$RUBY" -E UTF-8 "$1" 2>"$D/stderr")
  rc=$?
  [ -s "$D/stderr" ] && out="stderr: $(cat "$D/stderr") | $out"
}

expect_warn() { # expect_warn <name> <command-template> [cwd] [hook]
  run "${4:-$HOOK}" "$(fill "$2")" "${3:-$O}"
  if [ "$rc" -eq 0 ] && [[ "$out" == *"WARNING: this git mutation targets $L,"* ]]; then
    ok "$1" "WARN"
  else
    bad "$1" "want=WARN got rc=$rc :: ${out:0:160}"
  fi
}

expect_silent() { # expect_silent <name> <command-template> [cwd] [registry]
  run "$HOOK" "$(fill "$2")" "${3:-$O}" "${4:-}"
  if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
    ok "$1" "SILENT"
  else
    bad "$1" "want=SILENT got rc=$rc :: ${out:0:160}"
  fi
}

echo "== warned"
expect_warn "literal -C into the loop repo" 'git -C @L@ commit -m x'
expect_warn "cd into the loop repo, then add" 'cd @L@ && git add x'
expect_warn "plain add in the loop repo's cwd" 'git add x' "$L"
expect_warn "-C through an assigned variable" 'd=@L@; git -C $d commit -m x'
expect_warn "-C through a quoted assigned variable" 'r="@L@"; git -C "$r" checkout -b x origin/main'
expect_warn "assigned variable, heredoc message" "d=@L@; git -C \$d commit -q -F - <<'EOF'
msg
EOF"
expect_warn "-C in the ~/ form" 'git -C ~/loop commit -m x'
expect_warn "unresolved -C while the command names the loop" 'git -C "$X" add @L@/f'
expect_warn "unresolved -C from the loop repo's cwd" 'git -C "$UNSET" add x' "$L"
expect_warn "committing wrapper by absolute path" '@L@/bin/bump-session-search --engine-off h'
expect_warn "committing wrapper relative to the loop cwd" 'bin/bump-session-search abc --hosts h' "$L"

echo "== silent"
expect_silent "-C into a loop worktree" 'git -C @L@/.claude/worktrees/w commit -m x'
expect_silent "cd into a loop worktree, then commit" 'cd @L@/.claude/worktrees/w && git commit -m x'
expect_silent "wrapper inside a loop worktree" '@L@/.claude/worktrees/w/bin/bump-session-search --engine-off h'
expect_silent "-C into another repo from the loop cwd" 'git -C @O@ commit -m x' "$L"
expect_silent "unresolved -C from another cwd" 'git -C "$UNSET" add x'
expect_silent "log in the loop repo" 'cd @L@ && git log --oneline -3'
expect_silent "status in the loop repo" 'git -C @L@ status --porcelain'
expect_silent "worktree add from the loop repo" 'git -C @L@ worktree add @L@/.claude/worktrees/n -b n origin/main'
expect_silent "git text inside echo data" 'echo "git -C @L@ commit -m x"'
expect_silent "no registry file" 'git -C @L@ commit -m x' "$O" "$D/missing.json"
expect_silent "empty command" ''

printf 'not json' | HOME="$D/home" LOOP_REPOS_FILE="$D/loop-repos.json" "$RUBY" -E UTF-8 "$HOOK" >"$D/out" 2>&1
if [ $? -eq 0 ] && [ ! -s "$D/out" ]; then ok "invalid JSON payload" "SILENT"; else bad "invalid JSON payload" "$(cat "$D/out")"; fi

echo "== fallback without git-command.rb"
expect_warn "literal -C still warns through the regex" 'git -C @L@ commit -m x' "$O" "$D/nolib/warn-loop-repo-shared-tree.rb"

echo "---- pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
