# frozen_string_literal: true
#
# cos-ledger-client — the Chief of Staff ledger client config (design 5898e407e00a4d22 sections 4.4, 9.7,
# 11.1 and 13). Two bindings, chosen by the host's boundary.
#
# WORK BOUNDARY (step M4w; work-pro, and the work hosts sh1-cloud and work-claude): a local SQLite ledger.
#   ~/.config/cos-ledger/config.json (0600), backend "files" until work_backend "sqlite" is set:
#       {"backend": "files", "boundary": "work", "path": "~/.local/state/cos-ledger/ledger.sqlite3", "schema": 1}
#   ~/.local/state/cos-ledger/ (0700): the SQLite file, its blobs and backups (sqlite_store.py). ~/.local and
#       ~/.local/state become 0700 too: the store refuses a database under a directory others can read.
#   Nothing else: no AWS call, no SSM read, no profile, region, role ARN or function URL, no systemd unit or
#   timer. Work data never goes to the personal account (design 9.7). ledger_store.py refuses a work config
#   that carries any personal AWS field or names a non-local backend (C13), so a hand edit fails closed too.
#   A host is on the work boundary when its host-profile label is a work label, its short hostname is a
#   work hostname, or node[:cos_ledger_client][:boundary] is "work". The attribute can only add the work
#   boundary; a work host never becomes personal. node[:cos_ledger_client][:work_backend] is "files"
#   (default, SH1-678 N1) or "sqlite": a work host stays on its file ledger until sqlite is chosen
#   explicitly, after the import below, and ledger_store.open() refuses a sqlite path whose database does
#   not exist yet (it never creates one). The role binds work-pro through the fleet inventory (role platform
#   macos); its converge is manual (home-monitor contracts/devices.json), so nothing flips until the owner
#   runs it. darwin.rb includes this cookbook too (M11, for the personal Macs), so on a Mac the work binding
#   is opt-in: work-pro is skipped (no config), and keeps its files ledger, unless work_backend is set
#   explicitly (binding.rb). Linux work hosts get the work config with backend "files" by default.
#
#   Before converging with work_backend "sqlite" (design 4.5 steps 1-4, on the host itself): quiesce, freeze a copy
#   of the ledger root (~/.local/state/deskstack/ledger, see LEDGER ROOT below),
#   `ledger_import.py --from <frozen copy> --to sqlite:<path>`, and run
#   C1-C10 (ledger_conservation.py) and `sqlite_store.py doctor` (C13) against it.
#
#   ROLLBACK (design 4.5, M4w row):
#   - Before any command has run on SQLite: converge with work_backend "files" (or set "backend": "files"
#     in the config). The file ledger directory was never written by the import.
#   - After commands have run on SQLite: export the store back to the file layout, then point the scripts
#     at it (C10 proves the export reproduces the files):
#       python3 ~/.agents/skills/chief-of-staff/scripts/ledger_export.py \
#         --from sqlite:$HOME/.local/state/cos-ledger/ledger.sqlite3 --to files:<new empty dir>
#     then converge with work_backend "files" and run with COS_STATE_DIR=<new dir> (or move it into place).
#   - Check either way: `python3 ~/.agents/skills/chief-of-staff/scripts/sqlite_store.py doctor` reports
#     the backend and boundary and exits 0 only for a clean SQLite work ledger.
#
# PERSONAL BOUNDARY (personal Linux hosts, M5/M6). Places, for the workstation user:
#   ~/.config/cos-ledger/config.json   (0600) boundary personal, the backend,
#       the function URLs, role ARNs and region from SSM /cos-ledger/client-config
#       (Terraform in home-monitor writes it; not secret), the base profile and
#       the role session name. The backend is "files" unless the host is listed
#       in dual_hosts below (design 13, M6): "dual" makes tasks.py mirror every
#       task write to the control function after the files write, which stays
#       authoritative (ledger_client.py). An existing config gets the backend
#       set in place, without an AWS call, whenever the list changes.
#   ~/.local/state/cos-ledger/         (0700) role credential cache, manifest,
#       last receipt (ledger_import.py remote mode)
#   ~/.config/systemd/user/cos-ledger-import.{service,timer}: a user timer that
#       runs ledger_import.py in remote loop mode 5 minutes after each run ends
#       (quiescent terminal tasks only; see the unit's comments).
# Air is skipped.
#
# PERSONAL MACS (M11; neo, mini). A Mac gets the personal config only when its
# name (host-profile label, else short hostname) is listed in mac_hosts below;
# every other Mac, and every Mac while the list is empty, is skipped and keeps
# no config, so its scripts stay on files. A listed Mac's config differs from a
# Linux host's in four fields: session_name and owner_host are "mac.<name>"
# (the only Mac session names the controller role trusts; owner_host makes the
# Mac's controller ids host-qualified, `mac.<name>/<local id>`, so they never
# collide with pro-dev's), source_profile is "default" (the Macs' `aws login`
# profile, design 9.6), and there is no import timer. backend follows
# dual_hosts as on Linux. binding.rb holds the decision; test/test-binding.rb
# runs it with negative controls. Enable a Mac only after home-monitor's trust
# for mac.<name> is applied and the Mac can run `aws login`; rollback is
# removing it from mac_hosts and deleting ~/.config/cos-ledger on that Mac
# (design 13 M11: "the Mac keeps no ledger").
#
# BLOBS OPTION (M10, SH1-687; both boundaries). node[:cos_ledger_client][:blobs] renders "blobs" in the
# config: {"store": "local"} (optional "dir", "limit") or, on a personal host only, {"store": "s3"}.
# binding.rb blobs_option decides; test/converge-work-blobs.sh converges a work host for real into a temp home.
#   unset   the config keeps the "blobs" it has, also one set by hand: the work config is rewritten on every
#           converge, but this key is carried over (before SH1-687 it was dropped, so an envelope citing a
#           reference was refused again and the local store was no longer swept)
#   a Hash  the option is set to it (a work host refuses store "s3": the converge raises, nothing is written)
#   false   the option is removed
# Removing the option is the M10 rollback, and the policy for tasks in flight is the one the scripts already
# apply without it (decisions 3 and 6 of the M10 task; test_ledger_blobs OptionUnsetTest): files were still
# written, so every task keeps working from its paths; an envelope that cites a blob:sha256 reference is
# refused at receive with main's message (a reference is not an absolute path), and its worker resubmits with
# the paths, which the attempt's blob-refs-<n>.jsonl names; nothing reads, copies or sweeps the blob store, and
# the converge deletes no blob. Setting the option again resumes copies and the sweep on the same directory.
#
# UNIFIED LEDGER (plan-v2 step S4). Two more parts, each described where it is declared: ITEM MIRROR (a personal
# dual host listed in item_mirror_hosts whose work-host overlay does not list it gets "items": "metadata") and
# SECRETARY STATE (deskstack's secretary ledger.jsonl is imported into the unified ledger once, checked, and then
# named in DESKSTACK_HOME/config.json; both boundaries). test/test-unified-ledger.rb runs both on synthetic hosts.
#
# Session name: the deployed controller trust allows user/fleet/<key> only with
# RoleSessionName = ${aws:username} (home-monitor cos-ledger.tf), and a fleet
# user is named after its machine, so the session name is the host name
# ("pro-dev"), not a purpose-specific name such as "import.pro-dev".
#
# ledger_import.py and ledger_client.py refuse the work boundary and the work
# host names again at run time.
#
# Target user: an unattended converge runs as root, so the workstation user is
# resolved as memory-mirror does. The AWS gate pins the fleet profile from
# ssh-keys/files/aws-config.json (pve-bootstrap-ssm), which may read
# /cos-ledger/client-config; the generator runs without `user` so the profile
# environment is not dropped by sudo, and its output is a temp file that a
# remote_file places with the user's owner.
#
# Verify after apply (personal): `systemctl --user list-timers cos-ledger-import.timer`
# shows a NEXT time, and ~/.local/state/cos-ledger/import-receipt.json has
# "complete": true after the first full run.

