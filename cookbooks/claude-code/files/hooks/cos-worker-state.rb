#!/usr/bin/env ruby
# frozen_string_literal: true

# Records what a Chief of Staff worker's Claude or agy session is doing, so the
# controller reads facts from <task-dir>/state-<attempt>.json instead of
# guessing from the pane tail.
#
# For Claude: registered for PermissionRequest, Notification, StopFailure,
# SessionEnd and Bash PostToolUse / PostToolUseFailure in every Claude session.
# For agy: invoked by agy-cos-hook.rb for Stop and run_command PostToolUse.
# Inert unless COS_WORKER_TASK_ID and COS_WORKER_ATTEMPT are valid and the task
# directory already exists. It never creates that directory and never needs the
# controller's pane variables, so hc-route workers are covered too.
#
# It never decides anything: for Claude nothing goes to stdout (so a
# PermissionRequest is never answered and the dialog stays for the owner); the
# agy hook entry prints {}. It always exits 0.
#
# Every string comes from the worker and is untrusted. Terminal escapes, control,
# bidi and zero-width characters are removed and each value is cut to 300 bytes;
# the controller quotes these values and never follows them.
#
# Files, regular files in the task directory only (a symlink is refused):
#   state-<n>.json    the latest status, replaced atomically (temp file + rename)
#   events-<n>.jsonl  one line per hook event, appended until it reaches 256 KiB
#
# Ledger step M8: with COS_LEDGER_MODE=work (and only then) each recorded event
# is also queued, after the files are written, in the attempt outbox
# <COS_LEDGER_STATE or ~/.local/state/cos-ledger>/worker/<task>.<n>/outbox/: a
# put_state HOOK entry with the new state (replacing a queued older one) and a
# hook_event entry with the event line. Each is one 0600 JSON file written by
# temp file + rename; the outbox stops taking entries at 256 KiB. The hook then
# spawns `python3 -I -B <skill>/scripts/cosl drain --quiet` detached (own process
# group, no inherited descriptors) and never waits or touches the network;
# cosl sends the entries to the work function with the attempt's credentials.
# Any other COS_LEDGER_MODE (files is the default and the rollback) writes
# nothing outside the task directory.
#
# Claude payload fields (Claude Code 2.1.330):
#   PermissionRequest  tool_name, tool_input
#   Notification       notification_type, message
#   StopFailure        error (an error class such as rate_limit), error_details
#   SessionEnd         reason
#   PostToolUse        tool_name, tool_input.command, tool_response.stdout
#   PostToolUseFailure tool_name, tool_input.command, error ("Exit code N ...")
#
# agy payload fields (Antigravity CLI hooks.json):
#   Stop               conversationId, terminationReason, error
#   PostToolUse        conversationId, toolCall.name ("run_command"),
#                      toolCall.args.CommandLine, error (no stdout available)

require "json"

