#!/usr/bin/env bash
set -euo pipefail
HOOK=${1:?hook path required}
HOOK=$(realpath "$HOOK")
ruby - "$HOOK" <<'RUBY'
require 'json'
require 'tmpdir'
require 'fileutils'
require 'open3'

hook = ARGV.fetch(0)
Dir.mktmpdir('memory-hook-') do |home|
  dir = File.join(home, '.claude', 'projects', '-home-user', 'memory')
  FileUtils.mkdir_p(dir)
  path = File.join(dir, 'MEMORY.md')
  # Fixtures are recorded Claude Code 2.1.334 PostToolUse events, with personal data removed.
  fixtures = JSON.parse('''{"Edit":{"session_id":"REDACTED","transcript_path":"/redacted/transcript.jsonl","cwd":"/redacted","prompt_id":"REDACTED","permission_mode":"default","effort":{"level":"medium"},"hook_event_name":"PostToolUse","tool_name":"Edit","tool_input":{"file_path":"/redacted/sample.txt","old_string":"alpha","new_string":"beta","replace_all":false},"tool_response":{"filePath":"/redacted/sample.txt","oldString":"alpha","newString":"beta","originalFile":"alpha\n","structuredPatch":[{"oldStart":1,"oldLines":1,"newStart":1,"newLines":1,"lines":["-alpha","+beta"]}],"userModified":false,"replaceAll":false},"tool_use_id":"REDACTED","duration_ms":14},"Write":{"session_id":"REDACTED","transcript_path":"/redacted/transcript.jsonl","cwd":"/redacted","prompt_id":"REDACTED","permission_mode":"default","effort":{"level":"medium"},"hook_event_name":"PostToolUse","tool_name":"Write","tool_input":{"file_path":"/redacted/sample.txt","content":"alpha\n"},"tool_response":{"type":"create","filePath":"/redacted/sample.txt","content":"alpha\n","structuredPatch":[],"originalFile":null,"userModified":false},"tool_use_id":"REDACTED","duration_ms":25}}''')
  invoke = lambda do |target, tool = 'Edit'|
    payload = Marshal.load(Marshal.dump(fixtures.fetch(tool)))
    payload['tool_input']['file_path'] = target
    payload['tool_response']['filePath'] = target
    Open3.capture3({'HOME' => home}, RbConfig.ruby, hook, stdin_data: JSON.generate(payload))
  end
  check = lambda { |condition, message| abort "FAIL: #{message}" unless condition; puts "PASS: #{message}" }
  long = '- [' + 'x' * 397
  File.binwrite(path, "heading\n#{long}\n")
  before = File.binread(path)
  out, err, status = invoke.call(path)
  check.call(status.exitstatus == 2 && out.empty? && err.include?('2') && err.include?('150'), '400-byte entry reports line 2 and cap')
  check.call(File.binread(path) == before, 'warning leaves file unchanged')
  File.binwrite(path, '- [' + 'x' * 147 + "\n")
  out, err, status = invoke.call(path, 'Write')
  check.call(status.exitstatus == 0 && out.empty? && err.empty?, '150-byte entry is silent')
  other = File.join(dir, 'other.md')
  File.binwrite(other, long)
  out, err, status = invoke.call(other)
  check.call(status.exitstatus == 0 && out.empty? && err.empty?, 'another file is silent')
  out, err, status = invoke.call(File.join(home, '.claude', 'projects', 'p', 'memory', 'MEMORY.md'))
  check.call(status.exitstatus == 0 && out.empty? && err.empty?, 'missing file is silent')
  outside = File.join(home, 'MEMORY.md')
  File.binwrite(outside, long)
  out, err, status = invoke.call(outside)
  check.call(status.exitstatus == 0 && out.empty? && err.empty?, 'outside projects is silent')
end
RUBY
