# frozen_string_literal: true
#
# Mask systemd units that are structurally non-functional in a PVE LXC
# (privileged or unprivileged). These are units whose ExecStart depends on
# operations the LXC cgroup/namespace boundary forbids (mounting filesystems,
# allocating kernel hugepages, loading udev rules, opening real getty TTYs,
# etc.).
#
# Unlike hardening-related failures (handled by lxc-systemd-hardening-fix),
# these units cannot be made to start by editing their service file. Masking
# removes them from `systemctl --failed` and lets `is-system-running`
# return `running` instead of `degraded`.
#
# journald is the exception: it is NOT structurally unsupported. #365 masked
# it on every CT; it is now restored by default and privileged CTs stay masked.
# See the journald section below.
#
# Why masking is safe in an LXC:
#   - mount units (dev-*.mount, run-lock.mount, tmp.mount): the LXC has its
#     own /run and /tmp tmpfs already populated by the container runtime; the
#     systemd-managed mount units usually cannot mount over them (CT 116 is an
#     exception: run-lock.mount and tmp.mount are mounted there, so the mask
#     loop masks mounts without --now). NOTE: /run/lock is
#     NOT a host bind-mount — it is created as a 1777 dir on the /run tmpfs by
#     systemd-tmpfiles-setup.service (which therefore must NOT be masked; see
#     the unmask step below).
#   - getty: LXC has no real TTY; `pct enter` and SSH bypass them entirely
#   - networkd: LXC inherits its veth from the host; in-LXC networkd would
#     conflict with the host-side network config
#   - sysctl, udev, systemd-tmpfiles-setup-dev*: host owns /dev + sysctl for
#     LXC guests. Only the -dev tmpfiles variants are masked — the plain
#     systemd-tmpfiles-setup.service must run (it creates /run/lock et al.).
#
# journald (restored by default; privileged CTs stay masked):
#   #365 masked it on the belief that the PVE host's journald captures
#   container output. It does not: pve-container@.service runs lxc-start with
#   StandardOutput=null, and `journalctl --machine=<vmid>` on the host fails
#   (both verified 2026-11-29). With journald masked, every service's stdout
#   and stderr in the CT goes to /dev/null, and elastic-agent's journald input
#   (cookbooks/elastic-agent) has had nothing to read since 2026-05-16: the
#   last 7 days of logs-system.journal held 0 documents from any agent LXC.
#   journald runs normally in an unprivileged CT (CT 116 apm-server, which
#   never includes this cookbook, has run it since 2026-06).
#
#   `node[:lxc_journald][:enabled]` defaults to true (canary CT 103 ran it
#   for 24 h from 2026-11-29 with every entry reaching ES). The cookbook then
#   keeps the journald units off the mask list, unmasks them, installs a
#   size-cap drop-in (/etc/systemd/journald.conf.d/50-lxc-size-cap.conf,
#   values in node[:lxc_journald]) and starts journald.
#   A privileged CT (uid_map `0 0 4294967295`, i.e. CT 100 roon) keeps
#   journald masked regardless of the attribute. A CT opts out by setting
#   `node.reverse_merge!(lxc_journald: { enabled: false })` in its
#   pve/lxc-<name>.rb before lxc_entry: the next converge masks and stops
#   journald again and deletes the drop-in. Services that were already
#   running when journald started keep their stdout on /dev/null until they
#   restart; the owner restarts them per CT, this cookbook does not.
#
# Unused-by-design units also masked:
#   - postfix.service: every LXC in the fleet (Roon, monitoring,
#     application LXCs) has no need for local mail delivery. CT 111
#     (monitoring) had postfix in a failed exit=1 state for 5 days;
#     CT 100 had it hardening-strip-started but unused. Masking on
#     all LXCs is simpler than keeping per-LXC postfix configs.
#
# References: ~/.claude/docs/pve-lxc-detail.md, PR #363 (sibling cookbook).
#
# OS gate (darwin skip) now lives at the include site (roles/lxc-core).
# The container guard below is a SEPARATE concern and stays here.

