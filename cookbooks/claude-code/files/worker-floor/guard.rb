#!/usr/bin/env ruby
# frozen_string_literal: true

# PreToolUse (Bash) hook of the profile-floor agent (minimal-load design
# SH1-608, guarantee G3). The Agent tool takes no argv, so an Agent-route
# worker cannot get `--settings worker-floor/impl.json`; this hook applies the
# same Bash deny list instead. The list is read from impl.json beside this file,
# so the two never drift.
#
# What it denies (exit 2, the reason on stderr, which Claude Code shows the
# model and blocks the call):
#   1. Every simple command the shell would run that matches a deny entry of
#      impl.json. `Bash(<prefix>:*)` is the command equal to <prefix> or
#      starting with "<prefix> "; `Bash(<glob>)` is a glob whose * also
#      matches spaces and /, and ? one character ([ ] and \ are refused).
#   2. Whatever impl.json says, a git push (or send-pack) that forces, mirrors
#      or deletes: --force, --force-with-lease, --force-if-includes, --mirror,
#      --delete, --prune or an unambiguous abbreviation of one, -f / -d in a
#      short-option cluster, a +refspec or a :refspec; and git config / git -c
#      that sets remote.*.mirror true or a remote.*.push refspec with + or :,
#      or an alias whose expansion would be denied.
#   3. A denied command hidden in a value some program runs: command-valued
#      environment variables (COMMAND_VARS: GIT_SSH_COMMAND, EDITOR, PAGER,
#      BASH_ENV ...), command-valued git configuration (GIT_COMMAND_KEY:
#      core.sshCommand, core.pager, credential helpers ...) set by -c, git
#      config or GIT_CONFIG_KEY_n, gh config set editor / pager / browser,
#      trap, ssh -o ProxyCommand / LocalCommand and rsync -e.
#   4. gh api calls that do what the denied gh pr subcommands do, or move or
#      delete a ref: the REST routes for pulls (create, merge, reopen),
#      merges and git/refs with a method other than GET, and the GraphQL
#      mutations in GH_MUTATIONS; a body from --input or -F key=@file in
#      such a call cannot be read and is refused.
#   5. What it cannot verify (fail closed): input that does not parse (an
#      unterminated quote, $( or backquote, an unbalanced parenthesis,
#      nesting deeper than MAX_DEPTH), eval / sh -c / ssh / watch of text that
#      is not literal, a shell reading its script from a pipe, a file or an
#      unknown stdin, an unreadable deny list or event.
#
# How a command is found: the command string is tokenized the way bash and
# zsh read it (single, double, $'...' and $"..." quoting, backslashes, line
# continuations, comments, ; & && || | |& and newlines, ( ) subshells, { }
# groups, if / while / until / for / case, functions, here-documents and
# here-strings), and every simple command is checked, including those inside
# $( ), backquotes, <( ) / >( ), ${...}, $(( )) and unquoted here-documents,
# all of which run. A command word is compared by its basename, lowercased
# (macOS file systems ignore case), after zsh's =cmd expansion. Leading
# NAME=value words, the keywords ! { } if then elif else do while until, and
# the wrappers in WRAPPERS (env, command, exec, nohup, sudo, doas, time, nice,
# timeout, stdbuf, xargs, ...) are unwrapped with their options. The scripts
# of sh / bash / zsh / dash / ksh / fish -c, eval, env -S, su / runuser /
# flock / script / sg -c, watch, ssh remote commands, aliases, git rebase
# --exec, git submodule foreach, git -c alias.X / git config alias.X and gh
# alias set are parsed and checked the same way, as is a shell's
# here-document or here-string script. Any later word of a command that is
# not a data command (DATA: echo, printf, grep ...) and names a command the
# guard knows (SCAN_HEADS) is checked as a command too, so wrappers the guard
# does not model (mise exec --, docker exec, find -exec ...) are covered.
# gh is compared with its -R / --repo options removed, git with its global
# options (-C, -c, --git-dir ...) removed, on both the command and the deny
# entry, so the options cannot hide the subcommand.
#
# Unknown text: an expansion the guard cannot resolve ($VAR the command did
# not assign, $(...) output, a glob or brace expansion) is a wildcard: unquoted
# it may be any text, spaces included (word splitting); quoted, any text
# within one word. A command is denied when some value of its wildcards would
# match an entry. Variables are resolved from assignments in the same command
# at its top level (NAME=value; export NAME=value), and HOME, USER, LOGNAME and
# TMPDIR from the environment; an assignment in a subshell, a branch, a loop
# or a pipeline, or a second different value, leaves the variable unknown.
#
# What it does not see: a script file run by name or `source` (the content
# is not in the command, and reading it here would race), code in another
# language (python -c, ruby -e, node -e ...), git or gh configuration or
# aliases set outside the command, a copied or renamed binary, GitHub API
# calls through curl or other clients and gh api routes beyond those in 4,
# and executors it does not model (tmux send-keys, expect, nsenter, at ...). Settings deny rules, the --tools limit and the
# repository's branch rulesets are the other layers.
#
# Usage: guard.rb [impl.json]   (stdin: the PreToolUse event JSON)

require "json"

