# frozen_string_literal: true
#
# The unified ledger (plan-v2 step S4) as the cos-ledger-client recipe declares it: the "items" key the personal
# setter writes (ITEM MIRROR) and the one-time import of the secretary's ledger.jsonl (SECRETARY STATE). Each case
# builds a host state in a temporary HOME, evaluates default.rb through the recipe stand-in (no mitamae, nothing
# converged), then runs the declared commands and guards in that HOME. The import runs the real chief-of-staff
# scripts of a deskstack checkout, linked into the HOME where the release puts them. Synthetic data only (Sample Co.).
#
#   DESKSTACK_CHECKOUT=<deskstack clone> ruby cookbooks/cos-ledger-client/test/test-unified-ledger.rb [<cookbook dir>]
#
# Requirements checked: items "metadata" only for a personal dual host whose overlay does not list it, and removed
# otherwise; the import step runs after the config names the ledger root, imports once, checks the item_id count of
# ledger.jsonl against the unified ledger, writes config.json ledger.root only after the check, never changes
# ledger.jsonl, and a second run changes nothing. Ends with negative controls: a recipe without the count check,
# without the not_if, with the unresolved root or without the opened-items check must fail this suite.
require "digest"
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require_relative "recipe-stand-in"

POSITIONAL = ARGV.reject { |arg| arg.start_with?("--") }
COOKBOOK = File.expand_path(POSITIONAL[0] || File.join(__dir__, ".."))
DESKSTACK = ENV.fetch("DESKSTACK_CHECKOUT", "")
SKILL = File.join(DESKSTACK, "skills", "chief-of-staff")
abort "DESKSTACK_CHECKOUT must name a deskstack clone (#{SKILL}/scripts/ledger_import.py is missing)" \
  unless File.file?(File.join(SKILL, "scripts", "ledger_import.py"))
BASE = Dir.mktmpdir("unified-ledger-test") # kept for inspection: one HOME per case inside it
$homes = 0
$pass = 0
$fail = 0

def check(name)
  if yield
    $pass += 1
    puts "ok   #{name}"
  else
    $fail += 1
    puts "FAIL #{name}"
  end
rescue StandardError => e
  $fail += 1
  puts "FAIL #{name}: #{e.class}: #{e.message}"
end

def new_home(tag)
  $homes += 1
  File.join(BASE, "#{tag}-#{$homes}").tap { |home| FileUtils.mkdir_p(home) }
end

def render(home, label: nil, hostname: "pro-dev")
  StandIn.render(File.join(COOKBOOK, "default.rb"), home, label: label, hostname: hostname)
end

# A command or guard of a declared resource, run in the HOME the way the converge runs it (sh -c), with no ledger
# or deskstack variable of the test's own environment.
CLEAN_ENV = %w[COS_LEDGER_CONFIG COS_STATE_DIR DESKSTACK_HOME DESKSTACK_SITE_DIR].to_h { |name| [name, nil] }.freeze
def sh(home, command)
  out, err, status = Open3.capture3(CLEAN_ENV.merge("HOME" => home), "sh", "-c", command)
  [status.success?, out + err]
end

def config_path(home)
  File.join(home, ".config/cos-ledger/config.json")
end

def write_json(path, value)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, JSON.generate(value))
end

def overlay_path(home)
  File.join(home, ".config/deskstack/work-hosts.json")
end

def row_named(recipe, kind, pattern)
  recipe.rows.find { |k, n, _| k == kind && n.to_s.match?(pattern) }
end

def mode_of(path)
  # Through python3, as the other suites do (lint-cookbooks flags File.stat in any .rb under cookbooks/).
  IO.popen(["python3", "-I", "-c", "import os,sys; print(oct(os.lstat(sys.argv[1]).st_mode & 0o777))", path], &:read).strip
end

SET_BACKEND = /\Aset cos-ledger client backend /
SET_ROOT = /\Aset cos-ledger client ledger_root\z/
IMPORT = /\Aimport the secretary ledger into the unified ledger\z/
WORK_OVERLAY = { "schema" => 1, "work_hosts" => %w[dgyk09tw31 sh1-cloud sh1-dev-instance-1 work-claude work-pro] }.freeze