# Only run inside an LXC container. lxc-core role (which includes this
# cookbook) is shared with the bare-metal PVE host (pve/pve-host.rb)
# which needs these units for normal operation — do NOT mask them
# there. `systemd-detect-virt --container` returns "lxc" inside an
# LXC and "none" on bare metal.
return unless `systemd-detect-virt --container 2>/dev/null`.strip == "lxc"

UNITS_TO_MASK = %w(
  dev-hugepages.mount
  dev-mqueue.mount
  run-lock.mount
  tmp.mount
  console-getty.service
  container-getty@1.service
  container-getty@2.service
  systemd-network-generator.service
  systemd-networkd.service
  systemd-sysctl.service
  systemd-tmpfiles-clean.service
  systemd-tmpfiles-setup-dev-early.service
  systemd-tmpfiles-setup-dev.service
  systemd-udev-load-credentials.service
  systemd-networkd.socket
  postfix.service
).freeze

# --- journald: restored by default; privileged CTs stay masked -------------
# Defaults only (reverse_merge!): a pve/lxc-<name>.rb that sets
# node[:lxc_journald] before lxc_entry wins (an opt-out, or a larger cap).
# The cap is sized from each CT's free root-fs space (smallest: 2.2 GB free on
# the 4 GB CTs) and the pre-mask journal growth (1.5-32 MB/day, upper bound),
# both read on 2026-11-29: 128 MB keeps months on the quiet CTs; the noisiest
# CT (104) overrides it to 512M in pve/lxc-pro-dev.rb.
node.reverse_merge!(
  lxc_journald: {
    enabled: true,
    system_max_use: "128M",   # hard cap of /var/log/journal
    system_keep_free: "512M", # journald stops growing when the fs has less free
    runtime_max_use: "32M",   # /run/log/journal before the flush to /var
  },
)

JOURNALD_UNITS = %w(
  systemd-journald.socket
  systemd-journald-dev-log.socket
  systemd-journald.service
  systemd-journal-flush.service
).freeze
JOURNALD_DROPIN = "/etc/systemd/journald.conf.d/50-lxc-size-cap.conf"

# A privileged CT maps container root to host root (`0 0 4294967295`). CT 100
# (roon) is the only one; it stays out of the restore although the attribute
# defaults to true, because nothing about journald there has been verified.
# This is the expected state on every converge there, so it logs at info.
uid_map = File.exist?("/proc/self/uid_map") ? File.read("/proc/self/uid_map").split : []
privileged_ct = uid_map == %w(0 0 4294967295)
restore_journald = node[:lxc_journald][:enabled] == true && !privileged_ct
if node[:lxc_journald][:enabled] == true && privileged_ct
  MItamae.logger.info("lxc-mask-unsupported-units: privileged CT; journald stays masked despite node[:lxc_journald][:enabled]")
end

units_to_mask = restore_journald ? UNITS_TO_MASK : UNITS_TO_MASK + JOURNALD_UNITS

# Postfix is an installed Debian package, not a built-in systemd unit.
# Debian's postfix package writes its unit file directly to
# /etc/systemd/system/postfix.service (rather than /lib/systemd/system/
# where most packages put theirs). `systemctl mask` then fails with
# "File '/etc/systemd/system/postfix.service' already exists" because
# the target slot for the /dev/null symlink is occupied by the package's
# regular file. Confirmed on CT 100 (roon) 2026-05-17: cycle stuck on
# mitamae_fail until the package was purged AND the unit file removed.
#
# Two-step preparation before the mask loop:
#   1. apt purge if the package is still installed (stops service, removes
#      most config; leaves the systemd unit file because Debian's postfix
#      does NOT list it as a dpkg-managed conffile)
#   2. rm the orphan unit file if it is a regular file (not yet the
#      /dev/null symlink mask --now will create)
#
# Both steps are idempotent — `only_if` gates ensure no-op on hosts that
# have already converged. Re-applies after `daemon-reload` so the mask
# step in the loop below sees a clean slot.
execute "purge postfix package (unused; mask supersedes)" do
  command "DEBIAN_FRONTEND=noninteractive apt-get purge -y postfix"
  user node[:setup][:system_user]
  only_if "dpkg -l postfix 2>/dev/null | grep -q '^ii'"
