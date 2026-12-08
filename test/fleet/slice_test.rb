# frozen_string_literal: true
#
# T4-5 of the role split plan (phase 4, section 5.4): per-machine slices of
# the schema-3 inventory (lib/fleet/slice.rb) on the synthetic fixture
# test/fleet/fixtures/inventory-synthetic.json (keys host-a..., addresses in
# 198.51.100.0/24) with the repository's role files, plus the inventory
# decode (lib/fleet/inventory.rb) and the bin/fleet-plan front end.
# Positive controls at the end.
#
#   ruby test/fleet/slice_test.rb
require_relative "helper"
require "base64"
require "digest"
require "stringio"
require "zlib"

FleetTest.load_lib
R = Fleet::Resolver
FIX = "#{FleetTest::FIXTURES}/inventory-synthetic.json"
BODY = JSON.parse(File.read(FIX)).freeze
ROLES = FleetTest.roles

def inv
  JSON.parse(JSON.generate(BODY))
end

def slice(body, key, roles = ROLES)
  R.slice(inventory: body, roles: roles, machine: key)
end

# The block must raise Fleet::Resolver::Error whose message contains expect.
def raises(expect)
  yield
  puts "     no error raised"
  false
rescue R::Error => e
  puts "     message: #{e.message}" unless e.message.include?(expect)
  e.message.include?(expect)
end

MOVE_ROLE = { "name" => "move-me", "platforms" => ["lxc"], "cardinality" => "1", "movable" => true, "order" => 150,
              "params" => {} }.freeze
USE_ROLE = { "name" => "use-me", "platforms" => ["lxc"], "cardinality" => "1", "movable" => false, "order" => 160,
             "params" => { "peer_ip" => { "type" => "string", "node" => "use_me.peer_ip", "derive" => "ip_of:move-me" } } }.freeze

FleetTest.check("T4-5 baselines by kind: an lxc gets lxc-base and elastic-agent, the pve-host pve-hypervisor and elastic-agent") do
  slice(inv, "host-g")["roles"].map { |r| r["name"] } == ["consent-app", "lxc-base", "elastic-agent"] &&
    slice(inv, "host-d")["roles"].map { |r| r["name"] } == ["pve-hypervisor", "elastic-agent", "dns-watchdog"]
end
FleetTest.check("T4-5 explicit roles and order sorted by (order, name), not by name") do
  slice(inv, "host-h")["roles"] == [{ "name" => "observability-stack", "order" => 100 }, { "name" => "lxc-base", "order" => 200 },
                                    { "name" => "elastic-agent", "order" => 300 }, { "name" => "fleet-orchestrator", "order" => 400 },
                                    { "name" => "self-heal-observer", "order" => 410 }]
end
FleetTest.check("T4-5 precedence: a role default holds without an instance value") do
  slice(inv, "host-g")["params"]["lxc_journald.system_max_use"] == "128M"
end
FleetTest.check("T4-5 precedence: an instance value wins over the role default") do
  slice(inv, "host-a")["params"]["lxc_journald.system_max_use"] == "512M" &&
    slice(inv, "host-j")["params"]["lxc_journald.enabled"] == false
end
FleetTest.check("T4-5 precedence: a derived fact cannot be set on an entry") do
  b = inv
  b["machines"]["host-a"]["roles"][0]["params"] = { "hostname" => "other" }
  raises("is derived (key) and cannot be set on an entry") { slice(b, "host-a") }
end
FleetTest.check("T4-5 a planned machine gets no slice") do
  slice(inv, "host-e").nil?
end
FleetTest.check("T4-5 an unmanaged entry has no slice (error)") do
  raises("not managed") { slice(inv, "app-1") }
end
FleetTest.check("T4-5 unknown role -> error") do
  b = inv
  b["machines"]["host-g"]["roles"] << { "role" => "no-such-role" }
  raises("unknown role no-such-role") { slice(b, "host-g") }
