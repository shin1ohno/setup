# frozen_string_literal: true
#
# The pin (role split phase 4, plan section 1.2): which version of the SSM
# inventory a setup commit activates. Two files, written only by bin/fleet-pin:
#
#   fleet/pin.json           the version, the SHA-256 and length of its body, and
#                            the home-monitor commit and input digests it was
#                            rendered from
#   fleet/pinned-roles.json  a summary that the body alone determines: machines
#                            per kind, and per role named on an entry its holders
#                            and their parameters with value types. It holds no
#                            machine key, address or hostname, and no baselines
#
# The summary lets a check without AWS compare every pull request's role files
# with the pinned assignment. This file holds the rules as pure functions, each
# returning a list of problems (empty: passes); bin/fleet-pin does the reads,
# the prompt and the writes. CRuby only. Needs inventory.rb and slice.rb.
require "json"

module ::Fleet
  module Pin
    class Error < StandardError; end

    PIN_FILE = "fleet/pin.json"
    ROLES_FILE = "fleet/pinned-roles.json"
    # Boundary 9 of the self-heal-resolve skill: paths an autonomous pull
    # request may not change (bin/fleet-pin guard-branch).
    GUARDED = [PIN_FILE, ROLES_FILE, "roles/*/role.json", "roles/catalog.json"].freeze
    # Roles that may become movable before phase 7 of the role split (owner
    # decision 2026-12-20). No other role reaches mac-block-tracker by address
    # or name, which is why the others wait. Remove the name once the role is
    # movable on main and its move is done: the exception has no use after that.
    MOVABLE_EARLY = %w[mac-block-tracker].freeze

    PIN_KEYS = %w[format pin_schema inventory home_monitor_commit inputs pinned_roles_sha256].freeze
    INVENTORY_KEYS = %w[parameter version schema sha256 bytes].freeze
    INPUT_KEYS = %w[devices_json_sha256 role_catalog_sha256 renderer_sha256].freeze
    INPUT_FILES = { "devices_json_sha256" => "contracts/devices.json", "role_catalog_sha256" => "contracts/role-catalog.json",
                    "renderer_sha256" => "inventory-body.tf" }.freeze
    # What a version determines: none of it changes without inventory.version.
    VERSIONED = (%w[inventory.sha256 inventory.bytes inventory.schema home_monitor_commit pinned_roles_sha256] + INPUT_KEYS.map { |k| "inputs.#{k}" }).freeze
    SUMMARY_KEYS = %w[format inventory_sha256 machines_by_kind roles].freeze
    # "empty-list": every holder's value is [], which both list types accept.
    VALUE_TYPES = %w[string string-list bool int object-list empty-list].freeze

    LIVE = %w[active draining].freeze
    RINGS = %w[canary early default].freeze
    NEVER_MANAGED = %w[ios-client app-client appliance ec2-tailscale].freeze
    PUSH_KINDS = %w[lxc pve-host].freeze
    SEAT_ROLE = "dev-workstation"

    # ---- computed from the body ----

    def self.value_type(v)
      case v
      when true, false then "bool"
      when Integer then "int"
      when String then "string"
      when Array
        if v.empty? then "empty-list"
        elsif v.all? { |x| x.is_a?(String) } then "string-list"
        elsif v.all? { |x| x.is_a?(Hash) } then "object-list"
        end
      end
    end

    def self.live?(m)
      m["managed"] == true && LIVE.include?(m["state"])
    end

    # The summary of a decoded inventory. Role files play no part, so the same
    # body always gives the same bytes.
    def self.summary(decoded)
      by_kind = {}
      roles = {}
      decoded["body"]["machines"].each do |key, m|
        next unless live?(m)
        kind = (by_kind[m["kind"]] ||= { "active" => 0, "draining" => 0 })
        kind[m["state"]] += 1
        (m["roles"] || []).each do |e|
          named = ((roles[e["role"]] ||= {})[m["kind"]] ||= { "active" => 0, "draining" => 0, "params" => {} })
          named[m["state"]] += 1
          (e["params"] || {}).each do |name, value|
            type = value_type(value) or raise Error, "#{key}: #{e["role"]}.#{name} has a value of no known type"
            param = (named["params"][name] ||= { "holders" => 0, "type" => type })
            param["holders"] += 1
            param["type"] = type if param["type"] == "empty-list" && type.end_with?("-list")
            next if param["type"] == type || (type == "empty-list" && param["type"].end_with?("-list"))
            raise Error, "#{e["role"]}.#{name} has type #{param["type"]} on one holder and #{type} on #{key}"
          end
        end
      end
      { "format" => "fleet-pinned-roles", "inventory_sha256" => decoded["sha256"], "machines_by_kind" => by_kind, "roles" => roles }
    end

    def self.sorted(obj)
      obj.is_a?(Hash) ? obj.keys.sort.to_h { |k| [k, sorted(obj[k])] } : obj
    end

    def self.summary_bytes(summary)
      JSON.pretty_generate(sorted(summary), indent: " ") + "\n"
    end

    def self.build(version:, decoded:, commit:, roles_bytes:)
      source = decoded["body"]["source"]
      { "format" => "fleet-pin", "pin_schema" => 1,
        "inventory" => { "parameter" => Inventory::PARAMETER, "version" => version, "schema" => decoded["body"]["schema"],
                         "sha256" => decoded["sha256"], "bytes" => decoded["bytes"].bytesize },
        "home_monitor_commit" => commit,
        "inputs" => INPUT_KEYS.to_h { |k| [k, source[k]] },
        "pinned_roles_sha256" => Inventory.sha256(roles_bytes) }
    end

    # One key per line, in the order of PIN_KEYS.
    def self.pin_bytes(pin)
      ordered = PIN_KEYS.to_h { |k| [k, pin[k]] }
      ordered["inventory"] = INVENTORY_KEYS.to_h { |k| [k, pin["inventory"][k]] }
      ordered["inputs"] = INPUT_KEYS.to_h { |k| [k, pin["inputs"][k]] }
      JSON.pretty_generate(ordered) + "\n"
    end

    # ---- the two files on their own ----

    def self.hex?(v, length)
      v.is_a?(String) && v.match?(/\A[0-9a-f]{#{length}}\z/)
    end

    def self.closed(where, obj, keys)
      return ["#{where} is not an object"] unless obj.is_a?(Hash)
      (obj.keys - keys).map { |k| "#{where} has an unknown key #{k}" } + (keys - obj.keys).map { |k| "#{where} lacks the key #{k}" }
    end

    def self.pin_problems(pin)
      out = closed(PIN_FILE, pin, PIN_KEYS)
      return out unless out.empty?
      out = closed("#{PIN_FILE} inventory", pin["inventory"], INVENTORY_KEYS) + closed("#{PIN_FILE} inputs", pin["inputs"], INPUT_KEYS)
      return out unless out.empty?
      inv = pin["inventory"]
      out << "#{PIN_FILE} format is not fleet-pin" unless pin["format"] == "fleet-pin"
      out << "#{PIN_FILE} pin_schema is not 1" unless pin["pin_schema"] == 1
      out << "#{PIN_FILE} inventory.parameter is not #{Inventory::PARAMETER}" unless inv["parameter"] == Inventory::PARAMETER
      out << "#{PIN_FILE} inventory.version is not an integer of 1 or more" unless inv["version"].is_a?(Integer) && inv["version"] >= 1
      out << "#{PIN_FILE} inventory.bytes is not a positive integer" unless inv["bytes"].is_a?(Integer) && inv["bytes"] >= 1
      unless Inventory::ACCEPTED_SCHEMAS.include?(inv["schema"])
        out << "#{PIN_FILE} inventory.schema #{inv["schema"].inspect} is not in ACCEPTED_SCHEMAS #{Inventory::ACCEPTED_SCHEMAS.inspect}"
      end
      out << "#{PIN_FILE} inventory.sha256 is not 64 hex digits" unless hex?(inv["sha256"], 64)
      out << "#{PIN_FILE} home_monitor_commit is not 40 hex digits" unless hex?(pin["home_monitor_commit"], 40)
      INPUT_KEYS.each { |k| out << "#{PIN_FILE} inputs.#{k} is not 64 hex digits" unless hex?(pin["inputs"][k], 64) }
      out << "#{PIN_FILE} pinned_roles_sha256 is not 64 hex digits" unless hex?(pin["pinned_roles_sha256"], 64)
      out
    end

    def self.count?(v)
      v.is_a?(Integer) && v >= 0
    end

    def self.summary_problems(summary)
      out = closed(ROLES_FILE, summary, SUMMARY_KEYS)
      return out unless out.empty?
      out << "#{ROLES_FILE} format is not fleet-pinned-roles" unless summary["format"] == "fleet-pinned-roles"
      out << "#{ROLES_FILE} inventory_sha256 is not 64 hex digits" unless hex?(summary["inventory_sha256"], 64)
      kinds = summary["machines_by_kind"]
      return out << "#{ROLES_FILE} machines_by_kind is not an object" unless kinds.is_a?(Hash)
      return out << "#{ROLES_FILE} roles is not an object" unless summary["roles"].is_a?(Hash)
      kinds.each do |kind, c|
        bad = closed("#{ROLES_FILE} machines_by_kind.#{kind}", c, LIVE)
        bad << "#{ROLES_FILE} machines_by_kind.#{kind} does not count machines" if bad.empty? && !(c.values.all? { |n| count?(n) } && c.values.sum.positive?)
        out.concat(bad)
      end
      return out unless out.empty?
      summary["roles"].each do |role, named|
        next out << "#{ROLES_FILE} roles.#{role} is not an object of kinds" unless named.is_a?(Hash) && !named.empty?
        named.each do |kind, c|
          where = "#{ROLES_FILE} roles.#{role}.#{kind}"
          bad = closed(where, c, LIVE + ["params"])
          next out.concat(bad) unless bad.empty?
          unless LIVE.all? { |s| count?(c[s]) && c[s] <= kinds.fetch(kind, {}).fetch(s, 0) } && c["active"] + c["draining"] > 0
            next out << "#{where} counts holders that machines_by_kind does not have"
          end
          next out << "#{where}.params is not an object" unless c["params"].is_a?(Hash)
          c["params"].each do |name, p|
            bad = closed("#{where}.params.#{name}", p, %w[holders type])
            next out.concat(bad) unless bad.empty?
            out << "#{where}.params.#{name} has an unknown type" unless VALUE_TYPES.include?(p["type"])
            out << "#{where}.params.#{name} has a holder count outside the role's" unless count?(p["holders"]) && p["holders"].between?(1, c["active"] + c["draining"])
          end
        end
      end
      out
    end

    # Both files as read from disk: [pin, summary, problems]. Any other byte
    # form than bin/fleet-pin's is refused, so that no two JSON readers can see
    # different values (a key written twice).
    def self.parse(pin_text, roles_text)
      pin = JSON.parse(pin_text)
      summary = JSON.parse(roles_text)
      out = pin_problems(pin) + summary_problems(summary)
      return [pin, summary, out] unless out.empty?
      out << "#{PIN_FILE} is not in the form bin/fleet-pin writes" unless pin_bytes(pin) == pin_text
      out << "#{ROLES_FILE} is not in the form bin/fleet-pin writes" unless summary_bytes(summary) == roles_text
      out << "#{ROLES_FILE} inventory_sha256 differs from the pin's inventory.sha256" unless summary["inventory_sha256"] == pin["inventory"]["sha256"]
      out << "#{PIN_FILE} pinned_roles_sha256 is not the SHA-256 of #{ROLES_FILE}" unless pin["pinned_roles_sha256"] == Inventory.sha256(roles_text)
      [pin, summary, out]
    rescue JSON::ParserError => e
      [nil, nil, ["#{PIN_FILE} or #{ROLES_FILE} is not JSON: #{e.message.lines.first.to_s.strip}"]]
    end

    # ---- the summary against the role files ----

    def self.accepts?(declared, recorded)
      recorded == "empty-list" ? declared.to_s.end_with?("-list") : declared == recorded
    end

    # The rules of Fleet::Resolver.slice that the summary can decide. The holders
    # of a baseline role of kind k are all machines of kind k; baselines come
    # from the role files, so a changed baseline is checked like any other.
    def self.role_problems(summary, roles)
      idx = Resolver.role_index(roles)
      out = []
      machines = summary["machines_by_kind"]
      baseline = ->(name) { ((idx[name] || {})["baseline"] || {})["kind"] || [] }
      (summary["roles"].keys | idx.keys.reject { |n| baseline.call(n).empty? }).sort.each do |name|
        role = idx[name]
        next out << "pinned role #{name} has no roles/#{name}/role.json" unless role
        named = summary["roles"][name] || {}
        totals = { "active" => 0, "draining" => 0 }
        (named.keys | (baseline.call(name) & machines.keys)).sort.each do |kind|
          mine = named[kind] || { "active" => 0, "draining" => 0, "params" => {} }
          held = baseline.call(name).include?(kind) ? machines[kind] : mine
          holders = held["active"] + held["draining"]
          LIVE.each { |s| totals[s] += held[s] }
          out << "role #{name}: kind #{kind} has #{holders} pinned holder(s) but is not in its platforms" unless role["platforms"].include?(kind)
          declared = role["params"] || {}
          mine["params"].each do |pn, p|
            pd = declared[pn]
            next out << "role #{name}: parameter #{pn} is pinned on #{p["holders"]} holder(s) of kind #{kind} but not declared" unless pd
            out << "role #{name}: parameter #{pn} is derived but pinned on an entry" if pd["derive"] && pd["derive"] != "agent_tags"
            out << "role #{name}: parameter #{pn} is declared #{pd["type"]} but pinned as #{p["type"]}" unless accepts?(pd["type"], p["type"])
          end
          declared.select { |_, pd| pd["required"] == true }.each_key do |pn|
            carried = (mine["params"][pn] || {})["holders"].to_i
            out << "role #{name}: parameter #{pn} is required but #{carried} of #{holders} pinned holder(s) of kind #{kind} carry it" unless carried == holders
          end
        end
        if role["cardinality"] == "1" && totals.values.any? { |n| n > 1 }
          out << "role #{name} has cardinality 1 but #{totals["active"]} active and #{totals["draining"]} draining pinned holders"
        end
        out << "role #{name} is movable: false and has a draining pinned holder" if role["movable"] == false && totals["draining"] > 0
      end
      out
    end

    # ---- a pin change against the pin before it ----

    # old and new: {"pin" => hash, "roles_text" => bytes of fleet/pinned-roles.json}.
    def self.change_problems(old, new)
      was = old["pin"]
      now = new["pin"]
      digest = was["inventory"]["sha256"] != now["inventory"]["sha256"]
      version = was["inventory"]["version"] != now["inventory"]["version"]
      out = []
      out << "#{ROLES_FILE} changes but inventory.sha256 does not" if old["roles_text"] != new["roles_text"] && !digest
      if version
        out << "inventory.version changes but inventory.sha256 does not" unless digest
        out << "inventory.version changes but home_monitor_commit does not" if was["home_monitor_commit"] == now["home_monitor_commit"]
        out << "inventory.version changes but no inputs digest does" if was["inputs"] == now["inputs"]
      else
        changed = VERSIONED.reject { |f| was.dig(*f.split(".")) == now.dig(*f.split(".")) }
        out.concat(changed.map { |f| "#{f} changes but inventory.version does not" })
      end
      out
    end

    # old_roles: the base's role files of the roles its pin names. An immovable
    # one stays immovable and gets no baseline (note B5): either change would let
    # its holders change past holder_problems, which asks the role files of the
    # new tree. Phase 7 of the role split, which makes these roles movable, has to
    # lift this rule; MOVABLE_EARLY lifts its first half for the roles it names.
    def self.role_change_problems(old_roles, new_roles)
      was = Resolver.role_index(old_roles)
      now = Resolver.role_index(new_roles)
      fixed = was.keys.sort.select { |n| now[n] && was[n]["movable"] == false }
      (fixed - MOVABLE_EARLY).reject { |n| now[n]["movable"] == false }.map { |n| "role #{n} is pinned as movable: false and becomes movable" } +
        fixed.select { |n| now[n]["baseline"] && now[n]["baseline"] != was[n]["baseline"] }.map { |n| "role #{n} is pinned as movable: false and gains a baseline" }
    end

    def self.accepted_schemas(inventory_rb)
      list = inventory_rb[/^\s*ACCEPTED_SCHEMAS = \[([\d, ]*)\]/, 1] or raise Error, "cannot read ACCEPTED_SCHEMAS"
      list.split(",").map(&:to_i)
    end

    # Setup must accept a new schema, on every machine, before a pin names it.
    def self.schema_change_problems(old_pin, new_pin, old_accepted)
      return [] if old_accepted == Inventory::ACCEPTED_SCHEMAS || old_pin["inventory"]["schema"] == new_pin["inventory"]["schema"]
      ["ACCEPTED_SCHEMAS and inventory.schema change together; accept the schema in an earlier pull request"]
    end

    # ---- rules that need the body ----

    # The assignment rules of plan section 1.1 over the whole inventory, with
    # the given role files: every managed machine must resolve.
    def self.plan_problems(body, roles)
      idx = Resolver.role_index(roles)
      # A planned machine gets no slice, but its entry follows the same rules,
      # apart from the holder counts it does not take part in.
      uncounted = idx.transform_values { |r| r.merge("cardinality" => "n", "movable" => true) }
      out = []
      owners = {}
      body["machines"].each do |key, m|
        unless m["managed"] == true
          bound = %w[state ring converge hostnames roles] & m.keys
          out << "#{key}: not managed, but carries #{bound.join(", ")}" unless bound.empty?
          next
        end
        out << "#{key}: kind #{m["kind"]} is never managed" if NEVER_MANAGED.include?(m["kind"])
        out << "#{key}: provides is only for machines that are not managed" if m.key?("provides")
        out << "#{key}: unknown state" unless (LIVE + ["planned"]).include?(m["state"])
        out << "#{key}: unknown ring" unless RINGS.include?(m["ring"])
        out.concat(converge_problems(key, m))
        names = m["hostnames"]
        if names.is_a?(Array) && !names.empty? && names.all? { |h| h.is_a?(String) && !h.empty? && h == h.downcase }
          names.each { |h| (owners[h] ||= []) << key }
        else
          out << "#{key}: hostnames must be a non-empty list of lower-case names"
        end
        begin
          if m["state"] == "planned"
            active = body.merge("machines" => body["machines"].merge(key => m.merge("state" => "active")))
            Resolver.slice(inventory: active, roles: uncounted, machine: key)
          else
            Resolver.slice(inventory: body, roles: roles, machine: key)
          end
        rescue Resolver::Error => e
          out << e.message
        end
      end
      # Names no hostname: CI logs and pull requests are public.
      owners.each_value { |keys| out << "#{keys.join(" and ")} have the same hostname" if keys.size > 1 }
      ready = Inventory.canaries(body).select { |k| body["machines"][k]["state"] == "active" }
      out << "no active push machine has ring canary" if ready.empty?
      out
    end

    def self.converge_problems(key, m)
      c = m["converge"]
      return [] if c == { "mode" => "manual" }
      return ["#{key}: converge must be {mode: push, user} or {mode: manual}"] unless c.is_a?(Hash) && c["mode"] == "push" && c["user"].is_a?(String) && c.size == 2
      return [] if PUSH_KINDS.include?(m["kind"]) && !m["ip"].to_s.empty?
      ["#{key}: converge mode push needs kind #{PUSH_KINDS.join(" or ")} and an ip"]
    end

    def self.holder_keys(body, idx, role)
      Resolver.holders(body, idx, role).map(&:first)
    end

    # A movable: false role keeps its holders: other roles still reach them by
    # address or name until phase 7. One exception (owner decision 2026-12-22): a
    # cardinality "n" role that no machine held may get its first holder, one
    # machine, because nothing can reach a holder that did not exist. A
    # cardinality "1" role may not: others look up its one holder.
    def self.holder_problems(old_body, new_body, roles)
      idx = Resolver.role_index(roles)
      idx.keys.sort.select { |n| idx[n]["movable"] == false }.filter_map do |n|
        was = holder_keys(old_body, idx, n)
        now = holder_keys(new_body, idx, n)
        next if was.empty? && now.size == 1 && idx[n]["cardinality"] == "n"
        "role #{n} is movable: false but its holders change (+#{(now - was).join(",")} -#{(was - now).join(",")})" unless was == now
      end
    end

    # The canary is the operator's seat: losing its role locks the operator out
    # of the machine that repairs the fleet.
    def self.seat_problems(old_body, new_body, roles)
      idx = Resolver.role_index(roles)
      lost = holder_keys(old_body, idx, SEAT_ROLE) - holder_keys(new_body, idx, SEAT_ROLE)
      lost.select { |k| old_body["machines"][k]["ring"] == "canary" }.map { |k| "canary #{k} loses #{SEAT_ROLE} (--allow-seat-change accepts this)" }
    end

    # A pin against the body it names.
    def self.body_problems(pin, roles_text, decoded)
      out = []
      begin
        Inventory.verify_pin(decoded, pin)
      rescue Inventory::Error => e
        out << e.message
      end
      source = decoded["body"]["source"] || {}
      INPUT_KEYS.each { |k| out << "inputs.#{k} differs from the body's source" unless pin["inputs"][k] == source[k] }
      out << "#{ROLES_FILE} differs from its recomputation from the body" unless summary_bytes(summary(decoded)) == roles_text
      out
    end

    # The key of the machine whose `hostname -s` is given.
    def self.machine_of(body, hostname)
      keys = body["machines"].select { |_, m| m["managed"] == true && Array(m["hostnames"]).include?(hostname.downcase) }.keys
      keys.size == 1 ? keys.first : nil
    end
  end
end
