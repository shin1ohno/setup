# frozen_string_literal: true
#
# The ledger root's new place (plan-v2 4.4 L1, step S6): what the cos-ledger-client recipe declares for each
# state of ~/.local/state/deskstack/ledger and ~/.local/state/chief-of-staff, and what the declared commands do when
# they run. Each case builds the state in a temporary HOME, evaluates default.rb through a stand-in of the recipe
# DSL (no mitamae, nothing converged), then runs the rendered link and config commands in that HOME.
#
#   ruby cookbooks/cos-ledger-client/test/test-ledger-root.rb [<cookbook dir>]
#
# Requirements checked: the new place becomes a relative link (../chief-of-staff) to the old directory, never a
# second directory; the link step comes before every config resource and fails when the places changed after the
# plan; "ledger_root" is written only once the new place leads to the ledger; two ledgers or a broken place are
# refused with an error and leave an existing "ledger_root" alone. Ends with negative controls: a recipe whose
# config names the new place before linking, or that links an absolute target, must fail this suite.
require "fileutils"
require "json"
require "open3"
require "tmpdir"

POSITIONAL = ARGV.reject { |arg| arg.start_with?("--") }
COOKBOOK = File.expand_path(POSITIONAL[0] || File.join(__dir__, ".."))
# One directory per run under $TMPDIR, kept for inspection: every case gets its own HOME inside it.
BASE = Dir.mktmpdir("ledger-root-test")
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

module MItamae
  class Log
    attr_reader :lines

    def initialize
      @lines = []
    end

    %i[info warn error].each { |level| define_method(level) { |text| @lines << [level, text] } }
  end

  def self.logger
    @logger ||= Log.new
  end
end

class Resource
  attr_reader :attributes

  def initialize
    @attributes = {}
  end

  def method_missing(name, *args, &block)
    @attributes[name.to_s] = block ? "block" : (args.size == 1 ? args.first : args)
  end

  def respond_to_missing?(*)
    true
  end
end

# The recipe DSL the cookbook uses, recording each resource as [kind, name, attributes] in declaration order.
class Recipe
  attr_reader :rows, :node

  def initialize(node)
    @node = node
    @rows = []
  end

  def evaluate(path)
    instance_eval(File.read(path), path, 1)
    nil
  end

  %i[directory file remote_file execute].each do |kind|
    define_method(kind) do |name, &block|
      resource = Resource.new
      resource.instance_eval(&block) if block
      @rows << [kind.to_s, name, resource.attributes]
    end
  end

  def platform_value(darwin:, linux:)
    linux
  end

  def run_command(command, error: true)
    Struct.new(:stdout).new(command == "id -u" ? "1000\n" : "")
  end

  def require_external_auth(**)
    yield
  end

  def file_has_all?(*)
    false
  end
end

def render(home, label:, hostname:, recipe: File.join(COOKBOOK, "default.rb"))
  MItamae.logger.lines.clear
  node = { profile: { label: label, hostname: hostname },
           setup: { user: "fixture-user", group: "fixture-group", home: home, root: File.join(home, "setup-root") } }
  Recipe.new(node).tap { |r| r.evaluate(recipe) }
end

def new_home(tag)
  $homes += 1
  File.join(BASE, "#{tag}-#{$homes}").tap { |home| FileUtils.mkdir_p(home) }
end

def sh(command)
  _out, err, status = Open3.capture3("sh", "-c", command)
  [status.success?, err]
end

def layout(home, name)
  state = File.join(home, ".local/state")
  FileUtils.mkdir_p(state)
  old = File.join(state, "chief-of-staff")
  new = File.join(state, "deskstack/ledger")
  case name
  when "legacy" then FileUtils.mkdir_p(old)
  when "aliased" then FileUtils.mkdir_p([old, File.dirname(new)]) && File.symlink("../chief-of-staff", new)
  when "moved" then FileUtils.mkdir_p(new) && File.symlink("deskstack/ledger", old)
  when "new-only" then FileUtils.mkdir_p(new)
  when "fresh" then nil
  when "two" then FileUtils.mkdir_p([old, new])
  when "dangling" then FileUtils.mkdir_p([old, File.dirname(new)]) && File.symlink("../nowhere", new)
  when "elsewhere" then FileUtils.mkdir_p([old, File.join(state, "other"), File.dirname(new)]) &&
                        File.symlink("../other", new)
  when "file" then FileUtils.mkdir_p([old, File.dirname(new)]) && File.write(new, "x")
  else raise "unknown layout #{name}"
  end
  [new, old]
end

def config_path(home)
  File.join(home, ".config/cos-ledger/config.json")
end

def write_config(home, extra = {})
  FileUtils.mkdir_p(File.dirname(config_path(home)))
  File.write(config_path(home), JSON.generate({ "backend" => "dual", "boundary" => "personal",
                                                "urls" => { "control" => "c" } }.merge(extra)))
end

def rows_named(recipe, kind, pattern)
  recipe.rows.each_with_index.select { |(k, n, _), _| k == kind && n.to_s.match?(pattern) }
