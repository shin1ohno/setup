#!/usr/bin/env ruby
# frozen_string_literal: true

# PreToolUse (Bash) hook: refuse a pull-request merge whose invariant guards
# do not hold. It checks guards (a) to (d) of "Merge Execution Default" in
# ~/.claude/rules/git-commit.md through gh, right before the merge runs:
#   (a) every required check of the base branch reported and passed
#       (SUCCESS, NEUTRAL or SKIPPED); a required check missing from the
#       status rollup fails the guard. Required names come from the
#       repository rulesets (GET repos/O/R/rules/branches/BASE) and the legacy
#       branch protection (GET repos/O/R/branches/BASE). With no required
#       check configured, every check in the rollup must have passed.
#   (b) with --delete-branch / -d: no open PR has the head branch as its base
#       (a deleted base closes stacked PRs for good).
#   (c) mergeStateStatus is not UNKNOWN; UNKNOWN is re-read up to
#       MERGE_GUARD_UNKNOWN_TRIES times (default 5), MERGE_GUARD_UNKNOWN_SLEEP
#       seconds apart (default 2), then refused.
#   (d) no unresolved review thread (the reviewThreads GraphQL query of
#       docs/git-commit-detail.md#pr-review-comment-fetch); more than 100
#       threads cannot be confirmed and fail the guard.
# Guard (e), recalling recorded holds, stays prose.
#
# What counts as a merge: `gh pr merge` (not with --disable-auto or --help;
# --auto and --admin merges are checked like any other), a REST merge
# (`gh api -X PUT repos/O/R/pulls/N/merge`, guards a, c, d), a non-shell gh
# alias expanding to `pr merge`; a GraphQL mergePullRequest, a shell gh alias
# (`!...`) whose text names a merge, and `gh alias set` of a merging alias in
# a command that runs gh again are refused outright, since what they merge is
# not knowable here. The command shape comes from the shared parser
# git-command.rb (compound commands, subshells, $(...), bash -c / eval /
# heredoc / piped scripts, wrappers such as env / command / exec / sudo / su
# / timeout / xargs, ssh command strings, nested command strings such as
# watch or flock -c, static variables and $'...' quoting), extended by a
# subclass that reads a `gh` word as a call to record instead of as data.
# Not found, by the parser's design (SH1-710 adversarial review): a script that is
# the output of a $(...) or a decoder (`bash -c "$(...)"`, `base64 -d |
# bash`), a script file (`bash m.sh`), an interpreter's program (`python3 -c`,
# `ruby -e`), bash arrays, `gh alias import`, a GraphQL query read from a
# file (`-F query=@f`, `--input`), and curl against the REST merge endpoint.
#
# Outcome: exit 2 with a reason naming each failed guard, or exit 0 with no
# output. The hook never prints a permission decision, so it can only refuse;
# it never approves or widens anything. Fail-closed by decision: when the
# command is a merge and a guard cannot be evaluated (gh missing, a gh error
# or timeout, an unknown repository or PR, a command the parser cannot read
# that names gh and merge, an internal error), the merge is refused with the
# reason. A command that is not a merge exits 0 untouched.
#
# CRuby stdlib only, Ruby 2.6 compatible (see git-command.rb).

require "json"
require "open3"
require "erb"

begin
  require_relative "git-command"
rescue LoadError, StandardError
  GitCommand = nil
end