end
FleetTest.check("T4-5 undeclared parameter -> error") do
  b = inv
  b["machines"]["host-g"]["roles"][0]["params"] = { "colour" => "red" }
  raises("consent-app declares no parameter colour") { slice(b, "host-g") }
end
FleetTest.check("T4-5 wrong parameter type (a string where string-list is declared) -> error") do
  b = inv
  b["machines"]["host-b"]["roles"][1]["params"]["tags"] = "lxc"
  raises("elastic-agent.tags must have type string-list") { slice(b, "host-b") }
end
FleetTest.check("T4-5 an empty list is accepted by both list types (B8)") do
  b = inv
  b["machines"]["host-d"]["roles"][0]["params"]["data_mounts"] = []
  b["machines"]["host-b"]["roles"][1]["params"]["tags"] = []
  slice(b, "host-d")["params"]["pve_host.data_mounts"] == [] && slice(b, "host-b")["params"]["elastic_agent.tags"] == []
end
FleetTest.check("T4-5 kind outside platforms -> error") do
  b = inv
  b["machines"]["host-d"]["roles"] << { "role" => "homebridge" }
  raises("kind pve-host is not in the platforms of homebridge") { slice(b, "host-d") }
end
FleetTest.check("T4-5 a \"1\" role with two active holders -> error") do
  b = inv
  b["machines"]["host-j"]["roles"] << { "role" => "consent-app" }
  raises("consent-app has cardinality 1 but 2 active") { slice(b, "host-g") }
end
FleetTest.check("T4-5 one active plus one draining holder: both get the role, the consumer sees only the active one") do
  b = inv
  b["machines"]["host-g"]["roles"] << { "role" => "move-me" }
  b["machines"]["host-j"]["roles"] = [{ "role" => "move-me" }]
  b["machines"]["host-j"]["state"] = "draining"
  b["machines"]["host-k"]["roles"] << { "role" => "use-me" }
  roles = ROLES + [MOVE_ROLE, USE_ROLE]
  g = slice(b, "host-g", roles)
  j = slice(b, "host-j", roles)
  k = slice(b, "host-k", roles)
  g["roles"].any? { |r| r["name"] == "move-me" } && j["roles"].any? { |r| r["name"] == "move-me" } &&
    k["params"]["use_me.peer_ip"] == "198.51.100.16" && k["facts"]["peers"] == { "move-me" => [{ "key" => "host-g", "ip" => "198.51.100.16" }] }
end
FleetTest.check("T4-5 a \"1\" role with two draining holders -> error") do
  b = inv
  %w[host-g host-j].each do |k|
    b["machines"][k]["roles"] = [{ "role" => "move-me" }]
    b["machines"][k]["state"] = "draining"
  end
  b["machines"]["host-k"]["roles"] << { "role" => "move-me" }
  raises("move-me has cardinality 1 but 1 active and 2 draining") { slice(b, "host-k", ROLES + [MOVE_ROLE]) }
end
FleetTest.check("T4-5 a draining holder of a movable: false role -> error") do
  b = inv
  b["machines"]["host-g"]["state"] = "draining"
  raises("consent-app is movable: false and has a draining holder") { slice(b, "host-g") }
end
FleetTest.check("T4-5 a fault in another machine's entry does not fail this machine's slice") do
  b = inv
  b["machines"]["host-c"]["roles"] << { "role" => "no-such-role" }
  b["machines"]["host-c"]["roles"][1]["params"]["tags"] = 7
  b["machines"]["host-c"]["frame"] = nil
  s = slice(b, "host-b")
  s && s["machine"] == "host-b" && raises("host-c: ") { slice(b, "host-c") }
end
FleetTest.check("T4-5 a required parameter missing on one holder -> error") do
  b = inv
  b["machines"]["host-d"]["roles"][0]["params"].delete("service_nic")
  raises("pve-hypervisor requires parameter service_nic") { slice(b, "host-d") }