# --- ITEM MIRROR: the personal setter, rendered for pro-dev (dual, listed in item_mirror_hosts) ---------------------

def items_case(overlay:, prefill: {})
  home = new_home("items")
  write_json(config_path(home), { "backend" => "dual", "boundary" => "personal", "urls" => { "control" => "c" } }.merge(prefill))
  case overlay
  when :absent then nil
  when String then FileUtils.mkdir_p(File.dirname(overlay_path(home))) && File.write(overlay_path(home), overlay)
  else write_json(overlay_path(home), overlay)
  end
  recipe = render(home)
  setter = row_named(recipe, "execute", SET_BACKEND)
  ok, out = sh(home, setter[2]["command"])
  raise "setter failed: #{out}" unless ok

  [JSON.parse(File.read(config_path(home))), sh(home, setter[2]["not_if"]).first]
end

config, skip_again = items_case(overlay: WORK_OVERLAY)
check("items: pro-dev with an overlay that does not list it gets items metadata") { config["items"] == "metadata" }
check("items: a second converge skips the setter (nothing to change)") { skip_again }
check("items: the setter keeps every other field and the backend dual") do
  config == { "backend" => "dual", "boundary" => "personal", "items" => "metadata", "urls" => { "control" => "c" } }
end
[[:absent, "without the overlay"], ["{", "with an overlay that is not JSON"],
 [{ "schema" => 1, "work_hosts" => "pro-dev" }, "with an overlay of the wrong shape"],
 [{ "schema" => 1, "work_hosts" => %w[pro-dev] }, "with an overlay that lists it"]].each do |overlay, what|
  config, = items_case(overlay: overlay)
  check("items: pro-dev #{what} gets no items key") { !config.key?("items") }
  config, = items_case(overlay: overlay, prefill: { "items" => "metadata" })
  check("items: pro-dev #{what} loses an items key it had") { !config.key?("items") && config["backend"] == "dual" }
end
new_home("items-work").then do |home|
  write_json(overlay_path(home), { "schema" => 1, "work_hosts" => [] }) # a stale overlay that lists no work host
  recipe = render(home, label: "sh1-cloud", hostname: "sh1-dev-instance-1")
  work = recipe.rows.find { |k, n, _| k == "file" && n == config_path(home) }
  check("items: a work host gets a config without items and no setter, even with an overlay that does not list it") do
    work && !JSON.parse(work[2]["content"]).key?("items") && row_named(recipe, "execute", SET_BACKEND).nil?
  end
end
new_home("items-files").then do |home|
  write_json(overlay_path(home), WORK_OVERLAY)
  write_json(config_path(home), { "backend" => "files", "boundary" => "personal", "items" => "metadata" })
  setter = row_named(render(home, hostname: "pro"), "execute", SET_BACKEND)
  ok, = sh(home, setter[2]["command"])
  check("items: a personal files host (not in dual_hosts) loses items") do
    ok && !JSON.parse(File.read(config_path(home))).key?("items")
  end
end

# --- SECRETARY STATE: the import step ---------------------------------------------------------------------------

