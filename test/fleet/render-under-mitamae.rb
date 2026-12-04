# T8 (Linear SH1-487): runs the CT 111 render recipe itself,
# cookbooks/lxc-monitoring/fleet_sd.rb, under mitamae's mruby. Driven by
# test/fleet/render_under_mitamae_test.rb, which points every path at
# synthetic inputs through node[:fleet_sd] (-j).
include_recipe File.expand_path("../../cookbooks/lxc-monitoring/fleet_sd.rb", File.dirname(__FILE__))
