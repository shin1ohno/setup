# frozen_string_literal: true
#
# A stand-in of the mitamae recipe DSL that default.rb uses, for the suites that evaluate the recipe without
# mitamae (test-ledger-root.rb, test-unified-ledger.rb): each resource is recorded as [kind, name, attributes] in
# declaration order, nothing runs, and the host is a Linux host converged as its own user (id -u is 1000).
#
#   recipe = StandIn.render("<cookbook>/default.rb", home, label: nil, hostname: "pro-dev")
#   recipe.rows   # [["execute", "<name>", {"command" => ..., "only_if" => ..., ...}], ...]
#   MItamae.logger.lines   # [[:info | :warn | :error, text], ...] of the last render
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

module StandIn
  def self.render(recipe, home, label:, hostname:)
    MItamae.logger.lines.clear
    node = { profile: { label: label, hostname: hostname },
             setup: { user: "fixture-user", group: "fixture-group", home: home, root: File.join(home, "setup-root") } }
    Recipe.new(node).tap { |r| r.evaluate(recipe) }
  end
end
