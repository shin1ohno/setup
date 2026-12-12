#!/usr/bin/env ruby
# frozen_string_literal: true

# PreToolUse (Bash) hook: refuse a pull-request merge whose invariant guards
# do not hold. It checks guards (a) to (d) of "Merge Execution Default" in
# ~/.claude/rules/git-commit.md through gh, right before the merge runs:
#   (a) every required check of the base branch reported and passed
#       (SUCCESS, NEUTRAL or SKIPPED, judged on the newest run of each name;
#       a run with no timestamp yet, QUEUED / PENDING, is the newest); a
#       required check missing from the status rollup fails the guard.
#       Required names come from the repository rulesets (GET
#       repos/O/R/rules/branches/BASE) and the legacy branch protection (GET
#       repos/O/R/branches/BASE). A ruleset "workflows" rule (required
#       workflows, whose check names the API does not give) makes every check
#       in the rollup required, and so does having no required check at all;
#       then an empty rollup fails unless the base branch has no
#       .github/workflows directory (a repository without CI).
#   (b) with --delete-branch / -d: no open PR has the head branch as its base
#       (a deleted base closes stacked PRs for good).
#   (c) mergeStateStatus is not UNKNOWN; UNKNOWN is re-read up to
#       MERGE_GUARD_UNKNOWN_TRIES times (default 5), MERGE_GUARD_UNKNOWN_SLEEP
#       seconds apart (default 2), then refused.
#   (d) no unresolved review thread (the reviewThreads GraphQL query of
#       docs/git-commit-detail.md#pr-review-comment-fetch); more than 100
#       threads cannot be confirmed and fail the guard.
# `gh pr merge --auto` only arms auto-merge: GitHub itself waits for the
# required checks and mergeability, so (a) and (c) are left to GitHub and only
# (b) and (d) are checked (a thread opened after arming is not seen). Guard
# (e), recalling recorded holds, stays prose.
#
# What counts as a merge is only what the shell executes: `gh pr merge` (not
# with a true --disable-auto or --help; `--help=false` is a merge), a REST
# merge (`gh api -X PUT repos/O/R/pulls/N/merge`, guards a, c, d), a gh alias
# expanding to `pr merge` (looked up with the command's own GH_CONFIG_DIR /
# XDG_CONFIG_HOME). Refused outright, since what they merge is not knowable
# here: a GraphQL mergePullRequest / enablePullRequestAutoMerge (in the
# arguments or a heredoc), a shell gh alias (`!...`) whose text names a merge,
# `gh alias set` of a merging alias in a command that runs gh again, a git -c
# alias that runs gh ... merge, a merge run as an argument of a command that
# can append arguments (xargs, parallel, find -exec, fd -x), a merge whose
# repository the same command re-points first (gh repo set-default, git
# remote / clone / init) without -R or a URL, a merge with no PR named after
# the same command changes branch (git checkout / switch ..., gh pr
# checkout), and a merge in a directory that does not exist yet.
#
# The command shape comes from the shared parser git-command.rb (compound
# commands, subshells, $(...), bash -c / eval / heredoc / piped scripts,
# wrappers such as env / command / exec / sudo / su / timeout, ssh command
# strings, static variables and $'...' quoting), extended by a subclass that
# reads a `gh` word as a call to record instead of as data. A string that is
# only an argument is text, not a command: a call found in a nested command
# string counts only when the command holding the string is one that runs
# it (a shell, flock, watch, sg, parallel, tmux, trap, git rebase -x ...), so
# `inbox.py post --text '... gh pr merge 42'`, `claude -p '...'` or `hc send
# T '...'` is never read as a merge.
#
# Not found (SH1-710 reviews): a script that is the output of a $(...) or a
# decoder (`bash -c "$(...)"`, `base64 -d | bash`, `source <(...)`, `bash
# <(...)`), a script file, an interpreter's program (`python3 -c`, `ruby
# -e`), bash arrays, set -- / "$@" / functions forwarding arguments, brace
# expansion, IFS tricks, command-word substitution (`$(which gh)`, zsh =gh,
# hash -p, symlinks or copies of gh), `gh alias import`, a GraphQL query read
# from a file (`-F query=@f`, `--input`), curl against the REST merge
# endpoint, REST writes that are not a PR merge (POST repos/O/R/merges, PATCH
# git/refs), make or git aliases defined in an earlier command, gh
# extensions, tmux / hc sends to another terminal, the time between this
# check and the merge, and agents whose hooks are not Claude Code's (Codex,
# agy). It is an accident-prevention guard on the receiving side; the prose
# rule stays.
#
# Outcome: exit 2 with a reason naming each failed guard, or exit 0 with no
# output. The hook never prints a permission decision, so it can only refuse;
# it never approves or widens anything. Fail-closed by decision: when the
# command is a merge and a guard cannot be evaluated (gh missing, a gh error
# or timeout, an unknown repository or PR, a command the parser cannot read
# that names gh and merge, an internal error), the merge is refused with the
# reason. A TERM / INT / HUP (Claude Code's 60 s hook timeout) also exits 2
# after killing the gh children; a gh that ignores TERM gets KILL, so the
# hook finishes inside its budget. It is registered without onFailure:
# block, so a hook that cannot start at all (broken ruby) fails open rather
# than stopping every Bash command. A command that is not a merge exits 0
# untouched.
#
# CRuby stdlib only, Ruby 2.6 compatible (see git-command.rb).