end
FleetTest.check("T4-5 needs: nesting, privileged and mounts are checked against the frame") do
  b1 = inv
  b1["machines"]["host-g"]["frame"]["nesting"] = false
  b2 = inv
  b2["machines"]["host-k"]["frame"]["unprivileged"] = true
  b3 = inv
  b3["machines"]["host-b"]["frame"]["mounts"] = []
  raises("consent-app needs nesting") { slice(b1, "host-g") } && raises("roon-server needs a privileged frame") { slice(b2, "host-k") } &&
    raises("elasticsearch-node needs mount /data/elasticsearch") { slice(b3, "host-b") }
end
FleetTest.check("T4-5 derived facts: key, ip, ct_id; elasticsearch node_name and transport_host") do
  s = slice(inv, "host-b")
  s["facts"]["key"] == "host-b" && s["facts"]["ip"] == "198.51.100.12" && s["facts"]["ct_id"] == 902 &&
    s["params"]["elasticsearch.node_name"] == "host-b" && s["params"]["elasticsearch.transport_host"] == "198.51.100.12"
end
FleetTest.check("T4-5 derived hydra peers: self, consent and monitoring addresses") do
  s = slice(inv, "host-f")
  s["params"]["hydra_server.self_ip"] == "198.51.100.15" && s["params"]["hydra_server.consent_ip"] == "198.51.100.16" &&
    s["params"]["hydra_server.monitoring_ip"] == "198.51.100.17" && s["params"]["hydra_server.admin_bind_host"] == "0.0.0.0" &&
    s["facts"]["peers"].keys == ["consent-app", "observability-stack"]
end
FleetTest.check("T4-5 a derived peer with no active holder -> error") do
  b = inv
  b["machines"]["host-g"]["state"] = "planned"
  raises("needs one active holder of consent-app, found 0") { slice(b, "host-f") }
end
FleetTest.check("T4-5 derived elastic-agent tags: [kind, key] + agent_tags of co-held roles in (order, name) order") do
  slice(inv, "host-a")["params"]["elastic_agent.tags"] == ["lxc", "host-a", "dev-workstation"] &&
    slice(inv, "host-k")["params"]["elastic_agent.tags"] == ["lxc", "host-k", "privileged"] &&
    slice(inv, "host-l")["params"]["elastic_agent.tags"] == ["lxc", "host-l", "tailscale"] &&
    slice(inv, "host-g")["params"]["elastic_agent.tags"] == ["lxc", "host-g"]
end
FleetTest.check("T4-5 explicit tags replace the derived ones; inputs still come from co-held roles") do
  s = slice(inv, "host-b")
  s["params"]["elastic_agent.tags"] == ["lxc", "elasticsearch", "host-b"] &&
    s["params"]["elastic_agent.enable_es_node_monitoring_integration"] == true
end
FleetTest.check("T4-5 agent inputs of co-held roles switch on the elastic-agent integrations") do
  p = slice(inv, "host-h")["params"]
  %w[prometheus synthetics stack_monitoring aws_billing].all? { |i| p["elastic_agent.enable_#{i}_integration"] == true } &&
    slice(inv, "host-g")["params"].keys.grep(/enable_/).empty?
end
# The role body builds its unit names from lxc_dev.hostname; converge_test.rb
# compiles it and checks the names.
FleetTest.check("T4-5 the dev-workstation hostname (which names its units) and tailscale key are derived from the key") do
  p = slice(inv, "host-a")["params"]
  p["lxc_dev.hostname"] == "host-a" &&
    p["lxc_dev.tailscale_ssm_key"] == "/tailscale/host-a-auth-key" && p["lxc_dev.tailscale_tag"] == "tag:dev-host" &&
    p["codex_cli.remote_control"] == true && p["herdr_core.manage_history"] == true
end

