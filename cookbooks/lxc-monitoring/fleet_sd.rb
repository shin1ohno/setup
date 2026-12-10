# Generated node_exporter scrape targets for CT 111 (Linear SH1-487, phase 2).
# Renders #{deploy_dir}/sd/node.json, which prometheus.yml reads through file_sd,
# from the push set of the pinned inventory and roles/*/role.json; see
# lib/fleet/sd_render.rb for the keep-last-good rules.
#
# The inventory is the body of the version fleet/pin.json names in this checkout,
# from /var/lib/fleet. orchestrator.sh, which runs on this machine, puts it there
# before it pushes a commit; bin/fleet-apply does so too. bin/fleet-verify checks
# it, so a missing, altered or unsupported body is a failed fetch: the file is kept.
#
# This must never stop the CT 111 converge (a revert has to converge even when the
# inventory cannot be read) and never raise: so the library is loaded with eval
# (mitamae has no require) at converge time, inside the same `rescue Exception` as
# the fetch and the render. A bare rescue would miss NotImplementedError and
# SyntaxError (ScriptError in mruby). Every outcome lands in
# /var/lib/node_exporter/textfile/fleet-sd.prom (alerts/fleet-sd.yml). Prometheus
# re-reads the file on change, so nothing here notifies a restart.
#
# node[:fleet_sd] overrides any path below; only test/fleet uses it.
fleet_sd_override = node[:fleet_sd] || {}
fleet_sd_home = node[:setup] ? node[:setup][:home] : nil
fleet_sd_repo = File.expand_path("../..", File.dirname(__FILE__))

local_ruby_block "render fleet file_sd targets" do
  block do
    t = {}
    begin
      t = {
        lib_dir: "#{fleet_sd_repo}/lib/fleet",
        roles_dir: "#{fleet_sd_repo}/roles",
        alerts_dir: "#{fleet_sd_repo}/cookbooks/lxc-monitoring/files/alerts",
        prometheus_yml: "#{fleet_sd_repo}/cookbooks/lxc-monitoring/files/prometheus.yml",
        policy: "#{fleet_sd_repo}/config/host-policy.json",
        sd_path: "#{fleet_sd_home}/deploy/monitoring/sd/node.json",
        status_path: "/var/lib/node_exporter/textfile/fleet-sd.prom",
        allow_shrink_file: "/etc/fleet/sd-allow-shrink",
        pin: "#{fleet_sd_repo}/fleet/pin.json",
        verify: "#{fleet_sd_repo}/bin/fleet-verify",
        inventory_dir: "/var/lib/fleet",
      }
      fleet_sd_override.each { |k, v| t[k.to_sym] = v }
      %w[resolver inventory sd_render].each { |f| eval(File.read("#{t[:lib_dir]}/#{f}.rb")) }
      inputs = ::Fleet::SdRender.inputs(roles_dir: t[:roles_dir], alerts_dir: t[:alerts_dir],
                                        prometheus_yml: t[:prometheus_yml], policy: t[:policy])
      fetch = lambda do
        pin = ::Fleet::Inventory.check_pin_shape(JSON.parse(File.read(t[:pin])))
        path = "#{t[:inventory_dir]}/inventory-#{pin["inventory"]["version"]}.json"
        _out, err, status = Open3.capture3(t[:verify], "--no-identity", "--inventory", path)
        raise err.lines.first.to_s.strip unless status.success?
        File.read(path)
      end
      result, meta = ::Fleet::SdRender.run(sd_path: t[:sd_path], status_path: t[:status_path], fetch: fetch,
                                           inputs: inputs, allow_shrink: File.exist?(t[:allow_shrink_file]))
      line = "lxc-monitoring: fleet file_sd render #{result} (targets=#{meta["targets"].inspect} " \
             "ignored=#{meta["ignored"].inspect} unscraped=#{(meta["unscraped"] || []).size})"
      if result == "ok"
        MItamae.logger.info(line)
      else
        MItamae.logger.warn("#{line}; #{t[:sd_path]} kept: #{meta["error"]}")
      end
    rescue Exception => glue_error
      MItamae.logger.warn("lxc-monitoring: fleet file_sd render glue failed, file kept: #{glue_error.class}: #{glue_error.message}")
      begin
        status_path = t[:status_path] || "/var/lib/node_exporter/textfile/fleet-sd.prom"
        File.open("#{status_path}.tmp", "w") do |f|
          f.write("# TYPE fleet_sd_render_status gauge\nfleet_sd_render_status{result=\"resolver_error\"} 1\n" \
                  "# TYPE fleet_sd_render_timestamp_seconds gauge\nfleet_sd_render_timestamp_seconds #{Time.now.to_i}\n")
        end
        File.chmod(0644, "#{status_path}.tmp")
        File.rename("#{status_path}.tmp", status_path)
      rescue Exception => status_error
        MItamae.logger.warn("lxc-monitoring: fleet-sd.prom not written: #{status_error.class}: #{status_error.message}")
      end
    end
  end
end