# Three items: a commitment closed and seen (v1 seen mark), an awaiting_reply opened twice (the second open is a
# row the fold ignores) and a tracking item.
LEDGER_ROWS = [
  { "v" => 1, "at" => "2027-01-05T10:00:00+09:00", "op" => "open", "item_id" => "it-20270105-c301", "kind" => "commitment",
    "title" => "Sample Co. quarterly report", "state" => "todo", "counterpart" => "p-aoki",
    "due" => "2027-01-12T18:00:00+09:00", "next_action" => "none", "links" => ["https://sample.example/linear/SMP-103"] },
  { "v" => 1, "at" => "2027-01-06T10:00:00+09:00", "op" => "update", "item_id" => "it-20270105-c301", "state" => "doing" },
  { "v" => 1, "at" => "2027-01-07T10:00:00+09:00", "op" => "close", "item_id" => "it-20270105-c301", "state" => "done",
    "close_reason" => "completed" },
  { "v" => 1, "at" => "2027-01-07T11:00:00+09:00", "op" => "update", "item_id" => "it-20270105-c301", "next_action" => "none" },
  { "v" => 1, "at" => "2027-01-07T10:30:00+09:00", "op" => "open", "item_id" => "it-20270107-b201", "kind" => "awaiting_reply",
    "title" => "Sample Co. vendor answer", "state" => "waiting", "counterpart" => "p-mori-ken",
    "since" => "2027-01-07T10:30:00+09:00", "next_action" => "none" },
  { "v" => 1, "at" => "2027-01-07T10:40:00+09:00", "op" => "open", "item_id" => "it-20270107-b201", "kind" => "awaiting_reply",
    "title" => "Sample Co. vendor answer, again", "state" => "waiting", "counterpart" => "p-mori-ken",
    "since" => "2027-01-07T10:40:00+09:00", "next_action" => "none" },
  { "v" => 1, "at" => "2026-12-29T10:00:00+09:00", "op" => "open", "item_id" => "it-20261229-d401", "kind" => "tracking",
    "title" => "Sample Co. renewal", "state" => "waiting", "since" => "2026-12-29T10:00:00+09:00", "next_action" => "none" },
].freeze
ITEM_IDS = %w[it-20270105-c301 it-20270107-b201 it-20261229-d401].freeze

# The S6 state of a host (the new place a link to the old directory), its client config naming the new place, the
# release's chief-of-staff tree, and the secretary's DESKSTACK_HOME with the given ledger.jsonl rows (nil: none).
def secretary_home(tag, rows:, layout: "aliased", client: {}, settings: nil, label: nil, hostname: "pro-dev")
  home = new_home(tag)
  state = File.join(home, ".local/state")
  old, new = File.join(state, "chief-of-staff"), File.join(state, "deskstack/ledger")
  case layout
  when "aliased" then FileUtils.mkdir_p([old, File.dirname(new)], mode: 0o700) && File.symlink("../chief-of-staff", new)
  when "moved" then FileUtils.mkdir_p(new, mode: 0o700) && File.symlink("deskstack/ledger", old)
  end
  FileUtils.chmod(0o700, [state, File.dirname(new)])
  write_json(config_path(home), { "schema" => 1, "boundary" => "personal", "backend" => "dual", "ledger_root" => new }.merge(client))
  write_json(overlay_path(home), WORK_OVERLAY)
  FileUtils.mkdir_p(File.join(home, ".agents/skills"))
  File.symlink(SKILL, File.join(home, ".agents/skills/chief-of-staff"))
  dhome = File.dirname(new)
  File.write(File.join(dhome, "ledger.jsonl"), rows.map { |row| JSON.generate(row) + "\n" }.join) if rows
  write_json(File.join(dhome, "config.json"), settings) if settings
  { home: home, dhome: dhome, new: new, real: File.realpath(new), ledger: File.join(dhome, "ledger.jsonl"),
    settings: File.join(dhome, "config.json"), recipe: render(home, label: label, hostname: hostname) }
end

def import_row(host)
  row_named(host[:recipe], "execute", IMPORT)
end

def run_import(host, part = "command")
  sh(host[:home], import_row(host)[2][part])
end

# The unified ledger's items as the secretary reads them (the kernel on the resolved root).
def unified_items(host)
  code = "import sys; sys.path.insert(0, sys.argv[1]); import json, ledger_store; " \
         "print(json.dumps(ledger_store.open_items(sys.argv[2]).items(), sort_keys=True))"
  out, err, status = Open3.capture3(CLEAN_ENV.merge("HOME" => host[:home], "COS_LEDGER_CONFIG" => config_path(host[:home])),
                                    "python3", "-I", "-B", "-c", code, File.join(SKILL, "scripts"), host[:real])
  raise "reading the unified ledger failed: #{err}" unless status.success?

  JSON.parse(out)
end