# lib/fleet/inventory.rb
def envelope(bytes, sha: nil, format: "fleet-inventory", encoding: "gzip+base64", schema: 3)
  io = StringIO.new
  gz = Zlib::GzipWriter.new(io, 9)
  gz.mtime = 0
  gz.write(bytes)
  gz.close
  JSON.generate({ "body" => Base64.strict_encode64(io.string), "encoding" => encoding, "format" => format, "schema" => schema,
                  "sha256" => sha || Digest::SHA256.hexdigest(bytes) })
end
COMPACT = JSON.generate(BODY)
I = Fleet::Inventory
FleetTest.check("inventory: an envelope decodes to the exact body bytes and their digest") do
  d = I.decode_envelope(envelope(COMPACT))
  d["bytes"] == COMPACT && d["sha256"] == Digest::SHA256.hexdigest(COMPACT) && d["body"]["schema"] == 3
end
FleetTest.check("inventory: a body/envelope digest mismatch, an unknown format or encoding, an unaccepted schema are refused") do
  bad = [envelope(COMPACT, sha: "0" * 64), envelope(COMPACT, format: "x"), envelope(COMPACT, encoding: "zstd"),
         envelope(COMPACT.sub("\"schema\":3", "\"schema\":2"), schema: 2)]
  kinds = bad.map do |e|
    I.decode_envelope(e)
    nil
  rescue I::Error => x
    x.class.name.split("::").last
  end
  kinds == %w[DigestMismatch FormatError FormatError SchemaUnsupported]
end
FleetTest.check("inventory: an envelope whose schema differs from the body's is refused") do
  begin
    I.decode_envelope(envelope(COMPACT, schema: 4))
    false
  rescue I::FormatError => e
    e.message.include?("envelope schema 4 differs from the body's 3")
  end
end
FleetTest.check("inventory: ACCEPTED_SCHEMAS is [3] and equals the catalogue's inventory_schemas") do
  I::ACCEPTED_SCHEMAS == [3] && JSON.parse(File.read("#{FleetTest::ROOT}/roles/catalog.json"))["inventory_schemas"] == [3]
end
FleetTest.check("inventory: verify_pin refuses a digest or byte length that differs from the pin") do
  d = I.decode_envelope(envelope(COMPACT))
  pin = { "format" => "fleet-pin", "pin_schema" => 1,
          "inventory" => { "parameter" => I::PARAMETER, "sha256" => d["sha256"], "bytes" => COMPACT.bytesize, "schema" => 3 } }
  ok = I.verify_pin(d, pin)
  wrong = [pin.merge("inventory" => pin["inventory"].merge("sha256" => "f" * 64)),
           pin.merge("inventory" => pin["inventory"].merge("bytes" => COMPACT.bytesize + 1))].map do |p|
    I.verify_pin(d, p)
    false
  rescue I::DigestMismatch
    true
  end
  ok && wrong.all?
end
FleetTest.check("inventory: verify_pin refuses a schema other than the body's, pin_schema 2, another parameter, another format") do
  d = I.decode_envelope(envelope(COMPACT))
  pin = { "format" => "fleet-pin", "pin_schema" => 1,
          "inventory" => { "parameter" => I::PARAMETER, "sha256" => d["sha256"], "bytes" => COMPACT.bytesize, "schema" => 3 } }
  bad = [pin.merge("inventory" => pin["inventory"].merge("schema" => 4)), pin.merge("pin_schema" => 2),
         pin.merge("inventory" => pin["inventory"].merge("parameter" => "/host-registry/devices")), pin.merge("format" => "x")]
  kinds = bad.map do |p|
    I.verify_pin(d, p)
    nil
  rescue I::Error => e
    e.class.name.split("::").last
  end
  I.verify_pin(d, pin) && kinds == %w[SchemaUnsupported SchemaUnsupported FormatError FormatError]
end