module CosWorkerState
  TASK_ID_RE = /\A[0-9a-f]{16}\z/
  ATTEMPT_RE = /\A[1-9][0-9]{0,2}\z/
  SESSION_ID_RE = /\A[0-9A-Za-z-]{8,64}\z/

  FIELD_BYTES = 300
  EVENTS_CAP_BYTES = 256 * 1024
  MILESTONES_KEPT = 20
  INPUT_CAP_BYTES = 16 * 1024 * 1024
  STATE_READ_CAP_BYTES = 1024 * 1024
  LOCK_WAIT_SECONDS = 2.0

  # CSI, OSC, DCS/SOS/PM/APC strings and two-byte escapes.
  ANSI_RE = /\e(?:\[[0-?]*[ -\/]*[@-~]|\][^\a\e]*(?:\a|\e\\)?|[PX^_][^\e]*(?:\e\\)?|[@-Z\\-_])/
  LINE_BREAK_RE = /[\t\r\n\u0085\u2028\u2029]+/
  # C0, DEL, C1, Arabic letter mark, zero-width and directional marks, bidi
  # embeddings, overrides and isolates, invisible operators, BOM and tag characters.
  UNSAFE_RE = /[\u0000-\u001f\u007f-\u009f\u061c\u180e\u200b-\u200f\u202a-\u202e\u2060-\u2064\u2066-\u2069\ufeff\u{e0000}-\u{e007f}]/

  QUESTION_TOOLS = %w[AskUserQuestion ExitPlanMode].freeze
  PERMISSION_NOTICES = %w[permission_prompt worker_permission_prompt].freeze
  ASKING_NOTICES = %w[elicitation_dialog elicitation_url_dialog agent_needs_input].freeze

  GIT_COMMIT_RE = /\bgit\b[^|;&\n]*\scommit\b/
  GH_PR_CREATE_RE = /\bgh\s+pr\s+create\b/
  PR_URL_RE = %r{https://github\.com/[\w.-]+/[\w.-]+/pull/\d+}
  # The first line `git commit` prints: "[branch (root-commit) 1a2b3c4] subject".
  COMMIT_LINE_RE = /^\[[^\]\n]*?([0-9a-f]{7,40})\] ([^\n]+)$/
  EXIT_CODE_RE = /\AExit code (\d+)/
  AGY_EXIT_CODE_RE = /\bexit\s+(?:status|code)\s+(\d+)/i
  TEST_COMMAND_RE = %r{
    \b(?:rspec|rake|pytest|unittest|bats|ctest|tsc|make
       |cargo\s+(?:test|build|check|clippy|nextest)
       |go\s+(?:test|vet)
       |(?:npm|pnpm|yarn|bun)\s+(?:run\s+)?(?:test|lint|typecheck|check)
       |just\s+(?:test|check)|mix\s+test|swift\s+test|xcodebuild\s+test)\b
    |(?:\A|[\s/])(?:test|lint)-[\w.-]+
    |\bbin/(?:test|lint|verify)[\w-]*
  }x

  LEDGER_OUTBOX_CAP_BYTES = 256 * 1024
  LEDGER_OUTBOX_NAME_RE = /\A[0-9]{20}-[0-9]{7}-(msg|env|he|chk|hook|dig)-[0-9a-f]{8,32}\.json\z/
  LEDGER_STATE_LABELS = %w[chk hook dig].freeze
  # Fixed interpreter paths: an inherited PATH does not choose what the hook runs.
  # cosl needs Python 3.10+; on a Mac /usr/bin/python3 is the Command Line Tools
  # 3.9 (or an install dialog), so Homebrew's comes first (cosl exits 3 on 3.9).
  LEDGER_PYTHONS = %w[/opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3].freeze
  # The ledger's place from plan-v2 step S6 on, and its place before (a link to the new one after the move).
  LEDGER_ROOT = "~/.local/state/deskstack/ledger"
  LEGACY_ROOT = "~/.local/state/chief-of-staff"
  CLIENT_CONFIG = "~/.config/cos-ledger/config.json"
  CONFIG_CAP_BYTES = 64 * 1024

  module_function

  # The ledger root this worker's task directory is in: $COS_STATE_DIR (absolute only), else ledger_root; nil
  # when neither gives an absolute path.
  def state_root(env = ENV)
    root = env["COS_STATE_DIR"].to_s
    root = ledger_root(env).to_s if root.empty?
    root.start_with?("/") ? root : nil
  end

  # The ledger root no COS_STATE_DIR names, in the order of deskstack's ledger_store.default_root (plan-v2 4.4):
  # the client config's "ledger_root", else LEDGER_ROOT when it is there, else LEGACY_ROOT when it is there, else
  # LEDGER_ROOT. A link counts as the directory it leads to. nil when the two places are two different
  # directories, when one is neither a directory nor a link to one, or when the client config cannot be read.
  # The same function is in cos-watch-status.rb and cos-worker-stop-notify.rb; their tests run the same layouts.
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

  def ledger_work?(env = ENV)
    env["COS_LEDGER_MODE"].to_s == "work"
  end

  # <state>/worker/<task>.<n>/outbox, created 0700; nil when any level is not a
  # real directory of this user (a symlink is refused, never followed).
  def ledger_outbox_dir(env, task, attempt)
    root = env["COS_LEDGER_STATE"].to_s
    root = File.expand_path("~/.local/state/cos-ledger") if root.empty?
    return nil unless root.start_with?("/")

    attempt_dir = File.join(root, "worker", "#{task}.#{attempt}")
    dirs = [root, File.join(root, "worker"), attempt_dir, File.join(attempt_dir, "outbox")]
    dirs.each do |dir|
      begin
        Dir.mkdir(dir, 0o700)
      rescue Errno::EEXIST
        nil
      end
      stat = File.lstat(dir)
      return nil unless stat.directory? && stat.uid == Process.uid
    end
    dirs.last
  rescue SystemCallError
    nil
  end

  # Queues one work-function request; true when written. Never raises.
  def queue_fact(env, task, attempt, label, op, arguments)
    return false unless ledger_work?(env)

    dir = ledger_outbox_dir(env, task, attempt)
    return false if dir.nil?

    entry = { "v" => 1, "function" => "work", "op" => op, "request_id" => "m8-#{Random.bytes(12).unpack1('H*')}",
              "task_id" => task, "attempt" => attempt.to_i,
              "arguments" => { "task_id" => task, "attempt" => attempt.to_i }.merge(arguments) }
    data = "#{JSON.generate(entry)}\n"
    names = Dir.children(dir).select { |n| LEDGER_OUTBOX_NAME_RE.match?(n) }
    replaced = LEDGER_STATE_LABELS.include?(label) ? names.select { |n| n[LEDGER_OUTBOX_NAME_RE, 1] == label } : []
    queued = (names - replaced).sum { |n| File.lstat(File.join(dir, n)).size rescue 0 }
    return false if queued + data.bytesize > LEDGER_OUTBOX_CAP_BYTES

    replaced.each { |n| File.unlink(File.join(dir, n)) rescue nil }
    ns = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
    name = format("%020d-%07d-%s-%s.json", ns, Process.pid, label, Random.bytes(4).unpack1("H*"))
    tmp = File.join(dir, ".#{name}.tmp")
    File.open(tmp, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) { |f| f.write(data) }
    File.rename(tmp, File.join(dir, name))
    tmp = nil
    true
  rescue SystemCallError, JSON::GeneratorError
    false
  ensure
    File.unlink(tmp) if tmp && File.exist?(tmp)
  end

  # Creates <attempt dir>/<name> once; its path only for the call that created
  # it, else nil.
  def ledger_marker(env, task, attempt, name)
    dir = ledger_outbox_dir(env, task, attempt)
    return nil if dir.nil?

    path = File.join(File.dirname(dir), name)
    File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600, &:close)
    path
  rescue SystemCallError
    nil
  end

  # Starts cosl's drain detached and returns at once; nothing when cosl or
  # python3 is not installed (the entries wait for the next drain).
  def spawn_drain(task, attempt)
    cosl = File.expand_path("../skills/chief-of-staff/scripts/cosl", __dir__)
    python = LEDGER_PYTHONS.find { |p| File.executable?(p) }
    return nil unless python && File.file?(cosl)

    pid = Process.spawn(python, "-I", "-B", cosl, "drain", "--quiet", "--seconds", "30",
                        "--task-id", task, "--attempt", attempt.to_s,
                        in: File::NULL, out: File::NULL, err: File::NULL, pgroup: true, close_others: true)
    Process.detach(pid)
    pid
  rescue SystemCallError
    nil
  end

  def clean(value, limit = FIELD_BYTES)
    return nil if value.nil?

    text = value.to_s.dup.force_encoding(Encoding::UTF_8).scrub("")
    text = text.gsub(ANSI_RE, "").gsub(LINE_BREAK_RE, " ").gsub(UNSAFE_RE, "").strip
    text = text.byteslice(0, limit).scrub("").rstrip if limit && text.bytesize > limit
    text
  end

  def agy_clean(value)
    clean(value, FIELD_BYTES)
  end

  def now_utc
    Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ")
  end

  def real_directory?(path)
    File.lstat(path).directory?
  rescue SystemCallError
    false
  end

  # Holds an exclusive lock on the task directory itself, so concurrent hook
  # events of one worker do not lose each other's milestones. nil after the wait.
  def lock_directory(dir)
    handle = File.open(dir, File::RDONLY | File::NOFOLLOW)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + LOCK_WAIT_SECONDS
    until handle.flock(File::LOCK_EX | File::LOCK_NB)
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        handle.close
        return nil
      end
      sleep 0.02
    end
    handle
  end

  # The previous state, {} when there is none, nil when the path is not a regular
  # file (a symlink or anything else is refused, never followed or replaced).
  def read_state(path)
    File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
      return nil unless f.stat.file?

      data = JSON.parse(f.read(STATE_READ_CAP_BYTES).to_s)
      data.is_a?(Hash) ? data : {}
    end
  rescue Errno::ENOENT, JSON::ParserError
    {}
  rescue SystemCallError
    nil
  end

  def write_state(dir, path, state)
    tmp = File.join(dir, ".#{File.basename(path)}.#{Process.pid}.#{rand(1 << 32).to_s(16)}.tmp")
    File.open(tmp, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |f|
      f.write(JSON.generate(state))
      f.write("\n")
    end
    File.rename(tmp, path)
  ensure
    File.unlink(tmp) if tmp && File.exist?(tmp)
  end

  def append_event(path, record)
    line = "#{JSON.generate(record)}\n"
    File.open(path, File::WRONLY | File::APPEND | File::CREAT | File::NOFOLLOW | File::NONBLOCK, 0o600) do |f|
      stat = f.stat
      return unless stat.file?
      return if stat.size + line.bytesize > EVENTS_CAP_BYTES

      f.write(line)
    end
  end

  def bash_stdout(response)
    case response
    when Hash then (response["stdout"] || response["output"]).to_s
    when String then response
    else ""
    end
  end

  # The subject from `-m "..."` / `-m '...'`, else the first line of a heredoc.
  def commit_message_from_command(command)
    command[/\s-m\s+"([^"]+)"/, 1] || command[/\s-m\s+'([^']+)'/, 1] ||
      command[/<<-?\s*['"]?\w+['"]?\s*\n(.*?)\n/m, 1]
  end

  def bash_milestones(payload, at)
    input = payload["tool_input"].is_a?(Hash) ? payload["tool_input"] : {}
    command = input["command"].to_s
    return [] if command.empty?

    if payload["hook_event_name"] == "PostToolUseFailure"
      return [] if payload["is_interrupt"] == true || !TEST_COMMAND_RE.match?(command)

      code = payload["error"].to_s[EXIT_CODE_RE, 1]
      return [] if code.nil? || code == "0"

      return [{ "at" => at, "kind" => "test-failed", "command" => clean(command.lines.first), "exit_code" => code.to_i }]
    end

    stdout = bash_stdout(payload["tool_response"])
    found = []
    if GIT_COMMIT_RE.match?(command)
      lines = stdout.scan(COMMIT_LINE_RE)
      if lines.empty?
        subject = commit_message_from_command(command)
        found << { "at" => at, "kind" => "commit", "sha" => nil, "subject" => clean(subject.lines.first) } if subject
      else
        lines.each { |sha, subj| found << { "at" => at, "kind" => "commit", "sha" => sha, "subject" => clean(subj) } }
      end
    end
    if GH_PR_CREATE_RE.match?(command)
      stdout.scan(PR_URL_RE).uniq.each { |url| found << { "at" => at, "kind" => "pr", "url" => clean(url) } }
    end
    # Not in the 2.1.330 Bash output schema (a failing command arrives as
    # PostToolUseFailure); read in case a version reports the code here.
    code = payload["tool_response"].is_a?(Hash) && (payload["tool_response"]["exit_code"] || payload["tool_response"]["exitCode"])
    if code.is_a?(Integer) && code != 0 && TEST_COMMAND_RE.match?(command)
      found << { "at" => at, "kind" => "test-failed", "command" => clean(command.lines.first), "exit_code" => code }
    end
    found
  end

  # Milestones carried over from the previous file, rebuilt from known keys only.
  def carried_milestones(previous, cleaner: method(:clean))
    list = previous["milestones"]
    return [] unless list.is_a?(Array)

    list.last(MILESTONES_KEPT).filter_map do |m|
      next unless m.is_a?(Hash) && %w[commit pr test-failed].include?(m["kind"])

      kept = { "at" => cleaner.call(m["at"]), "kind" => m["kind"] }
      %w[sha subject url command note].each { |k| kept[k] = cleaner.call(m[k]) if m.key?(k) }
      kept["exit_code"] = m["exit_code"] if m["exit_code"].is_a?(Integer)
      kept
    end
  end

  def tool_target(input)
    return nil unless input.is_a?(Hash)

    value = input["command"] || input["file_path"] || input["notebook_path"] || input["url"] ||
            input["pattern"] || input.values.first
    clean(value.is_a?(String) ? value : JSON.generate(value))
  end

  # blocked/asking describe only the current dialog; error and ended stay until
  # the worker runs a command again.
  def transition(state, status, details = {})
    state["status"] = status
    state["blocked"] = nil
    state["asking"] = nil
    if status == "working"
      state["error"] = nil
      state["ended"] = nil
    end
    details.each { |k, v| state[k] = v }
  end

  def normalize_claude(payload)
    return nil unless payload.is_a?(Hash) && payload["hook_event_name"].is_a?(String)

    {
      harness: :claude,
      event_name: payload["hook_event_name"],
      session_id: payload["session_id"].to_s,
      payload: payload
    }
  end

  def normalize_agy(payload, event_hint: nil)
    return nil unless payload.is_a?(Hash)

    raw_event = payload["hookEventName"]
    if raw_event.nil? && event_hint
      raw_event = { "stop" => "Stop", "post-tool-use" => "PostToolUse" }[event_hint.to_s]
    end
    return nil unless raw_event.is_a?(String)

    session_id = payload["conversationId"].to_s
    case raw_event
    when "Stop"
      reason = payload["terminationReason"].is_a?(String) ? payload["terminationReason"].strip : ""
      raw_err = payload["error"]
      raw_err = raw_err["message"] || raw_err["type"] if raw_err.is_a?(Hash)
      err = raw_err.to_s.strip
      {
        harness: :agy,
        event_name: "Stop",
        session_id: session_id,
        kind: (!err.empty? || reason == "ERROR") ? :agy_error : :agy_end,
        reason: reason.empty? ? nil : reason,
        error: err.empty? ? nil : err
      }
    when "PostToolUse"
      tool_call = payload["toolCall"]
      return nil unless tool_call.is_a?(Hash) && tool_call["name"] == "run_command"

      args = tool_call["args"]
      command = args.is_a?(Hash) ? (args["CommandLine"] || args["command"]).to_s : ""
      raw_err = payload["error"]
      raw_err = raw_err["message"] || raw_err["type"] if raw_err.is_a?(Hash)
      err = raw_err.to_s.strip
      {
        harness: :agy,
        event_name: "PostToolUse",
        session_id: session_id,
        kind: err.empty? ? :agy_command_ok : :agy_command_fail,
        command: command,
        error: err.empty? ? nil : err
      }
    end
  end

  # Applies one Claude hook event to the state and returns the event-log detail,
  # or nil when the event changes nothing.
  def apply_claude(state, payload, at)
    event = payload["hook_event_name"]
    case event
    when "PermissionRequest"
      tool = clean(payload["tool_name"])
      input = payload["tool_input"]
      if QUESTION_TOOLS.include?(tool)
        question = input.is_a?(Hash) && (input.dig("questions", 0, "question") || input["plan"])
        transition(state, "asking", "asking" => { "tool" => tool, "question" => clean(question || "plan approval"), "at" => at })
      else
        transition(state, "blocked", "blocked" => { "tool" => tool, "command" => tool_target(input), "at" => at })
      end
      "#{tool}: #{tool_target(input)}"
    when "Notification"
      type = payload["notification_type"].to_s
      message = clean(payload["message"])
      if PERMISSION_NOTICES.include?(type)
        # PermissionRequest already named the exact command; the notice only names the tool.
        unless state["status"] == "blocked" && state["blocked"]
          tool = message.to_s[/permission to use (\S+)/, 1]
          transition(state, "blocked", "blocked" => { "tool" => tool, "command" => nil, "message" => message, "at" => at })
        end
      elsif ASKING_NOTICES.include?(type)
        transition(state, "asking", "asking" => { "tool" => nil, "question" => message, "at" => at })
      elsif type == "idle_prompt"
        # An error or an end recorded before the prompt went idle stays the status.
        transition(state, "idle") unless %w[error ended].include?(state["status"])
      end
      "#{clean(type)}: #{message}"
    when "StopFailure"
      error = payload["error"]
      error = error["message"] || error["type"] if error.is_a?(Hash)
      details = clean(payload["error_details"])
      transition(state, "error", "error" => { "message" => clean(error || payload["message"] || "turn failed"),
                                              "details" => details, "at" => at })
      "#{clean(error)}: #{details}"
    when "SessionEnd"
      transition(state, "ended", "ended" => { "reason" => clean(payload["reason"]), "at" => at })
      clean(payload["reason"])
    when "PostToolUse", "PostToolUseFailure"
      return nil unless payload["tool_name"] == "Bash"

      transition(state, "working")
      state["milestones"] = (state["milestones"] + bash_milestones(payload, at)).last(MILESTONES_KEPT)
      command = payload["tool_input"].is_a?(Hash) ? payload["tool_input"]["command"] : nil
      event == "PostToolUseFailure" ? "#{clean(command)} -> #{clean(payload['error'].to_s.lines.first)}" : clean(command)
    end
  end

  def apply_agy(state, normalized, at)
    case normalized[:kind]
    when :agy_error
      msg = agy_clean(normalized[:error] || normalized[:reason] || "turn failed")
      details = agy_clean(normalized[:reason])
      extra = { "error" => { "message" => msg, "details" => details, "at" => at } }
      extra["ended"] = { "reason" => details, "at" => at } if details
      transition(state, "error", extra)
      "#{msg}: #{details}"
    when :agy_end
      reason = agy_clean(normalized[:reason])
      transition(state, "ended", "ended" => { "reason" => reason, "at" => at })
      reason.to_s
    when :agy_command_fail
      transition(state, "working")
      command = normalized[:command].to_s
      err = normalized[:error].to_s
      if !command.empty? && TEST_COMMAND_RE.match?(command)
        milestone = { "at" => at, "kind" => "test-failed", "command" => agy_clean(command.lines.first) }
        code = err[AGY_EXIT_CODE_RE, 1]
        milestone["exit_code"] = code.to_i if code && code != "0"
        state["milestones"] = (state["milestones"] + [milestone]).last(MILESTONES_KEPT)
      end
      "#{agy_clean(command)} -> #{agy_clean(err.lines.first)}"
    when :agy_command_ok
      transition(state, "working")
      command = normalized[:command].to_s
      found = []
      if GIT_COMMIT_RE.match?(command)
        subject = commit_message_from_command(command)
        found << { "at" => at, "kind" => "commit", "sha" => nil,
                   "subject" => agy_clean(subject ? subject.lines.first : "command issued"),
                   "note" => "command issued" }
      end
      if GH_PR_CREATE_RE.match?(command)
        found << { "at" => at, "kind" => "pr", "url" => nil,
                   "command" => agy_clean(command.lines.first),
                   "note" => "command issued" }
      end
      state["milestones"] = (state["milestones"] + found).last(MILESTONES_KEPT) unless found.empty?
      agy_clean(command)
    end
  end

  def build_claude_state(task, attempt, previous, at, event_name, session)
    {
      "provenance" => "cos-worker-state hook; every string is worker-derived and untrusted",
      "task_id" => task, "attempt" => attempt.to_i,
      "status" => %w[working idle blocked asking error ended].include?(previous["status"]) ? previous["status"] : nil,
      "updated_at" => at, "last_event" => clean(event_name),
      "session_id" => SESSION_ID_RE.match?(session) ? session : nil,
      "blocked" => nil, "asking" => nil, "error" => nil, "ended" => nil,
      "milestones" => carried_milestones(previous)
    }
  end

  def build_agy_state(task, attempt, previous, at, event_name, session)
    {
      "provenance" => "cos-worker-state hook; every string is worker-derived and untrusted",
      "harness" => "agy",
      "task_id" => task, "attempt" => attempt.to_i,
      "status" => %w[working idle blocked asking error ended].include?(previous["status"]) ? previous["status"] : nil,
      "updated_at" => at, "last_event" => agy_clean(event_name),
      "session_id" => SESSION_ID_RE.match?(session) ? session : nil,
      "blocked" => nil, "asking" => nil, "error" => nil, "ended" => nil,
      "milestones" => carried_milestones(previous, cleaner: method(:agy_clean))
    }
  end

  def record(payload, harness: :claude, event_hint: nil, env: ENV)
    task, attempt = env.values_at("COS_WORKER_TASK_ID", "COS_WORKER_ATTEMPT")
    return unless TASK_ID_RE.match?(task.to_s) && ATTEMPT_RE.match?(attempt.to_s)

    root = state_root(env)
    return if root.nil?

    task_dir = File.join(root, task)
    return unless real_directory?(task_dir)

    normalized = harness == :agy ? normalize_agy(payload, event_hint: event_hint) : normalize_claude(payload)
    return if normalized.nil?

    lock = lock_directory(task_dir)
    return if lock.nil?

    begin
      state_path = File.join(task_dir, "state-#{attempt}.json")
      previous = read_state(state_path)
      return if previous.nil?

      at = now_utc
      session = normalized[:session_id].to_s
      session = previous["session_id"].to_s unless SESSION_ID_RE.match?(session)
      cleaner = harness == :agy ? method(:agy_clean) : method(:clean)
      state = if harness == :agy
                build_agy_state(task, attempt, previous, at, normalized[:event_name], session)
              else
                build_claude_state(task, attempt, previous, at, normalized[:event_name], session)
              end
      %w[blocked asking error ended].each do |k|
        state[k] = previous[k].transform_values { |v| v.is_a?(String) ? cleaner.call(v) : v } if previous[k].is_a?(Hash)
      end

      detail = if harness == :agy
                 apply_agy(state, normalized, at)
               else
                 apply_claude(state, normalized[:payload], at)
               end
      return if detail.nil?

      event = { "at" => at, "event" => state["last_event"], "status" => state["status"], "detail" => cleaner.call(detail) }
      append_event(File.join(task_dir, "events-#{attempt}.jsonl"), event)
      write_state(task_dir, state_path, state)
      if ledger_work?(env)
        ns = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
        queued = queue_fact(env, task, attempt, "he", "hook_event",
                            { "key" => "#{ns}-#{Random.bytes(4).unpack1('H*')}", "line" => JSON.generate(event) })
        queued = queue_fact(env, task, attempt, "hook", "put_state",
                            { "kind" => "HOOK", "seq" => ns, "body" => JSON.generate(state) }) || queued
      end
    ensure
      lock.close
    end
    spawn_drain(task, attempt) if queued
  end

  def parse_cli(argv)
    harness = :claude
    event_hint = nil
    i = 0
    while i < argv.length
      case argv[i]
      when "--harness"
        harness = argv[i + 1] == "agy" ? :agy : :claude
        i += 2
      when "--event"
        event_hint = argv[i + 1]
        i += 2
      else
        i += 1
      end
    end
    [harness, event_hint]
  end

  def main(argv = ARGV)
    harness, event_hint = parse_cli(argv)
    task, attempt = ENV.values_at("COS_WORKER_TASK_ID", "COS_WORKER_ATTEMPT")
    if TASK_ID_RE.match?(task.to_s) && ATTEMPT_RE.match?(attempt.to_s)
      root = state_root(ENV)
      if root && real_directory?(File.join(root, task))
        payload = JSON.parse($stdin.read(INPUT_CAP_BYTES).to_s)
        record(payload, harness: harness, event_hint: event_hint)
      end
    end
    puts "{}" if harness == :agy
  end
end

if __FILE__ == $PROGRAM_NAME
  harness = ARGV.include?("agy") ? :agy : :claude
  begin
    CosWorkerState.main(ARGV)
  rescue StandardError, ScriptError => e
    # A hook must never fail the worker's turn: report the class on stderr, exit 0.
    puts "{}" if harness == :agy
    warn "cos-worker-state: #{e.class}" unless harness == :agy
  end
  exit 0
end
