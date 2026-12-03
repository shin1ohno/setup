# T8 (Linear SH1-487): the file_sd render under mitamae's mruby, driven by
# test/fleet/render_under_mitamae_test.rb with node attributes (-j). It is
# the never-raise glue CT 111 runs: the library is loaded with eval (mitamae
# has no require) inside the same `rescue Exception` as the render, at
# converge time, so a library that fails to load, a fetch failure or a
# ScriptError from the resolver ends the run with exit 0 and the file kept.
t = node[:fleet_sd_test]

local_ruby_block "render fleet file_sd targets" do
  block do
    begin
      eval(File.read("#{t[:lib_dir]}/resolver.rb"))
      eval(File.read("#{t[:lib_dir]}/sd_render.rb"))
      inputs = ::Fleet::SdRender.inputs(roles_dir: t[:roles_dir], push_set: t[:push_set], alerts_dir: t[:alerts_dir],
                                        prometheus_yml: t[:prometheus_yml], policy: t[:policy])
      fetch = lambda do
        out, err, status = Open3.capture3(*t[:fetch_command])
        raise "registry fetch exited #{status.exitstatus}: #{err.strip}" unless status.success?
        out
      end
      result, meta = ::Fleet::SdRender.run(sd_path: t[:sd_path], status_path: t[:status_path], fetch: fetch,
                                           inputs: inputs, allow_shrink: File.exist?(t[:allow_shrink_file]))
      MItamae.logger.info("fleet-sd: render #{result} (targets=#{meta["targets"].inspect} ignored=#{meta["ignored"].inspect}) #{meta["error"]}")
    rescue Exception => glue_error
      MItamae.logger.warn("fleet-sd: render glue failed, file_sd kept: #{glue_error.class}: #{glue_error.message}")
      begin
        File.open("#{t[:status_path]}.tmp", "w") do |f|
          f.write("# TYPE fleet_sd_render_status gauge\nfleet_sd_render_status{result=\"resolver_error\"} 1\n" \
                  "# TYPE fleet_sd_render_timestamp_seconds gauge\nfleet_sd_render_timestamp_seconds #{Time.now.to_i}\n")
        end
        File.chmod(0644, "#{t[:status_path]}.tmp")
        File.rename("#{t[:status_path]}.tmp", t[:status_path])
      rescue Exception => status_error
        MItamae.logger.warn("fleet-sd: status metrics not written: #{status_error.class}: #{status_error.message}")
      end
    end
  end
end
