# frozen_string_literal: true
#
# apm-server: the standalone Elastic APM Server that receives OTLP from the
# fleet's services and writes to the Elasticsearch cluster
# (cookbooks/lxc-apm-server).

# Debian 13 minimal LXC bootstrap packages. Must precede awscli and any cookbook
# that uses jq, unzip or gpg --dearmor. Skipped when all six are installed.
execute "install bootstrap deps" do
  command "apt-get update -qq && apt-get install -y gnupg unzip ca-certificates curl jq python3"
  not_if "dpkg -s gnupg unzip ca-certificates curl jq python3 >/dev/null 2>&1"
end

include_cookbook "lxc-apm-server"
