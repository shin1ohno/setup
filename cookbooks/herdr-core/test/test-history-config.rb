# frozen_string_literal: true

require "minitest/autorun"
require "erb"
require "json"

ROOT = File.expand_path("../../..", __dir__)

class HistoryRecipe
  attr_reader :resources

  def initialize(platform, enabled = nil)
    @platform = platform
    @node = { hw: { machine: "x86_64" }, setup: { home: "/home/test", user: "test", group: "staff" } }
    @node[:herdr_core] = { manage_history: enabled } unless enabled.nil?
    @node.define_singleton_method(:reverse_merge!) do |defaults|
      defaults.each { |key, value| self[key] = value.merge(self[key] || {}) }
    end
    @resources = []
  end

  def node = @node
  def platform_value(darwin:, linux:) = @platform == "darwin" ? darwin : linux
  def agents_skill_link(*) = nil

  def method_missing(name, *args, &block)
    return super unless %i[directory template execute local_ruby_block link].include?(name)

    resource = Resource.new(node)
    resource.instance_eval(&block) if block
    @resources << [name, args.first, resource.attributes]
  end

  def respond_to_missing?(name, include_private = false)
    %i[directory template execute local_ruby_block link].include?(name) || super
  end

  def run
    path = File.join(ROOT, "cookbooks/herdr-core/default.rb")
    instance_eval("def evaluate_recipe\n#{File.read(path)}\nend", path, 0)
    evaluate_recipe
    self
  end
end

class Resource
  attr_reader :attributes
  def initialize(node)
    @node = node
    @attributes = {}
  end
  def node = @node
  def method_missing(name, *args, &block) = @attributes[name] = args.first
  def respond_to_missing?(*, **) = true
end

# Records the node attributes each role finds when the engine includes it.
class EngineContext
  attr_reader :seen_by

  def initialize
    @attributes = {}
    @seen_by = {}
  end

  def node = self
  def reverse_merge!(attributes) = @attributes = attributes.merge(@attributes)
  def include_role(name) = @seen_by[name] = @attributes
  def include_cookbook(_name) = nil
end

class HistoryConfigTest < Minitest::Test
  def test_opted_in_nodes_render_owned_config
    %w[linux darwin].each do |platform|
      resources = HistoryRecipe.new(platform, true).run.resources
      dir = resources.find { |type, path, _| type == :directory && path == "/home/test/.config/herdr-core" }
      file = resources.find { |type, path, _| type == :template && path == "/home/test/.config/herdr-core/config.toml" }
      assert_equal({ owner: "test", group: "staff", mode: "755" }, dir&.last)
      assert_equal({ owner: "test", group: "staff", mode: "644", source: "templates/config.toml.erb" }, file&.last)
      content = ERB.new(File.read(File.join(ROOT, "cookbooks/herdr-core", file.last[:source]))).result
      assert_equal "# Per-terminal history budget in MiB.\nhistory_mb = 50.0\n", content
    end
  end

  def test_default_and_explicit_false_leave_config_unmanaged
    %w[linux darwin].product([nil, false]).each do |platform, flag|
      resources = HistoryRecipe.new(platform, flag).run.resources
      refute resources.any? { |_, path, _| path.start_with?("/home/test/.config/herdr-core") }
    end
  end

  # The dev-workstation role opts in by its default, and the engine sets every
  # parameter before it includes a role.
  def test_dev_workstation_opt_in_precedes_role
    load File.join(ROOT, "lib/fleet/slice.rb")
    load File.join(ROOT, "lib/fleet/converge.rb")
    slice = Fleet::Converge.legacy_slice(
      role_files: Fleet::Converge.load_roles(File.join(ROOT, "roles")), machine: "host-a", roles: ["dev-workstation"]
    )
    engine = EngineContext.new
    Fleet::Converge.apply(engine, slice)
    assert_equal true, engine.seen_by.fetch("dev-workstation").dig("herdr_core", "manage_history")
  end

  def test_herdr_render_preserves_other_keys
    path = File.join(ROOT, "cookbooks/herdr/templates/config.toml.erb")
    rendered = ERB.new(File.read(path)).result_with_hash(zsh_path: "/usr/bin/zsh")
    assert_match(/^\[advanced\]\n# Per-pane scrollback budget in bytes \(50 MiB\)\.\nscrollback_limit_bytes = 52428800$/, rendered)
  end
end
