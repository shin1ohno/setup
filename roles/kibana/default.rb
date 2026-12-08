# frozen_string_literal: true
#
# kibana: the log analytics UI of the Elasticsearch cluster (cookbooks/lxc-kibana).

# Debian 13 minimal LXC bootstrap packages. Must precede awscli and any cookbook
# that uses jq, unzip or gpg --dearmor. Skipped when all five are installed.
execute "install bootstrap deps" do
  command "apt-get update -qq && apt-get install -y gnupg unzip ca-certificates curl jq"
  not_if "dpkg -s gnupg unzip ca-certificates curl jq >/dev/null 2>&1"
end

include_cookbook "lxc-kibana"
