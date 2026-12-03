#!/usr/bin/env ruby
# frozen_string_literal: true

# PostToolUse reports overlong entries after the edit has completed.
require "json"

MAX_LINE_BYTES = 150

def lines_of(text)
  text.lines.map { |line| line.chomp("\n").chomp("\r") }
end

# Verify the entire patch against both the recorded original and current file.
# Missing, inconsistent or unsupported patches cannot safely identify edits.
def changed_lines(response, current)
  original = response.fetch("originalFile")
  patch = response.fetch("structuredPatch")
  return nil unless original.is_a?(String) && patch.is_a?(Array) && !patch.empty?

  old = lines_of(original.b)
  new_lines = lines_of(current)
  old_pos = 0
  new_pos = 0
  changed = []
  patch.each do |hunk|
    return nil unless hunk.is_a?(Hash)

    old_start, new_start, old_count, new_count = hunk.values_at("oldStart", "newStart", "oldLines", "newLines")
    return nil unless [old_start, new_start, old_count, new_count].all? { |v| v.is_a?(Integer) && v >= 0 }

    old_target = old_count.zero? ? old_start : old_start - 1
    new_target = new_count.zero? ? new_start : new_start - 1
    return nil if old_target < old_pos || new_target < new_pos
    return nil unless old[old_pos...old_target] == new_lines[new_pos...new_target]

    old_pos = old_target
    new_pos = new_target
    old_seen = 0
    new_seen = 0
    entries = hunk["lines"]
    return nil unless entries.is_a?(Array)

    entries.each do |entry|
      return nil unless entry.is_a?(String) && !entry.empty?

      text = entry.byteslice(1..-1).b
      case entry.byteslice(0, 1)
      when " "
        return nil unless old[old_pos] == text && new_lines[new_pos] == text
        old_pos += 1
        new_pos += 1
        old_seen += 1
        new_seen += 1
      when "-"
        return nil unless old[old_pos] == text
        old_pos += 1
        old_seen += 1
      when "+"
        return nil unless new_lines[new_pos] == text
        changed << new_pos + 1
        new_pos += 1
        new_seen += 1
      else
        return nil
      end
    end
    return nil unless old_seen == old_count && new_seen == new_count
  end
  return nil unless old[old_pos..-1] == new_lines[new_pos..-1]

  changed
end

begin
  event = JSON.parse($stdin.read)
  exit 0 unless event["hook_event_name"] == "PostToolUse" && %w[Edit Write].include?(event["tool_name"])

  path = event.dig("tool_input", "file_path")
  exit 0 unless path.is_a?(String) && File.absolute_path(path) == path

  root = File.join(Dir.home, ".claude", "projects") + "/"
  parts = path.delete_prefix(root).split("/")
  exit 0 unless path.start_with?(root) && parts.length >= 3 && parts[-2..-1] == ["memory", "MEMORY.md"]
  exit 0 if parts.any? { |part| part == "." || part == ".." || part.empty? }

  current = File.binread(path)
  changed = event["tool_name"] == "Write" ? nil : changed_lines(event.fetch("tool_response"), current)
  exit 0 if event["tool_name"] == "Edit" && changed.nil?

  long_lines = []
  lines_of(current).each_with_index do |line, index|
    next if changed && !changed.include?(index + 1)

    long_lines << index + 1 if line.start_with?("- [") && line.bytesize > MAX_LINE_BYTES
  end
  exit 0 if long_lines.empty?

  warn "Changed MEMORY.md entry lines #{long_lines.join(', ')} exceed #{MAX_LINE_BYTES} bytes; shorten them."
  exit 2
rescue StandardError
  exit 0
end
