# frozen_string_literal: true
#
# Per-machine slice of the schema-3 inventory (role split phase 4, plan
# section 5.1 C2). Extends the phase 2 resolver (lib/fleet/resolver.rb):
#
#   Fleet::Resolver.slice(inventory: <body>, roles: <role.json hashes>, machine: <key>)
#     -> {"machine", "roles" => [{"name", "order"}], "params" => {node path => value},
#         "facts" => {"key", "ip", "ct_id", "peers" => {role => [{"key", "ip"}]}}}
#     -> nil for a planned machine (it gets no slice)
#
# Roles: the baselines of the machine's kind plus the roles its entry names,
# sorted by (order, name). Values, lowest first: role default < instance
# parameter < derived fact. Derived facts (param "derive": key, ip, ct_id,
# ip_of:<role>, format:<template>) cannot be set on an entry; "agent_tags" is
# a computed default ([kind, key] + observe.agent_tags of the co-held roles
# in (order, name) order) that an instance value replaces, and the co-held
# roles' observe.agent_inputs switch on <agent node>.enable_<input>_integration.
#
# Only the asked-for machine's entry is validated, so a fault in another
# entry cannot stop this machine's converge; other entries are read only for
# holder counts (cardinality, draining) and for the peers a derived fact
# names, and a consumer sees only the active holder of a role.
#
# Written in the Ruby subset CRuby and mitamae's mruby (1.14.0) share: no
# require and no Enumerable#sum, which that mruby lacks; converge.rb and the
# T4-6 parity test load it with eval (mitamae has no require).
module ::Fleet
  module Resolver
    class Error < StandardError; end

    SLICE_STATES = ["active", "draining"].freeze

    def self.value_type_ok?(type, v)
      if type == "string"
        v.is_a?(String)
      elsif type == "int"
        v.is_a?(Integer)
      elsif type == "bool"
        v == true || v == false
      elsif type == "string-list"
        v.is_a?(Array) && v.all? { |x| x.is_a?(String) }
      elsif type == "object-list"
        v.is_a?(Array) && v.all? { |x| x.is_a?(Hash) }
      else
        false
      end
    end

    def self.role_index(roles)
      idx = {}
      if roles.is_a?(Hash)
        roles.each { |n, r| idx[n] = r }
      else
        roles.each { |r| idx[r["name"]] = r }
      end
      idx
    end

    def self.baselines(idx, kind)
      out = []
      idx.keys.sort.each do |n|
        b = idx[n]["baseline"]
        out << n if b.is_a?(Hash) && b["kind"].is_a?(Array) && b["kind"].include?(kind)
      end
      out
    end

    # Names a machine holds, read leniently (another machine's entry is never
    # validated here): baselines of its kind plus the role names it lists.
    def self.held_names(idx, m)
      names = baselines(idx, m["kind"])
      list = m["roles"].is_a?(Array) ? m["roles"] : []
      list.each { |e| names << e["role"] if e.is_a?(Hash) && e["role"].is_a?(String) && !names.include?(e["role"]) }
      names
    end

    # [key, state] of every managed, non-planned holder of a role.
    def self.holders(body, idx, name)
      out = []
      body["machines"].keys.sort.each do |k|
        m = body["machines"][k]
        next unless m.is_a?(Hash) && m["managed"] == true && SLICE_STATES.include?(m["state"])
        out << [k, m["state"]] if held_names(idx, m).include?(name)
      end
      out
    end

    def self.format_template(t, key)
      t.gsub("<key>", key)
    end

    def self.slice(inventory:, roles:, machine:)
      body = inventory
      idx = role_index(roles)
      machines = body["machines"]
      raise Error, "inventory has no machines" unless machines.is_a?(Hash)
      m = machines[machine]
      raise Error, "#{machine}: no such machine in the inventory" unless m.is_a?(Hash)
      raise Error, "#{machine}: not managed" unless m["managed"] == true
      return nil if m["state"] == "planned"
      raise Error, "#{machine}: state #{m["state"].inspect} is not active, draining or planned" unless SLICE_STATES.include?(m["state"])
      kind = m["kind"]
      entries = m["roles"].nil? ? [] : m["roles"]
      raise Error, "#{machine}: roles must be a list" unless entries.is_a?(Array)

      given = {}
      entries.each do |e|
        raise Error, "#{machine}: a roles entry must be {role, params?}" unless e.is_a?(Hash) && e["role"].is_a?(String)
        raise Error, "#{machine}: role #{e["role"]} is listed twice" if given.key?(e["role"])
        ps = e["params"].nil? ? {} : e["params"]
        raise Error, "#{machine}: params of #{e["role"]} must be an object" unless ps.is_a?(Hash)
        given[e["role"]] = ps
      end
      names = baselines(idx, kind)
      given.keys.each { |n| names << n unless names.include?(n) }

      names.each do |n|
        r = idx[n]
        raise Error, "#{machine}: unknown role #{n}" unless r
        raise Error, "#{machine}: kind #{kind} is not in the platforms of #{n}" unless r["platforms"].include?(kind)
        decl = r["params"] || {}
        (given[n] || {}).each do |pn, v|
          pd = decl[pn]
          raise Error, "#{machine}: #{n} declares no parameter #{pn}" unless pd
          if pd["derive"] && pd["derive"] != "agent_tags"
            raise Error, "#{machine}: #{n}.#{pn} is derived (#{pd["derive"]}) and cannot be set on an entry"
          end
          raise Error, "#{machine}: #{n}.#{pn} must have type #{pd["type"]}" unless value_type_ok?(pd["type"], v)
        end
        decl.keys.sort.each do |pn|
          next unless decl[pn]["required"] == true
          raise Error, "#{machine}: #{n} requires parameter #{pn}" unless (given[n] || {}).key?(pn)
        end
        hs = holders(body, idx, n)
        active = hs.select { |h| h[1] == "active" }.size
        draining = hs.size - active
        if r["cardinality"] == "1" && (active > 1 || draining > 1)
          raise Error, "#{machine}: #{n} has cardinality 1 but #{active} active and #{draining} draining holders"
        end
        raise Error, "#{machine}: #{n} is movable: false and has a draining holder" if r["movable"] == false && draining > 0
        needs = r["needs"] || {}
        next if needs.empty? || kind != "lxc"
        frame = m["frame"]
        raise Error, "#{machine}: #{n} has needs but the entry has no frame" unless frame.is_a?(Hash)
        raise Error, "#{machine}: #{n} needs nesting" if needs["nesting"] == true && frame["nesting"] != true
        raise Error, "#{machine}: #{n} needs a privileged frame" if needs["privileged"] == true && frame["unprivileged"] != false
        (needs["mounts"] || []).each do |path|
          raise Error, "#{machine}: #{n} needs mount #{path}" unless (frame["mounts"] || []).include?(path)
        end
      end

      sorted = names.sort do |a, b|
        oa = idx[a]["order"]
        ob = idx[b]["order"]
        oa == ob ? a <=> b : oa <=> ob
      end

      params = {}
      peers = {}
      sorted.each do |n|
        decl = idx[n]["params"] || {}
        decl.keys.sort.each do |pn|
          pd = decl[pn]
          next if pd["derive"] && pd["derive"] != "agent_tags"
          inst = given[n] || {}
          if pd.key?("default")
            params[pd["node"]] = pd["default"]
          end
          if inst.key?(pn)
            params[pd["node"]] = inst[pn]
          end
        end
      end
      sorted.each do |n|
        decl = idx[n]["params"] || {}
        decl.keys.sort.each do |pn|
          pd = decl[pn]
          d = pd["derive"]
          next unless d
          if d == "key"
            params[pd["node"]] = machine
          elsif d == "ip"
            raise Error, "#{machine}: #{n}.#{pn} derives the ip, which the entry lacks" if m["ip"].nil?
            params[pd["node"]] = m["ip"]
          elsif d == "ct_id"
            raise Error, "#{machine}: #{n}.#{pn} derives the ct_id, which the entry lacks" if m["ct_id"].nil?
            params[pd["node"]] = m["ct_id"]
          elsif d.start_with?("ip_of:")
            target = d.sub("ip_of:", "")
            act = holders(body, idx, target).select { |h| h[1] == "active" }
            raise Error, "#{machine}: #{n}.#{pn} needs one active holder of #{target}, found #{act.size}" unless act.size == 1
            peer = act[0][0]
            ip = machines[peer]["ip"]
            raise Error, "#{machine}: #{n}.#{pn}: the #{target} holder #{peer} has no ip" if ip.nil?
            peers[target] = [{ "key" => peer, "ip" => ip }]
            params[pd["node"]] = ip
          elsif d.start_with?("format:")
            params[pd["node"]] = format_template(d.sub("format:", ""), machine)
          elsif d == "agent_tags"
            next if (given[n] || {}).key?(pn)
            tags = [kind, machine]
            sorted.each do |o|
              ob = idx[o]["observe"] || {}
              (ob["agent_tags"] || []).each { |t| tags << t }
            end
            params[pd["node"]] = tags
            prefix = pd["node"].split(".")[0..-2].join(".")
            sorted.each do |o|
              ob = idx[o]["observe"] || {}
              (ob["agent_inputs"] || []).each { |i| params["#{prefix}.enable_#{i}_integration"] = true }
            end
          end
        end
        # An instance value of agent_tags replaces the computed tags; the
        # inputs still come from the co-held roles.
        decl.keys.sort.each do |pn|
          pd = decl[pn]
          next unless pd["derive"] == "agent_tags" && (given[n] || {}).key?(pn)
          prefix = pd["node"].split(".")[0..-2].join(".")
          sorted.each do |o|
            ob = idx[o]["observe"] || {}
            (ob["agent_inputs"] || []).each { |i| params["#{prefix}.enable_#{i}_integration"] = true }
          end
        end
      end

      out_params = {}
      params.keys.sort.each { |k| out_params[k] = params[k] }
      out_peers = {}
      peers.keys.sort.each { |k| out_peers[k] = peers[k] }
      {
        "machine" => machine,
        "roles" => sorted.map { |n| { "name" => n, "order" => idx[n]["order"] } },
        "params" => out_params,
        "facts" => { "key" => machine, "ip" => m["ip"], "ct_id" => m["ct_id"], "peers" => out_peers },
      }
    end

    # Compact JSON with sorted keys: the byte form the CRuby/mruby parity
    # test (T4-6) compares. Strings go through JSON.generate of a one-element
    # array, which both runtimes support.
    def self.canonical_json(v)
      if v.is_a?(Hash)
        "{" + v.keys.sort.map { |k| canonical_json(k.to_s) + ":" + canonical_json(v[k]) }.join(",") + "}"
      elsif v.is_a?(Array)
        "[" + v.map { |x| canonical_json(x) }.join(",") + "]"
      elsif v.is_a?(String)
        s = JSON.generate([v])
        s[1, s.size - 2]
      elsif v.nil?
        "null"
      else
        v.to_s
      end
    end
  end
end
