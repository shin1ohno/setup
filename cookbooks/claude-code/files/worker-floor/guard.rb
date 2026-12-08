#!/usr/bin/env ruby
# frozen_string_literal: true

# PreToolUse (Bash) hook of the profile-floor agent (minimal-load design
# SH1-608, guarantee G3). The Agent tool takes no argv, so an Agent-route
# worker cannot get `--settings worker-floor/impl.json`; this hook applies the
# same Bash deny list instead. The list is read from impl.json beside this file,
# so the two never drift.
#
# Each deny entry is `Bash(<prefix>:*)` (the command or one of its &&, ||, ;,
# | or newline segments starts with <prefix>) or `Bash(<glob>)` (File.fnmatch,
# where * also matches /). A match exits 2 with the entry on stderr, which
# Claude Code shows the model and blocks the call. Unreadable input or an
# unreadable deny list also exits 2: the guard fails closed.
#
# Usage: guard.rb [impl.json]   (stdin: the PreToolUse event JSON)

require "json"

def deny_entries(path)
  JSON.parse(File.read(path)).fetch("permissions").fetch("deny").filter_map do |entry|
    entry[/\ABash\((.*)\)\z/m, 1]
  end
end

def segments(command)
  [command.strip] + command.split(/&&|\|\||[;|\n]/).map(&:strip).reject(&:empty?)
end

def denied_by(entry, segment)
  if entry.end_with?(":*")
    prefix = entry.delete_suffix(":*")
    segment == prefix || segment.start_with?("#{prefix} ")
  else
    File.fnmatch(entry, segment, File::FNM_DOTMATCH)
  end
end

def main(argv, input)
  impl = argv.first || File.join(__dir__, "impl.json")
  entries = deny_entries(impl)
  event = JSON.parse(input)
  return 0 unless event["tool_name"] == "Bash"

  command = event.dig("tool_input", "command").to_s
  segments(command).each do |segment|
    entry = entries.find { |candidate| denied_by(candidate, segment) }
    next unless entry

    warn "worker floor: `#{segment}` matches the denied Bash(#{entry}). Workers do not merge, open, ready or " \
         "reopen pull requests or force-push; report to the controller instead."
    return 2
  end
  0
rescue JSON::ParserError, KeyError, SystemCallError, TypeError, NoMethodError => e
  warn "worker floor guard failed closed: #{e.class}: #{e.message}"
  2
end

exit main(ARGV, $stdin.read) if $PROGRAM_NAME == __FILE__
