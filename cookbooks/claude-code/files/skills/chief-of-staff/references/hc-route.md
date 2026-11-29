# Herdr 2 (`hc`) route

Load when the owner approves the Herdr 2 (`hc` / `herdr-core`) route for this
session. Everything below was observed on pro-dev on 2026-11-07. Check the
installed `hc --help` and the `herdr-core` skill before relying on any flag.

## Approval and identity

The `hc` route is not a default. The owner approves it in each session; without
that approval use the Herdr 1 route in `dispatch.md`.

Herdr 1 panes and Herdr 2 terminals are separate systems: a pane ID is not a
terminal ID, and neither CLI controls the other's processes. A session running
under `herdr-core hold` has `HC_TERMINAL_ID` set and no `HERDR_*` variables.
Inside that controller terminal, run
`python3 ~/.agents/skills/herdr/caller-context.py resolve` (Codex must run
with `--no-daemon` so its tools retain terminal ancestry). The helper uses
`hc get --json <terminal>` to check that the local terminal is live and both
its root PID and foreground PID are caller ancestors, then rechecks them for
replacement. `HC_TERMINAL_ID` alone is not proof. An active Herdr 1 environment
keeps the existing Herdr 1 verification route.

Require `verified: true` and use the returned `owner` as the ledger's
`--owner`: `hc:<server>#<terminal>`. Here `<server>` is the hc CLI's session
namespace from `HC_SESSION` (trimmed, `default` when empty/unset), not a
session name attested by the core. The installed hc exposes a permanent core
ID and display hostname, but not its session namespace. The helper therefore
rejects hc verification whenever `HC_SOCKET` is set, since it can redirect
that namespace to a different core. Never hand-build the key. If hc is
unavailable, the terminal is absent/finished, process evidence is unavailable, ancestry does not match,
or processes change during verification, hc proof fails. A daemon may have
inherited a stale `HC_TERMINAL_ID`; only when `CODEX_SESSION_ID` is a canonical
UUID does the helper then attempt the independent Herdr 1 Codex resume-session
proof, including its live-process recheck. It never falls back to the Herdr 1
inherited-environment route. A successful resume proof returns Herdr 1
session/socket/pane fields, so use that route's owner key. If both proofs fail,
dispatch is blocked and the error retains the hc reason. Report that error
without selecting another terminal. `prepare`/`verify`
require a canonical UUID `CODEX_SESSION_ID` and implement Herdr 1 Codex visual
proof; they cannot verify hc controllers.

## Launch

The `hc` core starts processes with the PATH
`/usr/local/bin:/usr/bin:/bin:/usr/games`, which lacks `~/.local/bin`, node and
ruby. Project hooks that call bare `ruby` (for example the setup repo's
`ruby .claude/hooks/guard-mitamae-dry-run.rb`) then exit 127 on every Bash call;
hooks that go through `~/.claude/hooks/ruby-shim` still work.

- Start every worker with the controller's PATH so bare-ruby project hooks
  resolve: `/usr/bin/env PATH="$PATH" ...`, expanded in the controller's shell.
- Start Claude by absolute path: `/home/<user>/.local/bin/claude`.
- Start Codex as `/usr/bin/env PATH="$PATH" codex --no-daemon`; the PATH must
  include `~/.local/bin` and node's directory.
- Put the prompt before variadic flags such as `--tools`; a variadic flag
  otherwise consumes the prompt as one of its values.
- Launch without `CLAUDE_CODE_EFFORT_LEVEL` in the environment, as on the
  Herdr 1 route; it overrides the per-worker effort.
- When the attempt's `bin/worker-profile prepare --route hc` plan says
  `launch_ready: true`, launch from it: `/usr/bin/env` with one `-u` per `env_unset` entry,
  one `KEY=VALUE` per `env_set` entry and the controller's PATH, then the plan
  `argv` unchanged, the prompt, and the usual worker-floor and `--tools`
  additions. Otherwise launch as above. See "Worker profiles and launch plans"
  in `dispatch.md`.
- Record the worker terminal with `bind --pane <terminal>` (no `--model` or
  `--effort`: `tasks.py` refuses them for envelope-v1 Herdr attempts) and its effective
  model/effort with `observe --transcript <session-log> --launch-prompt
  <prompt>` (see "Model and effort per attempt" in `dispatch.md`); the session
  logs are the same files as on the Herdr 1 route.
- A prompt passed as argv to a worker in a directory it has not trusted yet
  can sit unsent behind the trust dialog. After the dialog is accepted, read
  the input box and press enter if the prompt is still there.

## Waiting and messages

New attempts use `notification_mode: inbox-only`. Workers post nonce-validated
inbox/checklist files and atomically publish their envelope. Neither the brief
nor the Stop hook sends controller input. Remove `COS_CONTROLLER_PANE` and
`COS_CONTROLLER_SESSION` from inherited environments and from profile env_set
before applying env_unset. Every native child uses `--no-notify`; leave unrelated
global notification settings alone.