module WorkerFloor
  ANY = :any    # unknown text, spaces included
  WORD = :word  # unknown text within one word
  MAX_DEPTH = 12
  ASSIGNMENT = /\A([A-Za-z_][A-Za-z0-9_]*)(\[[^\]]*\])?(\+)?=/.freeze
  NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/.freeze

  class Unverifiable < StandardError; end

  class Denied < StandardError; end

  Word = Struct.new(:parts, :raw) do
    def literal
      parts.all? { |part| part.is_a?(String) } ? parts.join : nil
    end
  end

  Command = Struct.new(:words, :stdin, :sep_before, :nest)

  # Shell variables as far as the command text shows them.
  class Scope
    ENV_NAMES = %w[HOME USER LOGNAME TMPDIR].freeze

    def initialize(vars = {}, exported = {})
      @vars = vars
      @exported = exported
    end

    def lookup(name)
      if @vars.key?(name)
        value = @vars[name]
        value.is_a?(String) ? value : nil
      elsif ENV_NAMES.include?(name)
        ENV.fetch(name, nil)
      end
    end

    def set(name, value)
      @vars[name] = value.nil? || (@vars.key?(name) && @vars[name] != value) ? :unknown : value
    end

    def forget(name)
      @vars[name] = :unknown
    end

    def export(name)
      @exported[name] = true
    end

    # Unquoted expansions split on IFS; once the command sets it, on anything.
    def ifs_set?
      @vars.key?("IFS")
    end

    # The scope a child shell starts with: exported variables and the
    # command's own NAME=value words; everything else is unknown.
    def child(env = {})
      vars = {}
      @exported.each_key { |name| vars[name] = @vars.fetch(name, :unknown) }
      env.each { |name, value| vars[name] = value.nil? ? :unknown : value }
      Scope.new(vars, vars.keys.map { |name| [name, true] }.to_h)
    end
  end

  # Splits shell text into simple commands, in the order they run. Commands
  # inside substitutions come before the command that holds them.
  class Parser
    BLANKS = [" ", "\t"].freeze
    WORD_END = [" ", "\t", "\n", ";", "&", "|", "(", ")"].freeze
    KEYWORDS = %w[! { } if then elif else fi do done while until esac].freeze
    OPENERS = %w[if while until for select case {].freeze
    CLOSERS = %w[fi done esac }].freeze

    def self.parse(src, scope, depth, nest = 0)
      out = []
      new(src, scope, out, depth, nest).script
      out
    end

    def self.assignment(word, scope)
      match = ASSIGNMENT.match(word.raw)
      return nil unless match

      name = match[1]
      return [name, nil] if match[2]

      first = word.parts[0]
      value = nil
      if first.is_a?(String) && first.start_with?(match[0])
        rest = [first[match[0].size..]] + word.parts[1..]
        value = Word.new(rest, "").literal
      end
      if match[3]
        before = scope.lookup(name)
        value = before && value ? before + value : nil
      end
      [name, value]
    end

    def initialize(src, scope, out, depth, nest)
      raise Unverifiable, "nesting deeper than #{MAX_DEPTH} levels" if depth > MAX_DEPTH

      @src = src
      @pos = 0
      @scope = scope
      @out = out
      @depth = depth
      @nest = nest
      @pending = []
      @word_end = -1
    end

    def script
      list(nil)
      read_heredocs
    end

    # Here-document text: only $ and ` are special.
    def text_parts
      parts = []
      quoted_text(parts, nil)
      parts
    end

    private

    def new_command(sep)
      Command.new([], nil, sep, @nest)
    end

    def list(term)
      cmd = new_command(:start)
      loop do
        skip_blanks
        c = @src[@pos]
        if c.nil?
          raise Unverifiable, "an unclosed ( or $(" if term == ")"
          raise Unverifiable, "a case without esac" if term == :case

          finish(cmd, :end)
          return
        end
        case c
        when "#"
          @pos += 1 until @src[@pos].nil? || @src[@pos] == "\n"
        when "\n"
          @pos += 1
          finish(cmd, :newline)
          read_heredocs
          cmd = new_command(:newline)
        when ";"
          if @src[@pos + 1] == ";" || @src[@pos + 1] == "&"
            raise Unverifiable, "a ;; outside case" unless term == :case

            @pos += @src[@pos + 1] == ";" && @src[@pos + 2] == "&" ? 3 : 2
            finish(cmd, :semi)
            return
          end
          @pos += 1
          finish(cmd, :semi)
          cmd = new_command(:semi)
        when "&"
          if @src[@pos + 1] == "&"
            @pos += 2
            finish(cmd, :and)
            cmd = new_command(:and)
          elsif @src[@pos + 1] == ">"
            redirection(cmd)
          else
            @pos += 1
            finish(cmd, :bg)
            cmd = new_command(:bg)
          end
        when "|"
          if @src[@pos + 1] == "|"
            @pos += 2
            finish(cmd, :or)
            cmd = new_command(:or)
          else
            @pos += @src[@pos + 1] == "&" ? 2 : 1
            finish(cmd, :pipe)
            cmd = new_command(:pipe)
          end
        when "("
          open_paren(cmd)
        when ")"
          raise Unverifiable, "an unmatched )" unless term == ")"

          @pos += 1
          finish(cmd, :end)
          return
        when "<", ">"
          if @src[@pos + 1] == "("
            cmd.words << read_word
          else
            redirection(cmd)
          end
        else
          if command_start?(cmd) && keyword_ahead?("esac") && term == :case
            finish(cmd, :end)
            return
          end
          if command_start?(cmd) && keyword_ahead?("case")
            @pos += 4
            case_clause
            cmd.words.clear
            next
          end
          word = read_word
          # An fd number written right before a redirection is not an argument.
          next if word.raw.match?(/\A\d+\z/) && ["<", ">"].include?(@src[@pos])

          cmd.words << word
        end
      end
    end

    def command_start?(cmd)
      cmd.words.all? { |word| KEYWORDS.include?(word.raw) }
    end

    def keyword_ahead?(keyword)
      @src[@pos, keyword.size] == keyword && (@src[@pos + keyword.size].nil? || WORD_END.include?(@src[@pos + keyword.size]))
    end

    def skip_blanks
      loop do
        if BLANKS.include?(@src[@pos])
          @pos += 1
        elsif @src[@pos] == "\\" && @src[@pos + 1] == "\n"
          @pos += 2
        else
          return
        end
      end
    end

    def skip_space_and_newlines
      loop do
        skip_blanks
        case @src[@pos]
        when "\n"
          @pos += 1
          read_heredocs
        when "#"
          @pos += 1 until @src[@pos].nil? || @src[@pos] == "\n"
        else
          return
        end
      end
    end

    def finish(cmd, sep)
      return if cmd.words.empty?

      @out << cmd
      track(cmd, sep)
      first = cmd.words[0].raw
      @nest += 1 if OPENERS.include?(first)
      @nest -= 1 if CLOSERS.include?(first) && @nest.positive?
    end

    # Records what the command does to variables.
    def track(cmd, sep)
      words = cmd.words
      reliable = @nest.zero? && %i[start newline semi].include?(cmd.sep_before) &&
                 %i[newline semi and end].include?(sep) && !KEYWORDS.include?(words[0].raw)
      i = 0
      i += 1 while i < words.size && KEYWORDS.include?(words[i].raw)
      assigns = []
      while i < words.size && (pair = Parser.assignment(words[i], @scope))
        assigns << pair
        i += 1
      end
      if i == words.size
        assigns.each { |name, value| reliable ? @scope.set(name, value) : @scope.forget(name) }
        return
      end
      # NAME=value before a command sets only that command's environment.
      assigns.each { |name, _| @scope.forget(name) }
      head = words[i].literal
      rest = words[(i + 1)..]
      case head
      when "export", "declare", "typeset", "local", "readonly"
        rest.each do |word|
          if (pair = Parser.assignment(word, @scope))
            reliable ? @scope.set(*pair) : @scope.forget(pair[0])
            @scope.export(pair[0]) if head == "export"
          elsif word.literal&.match?(NAME)
            @scope.export(word.literal) if head == "export"
            @scope.forget(word.literal) unless head == "export"
          end
        end
      when "read", "mapfile", "readarray", "getopts", "unset", "printf", "for", "select", "vared", "zparseopts"
        rest.each { |word| @scope.forget(word.literal) if word.literal&.match?(NAME) }
      end
    end

    def open_paren(cmd)
      last = cmd.words.last
      if command_start?(cmd)
        @pos += 1
        if @src[@pos] == "("
          @pos += 1
          arithmetic
        else
          @nest += 1
          list(")")
          @nest -= 1
        end
      elsif last && @word_end == @pos && last.raw.match?(ASSIGNMENT) && last.raw.end_with?("=")
        # NAME=( ... ): an array; its elements are words, never commands.
        @pos += 1
        loop do
          skip_space_and_newlines
          raise Unverifiable, "an unclosed array" if @src[@pos].nil?
          break if @src[@pos] == ")"

          raise Unverifiable, "an operator inside an array" if WORD_END.include?(@src[@pos])

          read_word
        end
        @pos += 1
        cmd.words[-1] = Word.new([ANY], last.raw)
      elsif @src[(@pos + 1)..].match?(/\A[ \t]*\)/)
        # NAME () { ...; }: a function definition; the name is not a command.
        @pos = @src.index(")", @pos) + 1
        cmd.words.clear
      else
        raise Unverifiable, "a ( inside a command"
      end
    end

    # (( ... )) and $(( ... )): only substitutions inside run.
    def arithmetic
      depth = 2
      start = @pos
      while depth.positive?
        c = @src[@pos]
        raise Unverifiable, "an unclosed ((" if c.nil?

        depth += 1 if c == "("
        depth -= 1 if c == ")"
        @pos += 1
      end
      Parser.new(@src[start...(@pos - 2)], @scope, @out, @depth + 1, @nest + 1).text_parts
    end

    def redirection(cmd)
      op = @src[@pos..][/\A(?:<<<|<<-|<<|<>|<&|>>|>&|>\||&>>|&>|<|>)/]
      @pos += op.size
      skip_blanks
      raise Unverifiable, "a redirection without a target" if @src[@pos].nil? || WORD_END.include?(@src[@pos])

      target = read_word
      case op
      when "<<", "<<-" then @pending << [cmd, target, op == "<<-"]
      when "<<<" then cmd.stdin = [:herestring, target]
      when "<", "<>", "<&" then cmd.stdin = [:file]
      end
    end

    def read_heredocs
      until @pending.empty?
        cmd, target, strip = @pending.shift
        quoted = target.raw.match?(/['"\\]/)
        delimiter = target.literal || target.raw
        body = +""
        while @pos < @src.size
          line_end = @src.index("\n", @pos) || @src.size
          line = @src[@pos...line_end]
          @pos = [line_end + 1, @src.size].min
          line = line.sub(/\A\t+/, "") if strip
          break if line == delimiter

          body << line << "\n"
        end
        parts = quoted ? [body] : Parser.new(body, @scope, @out, @depth + 1, @nest + 1).text_parts
        cmd.stdin = [:heredoc, Word.new(parts, body)]
      end
    end

    def case_clause
      @nest += 1
      loop do
        skip_space_and_newlines
        raise Unverifiable, "a case without in" if @src[@pos].nil? || WORD_END.include?(@src[@pos])
        break if read_word.raw == "in"
      end
      loop do
        skip_space_and_newlines
        raise Unverifiable, "a case without esac" if @src[@pos].nil?

        if keyword_ahead?("esac")
          @pos += 4
          break
        end
        @pos += 1 if @src[@pos] == "("
        loop do
          skip_blanks
          c = @src[@pos]
          raise Unverifiable, "an unterminated case pattern" if c.nil? || c == "\n"

          if c == ")"
            @pos += 1
            break
          elsif c == "|"
            @pos += 1
          elsif WORD_END.include?(c)
            raise Unverifiable, "an operator inside a case pattern"
          else
            read_word
          end
        end
        list(:case)
      end
      @nest -= 1
    end

    def add(parts, piece)
      if piece.is_a?(String) && parts.last.is_a?(String)
        parts[-1] << piece
      else
        parts << (piece.is_a?(String) ? piece.dup : piece)
      end
    end

    def read_word
      start = @pos
      parts = []
      expand = false
      brace = 0
      brace_list = false
      bracket = false
      loop do
        c = @src[@pos]
        break if c.nil? || WORD_END.include?(c)

        if c == "<" || c == ">"
          break unless @src[@pos + 1] == "("

          @pos += 2
          substitution
          add(parts, WORD)
          next
        end
        case c
        when "\\"
          n = @src[@pos + 1]
          if n.nil?
            add(parts, "\\")
            @pos += 1
          elsif n == "\n"
            @pos += 2
          else
            add(parts, n)
            @pos += 2
          end
        when "'"
          close = @src.index("'", @pos + 1)
          raise Unverifiable, "an unterminated single quote" unless close

          add(parts, @src[(@pos + 1)...close])
          @pos = close + 1
        when '"'
          @pos += 1
          quoted_text(parts, '"')
        when "$"
          dollar(parts, false)
        when "`"
          backquote(parts, false)
        else
          case c
          when "*", "?" then expand = true
          when "[" then bracket = true
          when "]" then expand = true if bracket
          when "{" then brace += 1
          when "}"
            expand = true if brace.positive? && brace_list
            brace -= 1 if brace.positive?
          when "," then brace_list = true if brace.positive?
          when "." then brace_list = true if brace.positive? && @src[@pos + 1] == "."
          end
          add(parts, c)
          @pos += 1
        end
      end
      raw = @src[start...@pos]
      raise Unverifiable, "an empty word at offset #{start}" if raw.empty?

      @word_end = @pos
      parts = [ANY] if expand && !raw.match?(ASSIGNMENT)
      parts = [WORD] if raw == "{}"
      Word.new(parts, raw)
    end

    # The inside of "..." (close '"') or here-document text (close nil).
    def quoted_text(parts, close)
      loop do
        c = @src[@pos]
        if c.nil?
          raise Unverifiable, "an unterminated double quote" if close

          return
        end
        if c == close
          @pos += 1
          return
        end
        case c
        when "\\"
          n = @src[@pos + 1]
          if n == "\n"
            @pos += 2
          elsif n && ("$`\\".include?(n) || (close && n == '"'))
            add(parts, n)
            @pos += 2
          else
            add(parts, "\\")
            @pos += 1
          end
        when "$" then dollar(parts, true)
        when "`" then backquote(parts, true)
        else
          add(parts, c)
          @pos += 1
        end
      end
    end

    def dollar(parts, quoted)
      n = @src[@pos + 1]
      unknown = quoted ? WORD : ANY
      if n == "("
        if @src[@pos + 2] == "("
          @pos += 3
          arithmetic
          add(parts, WORD)
        else
          @pos += 2
          substitution
          add(parts, unknown)
        end
      elsif n == "{"
        @pos += 2
        braced(parts, quoted)
      elsif n == "'" && !quoted
        @pos += 2
        ansi_c(parts)
      elsif n == '"' && !quoted
        @pos += 2
        quoted_text(parts, '"')
      elsif n&.match?(/[A-Za-z_]/)
        name = @src[(@pos + 1)..][/\A[A-Za-z0-9_]+/]
        @pos += 1 + name.size
        add(parts, expansion(@scope.lookup(name), quoted))
      elsif n && "=~^".include?(n) && @src[@pos + 2]&.match?(/[A-Za-z_{]/)
        # zsh $=NAME / $~NAME / $^NAME: an expansion that splits or globs.
        @pos += 2
        if @src[@pos] == "{"
          @pos += 1
          braced([], quoted)
        else
          @pos += @src[@pos..][/\A[A-Za-z0-9_]+/].size
        end
        add(parts, ANY)
      elsif n && "@*".include?(n)
        @pos += 2
        add(parts, ANY)
      elsif n && "#?$!-0123456789+".include?(n)
        @pos += 2
        add(parts, unknown)
      elsif n == "["
        close = @src.index("]", @pos)
        raise Unverifiable, "an unclosed $[" unless close

        Parser.new(@src[(@pos + 2)...close], @scope, @out, @depth + 1, @nest + 1).text_parts
        @pos = close + 1
        add(parts, WORD)
      else
        add(parts, "$")
        @pos += 1
      end
    end

    # An unquoted value the shell would split or glob becomes unknown text.
    def expansion(value, quoted)
      return quoted ? WORD : ANY if value.nil?
      return ANY if !quoted && (value.match?(/[\s*?\[]/) || @scope.ifs_set?)

      value
    end

    def substitution
      @nest += 1
      list(")")
      @nest -= 1
    end

    def braced(parts, quoted)
      start = @pos
      depth = 1
      while depth.positive?
        c = @src[@pos]
        raise Unverifiable, "an unclosed ${" if c.nil?

        case c
        when "\\" then @pos += 1
        when "{" then depth += 1
        when "}" then depth -= 1
        when "'"
          close = @src.index("'", @pos + 1) unless quoted
          @pos = close if close
        end
        @pos += 1
      end
      inner = @src[start...(@pos - 1)]
      if inner.match?(NAME)
        add(parts, expansion(@scope.lookup(inner), quoted))
        return
      end
      Parser.new(inner, @scope, @out, @depth + 1, @nest + 1).text_parts
      many = !quoted || inner.match?(/\A(?:[@*]|=|[A-Za-z_][A-Za-z0-9_]*\[[@*]\])/)
      add(parts, many ? ANY : WORD)
    end

    def backquote(parts, quoted)
      @pos += 1
      body = +""
      loop do
        c = @src[@pos]
        raise Unverifiable, "an unterminated backquote" if c.nil?

        @pos += 1
        break if c == "`"

        n = @src[@pos]
        if c == "\\" && n && ("$`\\".include?(n) || (quoted && n == '"'))
          body << n
          @pos += 1
        else
          body << c
        end
      end
      Parser.new(body, @scope, @out, @depth + 1, @nest + 1).script
      add(parts, quoted ? WORD : ANY)
    end

    ESCAPES = { "n" => "\n", "t" => "\t", "r" => "\r", "a" => "\a", "b" => "\b", "e" => "\e", "E" => "\e",
                "f" => "\f", "v" => "\v", "\\" => "\\", "'" => "'", '"' => '"', "?" => "?" }.freeze

    def ansi_c(parts)
      loop do
        c = @src[@pos]
        raise Unverifiable, "an unterminated $'" if c.nil?

        @pos += 1
        break if c == "'"

        unless c == "\\"
          add(parts, c)
          next
        end
        n = @src[@pos]
        raise Unverifiable, "an unterminated $'" if n.nil?

        @pos += 1
        if ESCAPES.key?(n)
          add(parts, ESCAPES[n])
        elsif n == "x" || n == "u" || n == "U"
          digits = @src[@pos..][{ "x" => /\A\h{1,2}/, "u" => /\A\h{1,4}/, "U" => /\A\h{1,8}/ }[n]]
          if digits
            @pos += digits.size
            add(parts, [digits.to_i(16)].pack("U"))
          else
            add(parts, "\\#{n}")
          end
        elsif n.match?(/[0-7]/)
          digits = n + @src[@pos..][/\A[0-7]{0,2}/]
          @pos += digits.size - 1
          add(parts, [digits.to_i(8)].pack("U"))
        elsif n == "c" && @src[@pos]
          add(parts, [@src[@pos].ord & 31].pack("U"))
          @pos += 1
        else
          add(parts, "\\#{n}")
        end
      end
    end
  end

  # One deny entry of impl.json, as glob token lists.
  class Rule
    attr_reader :source, :head, :raw, :canonical

    def initialize(source)
      raise ArgumentError, "unsupported deny pattern Bash(#{source})" if source.match?(/[\[\]\\]/) || source.strip.empty?

      @source = source
      bodies = source.end_with?(":*") ? [source.delete_suffix(":*"), "#{source.delete_suffix(':*')} *"] : [source]
      @head = source.split(" ", 2)[0].downcase
      @raw = bodies.map { |body| Rule.tokens(body) }
      @canonical = bodies.map do |body|
        words = body.split(" ").map { |text| Word.new([text], text) }
        Rule.tokens(Guard.canonical_words(@head, words).map(&:literal).join(" "))
      end
    end

    def self.tokens(text)
      text.downcase.chars.map do |char|
        case char
        when "*" then :star
        when "?" then :one
        else char
        end
      end
    end
  end

  # Decides whether a Bash command string may run.
  class Guard
    SHELLS = %w[sh bash zsh dash ksh mksh ash fish rbash].freeze
    DATA = %w(echo printf print grep egrep fgrep rg ag ack sed awk gawk jq yq test [ [[ man which type
              whence where whereis git gh).freeze
    # Wrappers that run the rest of their argv: option letters and long
    # options taking a value, operands before the command, NAME=value words.
    WRAPPERS = {
      "env" => { short: "uCP", long: %w[--unset --chdir], assign: true },
      "command" => {},
      "builtin" => {},
      "exec" => { short: "a" },
      "nohup" => {},
      "noglob" => {},
      "nocorrect" => {},
      "-" => {},
      "sudo" => { short: "ugpCDrtUThR",
                  long: %w[--user --group --prompt --close-from --chdir --role --type --other-user --host
                           --command-timeout --chroot],
                  assign: true, stdin_shell: "si" },
      "doas" => { short: "uC", stdin_shell: "s" },
      "time" => { short: "fo", long: %w[--format --output] },
      "nice" => { short: "n", long: %w[--adjustment] },
      "timeout" => { short: "sk", long: %w[--signal --kill-after], operands: 1 },
      "stdbuf" => { short: "ioe", long: %w[--input --output --error] },
      "setsid" => {},
      "ionice" => { short: "cnp", long: %w[--class --classdata --pid] },
      "taskset" => { short: "", operands: 1 },
      "chrt" => { operands: 1 },
      "caffeinate" => { short: "tw" },
      "unbuffer" => {},
      "chronic" => {},
      "xargs" => { short: "adEILnPs",
                   long: %w[--arg-file --delimiter --eof --replace --max-lines --max-args --max-procs --max-chars
                            --process-slot-var],
                   appends: true },
      "flock" => { short: "wEc", long: %w[--timeout --conflict-exit-code --command], operands: 1 },
    }.freeze
    C_EXECUTORS = %w[su runuser flock script sg].freeze
    SCAN_HEADS = (SHELLS + WRAPPERS.keys + C_EXECUTORS +
                  %w[eval git gh ssh watch alias parallel trap source export declare typeset rsync]).freeze
    STDIN_PATHS = %w[/dev/stdin /dev/fd/0 /proc/self/fd/0].freeze
    # Environment variables whose value a program runs as a command.
    COMMAND_VARS = %w[GIT_SSH_COMMAND GIT_SSH GIT_EDITOR GIT_SEQUENCE_EDITOR GIT_PAGER GIT_EXTERNAL_DIFF GIT_ASKPASS
                      GIT_PROXY_COMMAND SSH_ASKPASS EDITOR VISUAL PAGER MANPAGER GH_EDITOR GH_PAGER GH_BROWSER
                      BROWSER BASH_ENV ENV PROMPT_COMMAND].freeze
    # git configuration keys whose value git runs as a command.
    GIT_COMMAND_KEY = /\A(?:core\.(?:sshcommand|pager|editor|askpass|fsmonitor|gitproxy)|sequence\.editor|
                         diff\.external|diff\..+\.(?:command|textconv)|merge\..+\.driver|
                         filter\..+\.(?:clean|smudge|process)|credential(?:\..+)?\.helper|pager\..+|
                         gpg(?:\..+)?\.program|uploadpack\.packobjectshook|interactive\.difffilter|
                         remote\..+\.(?:receivepack|uploadpack)|sendemail\.(?:smtpserver|tocmd|cccmd)|
                         (?:man|browser)\..+\.(?:cmd|path)|web\.browser)\z/x.freeze
    GH_COMMAND_KEYS = %w[editor pager browser].freeze
    GH_SUBCOMMAND_ALIASES = { %w[pr new] => "create" }.freeze
    # GraphQL mutations and REST routes that merge, open, ready or reopen a
    # pull request, or move or delete a ref.
    GH_MUTATIONS = /mergepullrequest|createpullrequest|markpullrequestreadyforreview|reopenpullrequest|
                    enablepullrequestautomerge|mergebranch|updateref|deleteref|createref/x.freeze
    GIT_VALUE = %w[-C -c --git-dir --work-tree --namespace --exec-path --super-prefix --config-env --list-cmds
                   --attr-source].freeze
    FORCE_LONG = %w[force force-with-lease force-if-includes mirror delete prune].freeze
    PUSH_VALUE_LONG = %w[--repo --receive-pack --exec --push-option].freeze
    FLOOR = "Workers do not merge, open, ready or reopen pull requests or force-push; report to the controller instead."

    Ctx = Struct.new(:stdin, :scope, :depth, :env)

    def initialize(entries)
      @rules = entries.map { |entry| Rule.new(entry) }
    end

    # nil when the command may run, else the reason it may not.
    def verdict(command)
      check_script(command, Scope.new, 0, [:none])
      nil
    rescue Denied => e
      e.message
    rescue Unverifiable => e
      "worker floor guard cannot verify this command (#{e.message}) and fails closed. Write the command out " \
        "literally, without that construct. #{FLOOR}"
    end

    def self.canonical_words(head, words)
      case head
      when "gh" then gh_words(words)
      when "git" then git_split(words)[0]
      else words
      end
    end

    # gh with every -R / --repo option removed.
    def self.gh_words(words)
      out = [words[0]]
      i = 1
      while i < words.size
        text = words[i].literal
        if text == "-R" || text == "--repo"
          i += 2
          next
        end
        if text == "--" || (text && (text.start_with?("--repo=") || (text.start_with?("-R") && text.size > 2)))
          i += 1
          next
        end
        out << words[i]
        i += 1
      end
      alias_of = GH_SUBCOMMAND_ALIASES[[out[1]&.literal, out[2]&.literal]]
      out[2] = Word.new([alias_of], alias_of) if alias_of
      out
    end

    # [git + subcommand and its arguments, [-c / --config-env values]].
    def self.git_split(words)
      configs = []
      i = 1
      while i < words.size
        text = words[i].literal
        break if text.nil? || !text.start_with?("-")

        if text == "-c" || text == "--config-env"
          configs << words[i + 1] if words[i + 1]
          i += 2
        elsif text.start_with?("--config-env=")
          configs << Word.new([text.split("=", 2)[1]], text)
          i += 1
        elsif GIT_VALUE.include?(text)
          i += 2
        else
          i += 1
        end
      end
      [[words[0]] + (words[i..] || []), configs]
    end

    private

    def check_script(src, scope, depth, stdin, append_any: false)
      commands = Parser.parse(src, scope, depth)
      commands.last.words << Word.new([ANY], "") if append_any && commands.any?
      commands.each do |cmd|
        own = cmd.stdin || (cmd.sep_before == :pipe ? [:pipe] : nil)
        input = own || (cmd.nest.zero? ? stdin : [:unknown])
        analyze(cmd, Ctx.new(input, scope, depth, {}))
      end
    end

    def analyze(cmd, ctx)
      words = cmd.words.dup
      words.shift while words.any? && Parser::KEYWORDS.include?(words[0].raw)
      while words.any? && (pair = Parser.assignment(words[0], ctx.scope))
        ctx.env[pair[0]] = pair[1]
        words.shift
      end
      environment(ctx.env, ctx)
      return if words.empty?

      check(words, ctx, true)
      suffix_scan(words, ctx)
    end

    def command_name(word)
      text = word.literal
      return nil if text.nil?

      text = text[1..] if word.raw.start_with?("=") && text.size > 1 # zsh =cmd
      File.basename(text).downcase
    end

    def check(words, ctx, strict)
      return if words.empty?

      name = command_name(words[0])
      if name.nil?
        match(@rules, words, :raw)
        return
      end
      case name
      when *SHELLS then shell(words, ctx, strict)
      when "eval" then run_words(words[1..], ctx, ctx.scope)
      when "git" then git(words, ctx)
      when "gh" then gh(words, ctx)
      when "ssh" then ssh(words, ctx, strict)
      when "alias" then alias_words(words, ctx)
      when "watch" then watch(words, ctx)
      when "parallel" then parallel(words, ctx)
      when "trap" then trap(words, ctx)
      when "rsync" then rsync(words, ctx)
      when "source", "." then script_operand(words[1], ctx, strict) if words[1]
      when "export", "declare", "typeset", "local", "readonly"
        environment(words[1..].map { |word| Parser.assignment(word, ctx.scope) }.compact.to_h, ctx)
      end
      c_string(name, words, ctx, strict) if C_EXECUTORS.include?(name)
      wrapper(name, words, ctx, strict) if WRAPPERS.key?(name)
      return if %w[git gh].include?(name)

      named = [Word.new([name], name)] + words[1..]
      match(@rules.select { |rule| rule.head == name || rule.head.include?("*") }, named, :raw)
    end

    # A later word that names a command the guard knows is checked as one, so
    # an unmodelled wrapper cannot hide it.
    def suffix_scan(words, ctx)
      head = command_name(words[0])
      return if head && DATA.include?(head)

      appends = false
      (1...words.size).each do |k|
        appends ||= %w[xargs parallel].include?(command_name(words[k - 1]))
        name = command_name(words[k])
        next unless name && (SCAN_HEADS.include?(name) || @rules.any? { |rule| rule.head == name })

        sub = words[k..]
        sub += [Word.new([ANY], "")] if appends
        check(sub, ctx, false)
      end
    end

    def match(rules, words, mode)
      subject = subject(words)
      rules.each do |rule|
        patterns = mode == :raw ? rule.raw : rule.canonical
        next unless patterns.any? { |pattern| Guard.intersect?(pattern, subject) }

        unless subject.any? { |token| token.is_a?(Symbol) }
          raise Denied, "worker floor: `#{display(words)}` matches the denied Bash(#{rule.source}). #{FLOOR}"
        end

        raise Denied, "worker floor: `#{display(words)}` could match the denied Bash(#{rule.source}): … is text the " \
                      "guard cannot read (an expansion, substitution or glob). Write it out literally. #{FLOOR}"
      end
    end

    def subject(words)
      tokens = []
      words.each_with_index do |word, index|
        tokens << " " if index.positive?
        word.parts.each do |part|
          part.is_a?(String) ? tokens.concat(part.downcase.chars) : tokens << part
        end
      end
      tokens
    end

    def display(words)
      words.map { |word| word.parts.map { |part| part.is_a?(String) ? part : "…" }.join }.join(" ")
    end

    # Whether some text the subject's wildcards stand for matches the glob.
    def self.intersect?(pattern, subject)
      k = 0
      while k < pattern.size && k < subject.size && pattern[k].is_a?(String) && subject[k].is_a?(String)
        return false unless pattern[k] == subject[k]

        k += 1
      end
      m = subject.size
      row = Array.new(m + 1, false)
      row[m] = true
      (m - 1).downto(0) { |j| row[j] = subject[j].is_a?(Symbol) && row[j + 1] }
      (pattern.size - 1).downto(0) do |i|
        below = row
        row = Array.new(m + 1, false)
        token = pattern[i]
        m.downto(0) do |j|
          part = subject[j]
          row[j] =
            if token == :star
              below[j] || (j < m && row[j + 1])
            elsif part.is_a?(Symbol)
              row[j + 1] || ((part == ANY || token != " ") && below[j])
            elsif part
              (token == :one || token == part) && below[j + 1]
            else
              false
            end
        end
      end
      row[0]
    end

    def deny(words, reason)
      raise Denied, "worker floor: `#{display(words)}` #{reason}. #{FLOOR}"
    end

    def literal!(word, what)
      text = word&.literal
      raise Unverifiable, "#{what} that is not literal text" if text.nil?

      text
    end

    def run_words(words, ctx, scope, stdin = ctx.stdin)
      texts = words.map { |word| literal!(word, "an eval or remote command") }
      check_script(texts.join(" "), scope, ctx.depth + 1, stdin)
    end

    def run_script(word, ctx, stdin = ctx.stdin, append_any: false)
      text = literal!(word, "a script string")
      check_script(text, ctx.scope.child(ctx.env), ctx.depth + 1, stdin, append_any: append_any)
    end

    # A shell with no script operand runs its stdin.
    def stdin_shell(ctx, strict)
      kind, word = ctx.stdin
      case kind
      when :heredoc, :herestring
        run_script(word, ctx, [:none])
      when :none
        nil
      else
        # A shell found later in an argv (docker exec ... bash) may read a
        # file or an unknown stdin; a pipe into it is still refused.
        return if !strict && kind != :pipe

        raise Unverifiable, "a shell reading its script from #{kind == :unknown ? 'an unknown stdin' : "a #{kind}"}"
      end
    end

    def shell(words, ctx, strict)
      i = 1
      c_flag = false
      s_flag = false
      while i < words.size
        text = words[i].literal
        break if text.nil? || !text.match?(/\A[-+]./)

        i += 1
        break if text == "--"

        if text.start_with?("--")
          i += 1 if %w[--rcfile --init-file].include?(text)
          next
        end
        flags = text[1..]
        c_flag ||= flags.include?("c")
        s_flag ||= flags.include?("s")
        i += 1 if flags.end_with?("o", "O")
      end
      i += 1 if words[i]&.literal == "-"
      operands = words[i..] || []
      if c_flag
        raise Unverifiable, "a shell -c without a script" if operands.empty?

        run_script(operands[0], ctx)
      elsif s_flag || operands.empty?
        stdin_shell(ctx, strict)
      else
        script_operand(operands[0], ctx, strict)
      end
    end

    # A script file is not read (see the header), but stdin named as a file
    # is, and a path the guard cannot read is not accepted.
    def script_operand(word, ctx, strict)
      text = word.literal
      if text.nil?
        raise Unverifiable, "a script whose path is not literal text (a process substitution or expansion)" if strict
      elsif STDIN_PATHS.include?(text)
        stdin_shell(ctx, strict)
      end
    end

    def trap(words, ctx)
      args = words[1..].drop_while { |word| word.literal&.start_with?("-") && word.literal != "-" }
      return if args.size < 2 || args[0].literal == "-"

      run_script(args[0], ctx, [:none])
    end

    # NAME=value words: a command variable runs its value; GIT_CONFIG_* set git configuration.
    def environment(env, ctx)
      env.each do |name, value|
        if COMMAND_VARS.include?(name)
          raise Unverifiable, "#{name} set to text that is not literal" if value.nil?

          check_script(value, ctx.scope.child, ctx.depth + 1, [:none], append_any: true)
        elsif name == "GIT_CONFIG_PARAMETERS"
          raise Unverifiable, "GIT_CONFIG_PARAMETERS"
        elsif (index = name[/\AGIT_CONFIG_KEY_(\d+)\z/, 1])
          key = value
          setting = env["GIT_CONFIG_VALUE_#{index}"]
          raise Unverifiable, "#{name} set to text that is not literal" if key.nil?
          raise Unverifiable, "GIT_CONFIG_VALUE_#{index} set to text that is not literal" if setting.nil? && risky_key?(key)

          git_setting(key, setting || "", ctx)
        end
      end
    end

    def option_end(spec, words, i)
      text = words[i].literal
      if text.start_with?("--")
        name = text.split("=", 2)[0]
        return i + ((spec[:long] || []).include?(name) && !text.include?("=") ? 2 : 1)
      end
      flags = text[1..]
      flags.each_char.with_index do |char, j|
        next unless (spec[:short] || "").include?(char)

        return i + (j == flags.size - 1 ? 2 : 1)
      end
      i + 1
    end

    def wrapper(name, words, ctx, strict)
      spec = WRAPPERS[name]
      operands = spec[:operands] || 0
      shell_flag = false
      i = 1
      while i < words.size
        text = words[i].literal
        break if text.nil?

        if text == "--"
          i += 1
          break
        end
        if spec[:assign] && text.match?(ASSIGNMENT)
          environment({ text[ASSIGNMENT, 1] => text.sub(ASSIGNMENT, "") }, ctx)
          i += 1
        elsif name == "env" && (split = env_split(words, i))
          script, after = split
          rest = words[after..] || []
          commands = Parser.parse(literal!(script, "an env -S string"), ctx.scope.child(ctx.env), ctx.depth + 1)
          first = commands.shift
          check((first ? first.words : []) + rest, ctx, strict)
          commands.each { |cmd| analyze(cmd, Ctx.new(ctx.stdin, ctx.scope, ctx.depth + 1, {})) }
          return
        elsif text.start_with?("-") && text.size > 1
          shell_flag ||= spec[:stdin_shell] && !text.start_with?("--") && text[1..].count(spec[:stdin_shell]).positive?
          i = option_end(spec, words, i)
        elsif operands.positive?
          operands -= 1
          i += 1
        else
          break
        end
      end
      inner = words[i..] || []
      if inner.empty?
        stdin_shell(ctx, strict) if shell_flag
        return
      end
      if spec[:appends]
        # xargs -I R / -i: R in any later word is replaced by input text.
        replace = xargs_replace(words[1...i])
        inner = inner.map { |word| replace && word.raw.include?(replace) ? Word.new([ANY], word.raw) : word }
        inner += [Word.new([ANY], "")]
      end
      check(inner, ctx, strict)
    end

    def xargs_replace(options)
      options.each_with_index do |word, index|
        text = word.literal.to_s
        return options[index + 1]&.literal || "{}" if %w[-I --replace].include?(text)
        return text[2..] if text.start_with?("-I")
        return text.split("=", 2)[1] || "{}" if text.start_with?("--replace")
        return text.size > 2 ? text[2..] : "{}" if text.start_with?("-i")
      end
      nil
    end

    # env -S STRING / -SSTRING / --split-string[=]STRING: [script word, next index].
    def env_split(words, i)
      text = words[i].literal
      if text == "--split-string"
        [words[i + 1], i + 2]
      elsif text.start_with?("--split-string=")
        value = text.split("=", 2)[1]
        [Word.new([value], value), i + 1]
      elsif text.match?(/\A-[^-]/) && text.include?("S")
        rest = text[(text.index("S") + 1)..]
        rest.empty? ? [words[i + 1], i + 2] : [Word.new([rest], rest), i + 1]
      end
    end

    # su / runuser / flock / script / sg: the value of -c / --command is a script.
    def c_string(name, words, ctx, strict)
      found = false
      i = 1
      while i < words.size
        text = words[i].literal
        i += 1
        next unless text

        if %w[--command --session-command].include?(text)
          script = words[i]
          i += 1
        elsif text.start_with?("--command=", "--session-command=")
          value = text.split("=", 2)[1]
          script = Word.new([value], value)
        elsif text.match?(/\A-[A-Za-z]*c[A-Za-z]*\z/)
          rest = text[(text.index("c") + 1)..]
          if rest.empty?
            script = words[i]
            i += 1
          else
            script = Word.new([rest], rest)
          end
        else
          next
        end
        found = true
        raise Unverifiable, "#{name} -c without a script" unless script

        run_script(script, ctx)
      end
      return if found || !%w[su runuser].include?(name)
      return if name == "runuser" && words.any? { |word| word.literal == "-u" || word.literal&.start_with?("--user") }

      stdin_shell(ctx, strict)
    end

    SSH_VALUE = "BbcDEeFIiJLlmOoPpQRSWw"

    def ssh(words, ctx, strict)
      i = 1
      no_stdin = false
      no_command = false
      while i < words.size
        text = words[i].literal
        break if text.nil? || !text.match?(/\A-./)

        i += 1
        break if text == "--"

        flags = text[1..]
        flags.each_char.with_index do |char, j|
          if SSH_VALUE.include?(char)
            value = j == flags.size - 1 ? words[i] : Word.new([flags[(j + 1)..]], flags[(j + 1)..])
            i += 1 if j == flags.size - 1
            ssh_option(value, ctx) if char == "o"
            break
          end
          no_stdin ||= char == "n"
          no_command ||= char == "N"
        end
      end
      remote = words[(i + 1)..] || []
      stdin = no_stdin ? [:none] : ctx.stdin
      if remote.empty?
        stdin_shell(Ctx.new(stdin, ctx.scope, ctx.depth, {}), strict) unless no_command
        return
      end
      run_words(remote, ctx, Scope.new, stdin)
    end

    SSH_COMMAND_OPTIONS = /\A\s*(?:proxycommand|localcommand|knownhostscommand|remotecommand)\s*(?:=|\s)\s*(.*)\z/im.freeze

    # ssh -o ProxyCommand=... and the like run a local command.
    def ssh_option(word, ctx)
      return unless word

      text = word.literal
      if text.nil?
        first = word.parts[0]
        raise Unverifiable, "an ssh -o option that is not literal text" unless first.is_a?(String) && !first.match?(/command/i)

        return
      end
      command = text[SSH_COMMAND_OPTIONS, 1]
      check_script(command, ctx.scope.child, ctx.depth + 1, [:none]) if command
    end

    # rsync -e / --rsh runs its value as the remote shell command.
    def rsync(words, ctx)
      words[1..].each_with_index do |word, index|
        text = word.literal
        next unless text

        value = if %w[-e --rsh].include?(text) then words[index + 2]
                elsif text.start_with?("--rsh=") then Word.new([text.split("=", 2)[1]], text)
                elsif text.match?(/\A-[A-Za-z]*e/)
                  rest = text[(text.index("e") + 1)..]
                  rest.empty? ? words[index + 2] : Word.new([rest], rest)
                end
        run_script(value, ctx, [:none], append_any: true) if value
      end
    end

    def alias_words(words, ctx)
      words[1..].each do |word|
        text = literal!(word, "an alias definition")
        next if text.start_with?("-") || !text.include?("=")

        check_script(text.split("=", 2)[1], ctx.scope, ctx.depth + 1, ctx.stdin, append_any: true)
      end
    end

    def watch(words, ctx)
      i = 1
      exec = false
      while i < words.size
        text = words[i].literal
        break if text.nil? || !text.start_with?("-")

        exec ||= %w[-x --exec].include?(text)
        i += %w[-n --interval].include?(text) ? 2 : 1
        break if text == "--"
      end
      rest = words[i..] || []
      return if rest.empty?

      exec ? check(rest, ctx, true) : run_words(rest, ctx, ctx.scope.child(ctx.env))
    end

    def parallel(words, ctx)
      script = []
      words[1..].each do |word|
        break if %w[::: :::: ::::+ :::+].include?(word.literal)

        script << word unless word.literal&.start_with?("-")
      end
      return if script.empty?

      check_script(script.map { |word| literal!(word, "a parallel command") }.join(" "),
                   ctx.scope.child(ctx.env), ctx.depth + 1, ctx.stdin, append_any: true)
    end

    def gh(words, ctx)
      canonical = Guard.gh_words(words)
      canonical = [Word.new(["gh"], "gh")] + canonical[1..]
      match(@rules.select { |rule| rule.head == "gh" }, canonical, :canonical)
      gh_api(canonical, canonical[2..]) if canonical[1]&.literal == "api"
      gh_config(canonical[3..], ctx) if canonical[1]&.literal == "config" && canonical[2]&.literal == "set"
      if canonical[1]&.literal == "alias" && canonical[2]&.literal == "import"
        raise Unverifiable, "gh alias import, whose aliases are not in the command"
      end
      return unless canonical[1]&.literal == "alias" && canonical[2]&.literal == "set"

      args = canonical[3..].reject { |word| word.literal&.start_with?("-") }
      shell = canonical[3..].any? { |word| %w[-s --shell].include?(word.literal) }
      return if args.size < 2

      expansion = literal!(args[1], "a gh alias expansion")
      if shell || expansion.start_with?("!")
        check_script(expansion.delete_prefix("!"), ctx.scope, ctx.depth + 1, ctx.stdin, append_any: true)
      else
        expanded = Parser.parse(expansion, ctx.scope, ctx.depth + 1).flat_map(&:words)
        gh([Word.new(["gh"], "gh")] + expanded + [Word.new([ANY], "")], ctx)
      end
    end

    def gh_config(args, ctx)
      plain = []
      i = 0
      while i < args.size
        text = args[i].literal
        if text&.start_with?("-")
          i += %w[-h --host].include?(text) ? 2 : 1
          next
        end
        plain << args[i]
        i += 1
      end
      return if plain.size < 2

      key = literal!(plain[0], "a gh config key")
      return unless GH_COMMAND_KEYS.include?(key.downcase)

      check_script(literal!(plain[1], "a gh config value"), ctx.scope.child, ctx.depth + 1, [:none], append_any: true)
    end

    API_VALUE = %w[-X --method -f -F --field --raw-field -H --header --input -q --jq -t --template --hostname
                   --cache -p --preview].freeze
    API_FIELD = %w[-f -F --field --raw-field].freeze

    # gh api: the REST routes and GraphQL mutations behind the denied gh pr
    # subcommands and ref moves.
    def gh_api(canonical, args)
      method = nil
      fields = []
      input = false
      plain = []
      i = 0
      while i < args.size
        text = args[i].literal
        if text.nil? || !text.start_with?("-") || text == "-"
          plain << args[i]
          i += 1
          next
        end
        name, attached = text.split("=", 2)
        if text.start_with?("-X") && text.size > 2 && !text.start_with?("--")
          name = "-X"
          attached = text[2..]
        end
        value = attached ? Word.new([attached], attached) : args[i + 1]
        i += attached || !API_VALUE.include?(name) ? 1 : 2
        next unless API_VALUE.include?(name)

        method = value&.literal || :unknown if %w[-X --method].include?(name)
        fields << value if API_FIELD.include?(name)
        # --input and -F key=@file / @- carry a body the command text does not show.
        input ||= name == "--input" || (%w[-F --field].include?(name) && value&.literal.to_s.match?(/\A[^=]*=@/))
      end
      texts = (plain + fields).map { |word| word&.literal }
      deny(canonical, "is a GitHub API call the guard cannot read") if method == :unknown || texts.any?(&:nil?)
      path = texts.first.to_s.downcase.sub(%r{\Ahttps?://[^/]+/}, "").sub(%r{\A/+}, "").sub(/\?.*\z/m, "")
      method = (method || (fields.empty? && !input ? "GET" : "POST")).upcase
      if path == "graphql"
        deny(canonical, "is a GraphQL call with a body the guard cannot read") if input
        deny(canonical, "runs a pull request or ref mutation") if texts.any? { |text| text.downcase.match?(GH_MUTATIONS) }
        return
      end
      return if method == "GET" || method == "HEAD"

      denied = path.match?(%r{\Arepos/[^/]+/[^/]+/(?:pulls(?:/[^/]+/merge)?|merges|git/refs(?:/.*)?)\z}) ||
               (path.match?(%r{\Arepos/[^/]+/[^/]+/pulls/[^/]+\z}) && (input || texts.any? { |text| text.match?(/\Astate=/) }))
      deny(canonical, "merges, opens, reopens or readies a pull request, or moves a ref, through the API") if denied
    end

    def git(words, ctx)
      canonical, configs = Guard.git_split(words)
      configs.each { |word| git_config_pair(word, ctx) }
      sub = canonical[1..]
      return if sub.empty?

      name = sub[0].literal&.downcase
      canonical = [Word.new(["git"], "git")] + sub
      match(@rules.select { |rule| rule.head == "git" }, canonical, :canonical)
      case name
      when "push", "send-pack", nil then push(canonical, sub[1..])
      when "config" then git_config(sub[1..], ctx)
      when "rebase" then git_rebase(sub[1..], ctx)
      when "submodule"
        rest = sub[1..].drop_while { |word| word.literal&.start_with?("-") }
        if rest[0]&.literal == "foreach"
          script = rest[1..].drop_while { |word| word.literal&.start_with?("-") }
          run_words(script, ctx, ctx.scope.child(ctx.env)) if script.any?
        end
      when "bisect"
        check(sub[2..], ctx, true) if sub[1]&.literal == "run"
      end
    end

    def push(canonical, args)
      options = true
      i = 0
      while i < args.size
        text = args[i].literal
        deny(canonical, "is a git push with an argument the guard cannot read (it could force or delete)") if text.nil?

        if options && text == "--"
          options = false
        elsif options && text.start_with?("--")
          name = text[2..].split("=", 2)[0]
          if !name.empty? && !name.start_with?("no-") && FORCE_LONG.any? { |long| long.start_with?(name) }
            deny(canonical, "forces, mirrors or deletes (#{text})")
          end
          i += 1 if PUSH_VALUE_LONG.include?("--#{name}") && !text.include?("=")
        elsif options && text.start_with?("-") && text.size > 1
          text[1..].each_char.with_index do |char, j|
            if char == "o"
              i += 1 if j == text.size - 2
              break
            end
            deny(canonical, "forces or deletes (#{text})") if "fd".include?(char)
          end
        elsif text.start_with?("+", ":")
          deny(canonical, "forces or deletes with the refspec #{text}")
        end
        i += 1
      end
    end

    def git_config_pair(word, ctx)
      text = word.literal
      unless text
        first = word.parts[0]
        key = first.is_a?(String) && first.include?("=") ? first.split("=", 2)[0] : nil
        raise Unverifiable, "a git -c setting that is not literal text" unless key && !risky_key?(key)

        return
      end
      key, value = text.split("=", 2)
      git_setting(key, value || "true", ctx)
    end

    def risky_key?(key)
      key.downcase.match?(/\A(?:alias\.|remote\..+\.(?:push|mirror)\z)/) || key.downcase.match?(GIT_COMMAND_KEY)
    end

    def git_setting(key, value, ctx)
      key = key.downcase
      if key.start_with?("alias.")
        if value.start_with?("!")
          check_script(value[1..], ctx.scope, ctx.depth + 1, ctx.stdin, append_any: true)
        else
          expanded = Parser.parse(value, ctx.scope, ctx.depth + 1).flat_map(&:words)
          git([Word.new(["git"], "git")] + expanded + [Word.new([ANY], "")], ctx)
        end
      elsif key.match?(GIT_COMMAND_KEY)
        check_script(value.delete_prefix("!"), ctx.scope.child, ctx.depth + 1, [:none], append_any: true)
      elsif key.match?(/\Aremote\..+\.mirror\z/) && !%w[false no off 0].include?(value.downcase)
        raise Denied, "worker floor: setting #{key} makes every push a mirror push. #{FLOOR}"
      elsif key.match?(/\Aremote\..+\.push\z/) && value.start_with?("+", ":")
        raise Denied, "worker floor: setting #{key}=#{value} makes pushes force or delete. #{FLOOR}"
      end
    end

    CONFIG_VALUE = %w[-f --file --blob --type --default --comment].freeze

    def git_config(args, ctx)
      plain = []
      i = 0
      while i < args.size
        text = args[i].literal
        if text&.start_with?("-")
          i += CONFIG_VALUE.include?(text) ? 2 : 1
          next
        end
        plain << args[i]
        i += 1
      end
      plain.shift if plain[0]&.literal == "set"
      return if plain.size < 2

      key = plain[0].literal
      if key.nil?
        raise Unverifiable, "a git config key that is not literal text"
      elsif risky_key?(key)
        git_setting(key, literal!(plain[1], "a git config value"), ctx)
      end
    end

    def git_rebase(args, ctx)
      args.each_with_index do |word, i|
        text = word.literal
        next unless text

        if %w[-x --exec].include?(text)
          run_script(args[i + 1], ctx) if args[i + 1]
        elsif text.start_with?("--exec=")
          value = text.split("=", 2)[1]
          run_script(Word.new([value], value), ctx)
        elsif text.match?(/\A-x./)
          value = text[2..]
          run_script(Word.new([value], value), ctx)
        end
      end
    end
  end
end

def deny_entries(path)
  JSON.parse(File.read(path)).fetch("permissions").fetch("deny").map { |entry| entry[/\ABash\((.*)\)\z/m, 1] }.compact
end

def main(argv, input)
  impl = argv.first || File.join(__dir__, "impl.json")
  guard = WorkerFloor::Guard.new(deny_entries(impl))
  event = JSON.parse(input)
  return 0 unless event["tool_name"] == "Bash"

  command = event.dig("tool_input", "command")
  raise TypeError, "tool_input.command is #{command.class}, not a String" unless command.nil? || command.is_a?(String)

  reason = guard.verdict(command.to_s)
  return 0 unless reason

  warn reason
  2
rescue StandardError, SystemStackError => e
  warn "worker floor guard failed closed: #{e.class}: #{e.message}"
  2
end

exit main(ARGV, $stdin.read) if $PROGRAM_NAME == __FILE__
