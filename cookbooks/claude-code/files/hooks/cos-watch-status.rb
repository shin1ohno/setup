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
#
# Remote reads (ledger design 13, M7): `watch.py status` never asks the ledger service, whatever the
# client config selects. What the feed-driven `watch.py run` knows about the service it writes to
# feed-<controller>.json in the client state ($COS_LEDGER_STATE, ~/.local/state/cos-ledger); fetch
# adds it as data["ledger_feed"] (a local file read, size-capped; absent when the file is), and
# feed_stale? says whether the files had to answer the watcher's last read.

require "json"

module CosWatchStatus
  TIMEOUT_SECONDS = 5.0
  OUTPUT_CAP_BYTES = 1024 * 1024
  FEED_CAP_BYTES = 64 * 1024
  SCRIPT = "~/.agents/skills/chief-of-staff/scripts/watch.py"
  COMMAND = "python3 #{SCRIPT} run --owner".freeze
  # The ledger's place from plan-v2 step S6 on, and its place before (a link to the new one after the move).
  LEDGER_ROOT = "~/.local/state/deskstack/ledger"
  LEGACY_ROOT = "~/.local/state/chief-of-staff"
  CLIENT_CONFIG = "~/.config/cos-ledger/config.json"
  CONFIG_CAP_BYTES = 64 * 1024

  class RootUnknown < StandardError; end

  module_function

  def controller_environment?(env = ENV)
    return false if env["COS_WORKER_TASK_ID"].to_s != ""

    env["HC_TERMINAL_ID"].to_s != "" || env.keys.any? { |k| k.start_with?("HERDR_") }
  end

  # The ledger root: $COS_STATE_DIR, else ledger_root. RootUnknown when ledger_root is nil; every caller rescues
  # StandardError and stays silent, as watch.py's status refuses the same host.
  def state_dir(env = ENV)
    root = env["COS_STATE_DIR"].to_s
    return File.expand_path(root) unless root.empty?

    ledger_root(env) || raise(RootUnknown, "no ledger root: two different directories, or an unreadable client config")
  end

  # The ledger root no COS_STATE_DIR names, in the order of deskstack's ledger_store.default_root (plan-v2 4.4):
  # the client config's "ledger_root", else LEDGER_ROOT when it is there, else LEGACY_ROOT when it is there, else
  # LEDGER_ROOT. A link counts as the directory it leads to. nil when the two places are two different
  # directories, when one is neither a directory nor a link to one, or when the client config cannot be read.
  # The same function is in cos-worker-state.rb and cos-worker-stop-notify.rb; their tests run the same layouts.
  def ledger_root(env = ENV)
    places = [LEDGER_ROOT, LEGACY_ROOT].map { |name| File.expand_path(name) }
    found = places.select { |place| File.symlink?(place) || File.exist?(place) }
    return nil unless found.all? { |place| File.directory?(place) }
    return nil if found.map { |place| File.realpath(place) }.uniq.size > 1

    config_path = env["COS_LEDGER_CONFIG"].to_s
    config_path = File.expand_path(config_path.empty? ? CLIENT_CONFIG : config_path)
    named = nil
    if File.exist?(config_path)
      config = JSON.parse(File.binread(config_path, CONFIG_CAP_BYTES).to_s.force_encoding("UTF-8"))
      return nil unless config.is_a?(Hash)

      named = config["ledger_root"]
      named = nil if [nil, false, "", 0, [], {}].include?(named)
      return nil unless named.nil? || named.is_a?(String)
    end
    File.expand_path(named || found.first || places.first)
  rescue SystemCallError, JSON::ParserError
    nil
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

    feed = feed_status(data["owner"], env)
    data["ledger_feed"] = feed if feed
    data
  rescue StandardError
    nil
  end

  def ledger_state_dir(env = ENV)
    dir = env["COS_LEDGER_STATE"].to_s
    File.expand_path(dir.empty? ? "~/.local/state/cos-ledger" : dir)
  end

  # ledger_client.feed_file_name: "feed-" + the owner with every character outside [A-Za-z0-9._-] as "_".
  def feed_file(owner, env = ENV)
    name = owner.to_s.gsub(/[^A-Za-z0-9._-]/, "_")
    File.join(ledger_state_dir(env), "feed-#{name.empty? ? 'unknown' : name}.json")
  end

  # The watcher's feed record for owner ({"controller", "at", "source", "reason", "stale"}), or nil:
  # absent, a link, not a regular file, over FEED_CAP_BYTES, not JSON or another controller's.
  def feed_status(owner, env = ENV)
    path = feed_file(owner, env)
    info = File.lstat(path)
    return nil unless info.file? && info.size <= FEED_CAP_BYTES

    data = JSON.parse(File.binread(path, FEED_CAP_BYTES).force_encoding("UTF-8"))
    data.is_a?(Hash) && data["controller"] == owner ? data : nil
  rescue StandardError
    nil
  end

  def feed_stale?(data)
    feed = data.is_a?(Hash) ? data["ledger_feed"] : nil
    feed.is_a?(Hash) && feed["stale"] == true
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