# bin/fleet-plan --pinned with a stub aws first on PATH: it fetches
# /host-registry/inventory:<version> and checks the pin before any use.
def pinned(pin_edit = nil, env_edit = nil)
  Dir.mktmpdir("fleet-pinned") do |dir|
    env = envelope(COMPACT)
    env = env_edit.call(env) if env_edit
    File.write("#{dir}/envelope.json", env)
    File.write("#{dir}/aws", "#!/bin/sh\necho \"$*\" > #{dir}/aws-args\ncat #{dir}/envelope.json\n")
    File.chmod(0o755, "#{dir}/aws")
    pin = { "format" => "fleet-pin", "pin_schema" => 1,
            "inventory" => { "parameter" => I::PARAMETER, "version" => 7, "schema" => 3,
                             "sha256" => Digest::SHA256.hexdigest(COMPACT), "bytes" => COMPACT.bytesize } }
    pin = pin_edit.call(pin) if pin_edit
    File.write("#{dir}/pin.json", JSON.generate(pin))
    out, err, st = Open3.capture3({ "PATH" => "#{dir}:#{ENV["PATH"]}" }, RbConfig.ruby, "#{FleetTest::ROOT}/bin/fleet-plan",
                                  "table", "--pinned", "--pin", "#{dir}/pin.json")
    args = File.exist?("#{dir}/aws-args") ? File.read("#{dir}/aws-args") : ""
    [st.success?, out + err, args]
  end
end
FleetTest.check("fleet-plan --pinned reads the pinned version and lists the machines") do
  ok, out, args = pinned
  puts "     #{out.lines.first(3).join}" unless ok
  ok && out.include?("host-h\tlxc\tactive") && args.include?("--name /host-registry/inventory:7")
end
FleetTest.check("fleet-plan --pinned refuses pin_schema 2 before fetching") do
  ok, out, args = pinned(->(p) { p.merge("pin_schema" => 2) })
  !ok && out.include?("pin_schema 2 is not 1") && args.empty?
end
FleetTest.check("fleet-plan --pinned refuses a pin that names another parameter") do
  ok, out, = pinned(->(p) { p.merge("inventory" => p["inventory"].merge("parameter" => "/host-registry/devices")) })
  !ok && out.include?("not /host-registry/inventory")
end
FleetTest.check("fleet-plan --pinned refuses bytes whose digest differs from the pin") do
  ok, out, = pinned(->(p) { p.merge("inventory" => p["inventory"].merge("sha256" => "f" * 64)) })
  !ok && out.include?("DigestMismatch")
end
FleetTest.check("inventory: push set = managed active/draining push machines; planned and manual are not pushed") do
  b = inv
  b["machines"]["host-c"]["state"] = "draining"
  I.push_set(b) == %w[host-a host-b host-c host-d host-f host-g host-h host-j host-k host-l] && I.canaries(b) == ["host-a"]
end

# bin/fleet-plan front end on the fixture
FleetTest.check("fleet-plan table --inventory lists managed machines with roles in converge order") do
  out, _, st = FleetTest.run("bin/fleet-plan", "table", "--inventory", FIX)
  rows = out.lines.map { |l| l.chomp.split("\t", -1) }
  st.success? && rows.size == 13 && rows.find { |r| r[0] == "host-h" }[6] ==
    "observability-stack,lxc-base,elastic-agent,fleet-orchestrator,self-heal-observer"
end
FleetTest.check("fleet-plan slice <key> prints the canonical slice; an envelope gives the same bytes") do
  Dir.mktmpdir("fleet-env") do |dir|
    File.write("#{dir}/env.json", envelope(COMPACT))
    a, = FleetTest.run("bin/fleet-plan", "slice", "host-a", "--inventory", FIX)
    b, = FleetTest.run("bin/fleet-plan", "slice", "host-a", "--inventory", "#{dir}/env.json")
    a == b && a == R.canonical_json(slice(inv, "host-a")) + "\n"
  end