client_user = "shin1ohno"
# Hosts (short host names) whose tasks.py mirrors task writes to the ledger
# service (backend "dual", design 13 M6); every other host runs "files". The
# controller adds a host here after the M6 gates pass; rollback is removing it.
# pro-dev was enabled after its M6 gates passed: home-monitor PR 213 re-vendored
# the ledger kernel into the Lambda and was applied, and `ledger_client.py
# doctor` on pro-dev reports ok. cookbooks/cos-ledger-client/test/
# test-dual-hosts.rb pins this list.
dual_hosts = %w[pro-dev]
# Personal Macs (label, else short hostname) that get the personal config (M11).
# Empty: no Mac is bound. Add neo / mini only after home-monitor's controller
# trust for mac.<name> is applied; cookbooks/cos-ledger-client/test/
# test-binding.rb pins this list.
mac_hosts = %w[]
# Hosts (short host names, as in dual_hosts; a Mac by its mac_hosts name) whose config gets "items": "metadata"
# (ITEM MIRROR below). A host also needs the personal binding, backend dual and a work-host overlay that does not
# list it (binding.rb items_option). Rollback: remove the host and converge; the setter removes "items".
# cookbooks/cos-ledger-client/test/test-binding.rb pins this list.
item_mirror_hosts = %w[pro-dev]

