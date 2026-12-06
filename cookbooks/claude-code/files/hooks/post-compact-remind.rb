#!/usr/bin/env ruby
# frozen_string_literal: true

# SessionStart (compact) hook: remind critical rules after compaction
# Outputs a message that gets injected into the conversation context, plus a
# CoS section when a Chief of Staff controller has live workers (below).

puts <<~MSG
  REMINDER after compaction — critical rules still apply:
  1. AskUserQuestion: every ambiguity, every analysis must end with a question
  2. Communicate in Japanese
  3. Preserve: current plan state, modified file paths, test commands, AskUserQuestion decisions
  4. CLAUDE.md, AGENTS.md, rules/*.md source of truth: cookbooks/claude-code/files/instructions/{cos,dev,common,writing}.md → bin/build-instructions (never hand-edit the generated files)
  5. Shared Claude+Codex layer (imported by CLAUDE.md): generated cookbooks/claude-code/files/AGENTS.md → ~/.agents/AGENTS.md
MSG

# CoS section: only when `watch.py status` reports live hc / Herdr 1 worker
# attempts and no armed watcher (see cos-watch-status.rb); a watcher still
# running after compaction needs no second one. Fails open: any problem adds nothing.
begin
  require_relative "cos-watch-status"
  cos = CosWatchStatus.fetch
  if cos && !cos["unguarded"].empty? && !cos["armed"]
    puts <<~MSG
      CoS: live worker attempts owned by #{cos['owner']}: #{CosWatchStatus.attempts(cos)}.
      Arm the watcher before writing any reply (Bash tool, run_in_background: true):
      #{CosWatchStatus.arm_command(cos)}
    MSG
  end
rescue StandardError, ScriptError
  nil
end
