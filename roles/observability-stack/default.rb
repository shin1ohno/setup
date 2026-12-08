# frozen_string_literal: true
#
# observability-stack: Prometheus, Grafana, Alertmanager and Vector for the
# fleet (cookbooks/lxc-monitoring).
#
# role.json's observe.agent_inputs turns on four elastic-agent inputs on the
# holder. No other machine may run them, or the same data is collected twice:
#   prometheus        federates the stack's Prometheus into
#                     metrics-prometheus.collector-default (Kibana dashboards:
#                     RTX Routers, Auto-mitamae Fleet, Proxmox via Prometheus)
#   synthetics        probes the LXC service endpoints (HTTP and TCP) for
#                     Kibana's Uptime app; the endpoints are listed in
#                     cookbooks/elastic-agent/files/elastic-agent.synthetics-input.yml
#   stack_monitoring  collects Elasticsearch and Kibana stack metrics over the
#                     network for Kibana's Stack Monitoring UI; pairs with
#                     monitoring.ui.ccs.enabled: false in lxc-kibana's kibana.yml
#   aws_billing       aws/billing metrics for "[Metricbeat AWS] Billing
#                     Overview". A minimal-scope IAM user (elastic-billing-reader,
#                     home-monitor pve-monitoring-aws-billing.tf) reaches the
#                     agent through SSM, generate_env.sh and its EnvironmentFile;
#                     only a host with this input fetches those keys

# Debian 13 minimal LXC bootstrap packages. Must precede docker-engine, awscli
# and any cookbook that uses jq, unzip or gpg --dearmor. Skipped when all five
# are installed.
execute "install bootstrap deps" do
  command "apt-get update -qq && apt-get install -y gnupg unzip ca-certificates curl jq"
  not_if "dpkg -s gnupg unzip ca-certificates curl jq >/dev/null 2>&1"
end

include_cookbook "lxc-monitoring"
