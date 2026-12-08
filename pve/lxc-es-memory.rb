# frozen_string_literal: true
#
# Entry recipe for the es-memory LXC: unified knowledge-graph + Mem0 MCP server backed
# by the ElasticSearch cluster (es-0/1/2). Replaces the prior knowledge-graph (RDS pgvector /
# kuzu) and Mem0 (Qdrant / Aurora pgvector) storage stacks with BM25 +
# dense_vector kNN hybrid search. See cookbooks/lxc-es-memory.
#
# A shim (role split phase 4): it names the machine's roles, and the engine
# (lib/fleet/converge.rb) adds the baselines, the parameters and the order. What
# each role installs is in roles/<name>/.
#
# Run inside the LXC after the Terraform layer has provisioned it:
#   apt-get install -y git curl ca-certificates sudo
#   git clone https://github.com/shin1ohno/setup.git /root/setup
#   cd /root/setup && ./bin/setup
#   ./bin/mitamae local pve/lxc-es-memory.rb

include_recipe "../cookbooks/functions/default"

fleet_legacy_entry(
  machine: "es-memory",
  roles: ["memory-store"],
  params: {
    # journald stays masked here for now (cookbooks/lxc-mask-unsupported-units
    # restores it by default). ai-memory's Phase 0 measurements run on this CT
    # until 2026-12-05 04:29 JST, and starting journald (which also restarts
    # elastic-agent) would mix into that data. memory-mcp-v2 and memory-v2-proxy
    # keep their file logs in /var/log/es-memory (#1284) either way.
    # Remove this line in the third journald PR, after 2026-12-05 04:29 JST: that
    # PR also carries the elastic-agent template comment fix, which restarts
    # elastic-agent on every Linux host, this CT included.
    "lxc-base" => { journald_enabled: false },
  },
)