end

execute "remove orphan postfix.service unit file (left by apt purge)" do
  command "rm -f /etc/systemd/system/postfix.service && systemctl daemon-reload"
  user node[:setup][:system_user]
  only_if "test -f /etc/systemd/system/postfix.service && ! test -L /etc/systemd/system/postfix.service"
end

# Mount units are masked WITHOUT --now: the mask symlink is all that is
# needed (a masked mount is not mounted at the next boot), and the stop half
# of --now is an unmount that fails with "target is busy" whenever any
# process has a file open on the mount. The converge itself always does on
# /run/lock: bin/apply-pve-lxcs and the auto-mitamae runner hold
# `exec 9>/var/lock/auto-mitamae.lock` (/var/lock -> /run/lock) for the whole
# run, and mitamae inherits the fd. CT 116 (apm-server, Debian 13, nesting=1)
# has run-lock.mount and tmp.mount mounted, and its first apply of this
# cookbook (2026-12-08) failed at `mask --now run-lock.mount` after the
# symlink was already created. Leaving the mount in place until the next boot
# is also what keeps /tmp's files for the services already running. Service
# and socket units keep --now so they stop at once.
units_to_mask.each do |unit|
  mask_command = unit.end_with?(".mount") ? "systemctl mask #{unit}" : "systemctl mask --now #{unit}"
  execute "mask #{unit} (non-functional or unused in LXC)" do
    command mask_command
    user node[:setup][:system_user]
    not_if "systemctl is-enabled #{unit} 2>/dev/null | grep -qx 'masked'"
  end
end

if restore_journald
  max_use = node[:lxc_journald][:system_max_use]
  keep_free = node[:lxc_journald][:system_keep_free]
  runtime_max = node[:lxc_journald][:runtime_max_use]
  dropin_body = <<~CONF
    # Managed by shin1ohno/setup cookbooks/lxc-mask-unsupported-units.
    # Size cap for the journald restored by node[:lxc_journald][:enabled].
    [Journal]
    Storage=persistent
    SystemMaxUse=#{max_use}
    SystemKeepFree=#{keep_free}
    RuntimeMaxUse=#{runtime_max}
  CONF

  # The drop-in goes in BEFORE journald starts, so the daemon starts with the
  # cap. A later value change restarts journald only when it is running; journald
  # keeps the services' stdout streams across a restart (fd store in PID 1).
  # The body has no single quote, so the single-quoted printf argument
  # carries it verbatim.
  execute "install journald size cap #{JOURNALD_DROPIN}" do
    command <<~BASH
      set -e
      install -d -m 0755 /etc/systemd/journald.conf.d
      printf '%s' '#{dropin_body}' > #{JOURNALD_DROPIN}.tmp
      chmod 0644 #{JOURNALD_DROPIN}.tmp
      mv #{JOURNALD_DROPIN}.tmp #{JOURNALD_DROPIN}
      if systemctl is-active --quiet systemd-journald.service; then
        systemctl restart systemd-journald.service
        journalctl --vacuum-size=#{max_use}
      fi
    BASH
    user node[:setup][:system_user]
    not_if { File.exist?(JOURNALD_DROPIN) && File.read(JOURNALD_DROPIN) == dropin_body }
  end

  # `systemctl unmask` reloads the manager itself. All four units are static,
  # so after unmask `is-enabled` prints `static`, never `masked`.
  execute "unmask journald units (node[:lxc_journald][:enabled])" do
    command "systemctl unmask #{JOURNALD_UNITS.join(' ')}"
    user node[:setup][:system_user]
    only_if "systemctl is-enabled #{JOURNALD_UNITS.join(' ')} 2>/dev/null | grep -qx 'masked'"
  end

  # Sockets first so PID 1 and new processes can connect, then the daemon,
  # then the flush of /run/log/journal into /var/log/journal. The vacuum then
  # deletes archived pre-mask journal files beyond the cap (CT 104 still holds
  # 430 MB from May; its elastic-agent cursor already points past them), so
  # the cap holds from the first run instead of from the first rotation.
  # Last, restart elastic-agent when it runs: its journald input spawned
  # `journalctl --follow` while the CT had no journal, and a fresh journalctl
  # is the sure way to read the journal that now exists. This runs once per
  # restore, because the guard skips the resource while journald is active.
  execute "start journald and flush it to /var/log/journal" do
    command <<~BASH
      set -e
      systemctl start systemd-journald.socket systemd-journald-dev-log.socket systemd-journald.service
      systemctl start systemd-journal-flush.service
      journalctl --vacuum-size=#{max_use}
      if systemctl is-active --quiet elastic-agent.service; then systemctl restart elastic-agent.service; fi
    BASH
    user node[:setup][:system_user]
    not_if "systemctl is-active --quiet systemd-journald.service && systemctl is-active --quiet systemd-journal-flush.service"
  end
