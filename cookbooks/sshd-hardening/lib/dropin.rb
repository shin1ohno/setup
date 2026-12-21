# frozen_string_literal: true
#
# Pure rendering for cookbooks/sshd-hardening: a login user in, the drop-in's
# text and the values `sshd -T` must then report out. default.rb loads it with
# eval (mitamae has no require) and test/test-sshd-hardening.sh renders through
# it under CRuby, so it keeps to Ruby that mruby and CRuby both run.
module ::SshdHardening
  # A login name the drop-in may allow besides root: what useradd accepts by
  # default, so a typo or an empty name stops the converge instead of writing
  # an AllowUsers that shuts the owner out.
  USER_NAME = /\A[a-z_][a-z0-9_-]{0,31}\z/

  # Each setting: the line in the drop-in, and the lines `sshd -T` prints for
  # it once sshd uses it.
  #   PasswordAuthentication, KbdInteractiveAuthentication and
  #   AuthenticationMethods: public keys only. Debian's default for the first is
  #   yes, and AuthenticationMethods keeps it keys-only even if another file
  #   turns a method back on.
  #   PermitRootLogin prohibit-password: Debian's default, stated here so that
  #   root stays keys-only (sshd -T spells it without-password). root has a
  #   password, so no later file may bring root's password login back.
  #   AllowUsers: root and the login user. root has to stay for the fleet
  #   orchestrator, whose key in root's authorized_keys carries a forced
  #   command and from="<orchestrator>" (cookbooks/auto-mitamae-target).
  #   Leaving root out would not narrow much else: on pro-dev on 2026-12-21
  #   root had 13 keys, 12 of them without options (the PVE host's, the
  #   break-glass key, and the 10 operator-seat keys cookbooks/ssh-keys writes
  #   to the converging user's home), and the login user has the same seat
  #   keys and passwordless sudo.
  #   MaxStartups 10:30:60 and LoginGraceTime 20: fewer unauthenticated
  #   connections (default 10:30:100) held for less time (default 120 s).
  # These are global settings. A Match block (for example one that limits
  # where root may log in from) has to come after all of them in the drop-in,
  # because every line after a Match line belongs to that block; dropin puts
  # the global lines first for that reason.
  def self.settings(login_user)
    unless login_user.is_a?(String) && login_user =~ USER_NAME && login_user != "root"
      raise "sshd-hardening: login user #{login_user.inspect} is not a login name other than root"
    end

    [
      ["PasswordAuthentication no", ["passwordauthentication no"]],
      ["KbdInteractiveAuthentication no", ["kbdinteractiveauthentication no"]],
      ["AuthenticationMethods publickey", ["authenticationmethods publickey"]],
      ["PermitRootLogin prohibit-password", ["permitrootlogin without-password"]],
      ["AllowUsers root " + login_user, ["allowusers root", "allowusers " + login_user]],
      ["MaxStartups 10:30:60", ["maxstartups 10:30:60"]],
      ["LoginGraceTime 20", ["logingracetime 20"]],
    ]
  end

  def self.dropin(login_user)
    header = [
      "# Managed by setup cookbooks/sshd-hardening. A converge overwrites edits made here.",
      "# sshd_config includes sshd_config.d/*.conf in name order at its top, and for",
      "# most keywords sshd keeps the first value it reads, so these lines win over",
      "# sshd_config and over drop-ins named after this one. AllowUsers is the",
      "# exception: sshd adds up every AllowUsers line it reads, so a later file can",
      "# allow more users.",
    ]
    (header + settings(login_user).map { |s| s[0] }).join("\n") + "\n"
  end

  def self.expected(login_user)
    settings(login_user).map { |s| s[1] }.flatten
  end
end
