## Local integration (mitamae-managed)

This machine's herdr-core (Herdr 2) is managed by `cookbooks/herdr-core`
in the setup repo (`~/ManagedProjects/setup`). `hc` links to `herdr-core`.

**Do not run `hc update`.** Setup pins the version and sha256; an apply
reverts a self-update. To change versions, bump `herdr_core_version` and the
checksums in `cookbooks/herdr-core/default.rb` instead. This skill regenerates
from the pinned binary.

Herdr 1 (`herdr`, managed by `cookbooks/herdr`) keeps running beside it.
Herdr 1 panes and Herdr 2 terminals are separate.

Herdr UI starts the core on demand. **`hc server stop` parks kept terminals;
never stop a core you did not start.**

**Any `hc` command starts a missing core**, `hc server status` included, and
terminals inherit the core's environment. Do not let launchd's or cron's bare
environment run the first one.

**On macOS a core can outlive a logout.** XPC and user lookups then fail inside
it (`No user exists for uid <n>`). Before handing out a command the core runs,
such as `hc machine add`, check `hc exec -- launchctl managername`; a stale core
prints `Could not get manager name.` `hc server restart` keeps the programs
running; ask before restarting a core you did not start.
