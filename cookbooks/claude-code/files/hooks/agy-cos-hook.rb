#!/usr/bin/env ruby
# frozen_string_literal: true

# Antigravity CLI (agy) lifecycle hook for Chief of Staff controllers and workers.
# One entry point (--event stop|post-tool-use [--role auto|controller|worker]):
#
# - Controller Stop guard (reusing cos-watch-status.rb): when the controller
#   owns a live unguarded hc or Herdr 1 attempt and no watcher is armed, prints
#   {"decision":"continue","reason":...} naming the attempts and the exact
#   watch.py arm command. Stays silent ({}) when continuationActive is true,
#   when COS_WORKER_TASK_ID is set, when a watcher is armed, in non-CoS
#   sessions, or on any error / 5 s timeout.
# - Worker state recording (reusing cos-worker-state.rb): records agy Stop and
#   run_command PostToolUse events into <task-dir>/state-<n>.json and
#   events-<n>.jsonl with harness: "agy", under the same regex, sanitization,
#   300-byte field and 256 KiB event-log caps. Always prints {}. With
#   COS_LEDGER_MODE=work, cos-worker-state.rb also queues each recorded event in
#   the attempt's ledger outbox and spawns cosl's drain detached (step M8).
#
# Never prints environment values or hook payload text. Always exits 0.

INPUT_CAP_BYTES = 16 * 1024 * 1024

def parse_args(argv)
  event = nil
  role = "auto"
  i = 0
  while i < argv.length
    case argv[i]
    when "--event"
      event = argv[i + 1]
      i += 2
    when "--role"
      role = argv[i + 1]
      i += 2
    else
      return [nil, nil]
    end
  end
  return [nil, nil] unless %w[stop post-tool-use].include?(event)
  return [nil, nil] unless %w[auto controller worker].include?(role)

  [event, role]
end

def controller_stop(payload)
  return {} unless CosWatchStatus.controller_environment?
  return {} unless File.directory?(CosWatchStatus.state_dir)
  return {} if payload["continuationActive"]

  data = CosWatchStatus.fetch
  return {} if data.nil? || data["unguarded"].empty? || data["armed"]

  reason = <<~MSG.strip
    CoS: no watcher is armed for #{data['owner']}, and these live worker attempts have none: #{CosWatchStatus.attempts(data)}.
    Arm it now as a background command:
    #{CosWatchStatus.arm_command(data)}
    Then end the turn.
  MSG
  { "decision" => "continue", "reason" => reason }
end

def main(argv = ARGV)
  event, role = parse_args(argv)
  return "{}" if event.nil?

  require "json"
  raw = $stdin.read(INPUT_CAP_BYTES).to_s
  payload = JSON.parse(raw)
  return "{}" unless payload.is_a?(Hash)

  case event
  when "post-tool-use"
    if role != "controller"
      require_relative "cos-worker-state"
      CosWorkerState.record(payload, harness: :agy, event_hint: "post-tool-use")
    end
    "{}"
  when "stop"
    if role == "worker" || (role == "auto" && ENV["COS_WORKER_TASK_ID"].to_s != "")
      require_relative "cos-worker-state"
      CosWorkerState.record(payload, harness: :agy, event_hint: "stop")
      "{}"
    else
      require_relative "cos-watch-status"
      JSON.generate(controller_stop(payload))
    end
  else
    "{}"
  end
end

output = "{}"
begin
  output = main(ARGV)
rescue StandardError, ScriptError
  output = "{}"
end
puts output
exit 0
