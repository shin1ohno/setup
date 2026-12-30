#!/usr/bin/env ruby
# frozen_string_literal: true

# Fail-open agy Stop hook. If a normal stop would leave a prose choice prompt
# without calling ask_question, force one continuation with a fixed reminder.

require "json"

INPUT_CAP_BYTES = 16 * 1024 * 1024
REASON = "The last response presents choices without calling ask_question. Call ask_question now; do not end this turn with a prose menu."

def trailing_text(text)
  lines = text.lines.map(&:strip).reject(&:empty?)
  while lines.last && lines.last.match?(/\A(?:（.*）|\(.*\))\z/)
    lines.pop
  end
  lines.join("\n")
end

def enumerates_options?(text)
  lines = text.lines.map(&:strip)
  return true if lines.count { |line| line.match?(/\A[-*+]\s+\S/) } >= 2
  return true if lines.count { |line| line.match?(/\A\d+[.)]\s+\S/) } >= 2

  lines.count do |line|
    line.match?(/\A(?:[A-Za-z]|\d+|案[A-Za-z0-9]|選択肢\s*\d+)[:.)、]\s*\S/)
  end >= 2
end

def choice_tail?(text)
  tail = trailing_text(text)
  return false if tail.empty?

  last = tail.lines.map(&:strip).reject(&:empty?).last.to_s
  return true if last.end_with?("?", "？")
  return true if last.match?(/(?:ますか|ましょうか|でしょうか)\s*[。.]?\z/)
  return true if last.match?(/(?:方針|進め方|選択肢|選んで|選択).{0,30}(?:選んでください|選択してください|確認します)/)
  return true if last.match?(/(?:方針|進め方|対策|方法|どちら).{0,30}確認します/)

  false
end

def explicit_choice_prompt?(text)
  tail = trailing_text(text)
  return false if tail.empty?

  last_lines = tail.lines.map(&:strip).reject(&:empty?).last(2).join("\n")
  last_lines.match?(/(?:方針|進め方|選択肢|選んで|選択).{0,30}(?:方針を選んでください|選んでください|選択してください|進め方について確認します|確認します)/) ||
    last_lines.match?(/(?:方針|進め方|対策|方法|どちら).{0,30}確認します/)
end

def prose_menu?(text)
  (enumerates_options?(text) && choice_tail?(text)) || explicit_choice_prompt?(text)
end

def main
  payload = JSON.parse($stdin.read(INPUT_CAP_BYTES))
  return {} unless payload.is_a?(Hash)
  return {} unless payload["terminationReason"] == "NO_TOOL_CALL"
  return {} if payload["continuationActive"] == true

  path = payload["transcriptPath"]
  return {} unless path.is_a?(String) && !path.empty?

  last = nil
  bytes = 0
  File.foreach(path) do |line|
    bytes += line.bytesize
    break if bytes > INPUT_CAP_BYTES
    next if line.strip.empty?
    entry = JSON.parse(line)
    last = entry if entry.is_a?(Hash) && entry["type"] == "PLANNER_RESPONSE"
  end
  return {} unless last.is_a?(Hash) && last["content"].is_a?(String) && last["tool_calls"].is_a?(Array)
  return {} if last["tool_calls"].any? { |call| call.is_a?(Hash) && call["name"] == "ask_question" }
  return {} unless prose_menu?(last["content"])

  { "decision" => "continue", "reason" => REASON }
rescue StandardError, ScriptError
  {}
end

puts JSON.generate(main)
