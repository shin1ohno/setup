# frozen_string_literal: true
#
# Which cos-ledger-client binding a host gets (design 5898e407e00a4d22 sections 4.4, 9.6, 9.7, 13 M4w/M6/M11).
# Pure: no resource, no command, no node access, so cookbooks/cos-ledger-client/test/test-binding.rb runs the
# same code the recipe runs (default.rb loads this file with eval, as converge.rb loads lib/fleet).
#
#   CosLedgerClientBinding.decide(label:, hostname:, darwin:, boundary:, dual_hosts:, mac_hosts:, work_backend: nil)
#
# returns one Hash:
#   {kind: "work", backend: "files" | "sqlite"}      work boundary: local config, nothing personal
#   {kind: "skip", reason: ...}                      nothing is rendered; the scripts stay on files
#   {kind: "personal", platform:, mac:, session_name:, source_profile:, owner_host:, backend:, timer:}
#
# Order matters and each step is a guard:
# 1. A work label, a work hostname or the boundary attribute "work" is the work boundary, on any platform.
#    The attribute can only add the work boundary; nothing here makes a work host personal.
#    The work backend is node[:cos_ledger_client][:work_backend], "files" when unset (SH1-678 N1): "sqlite"
#    is the M4w flip that needs a quiesce, freeze and ledger_import first (default.rb), so it is never a
#    default; a work host stays on files until sqlite is chosen explicitly. Any other value raises.
#    On a Mac (darwin.rb applies to work-pro) the work binding needs work_backend set explicitly; without it
#    the work Mac is skipped (no config at all) and stays on files, so including this cookbook from
#    darwin.rb renders nothing on work-pro's next apply.
# 2. Excluded labels (air) get nothing.
# 3. A Mac (darwin) is personal only when its name is listed in mac_hosts (M11). Its name is the host-profile
#    label (neo) or, without a label, the short hostname (mini): a Mac's gethostname is not stable, so the
#    label wins (memory-mirror does the same). Any other Mac, listed or not elsewhere, is skipped and keeps no
#    config (ledger_store and ledger_client read an absent config as files). A Mac's session name and owner
#    qualifier are mac.<name>, the only session names the controller role's trust allows for the Macs'
#    user/sh1admin principal (home-monitor cos-ledger.tf; design 9.2), its base profile is the `aws login`
#    profile "default" (design 9.6), and it gets no import timer (systemd; the importer runs on pro-dev).
# 4. Every other host is a personal Linux host (M5/M6): session name = host name; source_profile nil means
#    the fleet profile of ssh-keys/files/aws-config.json, which the recipe reads only for personal hosts.
#
#   CosLedgerClientBinding.blobs_option(attribute:, existing:, kind:)
#
# returns the "blobs" value (M10) the config should hold after the converge, or nil for none (default.rb):
#   attribute false   nil: the option is removed (the M10 rollback)
#   attribute nil     existing when it is a Hash: a hand-set option survives the converge (SH1-687); its fields
#                     are checked by ledger_store.blob_settings at run time, which fails closed
#   attribute Hash    the attribute, stringified: fields store/dir/limit only, store "local" or "s3", and on
#                     the work boundary "local" only (s3 sends data to the personal account, design 9.7)
#
#   CosLedgerClientBinding.ledger_root_plan(new:, old:)
#
# returns what the converge does about the ledger root's new place (plan-v2 step S6; see the method). It reads
# the two places, the only part of this file that looks at the host; test/test-ledger-root.rb runs it on real
# directories.
#
#   CosLedgerClientBinding.items_option(binding:, names:, enabled:, overlay:)
#
# returns the "items" value (plan-v2 4.6, decision 18, M1; step S4) a personal config holds after the converge:
# "metadata" or nil for none (see the method). overlay is the text of the host's work-host overlay as the
# recipe read it, nil when there is none.
module ::CosLedgerClientBinding
  EXCLUDED_LABELS = %w[air].freeze
  WORK_LABELS = %w[work-pro sh1-cloud work-claude].freeze
  WORK_HOSTNAMES = %w[dgyk09tw31 sh1-dev-instance-1].freeze # host-profile's hostname_override of work-pro, sh1-cloud
  MAC_NAME = /\A[a-z][a-z0-9-]{0,30}\z/
  MAC_PROFILE = "default"
  WORK_BACKENDS = %w[files sqlite].freeze
  DEFAULT_WORK_BACKEND = "files" # SH1-678 N1: sqlite only when chosen explicitly
  BLOB_FIELDS = %w[store dir limit].freeze # ledger_store.BLOB_KEYS
  BLOB_STORES = %w[local s3].freeze
  ITEM_MIRROR = "metadata" # ledger_store.ITEM_MIRROR_MODES: what a host may mirror of an item (M1)

  # Short host names the work-host overlay (~/.config/deskstack/work-hosts.json) lists: every work label
  # and work hostname. The chief-of-staff scripts take the work boundary from that file only (plan-v2 3.2).
  def self.work_hosts
    (WORK_LABELS + WORK_HOSTNAMES).uniq.sort
  end

  # The short host names a work-host overlay lists, lowercased, when its text has the shape the scripts accept
  # (cos_site.read_overlay): a JSON object with exactly "schema" 1 and "work_hosts", a list of non-empty strings.
  # nil for a missing overlay (text nil) or any other text: the scripts then count the host as a work host.
  def self.overlay_work_hosts(text)
    return nil unless text.is_a?(String)

    overlay = begin
      JSON.parse(text)
    rescue StandardError
      return nil
    end
    return nil unless overlay.is_a?(Hash) && overlay.keys.sort == %w[schema work_hosts] && overlay["schema"] == 1

    hosts = overlay["work_hosts"]
    return nil unless hosts.is_a?(Array) && hosts.all? { |host| host.is_a?(String) && !host.empty? }

    hosts.map(&:downcase)
  end

  # plan-v2 4.6 (decision 18, M1), step S4: "metadata" only when every guard holds, else nil (no "items" key).
  # 1. The binding is personal and its backend is "dual" (ledger_store.check_boundary refuses "items" on a work
  #    config and without "dual", so a work host, a skipped host and a files host never get it).
  # 2. The owner enabled the host (item_mirror_hosts in default.rb).
  # 3. The host's work-host overlay is there and well formed (overlay_work_hosts), and lists none of the host's
  #    names (label and short hostname): the same file the scripts read, so a host they count as work, or whose
  #    overlay is missing or broken, gets no "items" either.
  def self.items_option(binding:, names:, enabled:, overlay:)
    return nil unless binding[:kind] == "personal" && binding[:backend] == "dual"
    return nil unless enabled

    work_hosts = overlay_work_hosts(overlay)
    return nil if work_hosts.nil?

    short = names.compact.map { |name| name.to_s.downcase.split(".").first.to_s }.reject(&:empty?)
    return nil if short.empty? || short.any? { |name| work_hosts.include?(name) }

    ITEM_MIRROR
  end

  def self.blobs_option(attribute:, existing:, kind:)
    return nil if attribute == false
    return (existing.is_a?(Hash) ? existing : nil) if attribute.nil?
    raise "cos-ledger-client: blobs must be a Hash or false, not #{attribute.inspect}" unless attribute.is_a?(Hash)

    value = {}
    attribute.each { |key, field| value[key.to_s] = field }
    unknown = value.keys - BLOB_FIELDS
    raise "cos-ledger-client: unknown blobs field #{unknown.join(", ")}" unless unknown.empty?
    unless BLOB_STORES.include?(value["store"])
      raise "cos-ledger-client: blobs store must be \"local\" or \"s3\", not #{value["store"].inspect}"
    end
    raise "cos-ledger-client: a work host may only use blobs store \"local\"" if kind == "work" && value["store"] != "local"

    value
  end

  # plan-v2 4.4 L1 (step S6, decision 17): what the converge does about the ledger root, from what is at the
  # ledger's new place (new, ~/.local/state/deskstack/ledger) and its old place (old, ~/.local/state/chief-of-staff)
  # now. Reads the two places and nothing else.
  #   {action: "link", ledger_root: true}   new becomes a relative link to the old directory, then the config
  #                                         names new as its "ledger_root"
  #   {action: "none", ledger_root: true}   already one ledger: new links to old (aliased), old links to new
  #                                         (moved), or new is the directory and old is absent
  #   {action: "none", ledger_root: false}  no ledger at either place: nothing is made (the scripts start one at
  #                                         new on their first write)
  #   {action: "refuse", ledger_root: false, reason:}  two ledgers, or a state ledger_move.py has no step for:
  #                                         nothing is made and no "ledger_root" is written
  def self.ledger_root_plan(new:, old:)
    kinds = [place_kind(new), place_kind(old)]
    case kinds
    when %w[absent dir] then { action: "link", ledger_root: true }
    when %w[absent absent] then { action: "none", ledger_root: false }
    when %w[dir absent] then { action: "none", ledger_root: true }
    when %w[link dir], %w[dir link]
      link, target = kinds.first == "link" ? [new, old] : [old, new]
      return { action: "none", ledger_root: true } if File.realpath(link) == File.realpath(target)

      { action: "refuse", ledger_root: false, reason: "#{link} is a link that does not lead to #{target}" }
    when %w[dir dir]
      { action: "refuse", ledger_root: false, reason: "two ledgers: #{new} and #{old} are both directories" }
    else
      { action: "refuse", ledger_root: false, reason: "#{new} is #{kinds.first} and #{old} is #{kinds.last}" }
    end
  end

  # "absent", "dir" (a directory), "link" (a link that leads to a directory) or "other" (anything else, a link
  # that leads nowhere included).
  def self.place_kind(path)
    return "absent" unless File.symlink?(path) || File.exist?(path)
    return "other" unless File.directory?(path)

    File.symlink?(path) ? "link" : "dir"
  end

  def self.decide(label:, hostname:, darwin:, boundary:, dual_hosts:, mac_hosts:, work_backend: nil)
    if WORK_LABELS.include?(label) || WORK_HOSTNAMES.include?(hostname) || boundary == "work"
      if darwin && work_backend.nil?
        return { kind: "skip", reason: "work Mac: no node[:cos_ledger_client][:work_backend] is set, so its " \
                                       "ledger stays on files (the M4w flip is explicit; quiesce and import first)" }
      end
      backend = work_backend || DEFAULT_WORK_BACKEND
      unless WORK_BACKENDS.include?(backend)
        raise "cos-ledger-client: work_backend must be \"sqlite\" or \"files\", not #{backend.inspect}"
      end

      return { kind: "work", backend: backend }
    end
    return { kind: "skip", reason: "excluded label #{label}" } if EXCLUDED_LABELS.include?(label)

    if darwin
      name = label || hostname
      unless mac_hosts.include?(name)
        return { kind: "skip", reason: "personal Mac #{name.inspect} is not listed in mac_hosts (M11)" }
      end
      raise "cos-ledger-client: Mac name #{name.inspect} is not a host label" unless name.to_s =~ MAC_NAME

      return { kind: "personal", platform: "darwin", mac: name, session_name: "mac.#{name}",
               source_profile: MAC_PROFILE, owner_host: "mac.#{name}",
               backend: dual_hosts.include?(name) ? "dual" : "files", timer: false }
    end

    { kind: "personal", platform: "linux", mac: nil, session_name: hostname, source_profile: nil,
      owner_host: nil, backend: dual_hosts.include?(hostname) ? "dual" : "files", timer: true }
  end
end
