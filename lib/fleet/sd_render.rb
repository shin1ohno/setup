# frozen_string_literal: true
#
# CT 111 render of the node-metrics file_sd file (Linear SH1-487, phase 2), from
# the pinned inventory (role split phase 5): its push set is what is scraped, so
# the targets change only with a new pin.
# Prometheus v2.55.1 drops every target of a file_sd job when the file is
# missing or an empty list, and keeps old targets only in process memory on a
# read error, which each --force-recreate of the stack discards. So a failed
# fetch, a resolver error or a body that fails validation keeps the file
# byte-identical, and every outcome is reported through node_exporter's
# textfile collector. Same Ruby subset as resolver.rb (no File.write in mruby).
module ::Fleet
  module SdRender
    RESULTS = %w[ok fetch_failed resolver_error validation_failed].freeze
    # One host decommissioned may drop one target; more needs the operator's
    # allow-shrink file.
    MAX_SHRINK = 1

    # The setup-side inputs; explicit paths so tests can use synthetic trees.
    def self.inputs(roles_dir:, alerts_dir:, prometheus_yml:, policy:)
      { roles: Dir.glob("#{roles_dir}/*/role.json").sort.map { |f| JSON.parse(File.read(f)) },
        alert_jobs: Resolver.alert_jobs(Dir.glob("#{alerts_dir}/*.yml").sort.map { |f| File.read(f) }),
        static_jobs: Resolver.static_node_jobs(YAML.load(File.read(prometheus_yml))),
        opt_out: (JSON.parse(File.read(policy))["unmonitored_by_node_exporter"] || {}).keys }
    end

    # The resolver's registry and push set, from an inventory body. A machine
    # without an ip gets host "": nil would equal the address of a target that
    # was not rendered, and Resolver.unscraped would take it for scraped.
    def self.from_inventory(inventory)
      machines = inventory["machines"]
      [{ "devices" => machines }, Inventory.push_set(inventory).map { |k| { "label" => k, "host" => machines[k]["ip"].to_s } }]
    end

    # fetch returns the text of a verified inventory body.
    # [:write, body, meta] or [:keep, reason, meta]; never raises.
    def self.render(fetch:, roles:, current:, alert_jobs:, allow_shrink: false, static_jobs: [], opt_out: [])
      meta = {}
      begin
        inventory = JSON.parse(fetch.call)
        raise "inventory has no machines object" unless inventory.is_a?(Hash) && inventory["machines"].is_a?(Hash)
      rescue Exception => e
        return [:keep, "fetch_failed", meta.merge("error" => "#{e.class}: #{e.message}")]
      end
      begin
        registry, push_set = from_inventory(inventory)
        loose = Resolver.plan(registry: registry, roles: roles, push_set: push_set, strict: false)
        meta["ignored"] = loose["ignored"]
        meta["unscraped"] = Resolver.unscraped(loose, push_set: push_set, static_jobs: static_jobs, opt_out: opt_out)
        body = Resolver.file_sd(Resolver.plan(registry: registry, roles: roles, push_set: push_set), "node-metrics")
      rescue Exception => e
        return [:keep, "resolver_error", meta.merge("error" => "#{e.class}: #{e.message}")]
      end
      problem = validate(body, current, alert_jobs, allow_shrink)
      return [:keep, "validation_failed", meta.merge("error" => problem)] if problem
      [:write, body, meta]
    end

    # nil when body may replace current, else why not.
    def self.validate(body, current, alert_jobs, allow_shrink)
      groups = parse_list(body)
      return "body does not parse as a list" unless groups
      return "body has no targets" if groups.empty?
      bad = groups.reject { |g| g.is_a?(Hash) && g["targets"].is_a?(Array) && !g["targets"].empty? && (g["labels"] || {})["job"] }
      return "#{bad.size} target groups lack targets or labels.job" unless bad.empty?
      jobs = groups.map { |g| g["labels"]["job"] }
      missing = alert_jobs.reject { |j| jobs.include?(j) }
      return "alert rules select jobs the body lacks: #{missing.join(", ")}" unless missing.empty?
      before = (parse_list(current) || []).size
      if before && groups.size < before - MAX_SHRINK && !allow_shrink
        return "targets would shrink from #{before} to #{groups.size} (create the allow-shrink file to accept)"
      end
      nil
    end

    def self.parse_list(text)
      list = text && JSON.parse(text)
      list.is_a?(Array) ? list : nil
    rescue Exception
      nil
    end

    # Renders, writes sd_path only on success and only when it changes, and
    # writes the status textfile. Returns [result, meta]; never raises.
    def self.run(sd_path:, status_path:, fetch:, inputs:, allow_shrink: false, now: Time.now.to_i)
      current = File.exist?(sd_path) ? File.read(sd_path) : nil
      action, detail, meta = render(fetch: fetch, roles: inputs[:roles], current: current,
                                    alert_jobs: inputs[:alert_jobs], allow_shrink: allow_shrink,
                                    static_jobs: inputs[:static_jobs], opt_out: inputs[:opt_out])
      result = "ok"
      if action == :write
        write_atomic(sd_path, detail) unless detail == current
        meta["targets"] = parse_list(detail).size
      else
        result = detail
        meta["targets"] = (parse_list(current) || []).size
      end
      write_atomic(status_path, status_text(result, now, meta))
      [result, meta]
    rescue Exception => e
      begin
        write_atomic(status_path, status_text("resolver_error", now, {}))
      rescue Exception
        nil
      end
      ["resolver_error", { "error" => "#{e.class}: #{e.message}" }]
    end

    # tmp + chmod 0644 + rename: Prometheus (uid 65534) never reads a partial file.
    def self.write_atomic(path, text)
      tmp = "#{path}.tmp"
      File.open(tmp, "w") { |f| f.write(text) }
      File.chmod(0644, tmp)
      File.rename(tmp, path)
    end

    def self.status_text(result, now, meta)
      lines = ["# HELP fleet_sd_render_status 1 for the result of the last node-metrics file_sd render.",
               "# TYPE fleet_sd_render_status gauge"]
      RESULTS.each { |r| lines << "fleet_sd_render_status{result=\"#{r}\"} #{r == result ? 1 : 0}" }
      gauges = [["render_timestamp_seconds", now, "Unix time of the last render attempt."],
                ["targets", meta["targets"], "Target groups in the file_sd file after the render."],
                ["ignored_entries", meta["ignored"], "Inventory entries that are not targets."]]
      gauges.each do |name, value, help|
        next if value.nil?
        lines.push("# HELP fleet_sd_#{name} #{help}", "# TYPE fleet_sd_#{name} gauge", "fleet_sd_#{name} #{value}")
      end
      unscraped = meta["unscraped"] || []
      unless unscraped.empty?
        lines.push("# HELP fleet_sd_unscraped 1 for a push-set host no scrape job covers, labelled with the reason.",
                   "# TYPE fleet_sd_unscraped gauge")
        unscraped.each { |u| lines << "fleet_sd_unscraped{label=\"#{u["label"].to_s.delete("\"\\")}\",reason=\"#{u["reason"]}\"} 1" }
      end
      lines.join("\n") + "\n"
    end
  end
end