unless Object.const_defined?(:CosLedgerClientBinding)
  binding_path = File.join(File.dirname(__FILE__), "binding.rb")
  eval(File.read(binding_path), nil, binding_path) # rubocop:disable Security/Eval
end

label = node[:profile][:label]
hostname = node[:profile][:hostname]
ledger_binding = ::CosLedgerClientBinding.decide(
  label: label, hostname: hostname, darwin: platform_value(darwin: true, linux: false),
  boundary: node.dig(:cos_ledger_client, :boundary), dual_hosts: dual_hosts, mac_hosts: mac_hosts,
  work_backend: node.dig(:cos_ledger_client, :work_backend),
)
work = ledger_binding[:kind] == "work"
work_backend = ledger_binding[:backend] if work # binding.rb: "files" unless node sets "sqlite" (SH1-678 N1)

backend = ledger_binding[:backend]
session_name = ledger_binding[:session_name]

converge_as_root = run_command("id -u", error: false).stdout.strip == "0"
if converge_as_root
  target_user = client_user
  target_home = run_command("sh -c 'printf %s ~#{client_user}'", error: false).stdout.strip
  target_group = run_command("id -gn #{client_user}", error: false).stdout.strip
  if target_home.empty? || target_home.start_with?("~") || target_group.empty?
    MItamae.logger.warn(
      "cos-ledger-client: running as root but user #{client_user} could not be resolved " \
      "(home=#{target_home.inspect} group=#{target_group.inspect}) — skipping.",
    )
    return
  end
else
  target_user = node[:setup][:user]
  target_home = node[:setup][:home]
  target_group = node[:setup][:group]
end

# WORK-HOST OVERLAY (plan-v2 3.2, decision 22): every host, skipped ones included, gets the list of work hosts
# by short host name in ~/.config/deskstack/work-hosts.json (0644). The chief-of-staff scripts read it
# through cos_site.py: a host the file does not list counts as personal, and a missing or broken file makes the
# host a work host (no remote reads, no dual mirror, no s3 blobs). The scripts carry no host names of their own.
site_dir = "#{target_home}/.config/deskstack"
directory "#{target_home}/.config" do
  owner target_user
  group target_group
end
directory site_dir do
  owner target_user
  group target_group
  mode "755"
end
file "#{site_dir}/work-hosts.json" do
  content JSON.pretty_generate({ "schema" => 1, "work_hosts" => ::CosLedgerClientBinding.work_hosts }) + "\n"
  owner target_user
  group target_group
  mode "644"
end