module MergeGuard
  PASS = %w[SUCCESS NEUTRAL SKIPPED].freeze
  # gh top-level commands; any other first word may be an alias.
  BUILTINS = %w[accessibility agent-task alias api attestation auth browse cache co codespace completion
                config copilot extension gist gpg-key help issue label org pr preview project release repo
                ruleset run search secret ssh-key status variable workflow].freeze
  # Flags of gh pr merge / gh api / gh (inherited) that take a value.
  VALUED_SHORT = "RbFtAXHfqp"
  VALUED_LONG = %w[--repo --body --body-file --subject --author-email --match-head-commit --method
                   --header --raw-field --field --jq --template --input --hostname --cache
                   --preview].freeze
  REST_MERGE = %r{(?:\A|/)repos/([^/]+)/([^/]+)/pulls/([^/?#]+)/merge(?:[/?#]|\z)}.freeze
  MERGE_TEXT = /pr\s+merge|pulls\/\S*\/merge|mergePullRequest/.freeze
  DEFAULT_BUDGET = 45 # seconds for all gh calls; settings.json gives the hook 60
  CALL_TIMEOUT = 15

  class GhError < StandardError; end

  # A gh call the parser found: argv after the gh word, the directory it runs
  # in (nil when unknown or on another host), whether it is certain to run as
  # written, its environment, and whether a command around it may append
  # arguments (xargs, find -exec ...).
  Call = Struct.new(:argv, :dir, :certain, :env, :tail, keyword_init: true)

  # A merge to check: kind :pr_merge / :rest_merge, the PR selector, the
  # -R value, --delete-branch, the shown text; or kind :refuse with reason.
  Merge = Struct.new(:kind, :selector, :repo, :delete_branch, :call, :text, :reason, keyword_init: true)

  module_function

  # [positionals, {flag => value or true}] for a gh argv.
  def split_flags(argv)
    pos = []
    flags = {}
    i = 0
    while i < argv.size
      a = argv[i]
      if a == "--"
        pos.concat(argv[(i + 1)..])
        break
      elsif a.start_with?("--")
        name, eq, val = a.partition("=")
        if eq.empty? && VALUED_LONG.include?(name)
          val = argv[i + 1]
          i += 1
        end
        (flags[name] ||= []) << (eq.empty? && !VALUED_LONG.include?(name) ? true : val)
      elsif a.start_with?("-") && a.size > 1
        j = 1
        while j < a.size
          ch = a[j]
          if VALUED_SHORT.include?(ch)
            rest = a[(j + 1)..]
            rest = rest[1..] if rest.start_with?("=")
            if rest.empty?
              rest = argv[i + 1]
              i += 1
            end
            (flags["-#{ch}"] ||= []) << rest
            break
          end
          (flags["-#{ch}"] ||= []) << true
          j += 1
        end
      else
        pos << a
      end
      i += 1
    end
    [pos, flags]
  end

  def flag(flags, *names)
    names.each { |n| return flags[n].last if flags[n] }
    nil
  end

  # The merge an argv performs, nil for none. aliases: a lambda giving the
  # alias table ({name => expansion}) or raising GhError.
  def classify(call, aliases, expanded: false)
    argv = call.argv
    pos, flags = split_flags(argv)
    return nil if pos.empty? || flags["--help"] || flags["-h"]

    # `X="pr merge"; gh $X 42`: the parser keeps an unquoted expansion as one
    # word; a command word with blanks is split as the shell would.
    if pos.first(2).any? { |w| w.match?(/\s/) }
      heads = pos.first(2)
      argv = argv.flat_map { |a| heads.include?(a) ? a.split : [a] }
      call = Call.new(argv: argv, dir: call.dir, certain: call.certain, env: call.env, tail: call.tail)
      pos, flags = split_flags(argv)
    end

    text = (["gh"] + argv).join(" ")
    case pos[0]
    when "alias"
      # An alias that merges, defined and called in one command, would be
      # looked up before it exists: refused when the command has another gh
      # call (see the main flow); alone it is harmless, its later use is found.
      return nil unless pos[1] == "set" && argv.join(" ").match?(/merge/i)

      Merge.new(kind: :alias_def, call: call, text: text,
                reason: "`gh alias set` defines an alias that merges and the same command runs gh again, " \
                        "which cannot be checked; define the alias in a separate command")
    when "pr"
      return nil unless pos[1] == "merge"
      return nil if flags["--disable-auto"]

      Merge.new(kind: :pr_merge, selector: pos[2], repo: flag(flags, "-R", "--repo"),
                delete_branch: !flag(flags, "-d", "--delete-branch").nil?, call: call, text: text)
    when "api"
      if pos[1] == "graphql"
        return nil unless argv.any? { |a| a.include?("mergePullRequest") }

        return Merge.new(kind: :refuse, call: call, text: text,
                         reason: "a GraphQL mergePullRequest cannot be checked here; merge with " \
                                 "`gh pr merge <n>` so guards (a)-(d) run")
      end
      m = REST_MERGE.match(pos[1].to_s)
      return nil unless m

      method = flag(flags, "-X", "--method")
      method = (flags["-f"] || flags["-F"] || flags["--field"] || flags["--raw-field"] || flags["--input"]) ? "POST" : "GET" if method.nil?
      return nil unless method.upcase == "PUT" || method.include?("$")

      owner, name, number = m.captures
      repo = owner.start_with?("{") || name.start_with?("{") ? nil : "#{owner}/#{name}"
      Merge.new(kind: :rest_merge, selector: number, repo: repo || flag(flags, "-R", "--repo"),
                delete_branch: false, call: call, text: text)
    else
      return nil if BUILTINS.include?(pos[0]) || expanded

      expansion = aliases.call[pos[0]]
      return nil unless expansion

      if expansion.start_with?("!")
        return nil unless expansion.match?(MERGE_TEXT)

        return Merge.new(kind: :refuse, call: call, text: text,
                         reason: "gh alias '#{pos[0]}' runs a shell command that merges; run " \
                                 "`gh pr merge <n>` directly so guards (a)-(d) run")
      end
      classify(Call.new(argv: expand_alias(expansion, argv, pos[0]), dir: call.dir, certain: call.certain,
                        env: call.env, tail: call.tail), aliases, expanded: true)
    end
  end

  # gh's alias expansion: $1.. take the arguments after the alias name, the
  # unused ones are appended.
  def expand_alias(expansion, argv, name)
    at = argv.index(name)
    args = argv[(at + 1)..]
    used = {}
    words = GitCommand::Lexer.words(expansion).map(&:value).map do |w|
      w.gsub(/\$(\d+)/) do
        n = Regexp.last_match(1).to_i
        used[n] = true
        args[n - 1].to_s
      end
    end
    argv[0...at] + words + args.each_with_index.reject { |_, k| used[k + 1] }.map(&:first)
  end

  # Runs gh with a per-call timeout inside the hook's total budget.
  class Gh
    def initialize(deadline)
      @deadline = deadline
      @env = { "GH_PROMPT_DISABLED" => "1", "GH_PAGER" => "cat", "NO_COLOR" => "1",
               "GH_NO_UPDATE_NOTIFIER" => "1", "GH_SPINNER_DISABLED" => "1" }
    end

    def run(args, dir: nil, env: {})
      left = @deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise GhError, "time budget exhausted before `gh #{args.first(3).join(' ')}`" if left < 1

      limit = [CALL_TIMEOUT, left].min
      opts = {}
      opts[:chdir] = dir if dir && File.directory?(dir)
      Open3.popen3(@env.merge(env), "gh", *args, **opts) do |stdin, out, err, thr|
        stdin.close
        o = reader(out)
        e = reader(err)
        unless thr.join(limit)
          kill(thr.pid)
          [o, e].each { |t| t.join(1) }
          raise GhError, "`gh #{args.first(3).join(' ')}` timed out after #{limit.round}s"
        end
        text = o.value.to_s
        msg = e.value.to_s.strip.lines.first.to_s.strip
        unless thr.value.success?
          raise GhError, "`gh #{args.first(3).join(' ')}` exited #{thr.value.exitstatus}: #{msg[0, 200]}"
        end
        text
      end
    rescue Errno::ENOENT
      raise GhError, "gh is not on PATH"
    end

    private

    # Both pipes are drained before popen3 closes them, so no reader thread
    # outlives the block.
    def reader(io)
      t = Thread.new do
        io.read
      rescue IOError
        ""
      end
      t.report_on_exception = false
      t
    end

    def kill(pid)
      Process.kill("TERM", pid)
    rescue StandardError
      nil
    end
  end

  def json(text, what)
    JSON.parse(text)
  rescue JSON::ParserError
    raise GhError, "#{what}: gh returned text that is not JSON"
  end

  # [failures, label] for one merge.
  def check(merge, gh, sleeper)
    return [[merge.reason], nil] if merge.kind == :refuse || merge.kind == :alias_def

    sel = merge.selector
    if sel.to_s.include?("$")
      return [["the PR selector '#{sel}' is not static; name the PR literally"], nil]
    end
    if sel.nil? && merge.call.tail
      return [["no PR is named and the surrounding command may supply one; name the PR in the gh call"], nil]
    end
    repo = merge.repo || merge.call.env["GH_REPO"]
    if repo.nil? && merge.call.dir.nil? && !sel.to_s.match?(%r{\Ahttps?://})
      return [["cannot tell which repository this merge targets (directory unknown, no -R); " \
               "run it as a plain command or pass -R OWNER/REPO"], nil]
    end

    view_args = ["pr", "view"]
    view_args << sel if sel
    view_args += ["-R", repo] if repo
    fields = "number,url,state,headRefName,baseRefName,mergeStateStatus,statusCheckRollup"
    # The command's own GH_HOST names the host its gh merges on.
    cenv = merge.call.env.select { |k, _| k == "GH_HOST" }
    pr = json(gh.run(view_args + ["--json", fields], dir: merge.call.dir, env: cenv), "pr view")
    host, owner, name = pr["url"].to_s.match(%r{\Ahttps?://([^/]+)/([^/]+)/([^/]+)/pull/\d+}).to_a[1..3]
    raise GhError, "pr view gave no PR url" unless owner

    full = "#{owner}/#{name}"
    env = host == "github.com" ? {} : { "GH_HOST" => host }
    rrepo = host == "github.com" ? full : "#{host}/#{full}"
    num = pr["number"].to_s
    label = "#{full}##{num}"
    failures = []
    guard(failures, "a") { guard_a(pr, gh, full, env) }
    guard(failures, "b") { guard_b(pr, gh, rrepo, env) } if merge.delete_branch
    guard(failures, "c") { guard_c(pr, gh, rrepo, num, env, sleeper) }
    guard(failures, "d") { guard_d(gh, owner, name, num, env) }
    [failures, label]
  end

  def guard(failures, letter)
    msg = yield
    failures << "guard (#{letter}) #{msg}" if msg
  rescue GhError => e
    failures << "guard (#{letter}) could not be verified, refusing (fail-closed): #{e.message}"
  end

  def rollup_states(pr)
    latest = {}
    Array(pr["statusCheckRollup"]).each do |c|
      name = c["name"] || c["context"]
      next unless name

      state = if c["__typename"] == "StatusContext" || (c.key?("state") && !c.key?("status"))
                c["state"].to_s
              elsif c["status"].to_s == "COMPLETED"
                c["conclusion"].to_s
              else
                c["status"].to_s
              end
      at = (c["completedAt"] || c["startedAt"]).to_s
      prev = latest[name]
      latest[name] = [state, at] if prev.nil? || at >= prev[1]
    end
    latest.transform_values(&:first)
  end

  def required_checks(pr, gh, full, env)
    base = ERB::Util.url_encode(pr["baseRefName"].to_s)
    names = []
    gh.run(["api", "--paginate", "repos/#{full}/rules/branches/#{base}", "--jq", ".[]"], env: env).each_line do |l|
      next if l.strip.empty?

      rule = json(l, "rules")
      next unless rule["type"] == "required_status_checks"

      Array(rule.dig("parameters", "required_status_checks")).each { |c| names << c["context"] }
    end
    branch = json(gh.run(["api", "repos/#{full}/branches/#{base}"], env: env), "branch")
    rsc = branch.dig("protection", "required_status_checks") || {}
    names.concat(Array(rsc["contexts"]))
    names.concat(Array(rsc["checks"]).map { |c| c["context"] })
    names.compact.uniq
  end

  def guard_a(pr, gh, full, env)
    states = rollup_states(pr)
    required = required_checks(pr, gh, full, env)
    bad = []
    if required.empty?
      states.each { |n, s| bad << "'#{n}' is #{s.empty? ? 'unknown' : s}" unless PASS.include?(s) }
      return nil if bad.empty?

      return "checks: no required check is configured, so every check must pass: #{bad.join(', ')}"
    end
    required.each do |n|
      s = states[n]
      if s.nil?
        bad << "'#{n}' has not reported yet"
      elsif !PASS.include?(s)
        bad << "'#{n}' is #{s.empty? ? 'unknown' : s}"
      end
    end
    bad.empty? ? nil : "required checks: #{bad.join(', ')}"
  end

  def guard_b(pr, gh, rrepo, env)
    head = pr["headRefName"].to_s
    list = json(gh.run(["pr", "list", "-R", rrepo, "--base", head, "--state", "open", "--json", "number"],
                       env: env), "pr list")
    return nil if list.empty?

    nums = list.map { |p| "##{p['number']}" }.join(", ")
    "stacked PRs: #{nums} target head branch '#{head}'; --delete-branch would close them for good " \
      "(retarget them first)"
  end

  def guard_c(pr, gh, rrepo, num, env, sleeper)
    state = pr["mergeStateStatus"].to_s
    tries = [ENV.fetch("MERGE_GUARD_UNKNOWN_TRIES", "5").to_i, 1].max
    pause = [ENV.fetch("MERGE_GUARD_UNKNOWN_SLEEP", "2").to_f, 0].max
    (tries - 1).times do
      break unless state == "UNKNOWN"

      sleeper.call(pause)
      state = json(gh.run(["pr", "view", num, "-R", rrepo, "--json", "mergeStateStatus"], env: env),
                   "pr view")["mergeStateStatus"].to_s
    end
    return nil unless state == "UNKNOWN" || state.empty?

    "mergeStateStatus is still #{state.empty? ? 'missing' : state} after #{tries} reads " \
      "(PR state #{pr['state']}); wait for GitHub to compute mergeability and retry"
  end

  GRAPHQL = <<~GQL
    query($owner:String!,$name:String!,$number:Int!){
      repository(owner:$owner,name:$name){
        pullRequest(number:$number){
          reviewThreads(first:100){
            pageInfo{hasNextPage}
            nodes{isResolved path comments(first:1){nodes{body}}}
          }}}}
  GQL

  def guard_d(gh, owner, name, num, env)
    out = gh.run(["api", "graphql", "-F", "owner=#{owner}", "-F", "name=#{name}", "-F", "number=#{num}",
                  "-f", "query=#{GRAPHQL}"], env: env)
    data = json(out, "graphql")
    threads = data.dig("data", "repository", "pullRequest", "reviewThreads")
    raise GhError, "graphql returned no reviewThreads" unless threads.is_a?(Hash)

    open = Array(threads["nodes"]).reject { |t| t["isResolved"] }
    more = threads.dig("pageInfo", "hasNextPage")
    return nil if open.empty? && !more

    paths = open.map { |t| t["path"] }.compact.uniq.first(5).join(", ")
    msg = "review threads: #{open.size} unresolved"
    msg += " (#{paths})" unless paths.empty?
    msg += "; more than 100 threads, the rest cannot be confirmed" if more
    msg
  end
end

if GitCommand
  # The shared parser, reading a `gh` word as a call to record. A gh call is
  # handed to git-command.rb as "git" so every model of where a command runs
  # (wrappers, shells, nested strings) applies; its subcommand is then set to
  # "commit" for a merge (recorded, its words not scanned) and "log" for any
  # other gh call (data, as git-command.rb treats gh).
  class MergeGuardScan < GitCommand::Evaluator
    attr_reader :calls, :unparsed

    def initialize(home, aliases)
      super(home)
      @calls = []
      @merges = []
      @unparsed = []
      @aliases = aliases
      @tail = 0
    end

    attr_reader :merges

    private

    def command_name(word)
      name = super
      name == "gh" ? "git" : name
    end

    def names_commit?(text)
      super || text.include?("gh")
    end

    def wrapped(*args, **kw)
      @tail += 1
      super
    ensure
      @tail -= 1
    end

    def fallback_nested(src, cwd)
      super
      @unparsed << src if src.include?("gh") && src.match?(/merge/i)
    end

    def git_invocation(cmd, words, dir, cwd, env, remote: false)
      inv = super
      return inv unless words[0].value.sub(%r{\A.*/}m, "") == "gh"

      call = MergeGuard::Call.new(argv: words[1..].map(&:value), dir: inv.dir, certain: inv.certain,
                                  env: inv.env, tail: @tail.positive?)
      @calls << call
      merge = MergeGuard.classify(call, @aliases)
      @merges << merge if merge
      inv.subcommand = merge ? "commit" : "log"
      inv
    end
  end
end

def merge_guard_refuse(lines)
  warn "merge-guard: refusing the merge:"
  lines.each { |l| warn "  - #{l}" }
  warn "This hook only refuses; it never approves a merge. Guards: \"Merge Execution Default\" in " \
       "~/.claude/rules/git-commit.md (guard (e), recorded holds, is still yours to check)."
  exit 2
end

raw = $stdin.read.to_s
begin
  data = JSON.parse(raw)
  exit 0 unless data["tool_name"].nil? || data["tool_name"] == "Bash"
  cmd = data.dig("tool_input", "command").to_s
  # No quick exit on the text: `${G}h`, `$'\x67h'` and `g""h` all run gh, and
  # a parse costs well under the Ruby start-up (about 2 ms for 1 KB).
  exit 0 if cmd.strip.empty?

  merge_guard_refuse(["git-command.rb could not be loaded, so the command shape is unknown"]) if GitCommand.nil? && cmd.match?(/merge/i)
  exit 0 if GitCommand.nil?

  alias_table = nil
  aliases = lambda do
    alias_table ||= begin
      out = MergeGuard::Gh.new(Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10).run(["alias", "list"])
      out.each_line.each_with_object({}) do |l, h|
        k, v = l.split(/:\s+|\t/, 2)
        h[k.strip] = v.to_s.strip if k && v
      end
    end
  end
  cwd = data["cwd"].to_s
  cwd = Dir.pwd if cwd.empty?
  scan = MergeGuardScan.new(ENV.fetch("HOME", nil), aliases)
  begin
    scan.send(:run_top, cmd.scrub, cwd)
  rescue MergeGuard::GhError => e
    merge_guard_refuse(["a gh alias could not be resolved (#{e.message}), so the command may be a merge"])
  rescue StandardError, SystemStackError
    merge_guard_refuse(["the command names gh and merge but could not be parsed; run the merge as a plain command"]) if cmd.match?(/merge/i)
    exit 0
  end
  unless scan.unparsed.empty?
    merge_guard_refuse(["a nested string names gh and merge but could not be parsed; run the merge as a plain command"])
  end
  merges = scan.merges.reject { |m| m.kind == :alias_def && scan.calls.size < 2 }
  exit 0 if merges.empty?

  budget = ENV.fetch("MERGE_GUARD_BUDGET", MergeGuard::DEFAULT_BUDGET.to_s).to_f
  gh = MergeGuard::Gh.new(Process.clock_gettime(Process::CLOCK_MONOTONIC) + budget)
  sleeper = ->(s) { sleep(s) }
  out = []
  merges.each do |m|
    begin
      failures, label = MergeGuard.check(m, gh, sleeper)
    rescue MergeGuard::GhError => e
      failures = ["the PR could not be read, refusing (fail-closed): #{e.message}"]
      label = nil
    end
    failures.each { |f| out << "#{label || m.text}: #{f}" }
  end
  merge_guard_refuse(out) unless out.empty?
  exit 0
rescue SystemExit
  raise
rescue StandardError, ScriptError => e
  # Internal error: refuse only when the payload may be a merge.
  flat = raw.delete("'\"\\")
  if flat.include?("gh") && flat.match?(/merge/i)
    warn "merge-guard: internal error (#{e.class}: #{e.message[0, 200]}); refusing (fail-closed)"
    exit 2
  end
  exit 0
end