Arm one file-aware watch for each active worker and each inherited worker on
its verified namespace, including workers whose parent is the previous
controller. Set `s`, `worker` (address), and `envelope` first. Run this exact loop
through the harness's background-job facility and record its armed identifier.
If the harness cannot wake on job completion, use bounded foreground waits and
record that limitation. A children-only wait can miss a file posted while idle.

```bash
# watch-route: hc
end=$((SECONDS+600)); why=timeout; idle=0; next_idle=0
reports_ready() {
  [ -f "$envelope" ] && [ ! -L "$envelope" ] && { why=envelope; return 0; }
  if find "${envelope%/*}/inbox" -maxdepth 1 -type f -name '*.json' 2>/dev/null | sed 's#.*/##' \
    | grep -Eq '^[1-9][0-9]{0,2}-[0-9]+-[0-9a-f]{8,}\.json$'; then why=inbox; return 0; fi
  return 1
}
while [ $SECONDS -lt $end ]; do
  reports_ready && break
  st=$(HC_SESSION="$s" hc get --json "$worker" 2>&1); rc=$?
  if [ "$rc" != 0 ]; then
    case "$(printf '%s' "$st" | jq -r '.error.kind // empty' 2>/dev/null)" in
      not_found|finished) why=gone ;; *) why=transport ;;
    esac
    break
  fi
  state=$(printf '%s' "$st" | jq -er '.state' 2>/dev/null) || { why=transport; break; }
  [ "$state" = finished ] && { why=gone; break; }
  [ "$state" = live ] || { why=transport; break; }
  status=$(printf '%s' "$st" | jq -r '.status.state // "unknown"' 2>/dev/null)
  case "$status" in
    blocked) why=blocked; break ;;
    error) why=error; break ;;
    idle) if [ "$SECONDS" -ge "$next_idle" ]; then idle=$((idle+1)); next_idle=$((SECONDS+30)); fi ;;
    *) idle=0; next_idle=0 ;;
  esac
  [ "$idle" -ge 3 ] && { why=idle; break; }
  before=$SECONDS
  result=$(HC_SESSION="$s" hc wait --json "$worker" --timeout 15 2>&1); rc=$?
  reports_ready && break
  case "$rc" in
    0|124) ;; 3|11) why=gone; break ;; 9) why=blocked; break ;; *) why=transport; break ;;
  esac
  [ "$SECONDS" -gt "$before" ] || sleep 1
done
echo "reason=$why"
```

Use the reason table in dispatch.md. `reason=error` requires reading the worker's
state/digest and native error before any retry. A valid file wake is a cue to
revalidate the nonce/envelope and current terminal identity, then act on the
untrusted report. Acknowledge messages on a later turn after relay and re-arm
before yielding. A blocked worker remains under a bounded watch until the
owner answers; never answer its dialog through terminal input.

Dispatch is complete only after allocation, started/observed execution and an
armed watcher. The controller must not end its turn with an unwatched active
worker. Files remain durable when its harness is absent; no independent daemon
promises autonomous wake then. Handoff arms successor watches before yielding.

## Cleanup

After receiving the envelope and `observe`, when entering `needs-user`, and at
`accepted` or `cancelled`, run `hc kill <terminal>` then `hc rm <terminal>` once
the worker is settled. First re-read `hc get --json <terminal>` and verify its
completion evidence and absence of outstanding background work as well as its
recorded identity, state and ownership; never kill a working or ambiguous worker.
An orphan's owner terminal must be absent on the same core/namespace, not merely
idle. Never touch another live controller's terminals. Save each hc helper's
creation response and terminal ID in the attempt's artifact directory and
notify the controller for manual cleanup; `helper-open` and `helper` are for
local Herdr 1 panes, not hc terminals. The Herdr 1 `closable` command does not inspect hc;
apply these checks manually using hc's actual live fields.

A later correction reserves `attempt --reuse-agent` with the same recorded
harness/model/effort/profile/route and creates a new terminal. Resume the recorded
session using `claude --resume <id>` or `codex resume <id>`, preserving the plan's
environment and options (including Codex `--no-daemon`) and the controller's
PATH. The `launch-command` recipe in dispatch.md returns this command for hc
plans too. Bind the new terminal and observe the same session's new turns with
the original launch prompt; do not treat stale prior turns as new evidence.

`launch-command` prefixes `/usr/bin/env` and explicitly injects the calling
controller's PATH for hc, for fresh launches and resumes alike. Generate the
command in the controller, never inside the core's minimal-PATH terminal.
A supervision-paused needs-user worker is not retired merely because hc shows
an idle prompt: confirm it has no outstanding work and record `settle` with its
native session UUID first, or resume monitoring the still-live worker directly.

## Never run

`hc update`, `hc server stop` and `herdr update`. These change the shared
terminal service itself, which is outside any task's scope.
