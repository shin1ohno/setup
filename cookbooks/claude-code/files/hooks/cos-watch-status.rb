# frozen_string_literal: true

# Shared by warn-cos-unarmed-watch.rb (Stop), warn-cos-retirement-due.rb (Stop)
# and post-compact-remind.rb (SessionStart compact): run the Chief of Staff
# `watch.py status` (or `status --retirement-only`) and return its JSON, or nil.
# Not a hook itself; loaded with require_relative.
#
# nil (the callers then stay silent) when: no hc or Herdr environment, a worker
# session (COS_WORKER_TASK_ID), no state directory, no watch.py, a non-zero
# exit, more than TIMEOUT_SECONDS, output that is not the expected JSON, or a
# null owner (no owner has a live non-agent attempt, so watch.py skipped the
# owner resolution). For the retirement also when one `hc ls` shows no cos-*
# terminal whose parent is this hc terminal (own_workers?). Local processes only: watch.py reads the ledger and the
# caller-context helper asks the local hc/herdr server; nothing goes on the network.

require "json"

module CosWatchStatus
  TIMEOUT_SECONDS = 5.0
  OUTPUT_CAP_BYTES = 1024 * 1024
  SCRIPT = "~/.agents/skills/chief-of-staff/scripts/watch.py"
  COMMAND = "python3 #{SCRIPT} run --owner".freeze

  module_function

  def controller_environment?(env = ENV)
    return false if env["COS_WORKER_TASK_ID"].to_s != ""

    env["HC_TERMINAL_ID"].to_s != "" || env.keys.any? { |k| k.start_with?("HERDR_") }
  end

  def state_dir(env = ENV)
    root = env["COS_STATE_DIR"].to_s
    root.empty? ? File.expand_path("~/.local/state/chief-of-staff") : File.expand_path(root)
  end

  def now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def capture(argv, deadline = now + TIMEOUT_SECONDS)
    reader, writer = IO.pipe
    pid = Process.spawn(*argv, in: File::NULL, out: writer, err: File::NULL, pgroup: true)
    writer.close
    output = +""
    loop do
      remaining = deadline - now
      return nil if remaining <= 0

      next unless reader.wait_readable(remaining)

      chunk = reader.read_nonblock(65_536, exception: false)
      break if chunk.nil?
      next if chunk == :wait_readable

      output << chunk
      return nil if output.bytesize > OUTPUT_CAP_BYTES
    end
    until (status = Process.wait2(pid, Process::WNOHANG)&.last)
      return nil if now >= deadline

      sleep 0.02
    end
    pid = nil
    status.success? ? output : nil
  ensure
    reader&.close
    if pid
      begin
        Process.kill("KILL", -pid)
        Process.wait(pid)
      rescue SystemCallError
        nil
      end
    end
  end

  # The parsed status Hash, or nil.
  def fetch(env = ENV)
    return nil unless controller_environment?(env) && File.directory?(state_dir(env))

    script = File.expand_path(SCRIPT)
    return nil unless File.file?(script)

    output = capture(["python3", script, "status"])
    data = output && JSON.parse(output)
    return nil unless data.is_a?(Hash) && data["owner"].is_a?(String) && !data["owner"].empty?
    return nil unless data["unguarded"].is_a?(Array) && [true, false].include?(data["armed"])
    return nil unless data["unguarded"].all? { |i| i.is_a?(Hash) && i["task"].is_a?(String) }

    data
  rescue StandardError
    nil
  end

  # Whether one `hc ls` shows a cos-* terminal whose parent is this hc terminal (review
  # e11d7ad4783b4811 N2): a session without one skips the caller resolution (about 0.7 s)
  # and tasks.py. When this terminal is not in the list, or finished terminals are hidden,
  # the list cannot answer and the full check runs. No HC_TERMINAL_ID (Herdr 1 only: the
  # retirement is null for a non-hc owner), any hc error, bad JSON or the deadline: false,
  # so the hook stays silent (fails open). Workers adopted with takeover keep the old
  # controller as their hc parent, so they do not count here.
  def own_workers?(env = ENV, deadline = now + TIMEOUT_SECONDS)
    me = env["HC_TERMINAL_ID"].to_s
    return false if me.empty?

    output = capture(%w[hc ls --all --json], deadline)
    data = output && JSON.parse(output)
    return false unless data.is_a?(Hash) && data["terminals"].is_a?(Array)

    terminals = data["terminals"].select { |t| t.is_a?(Hash) }
    return true unless data["hidden_finished"] == 0 && terminals.any? { |t| t["address"] == me }

    terminals.any? { |t| t["parent"] == me && t["name"].is_a?(String) && t["name"].start_with?("cos-") }
  rescue StandardError
    false
  end

  # The parsed {owner, retirement} Hash of `watch.py status --retirement-only`, or nil:
  # the same refusals as fetch, plus a null retirement (non-hc owner or any hc error), and
  # nil without asking watch.py when own_workers? is false. One deadline covers both calls.
  # This path reads hc, the task files its terminals name and, for the prune check, the
  # owner of every task file in their roots; it runs no ledger step.
  def fetch_retirement(env = ENV)
    return nil unless controller_environment?(env)

    script = File.expand_path(SCRIPT)
    return nil unless File.file?(script)

    deadline = now + TIMEOUT_SECONDS
    return nil unless own_workers?(env, deadline)

    output = capture(["python3", script, "status", "--retirement-only"], deadline)
    data = output && JSON.parse(output)
    return nil unless data.is_a?(Hash) && data["owner"].is_a?(String) && data["retirement"].is_a?(Hash)

    rows = data["retirement"]["retire"]
    return nil unless rows.is_a?(Array)
    return nil unless rows.all? { |r| r.is_a?(Hash) && %w[address class command].all? { |k| r[k].is_a?(String) } }

    data
  rescue StandardError
    nil
  end

  def shell_quote(text)
    "'#{text.gsub("'", %q('\\\\''))}'"
  end

  def attempts(data)
    data["unguarded"].map { |i| "#{i['task']} attempt #{i['attempt']} (#{i['route']})" }.join(", ")
  end

  def arm_command(data)
    "#{COMMAND} #{shell_quote(data['owner'])}"
  end
end
