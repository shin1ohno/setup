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
  #   root stays keys-only (sshd -T spells it without-password).
  #   AllowUsers: root (the fleet orchestrator's forced-command key and the
  #   break-glass key, cookbooks/auto-mitamae-target) and the login user.
  #   MaxStartups 10:30:60 and LoginGraceTime 20: fewer unauthenticated
  #   connections (default 10:30:100) held for less time (default 120 s).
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
      "# sshd keeps the first value it reads for a keyword, and sshd_config includes",
      "# sshd_config.d/*.conf in name order at its top, so these lines win over",
      "# sshd_config and over drop-ins named after this one.",
    ]
    (header + settings(login_user).map { |s| s[0] }).join("\n") + "\n"
  end

  def self.expected(login_user)
    settings(login_user).map { |s| s[1] }.flatten
  end
end