else
  # Rollback path: the mask loop above has already stopped journald; remove the
  # cap so a masked CT carries no journald config this cookbook once wrote.
  execute "remove journald size cap #{JOURNALD_DROPIN} (journald masked)" do
    command "rm -f #{JOURNALD_DROPIN}"
    user node[:setup][:system_user]
    only_if { File.exist?(JOURNALD_DROPIN) }
  end
end

# systemd-tmpfiles-setup.service was previously (incorrectly) in UNITS_TO_MASK.
# It IS functional inside an LXC and is what CREATES /run/lock (mode 1777)
# plus the other /run, /tmp, /var runtime dirs at boot — /run/lock is NOT
# inherited from the host. With it masked, every LXC restart loses /run/lock,
# silently breaking /var/lock → /run/lock consumers: notably the auto-mitamae
# mitamae-runner's `exec 9>/var/lock/auto-mitamae.lock` flock, which then
# emits no status= line and the orchestrator misclassifies the host as
# ssh_unreachable (so it never converges). Unmask it on hosts a prior apply
# masked, and run `systemd-tmpfiles --create` so /run/lock is restored
# immediately without waiting for a reboot. (2026-05-31: es-0/1/2 hit this
# after a storage-migration restart; the only -setup variant that must run is
# the non-dev one — the -dev / -dev-early variants stay masked because /dev is
# container-runtime-managed.)
execute "unmask systemd-tmpfiles-setup.service + create /run/lock" do
  command "systemctl unmask systemd-tmpfiles-setup.service && systemd-tmpfiles --create"
  user node[:setup][:system_user]
  only_if "systemctl is-enabled systemd-tmpfiles-setup.service 2>/dev/null | grep -qx 'masked'"
end

# After the mask the unit cannot transition back to active, but its historic
# failed state remains until reset-failed. Clean once when any
# failure is still recorded so `systemctl --failed` returns empty.
#
# Build the unit list from `systemctl --failed` rather than the hardcoded
# UNITS_TO_MASK list — once a unit is masked it becomes `not-loaded` and
# `systemctl reset-failed <not-loaded-unit>` exits 1 with
# "Unit <name> not loaded", failing the whole recipe even though the
# real failed-state cleanup is unnecessary for that unit. Iterating over
# the live failed list is both correct and idempotent.
execute "reset-failed for currently-failed units" do
  command "systemctl --failed --no-legend | awk '{print $2}' | xargs -r systemctl reset-failed"
  user node[:setup][:system_user]
  not_if "test \"$(systemctl --failed --no-legend | wc -l)\" = 0"
end
