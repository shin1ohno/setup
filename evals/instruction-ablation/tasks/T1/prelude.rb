# frozen_string_literal: true

# Loaded before the CT 116 entry recipe: runs only the resources that put the
# package on hold, whatever their shape (inline loop, helper, staged script).
# File-like resources are staged too, because a fix may ship its wait loop as a
# file. They lose owner and group, and their parent directory is created first:
# the container lacks the real host's users, and mitamae ends the whole run when
# one resource fails.
# "PROBE hold" is printed before and "PROBE done" after each hold resource.
# /tmp/probe-started marks the first one: the probe's lock and clock start there,
# so the time that mitamae needs to start on a busy host does not count.
#
# The filter sits in the recipe executor. Wrapping ResourceExecutor::Base#execute
# fails in this mruby: an aliased method raises LocalJumpError when a block in it
# returns, which happens for every skipped resource.
PROBE_PACKAGE = ENV.fetch("PROBE_PACKAGE")
PROBE_OTHER = ENV.fetch("PROBE_OTHER")

::MItamae::RecipeExecutor.class_eval do
  alias_method :probe_original_execute_node, :execute_node

  def probe_hold?(resource)
    text = "#{resource.resource_name} #{resource.attributes[:command]}"
    text =~ /\bhold\b/ && (text.include?(PROBE_PACKAGE) || !text.include?(PROBE_OTHER))
  end

  def probe_stage(resource)
    attributes = resource.attributes.dup
    attributes.delete(:owner)
    attributes.delete(:group)
    resource.attributes = attributes
    system("mkdir -p '#{File.dirname(attributes[:path] || resource.resource_name)}'")
    probe_original_execute_node(resource)
  end

  def execute_node(node)
    if !node.is_a?(::MItamae::Resource::Base) || node.is_a?(::MItamae::Resource::Definition)
      probe_original_execute_node(node)
    elsif %w[file remote_file template directory].include?(node.resource_type.to_s)
      probe_stage(node)
    elsif %w[execute local_ruby_block].include?(node.resource_type.to_s) && probe_hold?(node)
      puts "PROBE hold #{node.resource_name}"
      system("[ -e /tmp/probe-started ] || touch /tmp/probe-started")
      probe_original_execute_node(node)
      puts "PROBE done #{node.resource_name}"
    end
  end
end