# deskstack's own reading of the secretary's items (bin/deskstack ledger list --all), stdout and status.
def deskstack_list(host)
  out, err, status = Open3.capture3(CLEAN_ENV.merge("HOME" => host[:home], "DESKSTACK_HOME" => host[:dhome]),
                                    "python3", "-B", File.join(DESKSTACK, "bin/deskstack"), "ledger", "list", "--all")
  [status.success?, out, err]
end

def settings_of(host)
  File.exist?(host[:settings]) ? JSON.parse(File.read(host[:settings])) : nil
end

def digest(path)
  File.exist?(path) ? Digest::SHA256.file(path).hexdigest : nil
end

def item_log(host)
  File.join(host[:real], "items/events.jsonl")
end

# The import of a v1 ledger on a host in the S6 state.
host = secretary_home("import", rows: LEDGER_ROWS)
row = import_row(host)
check("import: one step, after the config names the ledger root, run as the converge user") do
  rows = host[:recipe].rows
  set_root = rows.index { |k, n, _| k == "execute" && n.match?(SET_ROOT) }
  row && set_root && rows.index(row) > set_root && rows.count { |k, n, _| k == "execute" && n.match?(IMPORT) } == 1
end
before_list = deskstack_list(host)
ledger_digest, ledger_mode = digest(host[:ledger]), mode_of(host[:ledger])
check("import: its guards let it run (root and scripts there, no ledger.root yet)") do
  run_import(host, "only_if").first && !run_import(host, "not_if").first
end
ok, out = run_import(host)
check("import: the step succeeds") { ok || (puts(out) && false) }
items = unified_items(host)
check("import: the unified ledger holds exactly the #{ITEM_IDS.size} items of ledger.jsonl") { items.keys.sort == ITEM_IDS.sort }
check("import: config.json names the new place (the link) as ledger.root, mode 0600") do
  settings_of(host) == { "ledger" => { "root" => host[:new] } } && mode_of(host[:settings]) == "0o600"
end
check("import: ledger.jsonl is neither rewritten nor chmodded") do
  digest(host[:ledger]) == ledger_digest && mode_of(host[:ledger]) == ledger_mode
end
after_list = deskstack_list(host)
check("import: deskstack lists the same items, with the same fields, before and after (now from the unified ledger)") do
  before_list.first && after_list.first && after_list[1] == before_list[1] && JSON.parse(after_list[1]).size == ITEM_IDS.size
end
log_digest = digest(item_log(host))
check("import: a second converge skips the step (not_if)") { run_import(host, "not_if").first }
ok, = run_import(host)
check("import: the step run again anyway changes nothing") do
  ok && digest(item_log(host)) == log_digest && settings_of(host) == { "ledger" => { "root" => host[:new] } }
end
check("import: a second render still declares the step, which its not_if skips") do
  import_row(host.merge(recipe: render(host[:home])))
end

# The count check on a synthetic ledger: the unified ledger holds one item more than ledger.jsonl names.
host = secretary_home("count", rows: LEDGER_ROWS)
extra = LEDGER_ROWS.last.merge("item_id" => "it-20261230-e501", "title" => "Sample Co. extra item")
seed = File.join(BASE, "seed-#{$homes}.jsonl")
File.write(seed, JSON.generate(extra) + "\n")
seeded = system(CLEAN_ENV.merge("HOME" => host[:home], "COS_LEDGER_CONFIG" => config_path(host[:home])), "python3", "-B",
                File.join(SKILL, "scripts/ledger_import.py"), "--from", "secretary:#{seed}", "--to", "files:#{host[:real]}",
                out: File::NULL)
ledger_digest = digest(host[:ledger])
ok, out = run_import(host)
check("count check: #{ITEM_IDS.size} item ids against 1 unified item: refused, nothing imported, no ledger.root") do
  seeded && !ok && out.include?("count check: #{host[:ledger]} has #{ITEM_IDS.size} item ids") &&
    unified_items(host).keys == ["it-20261230-e501"] && settings_of(host).nil? && digest(host[:ledger]) == ledger_digest
