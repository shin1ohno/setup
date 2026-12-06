#!/usr/bin/env ruby
# frozen_string_literal: true

# Stop hook: a Chief of Staff controller must not end a turn while it owns a
# live hc or Herdr 1 worker and no watcher is armed. A thin wrapper around
# `watch.py status` (see cos-watch-status.rb): it blocks only when `unguarded`
# is non-empty and `armed` is false, naming the attempts and the exact command.
#
# Origin: 2026-12-05, three hc worker envelopes arrived 09:54-10:02Z and the
# controller saw them at 13:08Z, after a turn ended past compaction with live
# workers and no watcher. SKILL.md already forbade that; the text rule did not hold.
#
# Never blocks when stop_hook_active is true. Worker sessions own no tasks and
# stay silent. Fails open: any error, a 5 s timeout or bad JSON -> exit 0, no output.
# That includes a missing helper (a partial deploy): the require below sits inside
# the rescue, and LoadError is a ScriptError, not a StandardError.

def main
  return unless CosWatchStatus.controller_environment?
  return unless File.directory?(CosWatchStatus.state_dir)

  payload = JSON.parse($stdin.read)
  return unless payload.is_a?(Hash)
  return if payload["stop_hook_active"]

  data = CosWatchStatus.fetch
  return if data.nil? || data["unguarded"].empty? || data["armed"]

  reason = <<~MSG.strip
    CoS: no watcher is armed for #{data['owner']}, and these live worker attempts have none: #{CosWatchStatus.attempts(data)}.
    Arm it now with the Bash tool and run_in_background: true:
    #{CosWatchStatus.arm_command(data)}
    Then end the turn.
  MSG
  puts JSON.generate({ "decision" => "block", "reason" => reason })
end

begin
  require_relative "cos-watch-status"
  main
rescue StandardError, ScriptError
  nil
end
exit 0
