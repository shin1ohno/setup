# frozen_string_literal: true
#
# memory-store: the unified memory MCP server, with BM25 and dense_vector kNN search
# on the Elasticsearch cluster (cookbooks/lxc-es-memory). No docker-engine: the
# stack runs as native systemd units and a Python venv. The cookbook brings awscli
# for its SSM gate.
include_cookbook "lxc-es-memory"