end

# A row of an item that was never opened: refused before anything is written.
host = secretary_home("orphan", rows: LEDGER_ROWS + [{ "v" => 1, "at" => "2027-01-09T10:00:00+09:00", "op" => "update",
                                                        "item_id" => "it-20270109-f601", "state" => "doing" }])
ok, out = run_import(host)
check("orphan row: 4 item ids but 3 opened items: refused before the import, no ledger.root") do
  !ok && out.include?("names 4 item ids but opens 3 items") && unified_items(host).empty? && settings_of(host).nil?
end

# A run that stopped after the import (the items are there, ledger.root is not): no second import.
host = secretary_home("resume", rows: LEDGER_ROWS)
imported = system(CLEAN_ENV.merge("HOME" => host[:home], "COS_LEDGER_CONFIG" => config_path(host[:home])), "python3", "-B",
                  File.join(SKILL, "scripts/ledger_import.py"), "--from", "secretary:#{host[:ledger]}", "--to",
                  "files:#{host[:real]}", out: File::NULL)
log_digest = digest(item_log(host))
ok, = run_import(host)
check("resume: items already imported: no second import, the checks pass, ledger.root written") do
  imported && ok && digest(item_log(host)) == log_digest && settings_of(host) == { "ledger" => { "root" => host[:new] } }
end
# ... and the secretary changed an imported item before the step ran again: enabling would hide that change.
host = secretary_home("resume-changed", rows: LEDGER_ROWS)
system(CLEAN_ENV.merge("HOME" => host[:home], "COS_LEDGER_CONFIG" => config_path(host[:home])), "python3", "-B",
       File.join(SKILL, "scripts/ledger_import.py"), "--from", "secretary:#{host[:ledger]}", "--to", "files:#{host[:real]}",
       out: File::NULL)
File.write(host[:ledger], JSON.generate({ "v" => 1, "at" => "2027-01-10T10:00:00+09:00", "op" => "update",
                                          "item_id" => "it-20261229-d401", "state" => "doing" }) + "\n", mode: "a")
ok, out = run_import(host)
check("resume: an item changed in ledger.jsonl after the import: refused, no ledger.root") do
  !ok && out.include?("differ") && settings_of(host).nil?
end

# No secretary state: the secretary starts on the unified ledger; config.json keeps the owner's keys.
host = secretary_home("empty", rows: nil, settings: { "connector" => "fake", "approved_models" => ["sample-model"] })
ok, = run_import(host)
check("no ledger.jsonl: ledger.root written beside the owner's keys, nothing imported, no ledger.jsonl made") do
  ok && settings_of(host) == { "connector" => "fake", "approved_models" => ["sample-model"],
                               "ledger" => { "root" => host[:new] } } && unified_items(host).empty? && !File.exist?(host[:ledger])
end

# config.json already names a root (by hand, or another root): the step never runs and never imports.
host = secretary_home("named", rows: LEDGER_ROWS, settings: { "ledger" => { "root" => "/kept/as/it/was" } })
skipped = run_import(host, "not_if").first
ok, = run_import(host)
check("ledger.root already set: not_if skips, and the step itself imports nothing and keeps the value") do
  skipped && ok && unified_items(host).empty? && settings_of(host) == { "ledger" => { "root" => "/kept/as/it/was" } }
end

# After ledger_move.py --apply the new place is the directory itself.
host = secretary_home("moved", rows: LEDGER_ROWS, layout: "moved")
ok, = run_import(host)
check("moved root (the new place is the directory): imported, ledger.root written") do
  ok && unified_items(host).keys.sort == ITEM_IDS.sort && settings_of(host) == { "ledger" => { "root" => host[:new] } }
end

# A host whose config mirrors items (pro-dev after this step): the count check reads through the item mirror's
# ledger without sending anything.
host = secretary_home("items", rows: LEDGER_ROWS, client: { "items" => "metadata" })
ok, out = run_import(host)
check("items metadata in the client config: imported and enabled") { ok || (puts(out) && false) }