# ITEM MIRROR (plan-v2 4.6, decision 18, M1; step S4). "items": "metadata" makes the chief-of-staff scripts mirror
# an item's metadata (state, dates, counts, never its title, people, options or links) to the ledger service; without
# it nothing of an item leaves the host. binding.rb items_option decides: a personal dual host listed in
# item_mirror_hosts whose work-host overlay does not list it. The overlay is read here, before this converge writes
# the file above, so a host whose overlay is missing or broken now gets no "items" on this converge and is decided
# again on the next one: the direction that keeps data on the host. The scripts read the same file again at run
# time (ledger_client), so a host they count as work sends nothing even with the key. The personal setter below
# writes the value and removes the key when it is nil; a work config is rewritten whole and never has one.
overlay_text = begin
  File.read("#{site_dir}/work-hosts.json")
rescue StandardError
  nil
end
items = ::CosLedgerClientBinding.items_option(
  binding: ledger_binding, names: [label, hostname],
  enabled: item_mirror_hosts.include?(ledger_binding[:mac] || hostname), overlay: overlay_text
)

if ledger_binding[:kind] == "skip"
  MItamae.logger.warn("cos-ledger-client: host '#{hostname}' (label=#{label.inspect}): #{ledger_binding[:reason]} — skipping.")
  return
end

config_dir = "#{target_home}/.config/cos-ledger"
config_path = "#{config_dir}/config.json"
state_dir = "#{target_home}/.local/state/cos-ledger"

# The "blobs" the config holds now (nil when there is no readable config), and the one it gets (BLOBS OPTION).
existing_blobs = begin
  JSON.parse(File.read(config_path))["blobs"]
rescue StandardError
  nil
end
blobs = ::CosLedgerClientBinding.blobs_option(attribute: node.dig(:cos_ledger_client, :blobs),
                                              existing: existing_blobs, kind: ledger_binding[:kind])

# LEDGER ROOT (plan-v2 4.4 L1, step S6, decision 17; both boundaries). The ledger's new place is
# ~/.local/state/deskstack/ledger. This converge does the first half of the move: the new place becomes a relative
# link to the old directory (../chief-of-staff), and the client config names it as "ledger_root". Every path then
# leads to the same directory and no record moves. The second half, the rename (ledger_move.py --apply), is a step
# per host the owner runs: docs/runbook/ledger-move.md. The hooks and bin/cos-controller find the same root.
# The config names the new place only when it is that ledger after this converge (binding.rb
# ledger_root_plan): while a config names a "ledger_root" the stores refuse to create a missing root, so a host
# never holds a "ledger_root" that leads nowhere. The link step runs before any config resource and fails the
# converge if the place changed after the plan was made, so no config resource runs then. Two ledgers, or a
# state ledger_move.py has no step for, are refused: nothing is linked, the converge logs an error, and an
# existing "ledger_root" is kept (removing it would let a store start an empty ledger). No ledger at either place
# makes nothing. Rollback before the rename: revert, converge, then drop the link and "ledger_root" by hand, or
# keep them (the scripts read the link as the same ledger).
ledger_place = "#{target_home}/.local/state/deskstack/ledger"
legacy_place = "#{target_home}/.local/state/chief-of-staff"
ledger_plan = ::CosLedgerClientBinding.ledger_root_plan(new: ledger_place, old: legacy_place)
if ledger_plan[:action] == "refuse"
  MItamae.logger.error("cos-ledger-client: the ledger root is not linked and ledger_root is not written: " \
                       "#{ledger_plan[:reason]} (ledger_move.py --check shows the state; docs/runbook/ledger-move.md)")
end
existing_ledger_root = begin
  JSON.parse(File.read(config_path))["ledger_root"]
rescue StandardError
  nil
end
ledger_root = ledger_plan[:ledger_root] ? ledger_place : existing_ledger_root

