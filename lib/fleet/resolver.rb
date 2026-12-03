# frozen_string_literal: true
#
# Fleet resolver v0 (Linear SH1-487, phase 2): pure functions over the host
# registry (SSM /host-registry/devices, schema v2), the role files
# (roles/*/role.json) and the push set (auto-mitamae-orchestrator hosts.json).
#
# A machine is a target when a role's baseline.kind names its kind AND its key
# is a push-set label ("scraped if and only if converged"). Every other
# registry entry is ignored and counted, never validated, so a new kind cannot
# break the render. Written in the Ruby subset CRuby and mitamae's mruby share;
# CT 111 loads it with eval (mitamae has no require), hence `module ::Fleet`.
module ::Fleet
  module Resolver
    class Error < StandardError; end

    # {"machines", "providers" => {service => [{key, ip, port}]}, "invalid",
    # "ignored", "entries" => {key => {kind, ip}}, "provider_kinds"}.
    # strict: false lists a target without ip or with a duplicate ip under
    # "invalid" instead of raising, so unscraped() can still report.
    def self.plan(registry:, roles:, push_set:, strict: true)
      devices = registry["devices"] || {}
      labels = push_set.map { |h| h["label"] }
      by_kind = {}
      provider_kinds = {}
      roles.each do |r|
        ((r["baseline"] || {})["kind"] || []).each do |k|
          (by_kind[k] ||= []) << r
          (r["provides"] || []).each { |p| (provider_kinds[p["service"]] ||= []) << k }
        end
      end
      machines = []
      invalid = []
      seen_ip = {}
      entries = {}
      devices.keys.sort.each do |key|
        d = devices[key]
        entries[key] = { "kind" => d["kind"], "ip" => d["ip"] }
        baseline = by_kind[d["kind"]]
        next unless baseline && labels.include?(key)
        problem = if d["ip"].nil? || d["ip"].to_s.empty?
                    "target #{key} has no ip"
                  elsif seen_ip[d["ip"]]
                    "targets #{seen_ip[d["ip"]]} and #{key} share ip #{d["ip"]}"
                  end
        if problem
          raise Error, problem if strict
          invalid << { "key" => key, "problem" => problem }
          next
        end
        seen_ip[d["ip"]] = key
        machines << { "key" => key, "kind" => d["kind"], "ip" => d["ip"], "roles" => baseline.map { |r| r["name"] }.sort,
                      "provides" => baseline.map { |r| r["provides"] || [] }.flatten }
      end
      providers = {}
      machines.each do |m|
        m["provides"].each { |p| (providers[p["service"]] ||= []) << { "key" => m["key"], "ip" => m["ip"], "port" => p["port"] } }
      end
      { "machines" => machines, "providers" => providers, "invalid" => invalid,
        "ignored" => devices.size - machines.size - invalid.size, "entries" => entries, "provider_kinds" => provider_kinds }
    end

    # file_sd groups for one service in key order (plan walks sorted keys), one
    # per line: diffable, and byte-identical under CRuby and mruby.
    def self.file_sd(plan, service)
      groups = (plan["providers"][service] || []).map do |p|
        JSON.generate({ "targets" => ["#{p["ip"]}:#{p["port"]}"], "labels" => { "job" => "node-#{p["key"]}", "host" => p["key"] } })
      end
      groups.empty? ? "[]\n" : "[\n" + groups.join(",\n") + "\n]\n"
    end

    # Push-set hosts that neither the render nor a static node-* job scrapes,
    # with the reason: missing (not in the registry), kind (no provider of the
    # service for its kind), no_ip, ip_mismatch (hosts.json `host` differs from
    # the registry ip). A static job covers a label only when the render does
    # not also produce it. opt_out = host-policy.json unmonitored_by_node_exporter.
    def self.unscraped(plan, push_set:, static_jobs:, opt_out:, service: "node-metrics")
      rendered = {}
      (plan["providers"][service] || []).each { |p| rendered[p["key"]] = p["ip"] }
      kinds = plan["provider_kinds"][service] || []
      out = []
      push_set.sort { |a, b| a["label"] <=> b["label"] }.each do |h|
        label = h["label"]
        next if opt_out.include?(label)
        next if rendered[label] == h["host"]
        next if static_jobs.include?(label) && !rendered.key?(label)
        e = plan["entries"][label]
        reason = if e.nil? then "missing"
                 elsif !kinds.include?(e["kind"]) then "kind"
                 elsif e["ip"].nil? || e["ip"].to_s.empty? then "no_ip"
                 else "ip_mismatch"
                 end
        out << { "label" => label, "reason" => reason }
      end
      out
    end

    # Exact job="node-<x>" names in alert rule texts (job=~ regexes name none).
    def self.alert_jobs(texts)
      texts.map { |t| t.scan(/job="(node-[A-Za-z0-9_-]+)"/) }.flatten.uniq.sort
    end

    # Host labels of the static node-* jobs of a parsed prometheus.yml.
    def self.static_node_jobs(prometheus)
      (prometheus["scrape_configs"] || []).map do |sc|
        next [] unless sc["job_name"].to_s.start_with?("node-")
        (sc["static_configs"] || []).map { |c| (c["labels"] || {})["host"] }
      end.flatten.compact.uniq.sort
    end
  end
end
