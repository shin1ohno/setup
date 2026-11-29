#!/usr/bin/env ruby
# frozen_string_literal: true

# PreToolUse (Bash) hook — soft, non-blocking reminder.
#
# When a git mutation (add / commit / checkout / cherry-pick / stash) runs in a
# repository KNOWN to share its working tree with an autonomous loop (the
# loop-repos registry at ~/.claude/loop-repos.json), and the working path is NOT
# a worktree checkout (under .claude/worktrees/ or a *-wt directory), emit a
# reminder to work in a worktree instead of the shared tree. See
# rules/git-commit.md "Re-check after any long-running background operation".
# A wrapper that commits by itself (setup's bin/bump-*) counts as a commit in
# the repo the wrapper lives in.
#
# WARN-ONLY: it never blocks and never raises — any failure prints nothing and
# exits 0. It only *reminds*; it does not deny the tool call.

require "json"

MUTATIONS = %w[add commit checkout cherry-pick stash].freeze
MUTATION_WORD = /\bgit\b[^\n;|&]*\b(?:add|commit|checkout|cherry-pick|stash)\b/.freeze
# Wrappers that run `git commit` themselves, which the git parser cannot see:
# setup's bin/bump-session-search commits in the repo it lives in.
WRAPPER = %r{(?:\A|[\s;&|(])((?:[^\s;&|()'"<>]*/)?bin/bump-[A-Za-z0-9_-]+)(?=[\s;&|)]|\z)}.freeze

# Emit a non-blocking PreToolUse reminder (additionalContext), then exit 0.
def emit(msg)
  puts JSON.generate(
    "hookSpecificOutput" => {
      "hookEventName"     => "PreToolUse",
      "additionalContext" => msg,
    },
  )
end

# Worktree checkouts are the DESIRED state — never warn on them.
def worktree_path?(path)
  path.include?("/.claude/worktrees/") || path.match?(%r{(^|/)[^/]*-wt(/|$)})
end

# Directories the command's git mutations run in, from the parser the commit
# hooks share (hooks/git-command.rb). It follows `cd`, every -C and the
# variables the command assigns, so `d=/repo; git -C $d commit` resolves to
# /repo, and it ignores git text inside data (`echo "git commit"`). Returns
# [dirs, unresolved]; unresolved is true when some mutation's directory is not
# knowable (`git -C "$UNSET" add`, a call inside a nested command string).
def parsed_targets(command, cwd)
  require_relative "git-command"
  dirs = []
  unresolved = false
  GitCommand.parse(command, cwd: cwd).invocations.each do |inv|
    next unless MUTATIONS.include?(inv.subcommand)

    found = inv.dir ? [inv.dir] : inv.dir_candidates
    unresolved = true if found.empty?
    dirs.concat(found)
  end
  [dirs, unresolved]
end

# The resolution used before the parser, kept for when the parser cannot load
# or raises: every `git -C <path>` and every `cd <path>`, paths holding `$` or a
# backtick dropped, the cwd when nothing resolvable remains.
def regex_targets(command, cwd)
  targets = []
  command.scan(/\bgit\b[^\n;|&]*?\s-C[=\s]+(?:"([^"]+)"|'([^']+)'|(\S+))/) do |dq, sq, bare|
    targets << (dq || sq || bare)
  end
  command.scan(/(?:^|[\s;|&])cd\s+(?:"([^"]+)"|'([^']+)'|([^\s;|&]+))/) do |dq, sq, bare|
    targets << (dq || sq || bare)
  end
  targets = targets.compact.reject { |p| p.include?("$") || p.include?("`") }
  targets.empty? ? [cwd] : targets
end

# Loop roots the command text names as a path outside any worktree, in the
# absolute or the ~/ form. Used only for a mutation whose directory the parser
# could not resolve.
def named_roots(command, roots)
  home = Dir.home
  roots.select do |root|
    forms = [root]
    forms << "~#{root.delete_prefix(home)}" if root.start_with?("#{home}/")
    forms.any? do |form|
      command.scan(/#{Regexp.escape(form)}([^\s'";|&()]*)/).any? do |(rest)|
        (rest.empty? || rest.start_with?("/")) && !worktree_path?(root + rest)
      end
    end
  end
end

begin
  data    = JSON.parse($stdin.read)
  command = data.dig("tool_input", "command").to_s
  exit 0 if command.empty?

  cwd = (data["cwd"] || Dir.pwd).to_s

  # Cheap pre-filter: a git mutation word, or a wrapper that commits for you.
  # Only commands that pass it load the parser.
  wrapper_paths = command.scan(WRAPPER).flatten
  mutation_word = command.match?(MUTATION_WORD)
  exit 0 if wrapper_paths.empty? && !mutation_word

  # Load the loop-repo registry: {"repos": [<path>, ...]} or a bare [<path>, ...].
  # A host-local sibling (<registry>.local.json beside it, unmanaged) is unioned
  # in, so a loop repo that must not be named in this public file can still be
  # registered. A file that is absent / unparseable is skipped (fail-safe).
  # LOOP_REPOS_FILE is a test seam.
  registry_path = ENV["LOOP_REPOS_FILE"] || File.join(Dir.home, ".claude", "loop-repos.json")
  roots = [registry_path, registry_path.sub(/\.json\z/, ".local.json")].uniq.flat_map do |path|
    next [] unless File.exist?(path)

    registry = JSON.parse(File.read(path))
    repos = registry.is_a?(Hash) ? registry["repos"] : registry
    repos.is_a?(Array) ? repos.map { |p| File.expand_path(p.to_s) } : []
  rescue StandardError
    []
  end
  exit 0 if roots.empty?

  # A compound command can address several repos (`git -C /a add … && git -C /b
  # commit …`, `cd /a && git add …`); every target counts. Naming the wrong repo
  # trained readers to dismiss this warning (2026-07-08: 11 dismissals on "name
  # mismatch", then HEAD switched twice), so a target is never guessed from the
  # cwd while the command names a loop repo.
  targets = wrapper_paths.map { |path| File.expand_path(path, cwd) }
  if mutation_word
    begin
      dirs, unresolved = parsed_targets(command, cwd)
    rescue StandardError, ScriptError
      dirs = regex_targets(command, cwd)
      unresolved = false
    end
    targets.concat(dirs)
    if unresolved
      named = named_roots(command, roots)
      targets.concat(named.empty? ? [cwd] : named)
    end
  end
  targets = targets.map { |t| File.expand_path(t, cwd) }.reject { |t| worktree_path?(t) }

  loop_root = targets.filter_map { |t| roots.find { |root| t == root || t.start_with?("#{root}/") } }.first
  exit 0 if loop_root.nil?

  emit(
    "WARNING: this git mutation targets #{loop_root}, a repo that shares its " \
    "working tree with an autonomous loop (loop-repos.json). git add/commit/" \
    "checkout/cherry-pick/stash on the shared tree can collide with the loop. " \
    "Per rules/git-commit.md, work in a worktree instead — prefer EnterWorktree " \
    "(repo-internal .claude/worktrees/). If the repo name above differs from " \
    "the repo you think you are operating on, that mismatch is NOT grounds to " \
    "dismiss this warning — check the target repo's own registration in " \
    "~/.claude/loop-repos.json before deciding. Soft reminder; the command is " \
    "NOT blocked.",
  )
rescue StandardError
  # fail-safe: never disturb the tool call
end

exit 0
