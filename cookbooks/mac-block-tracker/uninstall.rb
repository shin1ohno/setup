# frozen_string_literal: true
#
# Removes what default.rb installed, on a machine that is not the holder. A
# converge still reaches this only while the machine holds the role, so the role
# moves in two steps: this recipe first, the new pin after it has run. Delete
# this file when no machine can have leftovers.
#
# The order matters, and every step looks at what is there, so a converge that
# stops half-way is finished by the next one:
#   1. no new run starts;
#   2. a run in progress ends by itself. Killing it could leave rewritten router
#      filters unsaved. The wait is 120 s because the orchestrator gives a
#      machine 300 s; a longer run fails this converge and the next one retries;
#   3. the credentials go first, then everything else.
# bind9-dnsutils stays: other software may use it.

MItamae.logger.info("mac-block-tracker: this machine is not the holder; removing leftovers, if any")

tracker_user = "mac-block-tracker"
unit_dir     = "/etc/systemd/system"
timer        = "#{unit_dir}/mac-block-tracker.timer"
service      = "#{unit_dir}/mac-block-tracker.service"
setup_root   = node[:setup][:root]

execute "stop mac-block-tracker.timer" do
  command "sudo systemctl disable --now mac-block-tracker.timer"
  only_if "test -e #{timer}"
end

# Only inactive and failed mean that no run is in progress. A state that cannot
# be read fails the converge.
execute "wait for the last mac-block-tracker run" do
  command <<~SH
    n=0
    while :; do
      state=$(systemctl show -p ActiveState --value mac-block-tracker.service) || exit 1
      case "$state" in inactive|failed) exit 0 ;; esac
      if [ "$n" -ge 60 ]; then
        echo "mac-block-tracker.service is still '$state' after 120 s; nothing was removed, the next converge tries again" >&2
        exit 1
      fi
      n=$((n + 1))
      sleep 2
    done
  SH
  only_if "test -e #{service}"
end

# An operator's apply staged its files below that user's home, a converge below
# root's.
staged = [setup_root, *Dir.glob("/home/*/#{File.basename(setup_root)}")].uniq.map { |root| "#{root}/mac-block-tracker" }

remove = lambda do |path|
  execute "remove #{path}" do
    command "sudo rm -rf #{path}"
    only_if "test -e #{path}"
  end
end

remove.call("/etc/mac-block-tracker")

execute "remove the mac-block-tracker units" do
  command "sudo rm -f #{timer} #{service} && sudo systemctl daemon-reload && " \
          "{ sudo systemctl reset-failed mac-block-tracker.service 2>/dev/null || true; }"
  only_if "test -e #{timer} || test -e #{service}"
end

[
  "/usr/local/libexec/mac-block-tracker",
  "/var/lib/mac-block-tracker",
  "/var/lib/node_exporter/textfile/mac-block-tracker.prom",
  *staged,
].each { |path| remove.call(path) }

execute "remove the #{tracker_user} user" do
  command "sudo userdel #{tracker_user}"
  only_if "id -u #{tracker_user} >/dev/null 2>&1"
end