# Rows as deskstack ledger.py writes them since D3 (version 2): either the scripts import them and the check passes,
# or the step refuses with nothing written. Never a half state.
v2 = LEDGER_ROWS.first(1) + [{ "v" => 2, "record" => "item", "at" => "2027-01-06T10:00:00+09:00", "op" => "update",
                                "item_id" => "it-20270105-c301", "seq" => 2, "state" => "doing" }]
host = secretary_home("v2", rows: v2)
ok, out = run_import(host)
puts "     v2 rows: #{ok ? "imported" : "refused: #{out.lines.last.to_s.strip}"}"
check("v2 rows: imported with ledger.root written, or refused with nothing imported and no ledger.root") do
  ok ? unified_items(host).keys == ["it-20270105-c301"] && settings_of(host)&.key?("ledger") :
       out.include?("ledger_import cannot read") && unified_items(host).empty? && settings_of(host).nil?
end

# Work hosts: files by default, after the rewritten config.
host = secretary_home("work", rows: LEDGER_ROWS, label: "sh1-cloud", hostname: "sh1-dev-instance-1",
                              client: { "boundary" => "work", "backend" => "files" })
work_config = host[:recipe].rows.find { |k, n, _| k == "file" && n == config_path(host[:home]) }
check("work host: the import step comes after the rewritten config and imports into the files root") do
  rows = host[:recipe].rows
  row = import_row(host)
  row && work_config && rows.index(row) > rows.index(work_config) && row[2]["command"].end_with?(" files")
end
File.write(config_path(host[:home]), work_config[2]["content"])
ok, = run_import(host)
check("work host (files): imported and enabled") { ok && unified_items(host).keys.sort == ITEM_IDS.sort }

# No ledger at either place: nothing to import into, no step.
new_home("fresh").then do |home|
  check("fresh host (no ledger): no import step") { row_named(render(home), "execute", IMPORT).nil? }
end

# --- negative controls: a broken recipe must fail the checks above ----------------------------------------------

unless ARGV.include?("--no-mutations")
  require "rbconfig"
  ssh_keys = File.join(COOKBOOK, "..", "ssh-keys", "files", "aws-config.json")
  [["no count check", "  if len(have) != len(ids):\n", "  if False:\n"],
   ["no opened-items check", "  if len(want) != len(ids):\n", "  if False:\n"],
   ["unresolved root", "  root = os.path.realpath(place)\n", "  root = place\n"],
   ["no not_if", "    not_if \"python3 -I -c 'import json,os,sys; p=sys.argv[1]; \" \\\n", "    not_if \"false # \" \\\n"],
   ["ledger.root written before the checks", "  have = unified()\n",
    "  config = read_settings()\n  config[\"ledger\"] = {\"root\": place}\n  json.dump(config, open(settings, \"w\"))\n  have = unified()\n"],
   ["items without the overlay", "overlay: overlay_text\n", "overlay: '{\"schema\": 1, \"work_hosts\": []}'\n"]].each do |name, from, to|
    check("negative control: #{name} fails this suite") do
      File.exist?(ssh_keys) && new_home("mutant").then do |root|
        FileUtils.mkdir_p(File.join(root, "cookbooks/ssh-keys/files"))
        FileUtils.cp(ssh_keys, File.join(root, "cookbooks/ssh-keys/files/"))
        dir = File.join(root, "cookbooks/cos-ledger-client")
        FileUtils.mkdir_p(dir)
        FileUtils.cp(Dir[File.join(COOKBOOK, "*.rb")], dir)
        text = File.read(File.join(dir, "default.rb"))
        raise "mutation text not found exactly once" unless text.scan(from).size == 1

        File.write(File.join(dir, "default.rb"), text.sub(from) { to })
        out, = Open3.capture2e(RbConfig.ruby, __FILE__, dir, "--no-mutations")
        out.include?("\nFAIL") && !out.end_with?(" 0 failed\n")
      end
    end
  end
end

puts "#{$pass} passed, #{$fail} failed"
exit($fail == 0 ? 0 : 1)
