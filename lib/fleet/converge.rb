# frozen_string_literal: true
#
# The converge engine (role split phase 4, plan section 5.1 C2): applies one
# machine's slice (lib/fleet/slice.rb) inside mitamae. Two callers hand it a
# slice: converge.rb, from the inventory file, and fleet_legacy_entry
# (cookbooks/functions), from the literals of a pve/*.rb shim.
#
#   Fleet::Converge.load_roles(dir)        -> the role.json hashes under dir
#   Fleet::Converge.legacy_slice(...)      -> a shim's arguments as a slice
#   Fleet::Converge.apply(context, slice)  -> node attributes, then the roles
#
# Order (plan section 2.4): every parameter is in the node before any role
# compiles, because cookbooks read node attributes at compile time; then the
# roles in the slice's (order, name) order, with the gate-report cookbook at
# 350. That is after elastic-agent (300) and before the roles that followed
# lxc_entry in the entry recipes (400 and up). gate-report reports the gates
# compiled before it, so a gate inside a role at 400 or later is not in the
# report, as before.
#
# Written in the Ruby subset CRuby and mitamae's mruby (1.14.0) share, and
# loaded with eval after slice.rb (mitamae has no require).
module ::Fleet
  module Converge
    GATE_REPORT_ORDER = 350
    LEGACY_FACTS = ["kind", "ip", "ct_id", "peers"].freeze

    def self.load_roles(dir)
      Dir.glob("#{dir}/*/role.json").sort.map { |f| JSON.parse(File.read(f)) }
    end

    # {"a.b" => 1, "a.c.d" => 2} -> {"a" => {"b" => 1, "c" => {"d" => 2}}}
    def self.attributes(params)
      out = {}
      params.each do |path, value|
        keys = path.split(".")
        last = keys.pop
        at = out
        keys.each { |k| at = (at[k] ||= {}) }
        at[last] = value
      end
      out
    end

    # [["role" | "cookbook", name], ...] in converge order.
    def self.sequence(slice)
      steps = slice["roles"].map { |r| [r["order"], r["name"], "role"] }
      steps << [GATE_REPORT_ORDER, "gate-report", "cookbook"]
      steps.sort.map { |s| [s[2], s[1]] }
    end

    # context is the recipe context mitamae evaluates recipes in, with
    # include_role and include_cookbook from cookbooks/functions. A value the
    # node already has wins (reverse_merge!), as in the entry recipes.
    def self.apply(context, slice)
      context.node.reverse_merge!(attributes(slice["params"]))
      sequence(slice).each do |type, name|
        type == "role" ? context.include_role(name) : context.include_cookbook(name)
      end
    end

    # The slice of a machine whose binding still sits in a pve/*.rb shim. The
    # arguments are turned into a one-machine inventory for
    # Fleet::Resolver.slice, so a shim gets the same defaults, precedence,
    # derived values, type checks and order as converge.rb.
    #
    #   roles      explicit role names
    #   params     {role => {param => value}}, for roles the machine holds
    #   facts      kind (default "lxc"), ip, ct_id, and peers, {role => {key:,
    #              ip:}}: the holder a derived ip_of:<role> value needs
    #   baselines  false: the machine gets no role by its kind
    #
    # A shim has no frame, so a role's needs are not checked here; home-monitor
    # checks them when it plans, and slice does on the converge.rb path.
    def self.legacy_slice(role_files:, machine:, roles:, params: {}, facts: {}, baselines: true)
      # Through JSON, so symbol keys become the strings role.json uses, also
      # inside a value such as a list of objects.
      args = JSON.parse(JSON.generate({ "roles" => roles, "params" => params, "facts" => facts }))
      given = args["facts"]
      unknown = given.keys - LEGACY_FACTS
      raise Resolver::Error, "#{machine}: unknown fact #{unknown.join(", ")}" unless unknown.empty?
      kind = given["kind"] || "lxc"

      idx = {}
      Resolver.role_index(role_files).each do |name, role|
        r = role.dup
        r.delete("needs")
        r.delete("baseline") unless baselines
        idx[name] = r
      end
      stray = args["params"].keys - args["roles"] - Resolver.baselines(idx, kind)
      raise Resolver::Error, "#{machine}: params for #{stray.join(", ")}, which it does not hold" unless stray.empty?

      machines = {}
      (given["peers"] || {}).each do |role, peer|
        m = (machines[peer["key"]] ||= { "managed" => true, "state" => "active", "ip" => peer["ip"], "roles" => [] })
        m["roles"] << { "role" => role }
      end
      entries = args["roles"].map { |n| { "role" => n, "params" => args["params"][n] } }
      (args["params"].keys - args["roles"]).each { |n| entries << { "role" => n, "params" => args["params"][n] } }
      machines[machine] = { "kind" => kind, "managed" => true, "state" => "active", "ip" => given["ip"],
                            "ct_id" => given["ct_id"], "roles" => entries }
      Resolver.slice(inventory: { "machines" => machines }, roles: idx, machine: machine)
    end
  end
end