end
FleetTest.check("fleet-plan diff reports a role, a state and a push-set change") do
  Dir.mktmpdir("fleet-diff") do |dir|
    b = inv
    b["machines"]["host-e"]["state"] = "active"
    b["machines"]["host-g"]["roles"] << { "role" => "homebridge" }
    File.write("#{dir}/to.json", JSON.generate(b))
    out, _, st = FleetTest.run("bin/fleet-plan", "diff", "--from", FIX, "--to", "#{dir}/to.json")
    st.success? && out.include?("host-e\tstate\tplanned -> active") && out.include?("host-g\troles\t") &&
      out.include?("push-set\t+host-e\t-")
  end
end

FleetTest.positive_controls(__FILE__, [
  ["swap the precedence (default over instance)", "lib/fleet/slice.rb",
   "          if pd.key?(\"default\")\n            params[pd[\"node\"]] = pd[\"default\"]\n          end\n          if inst.key?(pn)\n            params[pd[\"node\"]] = inst[pn]\n          end\n",
   "          if inst.key?(pn)\n            params[pd[\"node\"]] = inst[pn]\n          end\n          if pd.key?(\"default\")\n            params[pd[\"node\"]] = pd[\"default\"]\n          end\n"],
  ["drop the cardinality check", "lib/fleet/slice.rb", "if r[\"cardinality\"] == \"1\" && (active > 1 || draining > 1)", "if false"],
  ["drop the draining half of the cardinality check", "lib/fleet/slice.rb", "(active > 1 || draining > 1)", "(active > 1)"],
  ["drop the envelope/body schema check", "lib/fleet/inventory.rb", "unless env[\"schema\"] == body[\"schema\"]", "if false"],
  ["drop verify_pin's schema check", "lib/fleet/inventory.rb", "unless inv[\"schema\"] == decoded[\"body\"][\"schema\"]", "if false"],
  ["accept any pin_schema", "lib/fleet/inventory.rb", "unless pin[\"pin_schema\"] == 1", "if false"],
  ["accept any parameter in the pin", "lib/fleet/inventory.rb", "unless inv.is_a?(Hash) && inv[\"parameter\"] == PARAMETER", "unless inv.is_a?(Hash)"],
  ["skip the pin shape in fleet-plan --pinned", "bin/fleet-plan", "pin = Fleet::Inventory.check_pin_shape(JSON.parse(File.read(opts[:pin])))", "pin = JSON.parse(File.read(opts[:pin]))"],
  ["validate the whole inventory per machine", "lib/fleet/slice.rb", "      return nil if m[\"state\"] == \"planned\"\n",
   "      return nil if m[\"state\"] == \"planned\"\n      machines.each_value { |x| held_names(idx, x).each { |n| raise Error, \"\#{machine}: unknown role \#{n}\" unless idx[n] } }\n"],
  ["sort by name only", "lib/fleet/slice.rb", "oa == ob ? a <=> b : oa <=> ob", "a <=> b"],
  ["drop agent_tags", "lib/fleet/slice.rb", "(ob[\"agent_tags\"] || []).each { |t| tags << t }", "nil"],
  ["drop dev-workstation's agent_tags", "roles/dev-workstation/role.json",
   "  \"observe\": {\n    \"agent_tags\": [\n      \"dev-workstation\"\n    ]\n  },\n", ""],
  ["drop the required-parameter check", "lib/fleet/slice.rb", "next unless decl[pn][\"required\"] == true", "next"],
  ["let a consumer see a draining holder", "lib/fleet/slice.rb",
   "act = holders(body, idx, target).select { |h| h[1] == \"active\" }", "act = holders(body, idx, target)"],
  ["give a planned machine a slice", "lib/fleet/slice.rb", "      return nil if m[\"state\"] == \"planned\"\n", ""],
  ["skip the platforms check", "lib/fleet/slice.rb", "unless r[\"platforms\"].include?(kind)", "if false"],
  ["skip the type check", "lib/fleet/slice.rb", "unless value_type_ok?(pd[\"type\"], v)", "if false"],
  ["hash the envelope instead of the body", "lib/fleet/inventory.rb", "digest = sha256(bytes)", "digest = sha256(text)"],
])
FleetTest.finish
