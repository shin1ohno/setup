#!/usr/bin/env bash
set -euo pipefail
HOOK=${1:?hook path required}
HOOK=$(realpath "$HOOK")
HERE=$(cd "$(dirname "$0")" && pwd)
ruby - "$HOOK" "$HERE" <<'RUBY'
# encoding: utf-8
require 'json'
require 'base64'
require 'tmpdir'
require 'fileutils'
require 'open3'

hook, here = ARGV
Dir.mktmpdir('memory-hook-') do |home|
  dir = File.join(home, '.claude', 'projects', '-home-user', 'memory')
  FileUtils.mkdir_p(dir)
  path = File.join(dir, 'MEMORY.md')
  # Fixtures are recorded Claude Code 2.1.334 PostToolUse events, with personal data removed.
  fixtures = JSON.parse('''{"Edit":{"session_id":"REDACTED","transcript_path":"/redacted/transcript.jsonl","cwd":"/redacted","prompt_id":"REDACTED","permission_mode":"default","effort":{"level":"medium"},"hook_event_name":"PostToolUse","tool_name":"Edit","tool_input":{"file_path":"/redacted/sample.txt","old_string":"alpha","new_string":"beta","replace_all":false},"tool_response":{"filePath":"/redacted/sample.txt","oldString":"alpha","newString":"beta","originalFile":"alpha\n","structuredPatch":[{"oldStart":1,"oldLines":1,"newStart":1,"newLines":1,"lines":["-alpha","+beta"]}],"userModified":false,"replaceAll":false},"tool_use_id":"REDACTED","duration_ms":14},"Write":{"session_id":"REDACTED","transcript_path":"/redacted/transcript.jsonl","cwd":"/redacted","prompt_id":"REDACTED","permission_mode":"default","effort":{"level":"medium"},"hook_event_name":"PostToolUse","tool_name":"Write","tool_input":{"file_path":"/redacted/sample.txt","content":"alpha\n"},"tool_response":{"type":"create","filePath":"/redacted/sample.txt","content":"alpha\n","structuredPatch":[],"originalFile":null,"userModified":false},"tool_use_id":"REDACTED","duration_ms":25}}''')
  multi_fixture = JSON.parse('''{"session_id":"REDACTED","transcript_path":"/redacted/transcript.jsonl","cwd":"/redacted","prompt_id":"REDACTED","permission_mode":"default","effort":{"level":"medium"},"hook_event_name":"PostToolUse","tool_name":"Edit","tool_input":{"file_path":"/redacted/sample.txt","old_string":"alpha","new_string":"beta","replace_all":true},"tool_response":{"filePath":"/redacted/sample.txt","oldString":"alpha","newString":"beta","originalFile":"1. alpha\n2. line two\n3. line three\n4. line four\n5. line five\n6. line six\n7. line seven\n8. line eight\n9. line nine\n10. line ten\n11. line eleven\n12. line twelve\n13. line thirteen\n14. line fourteen\n15. line fifteen\n16. line sixteen\n17. line seventeen\n18. line eighteen\n19. line nineteen\n20. alpha\n","structuredPatch":[{"oldStart":1,"oldLines":4,"newStart":1,"newLines":4,"lines":["-1. alpha","+1. beta"," 2. line two"," 3. line three"," 4. line four"]},{"oldStart":17,"oldLines":4,"newStart":17,"newLines":4,"lines":[" 17. line seventeen"," 18. line eighteen"," 19. line nineteen","-20. alpha","+20. beta"]}],"userModified":false,"replaceAll":true},"tool_use_id":"REDACTED","duration_ms":16}''' )
  update_fixture = JSON.parse(Base64.strict_decode64('eyJzZXNzaW9uX2lkIjoiUkVEQUNURUQiLCJ0cmFuc2NyaXB0X3BhdGgiOiIvcmVkYWN0ZWQvdHJhbnNjcmlwdC5qc29ubCIsImN3ZCI6Ii9yZWRhY3RlZCIsInByb21wdF9pZCI6IlJFREFDVEVEIiwicGVybWlzc2lvbl9tb2RlIjoiZGVmYXVsdCIsImVmZm9ydCI6eyJsZXZlbCI6Im1lZGl1bSJ9LCJob29rX2V2ZW50X25hbWUiOiJQb3N0VG9vbFVzZSIsInRvb2xfbmFtZSI6IldyaXRlIiwidG9vbF9pbnB1dCI6eyJmaWxlX3BhdGgiOiIvcmVkYWN0ZWQvc2FtcGxlLnR4dCIsImNvbnRlbnQiOiJnYW1tYSJ9LCJ0b29sX3Jlc3BvbnNlIjp7InR5cGUiOiJ1cGRhdGUiLCJmaWxlUGF0aCI6Ii9yZWRhY3RlZC9zYW1wbGUudHh0IiwiY29udGVudCI6ImdhbW1hIiwic3RydWN0dXJlZFBhdGNoIjpbeyJvbGRTdGFydCI6MSwib2xkTGluZXMiOjEsIm5ld1N0YXJ0IjoxLCJuZXdMaW5lcyI6MSwibGluZXMiOlsiLWJldGEiLCIrZ2FtbWEiLCJcXCBObyBuZXdsaW5lIGF0IGVuZCBvZiBmaWxlIl19XSwib3JpZ2luYWxGaWxlIjoiYmV0YVxuIiwidXNlck1vZGlmaWVkIjpmYWxzZX0sInRvb2xfdXNlX2lkIjoiUkVEQUNURUQiLCJkdXJhdGlvbl9tcyI6MjF9'))
  shim = File.join(here, 'ruby-shim')
  invoke = lambda do |payload|
    Open3.capture3({'HOME' => home}, 'sh', shim, hook, stdin_data: payload.is_a?(String) ? payload : JSON.generate(payload))
  end
  check = lambda { |ok, name| abort "FAIL: #{name}" unless ok; puts "PASS: #{name}" }
  event = lambda do |target, old_lines, new_lines, patch_lines, tool = 'Edit'|
    e = Marshal.load(Marshal.dump(fixtures.fetch(tool)))
    e['tool_input']['file_path'] = target
    e['tool_response']['filePath'] = target
    if tool == 'Edit'
      e['tool_response']['originalFile'] = old_lines.join("\n") + "\n"
      e['tool_response']['structuredPatch'] = [{'oldStart' => 1, 'oldLines' => old_lines.length,
        'newStart' => 1, 'newLines' => new_lines.length, 'lines' => patch_lines}]
    end
    e
  end
  run = lambda do |target, old_lines, new_lines, patch_lines, tool = 'Edit'|
    FileUtils.mkdir_p(File.dirname(target))
    File.binwrite(target, new_lines.join("\n") + "\n")
    before = File.binread(target)
    result = invoke.call(event.call(target, old_lines, new_lines, patch_lines, tool))
    check.call(File.binread(target) == before, 'hook leaves file unchanged')
    result
  end
  silent = lambda { |result| out, err, status = result; status.exitstatus == 0 && out.empty? && err.empty? }
  warned = lambda { |result, line| out, err, status = result; status.exitstatus == 2 && out.empty? && err.match?(/\b#{line}\b/) && err.include?('150') }
  long = '- [' + 'x' * 397
  short = '- [' + 'x' * 147
  edge = '- [' + 'x' * 148
  japanese = '- [' + 'あ' * 50
  changed = lambda { |line| run.call(path, ['heading', 'before'], ['heading', line], [' heading', '-before', '+' + line]) }
  check.call(warned.call(changed.call(long), 2), 'changed 400-byte entry reports line 2')
  unchanged = run.call(path, [long, 'old'], [long, 'new'], [' ' + long, '-old', '+new'])
  check.call(silent.call(unchanged), 'unchanged long entry stays silent')
  deletion = run.call(path, ['- [short]', long], [long], ['-- [short]', ' ' + long])
  check.call(silent.call(deletion), 'deleting short entry leaves next long entry silent')
  check.call(silent.call(changed.call(short)), '150-byte entry is silent')
  check.call(warned.call(changed.call(edge), 2), '151-byte entry reports')
  check.call(japanese.bytesize > 150 && japanese.size < 150 && warned.call(changed.call(japanese), 2), 'multibyte length counts bytes')
  check.call(warned.call(run.call(path, [], [long], [], 'Write'), 1), 'Write reports a long entry')
  update = Marshal.load(Marshal.dump(update_fixture))
  update['tool_input']['file_path'] = path
  update['tool_input']['content'] = long + "\nnew\n"
  update['tool_response']['filePath'] = path
  update['tool_response']['content'] = update['tool_input']['content']
  update['tool_response']['originalFile'] = long + "\nold\n"
  update['tool_response']['structuredPatch'] = [{'oldStart' => 1, 'oldLines' => 2, 'newStart' => 1,
    'newLines' => 2, 'lines' => [' ' + long, '-old', '+new']}]
  File.binwrite(path, update['tool_input']['content'])
  check.call(warned.call(invoke.call(update), 1), 'Write update reports untouched long entry')
  # Preserve the captured replace_all multi-hunk shape, replacing content only.
  multi = Marshal.load(Marshal.dump(multi_fixture))
  multi['tool_input']['file_path'] = path
  multi['tool_response']['filePath'] = path
  original = multi['tool_response']['originalFile'].lines.map(&:chomp)
  first = original[0]; last = original[-1]
  original[9] = long
  multi['tool_response']['originalFile'] = original.join("\n") + "\n"
  hunks = multi['tool_response']['structuredPatch']
  hunks[0]['lines'][1] = '+' + edge
  hunks[1]['lines'][-1] = '+' + long
  updated = original.dup
  updated[0] = edge; updated[-1] = long
  File.binwrite(path, updated.join("\n") + "\n")
  multi_result = invoke.call(multi)
  check.call(warned.call(multi_result, 1) && warned.call(multi_result, 20) && !multi_result[1].match?(/\b10\b/), 'recorded multi-hunk replace_all reports only changed entries')
  check.call(silent.call(run.call(File.join(dir, 'other.md'), [], [long], [], 'Write')), 'other filename is silent')
  check.call(silent.call(run.call(File.join(home, 'work', 'memory', 'MEMORY.md'), [], [long], [], 'Write')), 'outside projects is silent')
  check.call(silent.call(run.call(File.join(home, '.claude', 'projects', 'p', 'MEMORY.md'), [], [long], [], 'Write')), 'outside memory directory is silent')
  check.call(silent.call(run.call(File.join(home, '.claude', 'projects', 'p', 'sub', 'MEMORY.md'), [], [long], [], 'Write')), 'nested non-memory directory is silent')
  check.call(silent.call(run.call(File.join(home, '.claude', 'projects', 'memory', 'MEMORY.md'), [], [long], [], 'Write')), 'project directory is required')
  check.call(silent.call(run.call(path, [], ['heading' + 'x' * 400], [], 'Write')), 'long non-entry is silent')
  check.call(silent.call(changed.call('- plain note ' + 'x' * 400)), 'plain bullet is not an entry')
  check.call(silent.call(changed.call('  - [nested]' + 'x' * 400)), 'nested bullet is not an entry')
  base = event.call(path, [], [long], [], 'Write')
  File.binwrite(path, long + "\n")
  wrong_event = Marshal.load(Marshal.dump(base)); wrong_event['hook_event_name'] = 'PreToolUse'
  check.call(silent.call(invoke.call(wrong_event)), 'other event is silent')
  wrong_event['hook_event_name'] = 'PostToolUseFailure'
  check.call(silent.call(invoke.call(wrong_event)), 'failure event is silent')
  wrong_tool = Marshal.load(Marshal.dump(base)); wrong_tool['tool_name'] = 'Read'
  check.call(silent.call(invoke.call(wrong_tool)), 'other tool is silent')
  %w[Bash MultiEdit].each do |name|
    wrong_tool['tool_name'] = name
    check.call(silent.call(invoke.call(wrong_tool)), "#{name} tool is silent")
  end
  check.call(silent.call(invoke.call('{broken')), 'malformed input is silent')
  base['tool_input']['file_path'] = File.join(dir, 'missing', 'memory', 'MEMORY.md')
  check.call(silent.call(invoke.call(base)), 'missing file is silent')
  base['tool_input']['file_path'] = path
  File.chmod(0, path)
  begin
    check.call(silent.call(invoke.call(base)), 'unreadable file is silent')
  ensure
    File.chmod(0o600, path)
  end
  bad = event.call(path, ['old'], [long], ['-old', '+' + long])
  bad['tool_response']['structuredPatch'][0]['lines'][1] = '+wrong'
  check.call(silent.call(invoke.call(bad)), 'inconsistent patch is silent')
  bad['tool_response'].delete('structuredPatch')
  check.call(silent.call(invoke.call(bad)), 'missing patch is silent')
  settings = JSON.parse(File.read(File.join(here, '..', 'settings.json')))
  registrations = settings.fetch('hooks').fetch('PostToolUse').select { |group| group['matcher'] == 'Edit|Write' }
  check.call(registrations.flat_map { |group| group['hooks'] }.any? { |h| h['command'] == '~/.claude/hooks/ruby-shim ~/.claude/hooks/warn-memory-index-line.rb' }, 'registered under PostToolUse Edit|Write')
end
RUBY
