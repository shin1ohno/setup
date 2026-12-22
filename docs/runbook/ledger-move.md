# Move the Chief of Staff ledger with ledger_move.py

The ledger moves from `~/.local/state/chief-of-staff` to
`~/.local/state/deskstack/ledger` in two halves (plan 4.4 L1, owner decision
2026-12-21). The converge does the first half. You do the second half once on
each host with `ledger_move.py`. Nothing is copied: the directory is renamed and
keeps its inode, and the old path stays a link, so records that name it keep
working.

| State | `~/.local/state/chief-of-staff` | `~/.local/state/deskstack/ledger` |
|---|---|---|
| legacy | the directory | absent |
| aliased | the directory | link `../chief-of-staff` |
| half | absent | the directory |
| moved | link `deskstack/ledger` | the directory |

The converge takes a host from legacy to aliased. `--apply` takes it to moved.
`--rollback` takes it back to aliased.

The commands below use the deployed skill:

```sh
mv_tool=~/.agents/skills/chief-of-staff/scripts/ledger_move.py
```

## Confirm the first half

The second half needs the converge of this setup change and a deskstack release
whose `skills/chief-of-staff/DEPLOY` lists `ledger_move.py`. That is deskstack
main at or after PR 22, "deploy: ship ledger_move.py and check DEPLOY against
the tree". Releases from `845e65f` up to that PR have the file in the tree but
do not deploy it. On the host, the release is new enough when
`~/.agents/skills/chief-of-staff/scripts/ledger_move.py` exists. Step 3 checks
it.

1. Check the alias. The output must be `../chief-of-staff`.

   ```sh
   readlink ~/.local/state/deskstack/ledger
   ```

2. Check that the client config names the new place. The output must be the
   absolute path of `~/.local/state/deskstack/ledger`.

   ```sh
   jq -r .ledger_root ~/.config/cos-ledger/config.json
   ```

3. Check that the tool is deployed.

   ```sh
   test -f "$mv_tool" && echo deployed
   ```

If the converge logged `cos-ledger-client: the ledger root is not linked and
ledger_root is not written`, it found something it does not move by itself: two
real directories, a link that leads elsewhere, or a file at either place. It
left both places and the client config as they were. Run `python3 "$mv_tool"
--check` to see the state. Resolve the two places by hand, then converge again.
Do not continue with `--apply` until steps 1 and 2 pass.

## Save the record digests

Save the digests outside the ledger, so that you can compare them after the
move (plan 4.5.2). `find -H` follows the link at the starting point, so the
same command works in every state.

```sh
d=~/.local/state/cos-migration-$(date +%Y%m%d)
mkdir -m 700 -p "$d"
find -H ~/.local/state/deskstack/ledger -maxdepth 2 -name task.json -print0 | sort -z | xargs -0 sha256sum > "$d/before.sha256"
find -H ~/.local/state/deskstack/ledger -maxdepth 2 \( -path '*/journal/*.md' -o -name 'linear-*.json' \) -print0 | sort -z | xargs -0 sha256sum > "$d/before-named.sha256"
wc -l "$d"/before*.sha256
```

## Stop every process that could create an empty ledger

`--apply` and `--rollback` take the ledger lock (`<root>/.lock`). A process
that does not take the lock can still create a directory while one place is
briefly absent: between the unlink of the alias and the rename, and between
the rename and the new link. On Linux, `rename` replaces an empty directory
at the new place, so anything written there in that window is lost. With
`ledger_root` in the client config, the D4 code never creates a missing root.
Code from before D4 and before this setup change does create one (the Low
finding of the D4 report, deskstack PR 12). `--check` finds most of these processes by their argv,
environment, and working directory, but a process that names neither place
in any of them is invisible to it.

Stop these before `--check`, and keep them stopped until the move is
verified:

1. Controllers. End every Chief of Staff controller session on this host,
   and every `watch.py run` watcher. The controller launcher from before this
   change creates `~/.local/state/chief-of-staff/controller` with all its
   parents when it starts.
2. The import timer. On a host that has `cos-ledger-import.timer`, stop it
   and wait until the service is inactive.

   ```sh
   systemctl --user stop cos-ledger-import.timer
   systemctl --user is-active cos-ledger-import.service   # repeat until it prints inactive
   ```

   On a personal Mac, the converge installs no timer. Skip this step there.
3. Workers and hooks from old code. Wait until no worker session (Claude
   Code, Codex, or agy) runs on this host. Check that the deployed hooks are
   the ones from this change. Each file must print a count of 1 or more.

   ```sh
   grep -c 'deskstack/ledger' ~/.claude/hooks/cos-watch-status.rb ~/.claude/hooks/cos-worker-state.rb ~/.claude/hooks/cos-worker-stop-notify.rb
   ```

   A count of 0 means that the host has not converged this change. Converge
   it before you continue.

## Check and apply

1. Run the check. It prints the state, the blockers, and `ready`. It exits 0
   only when nothing blocks the move.

   ```sh
   python3 "$mv_tool" --check
   ```

   The blockers are tasks in `queued`, `starting`, or `running`, processes
   whose argv or environment names either place, processes whose working
   directory is in the ledger, and a client config whose `ledger_root` is not
   this ledger. Clear each one and run `--check` again.

2. Apply the move. It looks for blockers again under the ledger lock, renames
   the directory, links the old place to it, and compares the sha256 of every
   `task.json` before and after.

   ```sh
   python3 "$mv_tool" --apply
   ```

   If it stops part way, run it again. It reads the state and does only the
   steps that are left. If it reports that the hashes differ, it leaves the
   places as they are. Do not run `--rollback` before you compare the digests
   in the next section.

## Verify the move

1. Check the state. `--check` must print `"state": "moved"`.

   ```sh
   python3 "$mv_tool" --check
   readlink ~/.local/state/chief-of-staff   # deskstack/ledger
   ```

2. Compare the digests. Set `d` to the directory of
   [Save the record digests](#save-the-record-digests) if this is a new shell.
   Both commands must print nothing.

   ```sh
   find -H ~/.local/state/deskstack/ledger -maxdepth 2 -name task.json -print0 | sort -z | xargs -0 sha256sum | diff "$d/before.sha256" -
   find -H ~/.local/state/deskstack/ledger -maxdepth 2 \( -path '*/journal/*.md' -o -name 'linear-*.json' \) -print0 | sort -z | xargs -0 sha256sum | diff "$d/before-named.sha256" -
   ```

3. Start the import timer again, where you stopped it.

   ```sh
   systemctl --user start cos-ledger-import.timer
   ```

4. Start a controller and run the live checks of the plan's S1 step. Then
   check that the next run of `cos-ledger-import.service` succeeds.

## Roll back

`--rollback` does the same steps in reverse: it removes the link at the old
place, renames the directory back, and links the new place to it. The host
ends in the aliased state. The same windows exist, so do the stop step first.

1. Do every step of [Stop every process that could create an empty
   ledger](#stop-every-process-that-could-create-an-empty-ledger).
2. Run the check. It must exit 0.

   ```sh
   python3 "$mv_tool" --check
   ```

3. Roll back.

   ```sh
   python3 "$mv_tool" --rollback
   ```

4. Check that `--check` prints `"state": "aliased"`. Compare the digests as in
   [Verify the move](#verify-the-move), then start the import timer again.

To undo the first half as well, roll back first, then revert this setup
change and converge. The link at `~/.local/state/deskstack/ledger` can stay.
Every reader resolves it to the same directory as the old place.
