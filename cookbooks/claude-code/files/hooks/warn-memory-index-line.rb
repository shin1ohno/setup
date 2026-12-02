#!/usr/bin/env ruby
# frozen_string_literal: true

# PostToolUse reports overlong index entries after the edit has completed.
require "json"

MAX_LINE_BYTES = 150

begin
  event = JSON.parse($stdin.read)
  exit 0 unless event["hook_event_name"] == "PostToolUse" && %w[Edit Write].include?(event["tool_name"])

  path = event.dig("tool_input", "file_path")
  exit 0 unless path.is_a?(String) && File.absolute_path(path) == path

  root = File.join(Dir.home, ".claude", "projects") + "/"
  parts = path.delete_prefix(root).split("/")
  exit 0 unless path.start_with?(root) && parts.length >= 3 && parts[-2..-1] == ["memory", "MEMORY.md"]
  exit 0 if parts.any? { |part| part == "." || part == ".." || part.empty? }

  long_lines = []
  File.open(path, "rb") do |file|
    file.each_line.with_index(1) do |line, number|
      line = line.chomp("\n").chomp("\r")
      long_lines << number if line.start_with?("- [") && line.bytesize > MAX_LINE_BYTES
    end
  end
  exit 0 if long_lines.empty?

  warn "MEMORY.md entry lines #{long_lines.join(', ')} exceed #{MAX_LINE_BYTES} bytes; shorten them."
  exit 2
rescue StandardError
  exit 0
end