if ledger_plan[:action] == "link"
  directory File.dirname(ledger_place) do
    owner target_user
    group target_group
    mode "700"
  end

  # Fails, and so stops the converge before the config, when the places changed since the plan: the old
  # directory is gone, or anything is at the new place (os.symlink never replaces).
  link_ledger = <<~PY.strip
    import os, sys
    new, old = sys.argv[1], sys.argv[2]
    if os.path.islink(old) or not os.path.isdir(old):
        sys.exit("cos-ledger-client: %s is no longer a directory; nothing linked" % old)
    os.symlink("../chief-of-staff", new)
  PY
  execute "link the ledger root #{ledger_place} to its directory" do
    command "python3 -I -c '#{link_ledger}' #{ledger_place} #{legacy_place}"
    user target_user if converge_as_root
  end
end

# SECRETARY STATE (plan-v2 4.5 step 4, step S4; both boundaries). deskstack's secretary keeps its items in
# DESKSTACK_HOME/ledger.jsonl (DESKSTACK_HOME = ~/.local/state/deskstack, the ledger's parent) until its config.json
# names a unified ledger root, {"ledger": {"root": <path>}} (deskstack lib/deskstack/ledger.py). This step moves the
# secretary onto the unified ledger once, under the secretary's own lock (DESKSTACK_HOME/ledger.lock):
#   1. the rows of ledger.jsonl become item events through the kernel (ledger_import.secretary_item_events, which
#      refuses a row it cannot read; nothing is written then);
#   2. the item_id count of ledger.jsonl must equal the number of items those events project (a row of an item that
#      was never opened makes them differ);
#   3. into a unified ledger that holds no item, ledger_import.import_secretary appends them from a copy of the bytes
#      read in 1, so a row appended meanwhile is neither half read nor counted;
#   4. the count check: the item_id count of ledger.jsonl equals the item count of the unified ledger as the
#      secretary will read it (ledger_store.open_items on the resolved root, SQLite on a work host that runs it),
#      and every item projects the same;
#   5. only then config.json gets "ledger": {"root": <the new place>}, written atomically (0600), other keys kept.
# A failed step stops the converge with its reason before 5: ledger.jsonl is only read (never moved, rewritten or
# chmodded: deskstack's outbound.py still appends to it), the secretary keeps working on it, and the next converge
# tries again. A unified ledger that already holds items (a run that stopped after 3) gets no second import; 4 and 5
# decide. Once config.json names a root, by this step or by hand, not_if skips the step: a second converge changes
# nothing. The root is passed resolved: the kernel's files store refuses a path through a link (the S6 alias).
secretary_home = File.dirname(ledger_place)
cos_scripts = "#{target_home}/.agents/skills/chief-of-staff/scripts"
import_secretary = <<~PY.strip
  import fcntl, json, os, sys, tempfile
  home, place, client, scripts, target = sys.argv[1:6]
  settings, source = os.path.join(home, "config.json"), os.path.join(home, "ledger.jsonl")
  def stop(reason):
      sys.exit("cos-ledger-client: secretary ledger not imported, config.json ledger.root not written: " + reason)
  def read_settings():
      if not os.path.exists(settings):
          return {}
      with open(settings, encoding="utf-8") as stream:
          config = json.load(stream)
      if not isinstance(config, dict):
          stop(settings + " is not a JSON object")
      return config
  os.environ["COS_LEDGER_CONFIG"] = client
  sys.path.insert(0, scripts)
  import ledger_import, ledger_model, ledger_store
  lock = os.open(os.path.join(home, "ledger.lock"), os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
  fcntl.flock(lock, fcntl.LOCK_EX)
  if "ledger" in read_settings():
      sys.exit(0)
  data = b""
  if os.path.exists(source):
      with open(source, "rb") as stream:
          data = stream.read()
  lines = data.decode("utf-8").splitlines(keepends=True)
  try:
      events, _skipped = ledger_import.secretary_item_events(lines)
  except ledger_model.Rejected as error:
      stop("ledger_import cannot read %s: %s" % (source, error))
  ids = {json.loads(line).get("item_id") for line in lines}
  want = ledger_model.project_items(events)
  if len(want) != len(ids):
      stop("%s names %d item ids but opens %d items" % (source, len(ids), len(want)))
  root = os.path.realpath(place)
  def unified():
      return ledger_store.open_items(root).items()
  if want and not unified():
      with tempfile.NamedTemporaryFile(dir=home, prefix=".ledger-import-", suffix=".jsonl") as copy:
          copy.write(data)
          copy.flush()
          spec = target if target.startswith("sqlite:") else "files:" + root
          ledger_import.import_secretary(copy.name, ledger_import.open_item_target(spec))
  have = unified()
  if len(have) != len(ids):
      stop("count check: %s has %d item ids, the unified ledger %s has %d items" % (source, len(ids), root, len(have)))
  if have != want:
      stop("the items of the unified ledger %s differ from those of %s" % (root, source))
  config = read_settings()
  config["ledger"] = {"root": place}
  fd, tmp = tempfile.mkstemp(prefix=".config-", dir=home)
  with os.fdopen(fd, "w", encoding="utf-8") as out:
      os.fchmod(out.fileno(), 0o600)
      json.dump(config, out, indent=2, ensure_ascii=False)
      print(file=out)
  os.replace(tmp, settings)
PY
declare_secretary_import = lambda do |target|
  execute "import the secretary ledger into the unified ledger" do
    command "python3 -I -B -c '#{import_secretary}' #{secretary_home} #{ledger_place} #{config_path} #{cos_scripts} #{target}"
    user target_user if converge_as_root
    only_if "test -d #{ledger_place} && test -f #{cos_scripts}/ledger_import.py"
    not_if "python3 -I -c 'import json,os,sys; p=sys.argv[1]; " \
           "sys.exit(0 if os.path.exists(p) and \"ledger\" in json.load(open(p)) else 1)' #{secretary_home}/config.json"
  end
end

if work
  directory "#{target_home}/.config" do
    owner target_user
    group target_group
  end

  # SqliteItemStore refuses a database below a group- or world-accessible directory of the user's own
  # between the home and the file (design 4.3, item_store._private_path), so ~/.local and ~/.local/state
  # are 0700 on a work host, like the two ledger directories.
  ["#{target_home}/.local", "#{target_home}/.local/state", config_dir, state_dir].each do |dir|
    directory dir do
      owner target_user
      group target_group
      mode "700"
    end
  end

  # The whole file is rewritten, so a personal field left by hand never survives a converge; "blobs" alone is
  # carried over or set (BLOBS OPTION).
  work_config = { "backend" => work_backend, "boundary" => "work",
                  "path" => "~/.local/state/cos-ledger/ledger.sqlite3", "schema" => 1 }
  work_config["blobs"] = blobs if blobs
  work_config["ledger_root"] = ledger_root if ledger_root
  file config_path do
    content JSON.pretty_generate(work_config) + "\n"
    owner target_user
    group target_group
    mode "600"
  end

  # After the config: on backend sqlite the secretary's items go to the work host's SQLite store.
  if ledger_plan[:ledger_root]
    declare_secretary_import.call(work_backend == "sqlite" ? "sqlite:#{state_dir}/ledger.sqlite3" : "files")
  end

  MItamae.logger.info("cos-ledger-client: host '#{hostname}' (label=#{label.inspect}) is on the work boundary — " \
                      "local #{work_backend} ledger, no AWS, no timer.")
  return
end

aws_config = JSON.parse(File.read(File.join(File.dirname(__FILE__), "..", "ssh-keys", "files", "aws-config.json")))
aws_profile = ledger_binding[:source_profile] || aws_config["aws_profile"]
aws_region = aws_config["aws_region"]

unit_dir = "#{target_home}/.config/systemd/user"
config_temp_path = "#{node[:setup][:root]}/cos-ledger-client-config.json"

directory node[:setup][:root] do
  mode "755"
end

personal_dirs = ["#{target_home}/.config", "#{target_home}/.local", "#{target_home}/.local/state"]
personal_dirs += ["#{target_home}/.config/systemd", unit_dir] if ledger_binding[:timer]
personal_dirs.each do |dir|
  directory dir do
    owner target_user
    group target_group
  end
end

[config_dir, state_dir].each do |dir|
  directory dir do
    owner target_user
    group target_group
    mode "700"
  end
end

# The SSM value is {"functions": {control, read, work}, "region", "roles": {...}};
# the client config renames functions to urls (design 4.4) and adds the boundary,
# backend, base profile and session name, and on a Mac the owner qualifier
# (owner_host, M11; takeover.py and placement.py read it).
render_config = <<~PY.strip
  import json, sys
  s = json.load(sys.stdin)
  config = {"schema": 1, "boundary": "personal", "backend": sys.argv[3], "region": s["region"],
            "urls": s["functions"], "roles": s["roles"], "source_profile": sys.argv[1],
            "session_name": sys.argv[2]}
  if len(sys.argv) > 4:
      config["owner_host"] = sys.argv[4]
  json.dump(config, sys.stdout, indent=2, sort_keys=True)
  print()
PY
owner_host_arg = ledger_binding[:owner_host] ? " #{ledger_binding[:owner_host]}" : ""
config_markers = ['"urls"', '"session_name": "' + session_name + '"', '"source_profile"']
config_markers << '"owner_host": "' + ledger_binding[:owner_host] + '"' if ledger_binding[:owner_host]

require_external_auth(
  tool_name: "AWS SSM access for /cos-ledger/client-config (profile=#{aws_profile}, region=#{aws_region})",
  check_command: "aws ssm get-parameter --name /cos-ledger/client-config --query Parameter.Name " \
                 "--output text --profile #{aws_profile} --region #{aws_region} >/dev/null 2>&1",
  instructions: "Profile #{aws_profile} needs ssm:GetParameter on /cos-ledger/client-config, which " \
                "home-monitor cos-ledger.tf grants to the fleet user of each ledger host. Then press Enter to retry.",
  skip_if: -> { file_has_all?(config_path, config_markers) },
) do
  execute "generate cos-ledger client config" do
    command <<~SH
      set -e
      umask 077
      aws ssm get-parameter --name /cos-ledger/client-config --query Parameter.Value --output text \\
        --profile #{aws_profile} --region #{aws_region} \\
        | python3 -I -c '#{render_config}' #{aws_profile} #{session_name} #{backend}#{owner_host_arg} > #{config_temp_path}
      test -s #{config_temp_path}
    SH
  end
end

# The config holds no secret (URLs, role ARNs, a profile name), but it is
# produced at converge time; `sensitive` keeps its diff out of the runner log
# all the same (lint-cookbooks check 15).
remote_file config_path do
  source config_temp_path
  owner target_user
  group target_group
  mode "600"
  sensitive true
  only_if "test -s #{config_temp_path}"
end

file config_temp_path do
  action :delete
  only_if "test -f #{config_temp_path}"
end

# The generator above is skipped once a config exists, so the backend of an
# existing config is set here, locally and atomically (0600 kept), whenever it
# differs from the host's entry in dual_hosts, and so are "blobs" (BLOBS OPTION;
# argv[3] is its JSON, null for none) and "items" (ITEM MIRROR; argv[4], the
# same). One write sets all three, so the backend and "items" never disagree
# (ledger_store refuses "items" without backend "dual").
set_backend = <<~PY.strip
  import json, os, sys, tempfile
  path, backend = sys.argv[1], sys.argv[2]
  options = {"blobs": json.loads(sys.argv[3]), "items": json.loads(sys.argv[4])}
  config = json.load(open(path))
  if config.get("backend") == backend and all(config.get(key) == value for key, value in options.items()):
      sys.exit(0)
  config["backend"] = backend
  for key, value in options.items():
      config.pop(key, None)
      if value is not None:
          config[key] = value
  fd, tmp = tempfile.mkstemp(prefix=".config-", dir=os.path.dirname(path))
  with os.fdopen(fd, "w") as out:
      os.fchmod(out.fileno(), 0o600)
      json.dump(config, out, indent=2, sort_keys=True)
      print(file=out)
  os.replace(tmp, path)
PY

blobs_json = "'#{JSON.generate(blobs).gsub("'") { "'\\''" }}'" # one shell word (no Shellwords in mruby)
items_json = items ? "'\"#{items}\"'" : "null" # items is nil or ITEM_MIRROR, a word without quotes
execute "set cos-ledger client backend #{backend}" do
  command "python3 -I -c '#{set_backend}' #{config_path} #{backend} #{blobs_json} #{items_json}"
  user target_user unless ledger_binding[:mac] # a Mac applies as the workstation user itself
  only_if "test -f #{config_path}"
  not_if "python3 -I -c 'import json,sys; c=json.load(open(sys.argv[1])); " \
         "sys.exit((c.get(\"backend\"), c.get(\"blobs\"), c.get(\"items\")) != " \
         "(sys.argv[2], json.loads(sys.argv[3]), json.loads(sys.argv[4])))' " \
         "#{config_path} #{backend} #{blobs_json} #{items_json}"
end

# LEDGER ROOT: the config names the new place, in place and atomically (0600 kept), when the plan says it is the
# ledger after this converge. The link step above ran first; only_if checks again that the place leads to a
# directory, so a config never names a root that is not there. A refused or empty plan declares nothing here, so
# an existing "ledger_root" stays.
if ledger_plan[:ledger_root]
  set_ledger_root = <<~PY.strip
    import json, os, sys, tempfile
    path, root = sys.argv[1], sys.argv[2]
    config = json.load(open(path))
    if config.get("ledger_root") == root:
        sys.exit(0)
    config["ledger_root"] = root
    fd, tmp = tempfile.mkstemp(prefix=".config-", dir=os.path.dirname(path))
    with os.fdopen(fd, "w") as out:
        os.fchmod(out.fileno(), 0o600)
        json.dump(config, out, indent=2, sort_keys=True)
        print(file=out)
    os.replace(tmp, path)
  PY
  execute "set cos-ledger client ledger_root" do
    command "python3 -I -c '#{set_ledger_root}' #{config_path} #{ledger_place}"
    user target_user unless ledger_binding[:mac] # a Mac applies as the workstation user itself
    only_if "test -f #{config_path} && test -d #{ledger_place}"
    not_if "python3 -I -c 'import json,sys; sys.exit(json.load(open(sys.argv[1])).get(\"ledger_root\") != sys.argv[2])' " \
           "#{config_path} #{ledger_place}"
  end
end

# After the config names the ledger root (so no store starts a missing root) and before a Mac returns below.
declare_secretary_import.call("files") if ledger_plan[:ledger_root]

# The import timer is systemd and runs only on personal Linux hosts; a Mac stops here.
unless ledger_binding[:timer]
  MItamae.logger.info("cos-ledger-client: personal Mac '#{ledger_binding[:mac]}' — config only (backend #{backend}), no timer.")
  return
end

%w[cos-ledger-import.service cos-ledger-import.timer].each do |unit|
  remote_file "#{unit_dir}/#{unit}" do
    source "files/systemd/#{unit}"
    owner target_user
    group target_group
    mode "644"
    notifies :run, "execute[reload cos-ledger-import timer]"
  end
end

activate = <<~SH.strip
  sh -c '
    XDG_RUNTIME_DIR=/run/user/$(id -u)
    export XDG_RUNTIME_DIR
    if [ ! -S "$XDG_RUNTIME_DIR/bus" ]; then
      echo "WARN: no systemd user bus for $(id -un); cos-ledger-import.timer not activated (log in or enable linger, then re-apply)" >&2
      exit 0
    fi
    systemctl --user daemon-reload &&
      systemctl --user enable cos-ledger-import.timer &&
      systemctl --user restart cos-ledger-import.timer
  '
SH

# First activation; the enable symlink is the durable marker. The import does
# not start here: the timer's first run comes OnActiveSec after activation.
execute "activate cos-ledger-import timer" do
  command activate
  user target_user
  only_if "test -f #{config_path}"
  not_if "test -L #{unit_dir}/timers.target.wants/cos-ledger-import.timer"
end

execute "reload cos-ledger-import timer" do
  command activate
  user target_user
  action :nothing
  only_if "test -f #{config_path}"
end
