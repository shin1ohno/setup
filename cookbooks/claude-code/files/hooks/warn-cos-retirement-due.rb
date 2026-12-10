#!/usr/bin/env ruby
# frozen_string_literal: true

# Stop hook: a Chief of Staff controller must not end a turn while a worker of
# one of its accepted or cancelled tasks, or an outside-the-ledger worker it
# labelled with an outcome, is still in hc. A thin wrapper around
# `watch.py status --retirement-only` (see cos-watch-status.rb), which asks the
# read-only `tasks.py retirable`. It blocks only on rows of class retire-now or
# retire-finished whose task is accepted or cancelled, and on retire-outside,
# and names each exact command. A reviewing or settled needs-user worker may get
# a repair turn, so it never blocks on those (plan 87a217115737471b, Q2).
#
# Origin: 2026-12-08 (SH1-623), workers of accepted and cancelled tasks stayed
# in hc after their controllers moved on; SKILL.md already said to retire them,
# and the text rule did not hold.
#
# Never blocks when stop_hook_active is true. Worker sessions stay silent.
# Fails open: any error, a 5 s timeout or bad JSON -> exit 0, no output. That
# includes a missing helper (a partial deploy): the require below sits inside
# the rescue, and LoadError is a ScriptError, not a StandardError.

BLOCKING_TASK_STATES = %w[accepted cancelled].freeze
LEDGER_CLASSES = %w[retire-now retire-finished].freeze

def blocking?(row)
  return true if row["class"] == "retire-outside"

  LEDGER_CLASSES.include?(row["class"]) && BLOCKING_TASK_STATES.include?(row["task_state"])
end

def main
  return unless CosWatchStatus.controller_environment?

  payload = JSON.parse($stdin.read)
  return unless payload.is_a?(Hash)
  return if payload["stop_hook_active"]

  data = CosWatchStatus.fetch_retirement
  return if data.nil?

  rows = data["retirement"]["retire"].select { |row| blocking?(row) }
  return if rows.empty?

  lines = rows.map do |row|
    task = row["class"] == "retire-outside" ? "outside the ledger" : "task #{row['task_id']} #{row['task_state']}"
    "- #{row['address']} (#{row['class']}, #{task}): #{row['command']}"
  end
  reason = <<~MSG.strip
    CoS: #{data['owner']} still has finished workers in hc. Retire each with the Bash tool, in this order:
    #{lines.join("\n")}
    Each command refuses before hc kill if the worker resumed or changed. Then end the turn.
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
