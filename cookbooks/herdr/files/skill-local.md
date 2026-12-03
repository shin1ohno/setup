## Local integration (mitamae-managed)

This machine's herdr is managed by `cookbooks/herdr` in the setup repo
(`~/ManagedProjects/setup`).

The owner-approved Chief of Staff policy creates a recorded worker workspace
per controller and target and a separate tab for every worker, helper, reviewer
and resumed attempt. Use the CoS allocator with verified caller/target proof,
retain its unused shell anchor, and pass `--no-focus`. Existing bound workers
stay where they are; never move or rebind them to make the layout uniform.
This exception does not authorize topology changes for ordinary Herdr tasks.
Edit the composer and this supplement in setup; the deployed SKILL.md is generated.

Before using local keybindings, configuration, agent diagnostics, notifications, or pane controls, read `local-reference.md` in this skill's base directory.

**Do not run `herdr update` or `herdr channel set`, and refuse a `--remote`
binary replacement.** The cookbook pins the release by version plus sha256 and
reinstalls the pinned binary whenever the on-disk one differs, so a self-update
is reverted at the next apply. `channel set` installs immediately on a direct
install, and `--remote` offers to overwrite `~/.local/bin/herdr` when the two
ends disagree. To move versions, bump `herdr_version` and the checksums in
`cookbooks/herdr/default.rb`; this skill and the zsh completion regenerate from
the pinned binary automatically.

## Corrections and additions to the instructions above

Measured against herdr 0.8.0 on this machine, 2026-08-05. Where this section
disagrees with the text above it, this section was verified more recently.

**`--full-auto` is not a codex flag on the installed build (measured: codex
0.153.4, 2026-09-16).** Passing it after `--` to `herdr agent start --kind
codex` makes codex exit with a usage error, and `agent start` reports only a
startup timeout, so it looks like a herdr problem. Use `-s workspace-write -a
never` for unattended workspace-write access, and confirm any codex flag
against the installed version with `codex --help` before passing it.

**A prompt submitted immediately after `agent start` can be swallowed.**
`interactive_ready: true` is not proof the TUI accepts input: three of three
fresh Codex agents dropped their first prompt while MCP servers were still
initialising, and the CLI reported success anyway. Pass `--wait` so an
ineffective submission surfaces as `agent_prompt_stalled`, or confirm your own
text is echoed with `agent read` before assuming delivery.

**Discovery is incomplete in `herdr --help`.** Two whole groups are omitted:
`terminal` (`session observe` is a read-only live ANSI stream; `session
control` is writable and single-owner) and `plugin` (installs and runs
unsandboxed third-party code — never install one implicitly). `herdr server
--help` adds `agent-manifests`, `update-agent-manifests` and
`reload-agent-manifests`, and `pane read` accepts `--source detection` though
the group summary omits it. Run the nested `--help` when precision matters.

**`agent_prompt_stalled` is ambiguous delivery, not permission to resend.**
The text was already submitted; only the lifecycle change is missing. Inspect
`agent get` and `agent read` first. Prompting an already-`working` agent is
also not turn-correlated — the current turn finishing can satisfy your wait.

**Pass the topology target explicitly.** `tab create` needs the verified or
allocator-recorded `--workspace` target, plus `--cwd` and `--no-focus`.
`workspace create` creates its own target and takes `--cwd` and `--no-focus`.
Never derive placement from the UI-focused workspace or inherited IDs alone.

**Detach preserves processes; stopping does not.** `server stop` and `session
stop` kill every pane process. A restart restores layout, cwd and focus only:
pane text returns solely with experimental `pane_history`, and an agent
conversation only when an official integration reported a native session
reference. Never tell the user a restart preserves shells, tests or servers.

**A popup binding (`[[keys.command]]` with `type = "popup"`) is not a pane.**
It is session-modal, disables agent detection and gets no `HERDR_PANE_ID` —
never start an agent in one. Inside a popup, address the underlying pane with
`HERDR_ACTIVE_PANE_ID` and call the CLI through `HERDR_BIN_PATH`.

**Do not create a herdr worktree when Claude Code already owns one.** Pick one
lifecycle owner: `herdr worktree create` makes a checkout plus a grouped
workspace, `worktree remove` deletes the checkout but never the branch, and
Claude Code's `--worktree` creates its own. For visibility only, `worktree
open --path` the existing checkout.