end

LINK = /\Alink the ledger root /
SET_ROOT = /\Aset cos-ledger client ledger_root\z/

load File.join(COOKBOOK, "binding.rb")

# --- the plan on real directories (binding.rb ledger_root_plan) ---------------------------------------------

{ "legacy" => %w[link true], "aliased" => %w[none true], "moved" => %w[none true], "new-only" => %w[none true],
  "fresh" => %w[none false], "two" => %w[refuse false], "dangling" => %w[refuse false],
  "elsewhere" => %w[refuse false], "file" => %w[refuse false] }.each do |name, (action, root)|
  new, old = layout(new_home("plan"), name)
  plan = CosLedgerClientBinding.ledger_root_plan(new: new, old: old)
  check("plan, layout #{name}: #{action}, ledger_root #{root}") do
    plan[:action] == action && plan[:ledger_root].to_s == root && (action != "refuse" || plan[:reason].to_s != "")
  end
end

# --- the rendered recipe, personal Linux host (pro-dev) ------------------------------------------------------

def personal_case(name, prefill: {})
  home = new_home("personal")
  new, old = layout(home, name)
  write_config(home, prefill)
  recipe = render(home, label: nil, hostname: "pro-dev")
  yield recipe, home, new, old
end

personal_case("legacy") do |recipe, home, new, old|
  links = rows_named(recipe, "execute", LINK)
  sets = rows_named(recipe, "execute", SET_ROOT)
  dir = rows_named(recipe, "directory", /\A#{Regexp.escape(File.dirname(new))}\z/)
  first_config = recipe.rows.index { |k, n, _| n.to_s.start_with?(config_path(home)) || n.to_s.start_with?("set cos-ledger client") }
  check("legacy: one link step, one ledger_root step, the parent directory 0700") do
    links.size == 1 && sets.size == 1 && dir.size == 1 && dir.first.first[2]["mode"] == "700"
  end
  check("legacy: the link step comes before every config resource") do
    links.first.last < first_config && dir.first.last < links.first.last && sets.first.last > links.first.last
  end
  check("legacy: no error is logged") { MItamae.logger.lines.none? { |level, _| level == :error } }
  set = sets.first.first[2]
  ok, err = sh(set["only_if"])
  check("legacy: before the link runs, the ledger_root step's guard refuses (no root yet)") { !ok }
  # The directory resource runs before the link step, as mitamae would run it.
  FileUtils.mkdir_p(dir.first.first[1], mode: dir.first.first[2]["mode"].to_i(8))
  ok, err = sh(links.first.first[2]["command"])
  check("legacy: the link step makes a relative link to the old directory") do
    ok && File.symlink?(new) && File.readlink(new) == "../chief-of-staff" &&
      File.realpath(new) == File.realpath(old) && !File.symlink?(old)
  end
  check("legacy: after the link, the plan is one ledger with nothing to do") do
    CosLedgerClientBinding.ledger_root_plan(new: new, old: old) == { action: "none", ledger_root: true }
  end
  ok_guard, = sh(set["only_if"])
  skip, = sh(set["not_if"])
  ok, err = sh(set["command"])
  config = JSON.parse(File.read(config_path(home)))
  check("legacy: then the config names the new place as ledger_root and keeps every other field") do
    ok_guard && !skip && ok && config == { "backend" => "dual", "boundary" => "personal", "urls" => { "control" => "c" },
                                           "ledger_root" => new }
  end
  # The mode through python3, as test-binding.rb does (lint-cookbooks flags File.stat in any .rb under cookbooks/).
  mode = IO.popen(["python3", "-I", "-c", "import os,sys; print(oct(os.lstat(sys.argv[1]).st_mode & 0o777))",
                   config_path(home)], &:read).strip
  check("legacy: the config stays 0600") { mode == "0o600" }
  skip, = sh(set["not_if"])
  check("legacy: a second converge skips the ledger_root step") { skip }
  check("legacy: a second converge declares no link step (the plan is none)") do
    rows_named(render(home, label: nil, hostname: "pro-dev"), "execute", LINK).empty?
  end
end

personal_case("legacy") do |recipe, _home, new, old|
  FileUtils.mkdir_p(new) # something made the new place between the plan and the link step
  ok, err = sh(rows_named(recipe, "execute", LINK).first.first[2]["command"])
  check("race: the link step fails when anything is at the new place by then (the converge stops)") do
    !ok && File.directory?(new) && !File.symlink?(new) && err.include?("FileExistsError")
  end
end

personal_case("legacy") do |recipe, _home, new, old|
  File.rename(old, "#{old}.gone")
  ok, err = sh(rows_named(recipe, "execute", LINK).first.first[2]["command"])
  check("race: the link step fails when the old directory is gone by then, and links nothing") do
    !ok && !File.symlink?(new) && err.include?("no longer a directory")
  end
end

%w[aliased moved new-only].each do |name|
  personal_case(name) do |recipe, home, new, _old|
    set = rows_named(recipe, "execute", SET_ROOT)
    check("#{name}: no link step, a ledger_root step") { rows_named(recipe, "execute", LINK).empty? && set.size == 1 }
    ok = sh(set.first.first[2]["only_if"]).first && sh(set.first.first[2]["command"]).first
    check("#{name}: the config names the new place") { ok && JSON.parse(File.read(config_path(home)))["ledger_root"] == new }
  end
end

personal_case("fresh") do |recipe, home, new, old|
  check("fresh: no link, no ledger_root step, nothing made, no error") do
    rows_named(recipe, "execute", LINK).empty? && rows_named(recipe, "execute", SET_ROOT).empty? &&
      !File.exist?(new) && !File.exist?(old) && MItamae.logger.lines.none? { |level, _| level == :error }
  end
end

%w[two dangling elsewhere file].each do |name|
  personal_case(name, prefill: { "ledger_root" => "/kept/as/it/was" }) do |recipe, home, _new, _old|
    errors = MItamae.logger.lines.select { |level, _| level == :error }
    check("#{name}: refused: no link, no ledger_root step, one error naming the runbook") do
      rows_named(recipe, "execute", LINK).empty? && rows_named(recipe, "execute", SET_ROOT).empty? &&
        errors.size == 1 && errors.first.last.include?("ledger-move.md")
    end
    check("#{name}: an existing ledger_root is left as it was") do
      JSON.parse(File.read(config_path(home)))["ledger_root"] == "/kept/as/it/was"
    end
  end
end

# --- the rendered recipe, work host (sh1-cloud): the config is rewritten whole ------------------------------

def work_config_row(recipe, home)
  recipe.rows.find { |k, n, _| k == "file" && n == config_path(home) }
end

new_home("work").then do |home|
  new, = layout(home, "legacy")
  recipe = render(home, label: "sh1-cloud", hostname: "sh1-dev-instance-1")
  row = work_config_row(recipe, home)
  link_at = rows_named(recipe, "execute", LINK).first&.last
  check("work, legacy: the link step comes before the rewritten config, which names the new place") do
    row && link_at && link_at < recipe.rows.index(row) && JSON.parse(row[2]["content"])["ledger_root"] == new
  end
end
new_home("work").then do |home|
  layout(home, "two")
  FileUtils.mkdir_p(File.dirname(config_path(home)))
  File.write(config_path(home), JSON.generate("backend" => "files", "boundary" => "work", "ledger_root" => "/kept"))
  row = work_config_row(render(home, label: "sh1-cloud", hostname: "sh1-dev-instance-1"), home)
  check("work, two ledgers: the rewritten config keeps the existing ledger_root") do
    row && JSON.parse(row[2]["content"])["ledger_root"] == "/kept"
  end
end
new_home("work").then do |home|
  layout(home, "fresh")
  row = work_config_row(render(home, label: "sh1-cloud", hostname: "sh1-dev-instance-1"), home)
  check("work, fresh: the rewritten config names no ledger_root") { row && !JSON.parse(row[2]["content"]).key?("ledger_root") }
end

# --- negative controls: a broken recipe must fail the checks above ------------------------------------------

unless ARGV.include?("--no-mutations")
  require "rbconfig"
  ssh_keys = File.join(COOKBOOK, "..", "ssh-keys", "files", "aws-config.json")
  [["ledger_root written before the link exists", 'only_if "test -f #{config_path} && test -d #{ledger_place}"',
    'only_if "test -f #{config_path}"'],
   ["absolute link target", 'os.symlink("../chief-of-staff", new)', "os.symlink(old, new)"],
   ["link replaces what is at the new place", 'os.symlink("../chief-of-staff", new)',
    'os.makedirs(os.path.dirname(new), exist_ok=True); os.path.lexists(new) and (os.rmdir(new) if os.path.isdir(new) else os.unlink(new)); os.symlink("../chief-of-staff", new)'],
   ["refusal not logged", "if ledger_plan[:action] == \"refuse\"\n", "if false\n"]].each do |name, from, to|
    check("negative control: #{name} fails this suite") do
      File.exist?(ssh_keys) && new_home("mutant").then do |root|
        FileUtils.mkdir_p(File.join(root, "cookbooks/ssh-keys/files"))
        FileUtils.cp(ssh_keys, File.join(root, "cookbooks/ssh-keys/files/"))
        dir = File.join(root, "cookbooks/cos-ledger-client")
        FileUtils.mkdir_p(dir)
        FileUtils.cp(Dir[File.join(COOKBOOK, "*.rb")], dir)
        text = File.read(File.join(dir, "default.rb"))
        raise "mutation text not found" unless text.include?(from)

        File.write(File.join(dir, "default.rb"), text.sub(from, to))
        out, = Open3.capture2e(RbConfig.ruby, __FILE__, dir, "--no-mutations")
        out.include?("FAIL") && !out.end_with?(" 0 failed\n")
      end
    end
  end
end

puts "#{$pass} passed, #{$fail} failed"
exit($fail == 0 ? 0 : 1)