require "json"
require "open3"
require "erb"
require "yaml"

begin
  require_relative "git-command"
rescue LoadError, StandardError
  GitCommand = nil
end

module MergeGuard
  PASS = %w[SUCCESS NEUTRAL SKIPPED].freeze
  # pflag's boolean literals.
  TRUE_VALUES = %w[true 1 t T TRUE True].freeze
  FALSE_VALUES = %w[false 0 f F FALSE False].freeze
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
  MERGE_TEXT = /pr\s+merge|pulls\/\S*\/merge|mergePullRequest|enablePullRequestAutoMerge/.freeze
  GRAPHQL_MERGE = /mergePullRequest|enablePullRequestAutoMerge/.freeze
  # Commands that append arguments to the command they run.
  APPENDERS = %w[xargs parallel find fd fdfind rush].freeze
  # Commands that run a string argument as a command; a call found in a
  # nested string of any other command is text.
  STRING_RUNNERS = %w[bash sh zsh dash ksh flock watch sg parallel tmux screen trap git eval nsenter
                      unshare chroot systemd-run setsid runuser su sudo script osascript fish].freeze
  # Leading words skipped to find the command holding a string.
  PREFIXES = %w[env command builtin nohup time timeout nice exec noglob nocorrect stdbuf ionice chrt
                taskset caffeinate].freeze
  # git subcommands that change the current branch, and those that re-point
  # the repository gh resolves from the directory.
  BRANCH_MOVES = %w[checkout switch branch reset rebase merge pull worktree stash].freeze
  RETARGETS = %w[remote clone init].freeze
  DEFAULT_BUDGET = 45 # seconds for all gh calls; settings.json gives the hook 60
  CALL_TIMEOUT = 15

  class GhError < StandardError; end

  # A gh call the parser found: argv after the gh word, the directory it runs
  # in (nil when unknown or on another host), whether it is certain to run as
  # written, its environment, whether a command around it appends arguments
  # (xargs, find -exec ...), and its stdin text.
  Call = Struct.new(:argv, :dir, :certain, :env, :tail, :stdin, keyword_init: true)

  # A merge to check: kind :pr_merge / :rest_merge, the PR selector, the -R
  # value, --delete-branch, --auto, the shown text; or kind :refuse /
  # :alias_def with reason.
  Merge = Struct.new(:kind, :selector, :repo, :delete_branch, :auto, :call, :text, :reason,
                     keyword_init: true)

  # Every gh child, so a signal can kill them (see the trap below).
  CHILDREN = {}

  module_function

  # [positionals, {flag => [value or true, ...]}] for a gh argv.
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
          if a[j + 1] == "=" # `-d=false`: a boolean with a value
            (flags["-#{ch}"] ||= []) << a[(j + 2)..]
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

  # A boolean that is certainly true (bare, or a true literal): used where
  # true makes the call not a merge, so `--help=false` stays a merge.
  def set_true?(flags, *names)
    v = flag(flags, *names)
    v == true || TRUE_VALUES.include?(v)
  end

  # A boolean that may be true (present and not a false literal): used where
  # true makes a guard apply, so `--delete-branch=$X` is checked.
  def maybe_true?(flags, *names)
    v = flag(flags, *names)
    !v.nil? && !FALSE_VALUES.include?(v)
  end

  def refuse(call, text, reason)
    Merge.new(kind: :refuse, call: call, text: text, reason: reason)
  end

  # The merge an argv performs, nil for none. aliases: a lambda giving the
  # alias table ({name => expansion}) for an env, or raising GhError.
  def classify(call, aliases, expanded: false)
    merge = classify_argv(call, aliases, expanded)
    if merge && call.tail && %i[pr_merge rest_merge].include?(merge.kind)
      return refuse(call, merge.text, "a command around it (xargs, parallel, find -exec ...) can append " \
                                      "arguments such as -R or --delete-branch; run the merge directly")
    end
    merge
  end

  def classify_argv(call, aliases, expanded)
    argv = call.argv
    pos, flags = split_flags(argv)
    text = (["gh"] + argv).join(" ")
    if call.tail && (pos.empty? || (pos.size < 2 && %w[pr api].include?(pos[0])))
      return refuse(call, text, "gh takes its subcommand from the command around it (xargs, parallel, " \
                                "find -exec ...), which may be a merge; run gh directly")
    end
    return nil if pos.empty? || set_true?(flags, "--help", "-h")

    # `X="pr merge"; gh $X 42`: the parser keeps an unquoted expansion as one
    # word; a command word with blanks is split as the shell would.
    if pos.first(2).any? { |w| w.match?(/\s/) }
      heads = pos.first(2)
      argv = argv.flat_map { |a| heads.include?(a) ? a.split : [a] }
      call = Call.new(argv: argv, dir: call.dir, certain: call.certain, env: call.env, tail: call.tail,
                      stdin: call.stdin)
      pos, flags = split_flags(argv)
      text = (["gh"] + argv).join(" ")
    end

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
      return nil if set_true?(flags, "--disable-auto")

      Merge.new(kind: :pr_merge, selector: pos[2], repo: flag(flags, "-R", "--repo"),
                delete_branch: maybe_true?(flags, "-d", "--delete-branch"),
                auto: set_true?(flags, "--auto"), call: call, text: text)
    when "api"
      if pos[1] == "graphql"
        return nil unless argv.any? { |a| a.match?(GRAPHQL_MERGE) } || call.stdin.to_s.match?(GRAPHQL_MERGE)

        return refuse(call, text, "a GraphQL mergePullRequest / enablePullRequestAutoMerge cannot be " \
                                  "checked here; merge with `gh pr merge <n>` so guards (a)-(d) run")
      end
      m = REST_MERGE.match(pos[1].to_s)
      return nil unless m

      method = flag(flags, "-X", "--method")
      if method.nil? || method == true
        method = flags["-f"] || flags["-F"] || flags["--field"] || flags["--raw-field"] || flags["--input"] ? "POST" : "GET"
      end
      return nil unless method.upcase == "PUT" || method.include?("$")

      owner, name, number = m.captures
      repo = owner.start_with?("{") || name.start_with?("{") ? nil : "#{owner}/#{name}"
      Merge.new(kind: :rest_merge, selector: number, repo: repo || flag(flags, "-R", "--repo"),
                delete_branch: false, auto: false, call: call, text: text)
    else
      return nil if BUILTINS.include?(pos[0]) || expanded

      expansion = aliases.call(call.env)[pos[0]]
      return nil unless expansion

      if expansion.start_with?("!")
        return nil unless expansion.match?(MERGE_TEXT)

        return refuse(call, text, "gh alias '#{pos[0]}' runs a shell command that merges; run " \
                                  "`gh pr merge <n>` directly so guards (a)-(d) run")
      end
      classify(Call.new(argv: expand_alias(expansion, argv, pos[0]), dir: call.dir, certain: call.certain,
                        env: call.env, tail: call.tail, stdin: call.stdin), aliases, expanded: true)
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

  # The alias table gh uses for a call's environment: `gh alias list` (YAML,
  # a shell alias is quoted: `sm: '!gh pr merge'`) run with the command's own
  # GH_CONFIG_DIR / XDG_CONFIG_HOME, which must be static absolute paths.
  def alias_table(gh, env, cache)
    cenv = env.select { |k, _| %w[GH_CONFIG_DIR XDG_CONFIG_HOME].include?(k) }
    cenv.each do |k, v|
      unless v.start_with?("/") && !v.include?("$")
        raise GhError, "#{k}=#{v} is not a static absolute path, so the gh aliases it selects are unknown"
      end
    end
    cache[cenv] ||= begin
      table = YAML.safe_load(gh.run(["alias", "list"], env: cenv))
      table = {} if table.nil?
      raise GhError, "`gh alias list` did not give a name: expansion table" unless table.is_a?(Hash)

      table.each_with_object({}) { |(k, v), h| h[k.to_s] = v.to_s }
    rescue Psych::Exception => e
      raise GhError, "`gh alias list` output is not YAML (#{e.class})"
    end
  end

  # Runs gh with a per-call timeout inside the hook's total budget. The child
  # runs in its own process group; on timeout it gets TERM, then KILL.
  class Gh
    def initialize(deadline)
      @deadline = deadline
      @env = { "GH_PROMPT_DISABLED" => "1", "GH_PAGER" => "cat", "NO_COLOR" => "1",
               "GH_NO_UPDATE_NOTIFIER" => "1", "GH_SPINNER_DISABLED" => "1" }
    end

    def run(args, dir: nil, env: {})
      left = @deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      what = "`gh #{args.first(3).join(' ')}`"
      raise GhError, "time budget exhausted before #{what}" if left < 1

      limit = [CALL_TIMEOUT, left].min
      opts = { pgroup: true }
      if dir
        raise GhError, "directory #{dir} does not exist (yet)" unless File.directory?(dir)

        opts[:chdir] = dir
      end
      stdin, out, err, thr = Open3.popen3(@env.merge(env), "gh", *args, **opts)
      CHILDREN[thr.pid] = true
      begin
        stdin.close
        o = reader(out)
        e = reader(err)
        unless thr.join(limit)
          MergeGuard.kill_group(thr)
          [o, e].each { |t| t.join(1) }
          raise GhError, "#{what} timed out after #{limit.round}s"
        end
        text = o.join(2) ? o.value.to_s : ""
        msg = (e.join(2) ? e.value.to_s : "").strip.lines.first.to_s.strip
        raise GhError, "#{what} exited #{thr.value.exitstatus}: #{msg[0, 200]}" unless thr.value.success?

        text
      ensure
        CHILDREN.delete(thr.pid)
        [stdin, out, err].each { |io| io.close unless io.closed? }
      end
    rescue Errno::ENOENT
      raise GhError, "gh is not on PATH"
    end

    private

    # A pipe is drained by its own thread; the pipes are closed only after.
    def reader(io)
      t = Thread.new do
        io.read
      rescue IOError
        ""
      end
      t.report_on_exception = false
      t
    end
  end

  # TERM to the child's group, KILL after a second if it is still there
  # (open3's waiter thread reaps it).
  def kill_group(thr)
    signal_group("TERM", thr.pid)
    return if thr.join(1)

    signal_group("KILL", thr.pid)
    thr.join(2)
  end

  def signal_group(sig, pid)
    Process.kill(sig, -pid)
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end

  def json(text, what)
    JSON.parse(text)
  rescue JSON::ParserError
    raise GhError, "#{what}: gh returned text that is not JSON"
  end

  # [failures, label] for one merge. ctx: what the rest of the command does
  # (:retarget, :branch_move).
  def check(merge, gh, sleeper, ctx = {})
    return [[merge.reason], nil] if merge.kind == :refuse || merge.kind == :alias_def

    sel = merge.selector
    if sel.to_s.include?("$")
      return [["the PR selector '#{sel}' is not static; name the PR literally"], nil]
    end
    url = sel.to_s.match?(%r{\Ahttps?://})
    repo = merge.repo || merge.call.env["GH_REPO"]
    if repo.nil? && !url && ctx[:retarget]
      return [["the same command re-points the repository first (#{ctx[:retarget]}), so the PR gh will " \
               "merge is not the one readable now; pass -R OWNER/REPO or a PR URL"], nil]
    end
    if sel.nil? && ctx[:branch_move]
      return [["no PR is named and the same command changes branch first (#{ctx[:branch_move]}); " \
               "name the PR"], nil]
    end
    if repo.nil? && merge.call.dir.nil? && !url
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
    raise GhError, "pr view gave no PR" unless pr.is_a?(Hash)

    host, owner, name = pr["url"].to_s.match(%r{\Ahttps?://([^/]+)/([^/]+)/([^/]+)/pull/\d+}).to_a[1..3]
    raise GhError, "pr view gave no PR url" unless owner

    full = "#{owner}/#{name}"
    env = host == "github.com" ? {} : { "GH_HOST" => host }
    rrepo = host == "github.com" ? full : "#{host}/#{full}"
    num = pr["number"].to_s
    label = "#{full}##{num}"
    failures = []
    # --auto: GitHub waits for checks and mergeability itself.
    guard(failures, "a") { guard_a(pr, gh, full, env) } unless merge.auto
    guard(failures, "b") { guard_b(pr, gh, rrepo, env) } if merge.delete_branch
    guard(failures, "c") { guard_c(pr, gh, rrepo, num, env, sleeper) } unless merge.auto
    guard(failures, "d") { guard_d(gh, owner, name, num, env) }
    [failures, label]
  end

  def guard(failures, letter)
    msg = yield
    failures << "guard (#{letter}) #{msg}" if msg
  rescue GhError => e
    failures << "guard (#{letter}) could not be verified, refusing (fail-closed): #{e.message}"
  end

  LATEST = "\u{10FFFF}" # sorts after every timestamp: a run not started yet is the newest

  def rollup_states(pr)
    latest = {}
    Array(pr["statusCheckRollup"]).each do |c|
      next unless c.is_a?(Hash)

      name = c["name"] || c["context"] || "(unnamed check)"
      state = if c["__typename"] == "StatusContext" || (c.key?("state") && !c.key?("status"))
                c["state"].to_s
              elsif c["status"].to_s == "COMPLETED"
                c["conclusion"].to_s
              else
                c["status"].to_s
              end
      at = (c["completedAt"] || c["startedAt"]).to_s
      at = LATEST if at.empty? || at.start_with?("0001-")
      prev = latest[name]
      latest[name] = [state, at] if prev.nil? || at >= prev[1]
    end
    latest.transform_values(&:first)
  end

  # [required names, whether a ruleset requires workflows].
  def required_checks(pr, gh, full, env)
    base = ERB::Util.url_encode(pr["baseRefName"].to_s)
    names = []
    workflows = false
    gh.run(["api", "--paginate", "repos/#{full}/rules/branches/#{base}", "--jq", ".[]"], env: env).each_line do |l|
      next if l.strip.empty?

      rule = json(l, "rules")
      raise GhError, "rules: a rule is not an object" unless rule.is_a?(Hash)

      workflows = true if rule["type"] == "workflows"
      next unless rule["type"] == "required_status_checks"

      Array(rule.dig("parameters", "required_status_checks")).each { |c| names << c["context"] }
    end
    branch = json(gh.run(["api", "repos/#{full}/branches/#{base}"], env: env), "branch")
    raise GhError, "branch: not an object" unless branch.is_a?(Hash)

    rsc = branch.dig("protection", "required_status_checks") || {}
    names.concat(Array(rsc["contexts"]))
    names.concat(Array(rsc["checks"]).map { |c| c["context"] })
    [names.compact.uniq, workflows]
  end

  # Whether BASE has a .github/workflows directory (404: none).
  def has_workflows?(pr, gh, full, env)
    ref = ERB::Util.url_encode(pr["baseRefName"].to_s)
    gh.run(["api", "repos/#{full}/contents/.github/workflows?ref=#{ref}", "--jq", "length"], env: env)
    true
  rescue GhError => e
    return false if e.message.include?("HTTP 404")

    raise
  end

  def guard_a(pr, gh, full, env)
    states = rollup_states(pr)
    required, workflows = required_checks(pr, gh, full, env)
    bad = []
    required.each do |n|
      s = states[n]
      if s.nil?
        bad << "'#{n}' has not reported yet"
      elsif !PASS.include?(s)
        bad << "'#{n}' is #{s.empty? ? 'unknown' : s}"
      end
    end
    return (bad.empty? ? nil : "required checks: #{bad.join(', ')}") unless required.empty? || workflows

    why = workflows ? "a ruleset requires workflows" : "no required check is configured"
    if states.empty?
      return nil if !workflows && !has_workflows?(pr, gh, full, env)

      return "checks: #{why} and no check has reported yet (absence is not green); wait for CI"
    end
    states.each { |n, s| bad << "'#{n}' is #{s.empty? ? 'unknown' : s}" unless PASS.include?(s) || required.include?(n) }
    bad.empty? ? nil : "checks: #{why}, so every check must pass: #{bad.uniq.join(', ')}"
  end

  def guard_b(pr, gh, rrepo, env)
    head = pr["headRefName"].to_s
    list = json(gh.run(["pr", "list", "-R", rrepo, "--base", head, "--state", "open", "--json", "number"],
                       env: env), "pr list")
    raise GhError, "pr list: not a list" unless list.is_a?(Array)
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
      break unless state == "UNKNOWN" || state.empty?

      sleeper.call(pause)
      view = json(gh.run(["pr", "view", num, "-R", rrepo, "--json", "mergeStateStatus"], env: env), "pr view")
      state = view.is_a?(Hash) ? view["mergeStateStatus"].to_s : ""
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
    threads = data.is_a?(Hash) ? data.dig("data", "repository", "pullRequest", "reviewThreads") : nil
    raise GhError, "graphql returned no reviewThreads" unless threads.is_a?(Hash)

    open = Array(threads["nodes"]).reject { |t| t.is_a?(Hash) && t["isResolved"] == true }
    more = threads.dig("pageInfo", "hasNextPage")
    return nil if open.empty? && !more

    paths = open.map { |t| t.is_a?(Hash) ? t["path"] : nil }.compact.uniq.first(5).join(", ")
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
    attr_reader :calls, :unparsed, :merges, :git_subs, :git_refusals

    def initialize(home, aliases)
      super(home)
      @calls = []
      @merges = []
      @unparsed = []
      @git_subs = []
      @git_refusals = []
      @aliases = aliases
    end

    private

    def command_name(word)
      name = super
      name == "gh" ? "git" : name
    end

    def names_commit?(text)
      super || text.include?("gh")
    end

    # A nested string is read as commands only inside a command that runs
    # its string arguments (MergeGuard::STRING_RUNNERS); in any other
    # command (inbox.py --text, claude -p, hc send, mkdir) it is text.
    def scan_nested(cmd, word, cwd, depth, stdin_free, dir: cwd, remote: false)
      return nil unless MergeGuard::STRING_RUNNERS.include?(holder(cmd))

      super
    end

    # The name of the command holding cmd's words, past assignments and
    # prefix wrappers with their options and durations.
    def holder(cmd)
      cmd.words.each do |w|
        v = w.value
        next if w.raw.match?(ASSIGNMENT) || v.start_with?("-") || v.match?(/\A\d+(\.\d+)?[smhd]?\z/)

        name = v.sub(%r{\A.*/}m, "")
        next if MergeGuard::PREFIXES.include?(name)

        return name
      end
      nil
    end

    def fallback_nested(src, cwd)
      super
      @unparsed << src if src.include?("gh") && src.match?(/merge/i)
    end

    def git_invocation(cmd, words, dir, cwd, env, remote: false)
      inv = super
      unless words[0].value.sub(%r{\A.*/}m, "") == "gh"
        @git_subs << inv.subcommand.to_s
        inv.globals.each do |k, v|
          next unless k == "-c" && v.to_s.match?(/\Aalias\.[^=]*=\s*!/) && v.to_s.match?(/gh/) && v.to_s.match?(/merge/)

          @git_refusals << "git -c #{v[0, 80]}: a git alias that runs gh ... merge cannot be checked; " \
                           "run `gh pr merge <n>` directly"
        end
        return inv
      end

      before = cmd.words.take_while { |w| !w.equal?(words[0]) && w.value != words[0].value }
      tail = before.any? { |w| MergeGuard::APPENDERS.include?(w.value.sub(%r{\A.*/}m, "")) }
      call = MergeGuard::Call.new(argv: words[1..].map(&:value), dir: inv.dir, certain: inv.certain,
                                  env: inv.env, tail: tail, stdin: inv.stdin)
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

# Claude Code ends a hook past its timeout with a signal; a signal must not
# turn into a non-blocking error that lets the merge run. Kill the gh
# children and refuse.
%w[TERM INT HUP].each do |sig|
  Signal.trap(sig) do
    MergeGuard::CHILDREN.each_key do |pid|
      Process.kill("KILL", -pid)
    rescue StandardError
      nil
    end
    $stderr.write("merge-guard: stopped by SIG#{sig} before the guards finished; refusing (fail-closed)\n")
    exit!(2)
  end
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

  budget = ENV.fetch("MERGE_GUARD_BUDGET", MergeGuard::DEFAULT_BUDGET.to_s).to_f
  gh = MergeGuard::Gh.new(Process.clock_gettime(Process::CLOCK_MONOTONIC) + budget)
  alias_cache = {}
  aliases = ->(env) { MergeGuard.alias_table(gh, env || {}, alias_cache) }
  cwd = data["cwd"].to_s
  cwd = Dir.pwd if cwd.empty?
  scan = MergeGuardScan.new(ENV.fetch("HOME", nil), aliases)
  begin
    scan.run_top(cmd.scrub, cwd)
  rescue MergeGuard::GhError => e
    merge_guard_refuse(["a gh alias could not be resolved (#{e.message}), so the command may be a merge"])
  rescue StandardError, SystemStackError
    merge_guard_refuse(["the command names gh and merge but could not be parsed; run the merge as a plain command"]) if cmd.match?(/merge/i) && cmd.include?("gh")
    exit 0
  end
  unless scan.unparsed.empty?
    merge_guard_refuse(["a nested string names gh and merge but could not be parsed; run the merge as a plain command"])
  end
  merge_guard_refuse(scan.git_refusals) unless scan.git_refusals.empty?
  merges = scan.merges.reject { |m| m.kind == :alias_def && scan.calls.size < 2 }
  exit 0 if merges.empty?

  ctx = {}
  moves = scan.git_subs & MergeGuard::BRANCH_MOVES
  ctx[:branch_move] = "git #{moves.first}" unless moves.empty?
  ctx[:branch_move] ||= "gh pr checkout" if scan.calls.any? { |c| MergeGuard.split_flags(c.argv)[0].first(2) == %w[pr checkout] }
  targets = scan.git_subs & MergeGuard::RETARGETS
  ctx[:retarget] = "git #{targets.first}" unless targets.empty?
  ctx[:retarget] ||= "gh repo set-default" if scan.calls.any? { |c| MergeGuard.split_flags(c.argv)[0].first(2) == %w[repo set-default] }

  sleeper = ->(s) { sleep(s) }
  out = []
  merges.each do |m|
    begin
      failures, label = MergeGuard.check(m, gh, sleeper, ctx)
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
