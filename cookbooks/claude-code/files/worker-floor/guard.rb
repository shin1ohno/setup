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
# Claude Code shows the model and blocks the call.
#
# The guard fails closed: unreadable input, an unreadable deny list, a command
# over MAX_COMMAND_BYTES and any exception at all exit 2. Claude Code treats
# every other exit code, a timeout and a hook that cannot start as a
# non-blocking error and runs the command, so the hook entry in
# worker-profiles.rb also sets `onFailure: block` and a timeout.
#
# Usage: guard.rb [impl.json]   (stdin: the PreToolUse event JSON)

# 64 KiB. The largest of 20 269 real worker commands was 42 598 bytes (p99
# 6 844), and the guard scans a 64 KiB command in well under a second, so the
# cap refuses no real command and keeps every scan far inside the hook timeout.
MAX_COMMAND_BYTES = 65_536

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

def main(argv, stdin)
  require "json"
  impl = argv.first || File.join(__dir__, "impl.json")
  entries = deny_entries(impl)
  event = JSON.parse(stdin.read)
  return 0 unless event["tool_name"] == "Bash"

  command = event.dig("tool_input", "command").to_s
  if command.bytesize > MAX_COMMAND_BYTES
    warn "worker floor: the command is #{command.bytesize} bytes, over the guard's #{MAX_COMMAND_BYTES}-byte " \
         "limit, so it is refused without a scan. Split it into smaller commands."
    return 2
  end
  segments(command).each do |segment|
    entry = entries.find { |candidate| denied_by(candidate, segment) }
    next unless entry

    warn "worker floor: `#{segment}` matches the denied Bash(#{entry}). Workers do not merge, open, ready or " \
         "reopen pull requests or force-push; report to the controller instead."
    return 2
  end
  0
# Every exception class, not only StandardError: NoMemoryError, ScriptError
# (a failed require), SignalException (a kill) and the rest would otherwise
# exit 1, which lets the command run.
rescue Exception => e # rubocop:disable Lint/RescueException
  begin
    warn "worker floor guard failed closed: #{e.class}: #{e.message}"
  rescue Exception # rubocop:disable Lint/RescueException, Lint/SuppressedException
    # stderr itself failed; still deny.
  end
  2
end

exit main(ARGV, $stdin) if $PROGRAM_NAME == __FILE__
