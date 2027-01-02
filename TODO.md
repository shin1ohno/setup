# TODO

## the ghcup installer runs on every pro-dev converge and can stop the fleet rollout (Medium)

- **Failure class**: a guard that never holds makes every converge depend on a
  third-party server. `cookbooks/haskell/ghcup.rb` guards the installer with
  `not_if "which ghcup"`, but the converge's PATH has no `~/.ghcup/bin`, where
  the installer puts ghcup, so it runs again each time.
- **Why**: pro-dev is the canary. On 2027-01-02 12:00 JST `cabal update` got a
  403 from a Hackage mirror, the canary ended `mitamae_fail` and the rollout of
  3ae2da5b stopped for the whole fleet; the retry at 12:05 passed.
- **First step**: extend the guard to `which ghcup || test -x
  "$HOME/.ghcup/bin/ghcup"`, then converge pro-dev twice and read in
  /tmp/auto-mitamae.log that the second run skips the installer.

## pr_gate.py merges without guards (b) and (d), outside the merge-guard hook (Medium)

- **Failure class**: a merge path that the receiving guard cannot see.
  `pr_gate.py guard` (<deskstack>/skills/chief-of-staff/scripts/pr_gate.py,
  the `gh pr merge ... --delete-branch` subprocess near line 500) runs gh from
  Python, so the PreToolUse(Bash) hook merge-guard.rb never fires for the
  controller's own merges. Its `decide` checks required checks and a
  MERGEABLE state (guards a and c) but not stacked PRs on the head branch
  (guard b, which `--delete-branch` makes destructive) nor unresolved review
  threads (guard d). Found by the SH1-710 adversarial review (task
  e685d344655a4402, finding S8).
- **Why**: owner decision SH1-707 mechanises guards (a)-(d); the controller's
  merges, the most frequent ones, still rely on prose for (b) and (d).
- **First step**: make `pr_gate.py decide` run the same (b) and (d) logic as
  merge-guard.rb (`gh pr list --base <head> --state open` and the
  reviewThreads GraphQL query of docs/git-commit-detail.md#pr-review-comment-fetch),
  with a fake-gh test for each, or have it call `MergeGuard.check` through a
  small Ruby entry point.

## es env regeneration stops on the missing elastalert-password (Medium)

- **Failure class**: a role or script lists a secret that was never created in
  SSM, and the consumer runs under `set -e`.
  cookbooks/lxc-elasticsearch/files/generate_env.sh:39 calls
  `fetch_ssm "/monitoring/elastic/elastalert-password"` inside a command
  substitution; `fetch_ssm` returns 1 on a missing parameter (line 26), so the
  script exits at that line before it writes the env file. `aws ssm
  describe-parameters` with prefix `/monitoring/elastic/` (2026-12-12) lists 23
  names and `elastalert-password` is not one of them, while
  roles/elasticsearch-node/role.json:65 and bootstrap-init.sh:70,545 expect it.
- **Why**: whether a regenerated env on es-0/1/2 actually aborts is unverified;
  the elastalert_writer user is created from this value, so a fresh bootstrap
  would also need it.
- **First step**: read the live env file on es-0 (`grep -c ELASTALERT_PASSWORD`,
  shape only) and the cookbook gate that runs generate_env.sh (default.rb near
  line 437) to see whether it runs on every converge; then either create the
  SSM parameter (owner) or drop the line and the bootstrap-init.sh use. The
  home-monitor matrix change that lists the es-* reads (branch
  fix/fleet-access-matrix-drift) leaves this name out on purpose.

## Roles still declare /host-registry/devices after fleet_sd.rb stopped reading it (Low)

- **Failure class**: a declared read that no code path performs any more.
  fleet_sd.rb stopped reading /host-registry/devices in cb64631f (2026-12-08)
  and the last CloudTrail read by the monitoring principal is
  2026-12-10T06:42Z, but roles/observability-stack/role.json:95 (and
  roles/dev-workstation/role.json:55, roles/pve-hypervisor/role.json:70) still
  list it under secrets.fleet. bin/doctor:7 and bin/fleet-plan:542 still read
  it as operator tooling.
- **Why**: the role-declared reads feed the home-monitor access matrix and the
  seed check, so a stale declaration makes a re-seed check a name nothing needs.
- **First step**: run `git grep -n "host-registry/devices" -- cookbooks lib bin`
  per role, remove the declaration from the roles whose cookbooks no longer
  read it, and keep it where bin/ tooling runs under that role.

## The ledger journal can land in the caller's working directory (Low)

- **Failure class**: `ledger_store.directory_fd(path, create=True)` creates
  only the last component. When an ancestor of `<root>/journal` is missing it
  yields None, and `FileStore.append_journal` then calls
  `os.open(day, ..., dir_fd=None)`, which resolves the day file against the
  process working directory (<deskstack>/skills/chief-of-staff/scripts/ledger_store.py,
  `directory_fd` and `append_journal`). The code moved unchanged from
  tasks.py in M2 (pure refactor), so the behaviour predates the seam. Seen once
  while writing test_ledger_store_contract.py: a journal line landed in the
  scripts directory when the test root had no parent.
- **Why**: `tasks.py journal` runs under `lock()`, which creates the root
  first, so today it cannot happen through the CLI; any caller that appends
  without the lock would write outside the ledger.
- **First step**: in `append_journal`, raise ValueError when
  `directory_fd` yields None (or create the parents 0700 as `lock()`
  does), with a contract test that the journal never writes outside the root.

## First converges can still stop at once on the apt lists and archives locks (Medium)

- **Failure class**: the apt-daily collision that stopped CT 116's converge
  on 2026-12-08 at `apt-mark hold elastic-agent`. The two `apt-mark hold`
  resources on that path now retry for up to 120 s
  (cookbooks/elastic-agent/linux.rb, cookbooks/lxc-apm-server/default.rb).
  The fleet's `DPkg::Lock::Timeout` (cookbooks/apt-upgrades/lib/render.rb:126)
  covers only the dpkg locks: in a debian:13 container (apt 3.0.4) with it set
  to 120, `apt-get update` exits 100 at once while another process holds
  /var/lib/apt/lists/lock, and `apt-get clean` and `apt-get install` exit 100
  at once while /var/cache/apt/archives/lock is held. libapt-pkg has no other
  lock timeout setting. apt-daily's `apt-get update` holds the lists lock.
  Exposed: the `apt-get update` resources at roles/apm-server/default.rb:10,
  roles/lxc-core/default.rb:62, cookbooks/apt-upgrades/default.rb:194,
  cookbooks/lxc-apm-server/default.rb:101 and
  cookbooks/elastic-agent/linux.rb:109 (and the same shape in other entries).
  Each is guarded, so it runs only on a first converge. On a host that has
  never converged, the apt-get calls ordered before apt-upgrades
  (roles/apm-server/default.rb:10, cookbooks/lxc-apm-server/default.rb:73 and
  :108, cookbooks/lxc-mask-unsupported-units/default.rb:153, awscli's
  `install_package "unzip"`) also run before 52fleet-dpkg-lock exists, so they
  do not wait for the dpkg lock. The old one-shot `apt-mark hold` remains at
  cookbooks/lxc-elasticsearch/default.rb:178-181 and
  cookbooks/lxc-kibana/default.rb:128-131.
- **Why**: a new or rebuilt CT whose first converge starts near an apt-daily
  run can stop half-way, as CT 116 did on 2026-12-08.
- **First step**: move the retry loop into one helper in cookbooks/functions
  (that change makes role-equivalence compare every shim; plan for the
  diff), match `Could not get lock` as well, and use it for the `apt-get
  update` resources and the two remaining holds; write 52fleet-dpkg-lock
  before the first role. Close when
  cookbooks/elastic-agent/test/test-apt-mark-lock-wait.sh, or its successor,
  also covers `apt-get update` under a held lists lock.

## chief-of-staff tests: environment and load failures in the cos-ledger-tests suite (Low)

- **Cites**: every `file:line` below refers to commit
  4cad980da6ed3a4bc44293ffe5cdb7c8a79fc1f0; the files are in the `scripts`
  directory of the chief-of-staff skill unless the cite gives a path from the
  repository root.
- **Failure class**: pre-existing failures that come from the test
  environment, not from the code. (1) Under load, a subprocess call or a wait
  with a 10-second timeout runs out. One run of the cos-ledger-tests command on
  a copy of 4cad980d reaches these 10-second timeouts (the counts are calls in
  that run; the unittest discover run reaches the same sites with the same
  counts, except 70 `hc get` calls of the polling `terminal_condition` in place
  of 66). Test side, in the test process: `call` at `test_envelopes.py:51-52`
  (443 calls, also from `test_ledger_revisions.py` and `test_envelope_files.py`,
  which import it at `test_ledger_revisions.py:7` and
  `test_envelope_files.py:12`), `ledger` at `test_takeover.py:102-103` (308),
  `run_script` at `test_inbox.py:45-47` (189, with the timeout passed again at
  `test_inbox.py:227` and `test_inbox.py:239`), `call` at `test_tasks.py:49-50`
  (391) and the single calls at `test_tasks.py:153` (2), `test_tasks.py:278` (2)
  and `test_tasks.py:444-446` (1), `call` at `test_observe_herdr.py:51-52` (217)
  and `test_observe_herdr.py:407-410` (1), `call` at `test_observe.py:35-36`
  (49), `call` at `test_conditional_review.py:50-55` (75),
  `test_agy_dispatch.py:56` (1), the `communicate` calls at `test_watch.py:349`,
  `test_watch.py:365`, `test_watch.py:379`, `test_watch.py:383` and
  `test_watch.py:390` (1 each), the 10-second deadline loops at
  `test_watch.py:331` (in `start`, 4), `test_watch.py:360` (1) and
  `test_watch.py:374` (1), and the `wait` at `test_board.py:1300` (1). The
  `wait` in `stop` at `test_board.py:1227` (12) is caught: the process is then
  killed and waited for again (`test_board.py:1228-1230`), so its expiry cannot
  fail a test on its own. Helper side: the `git` helper of `codex_repository`
  (`placement.py:68`, timeout at `placement.py:80`; 7572 calls), the `git`
  helper of `read_scope_snapshot` (`placement.py:180`, timeout at
  `placement.py:190-191`; 1155), the `git` helper of `workspace_facts`
  (`placement.py:162`, run at `placement.py:165-166`; 57, all from
  `test_quota.py`: 33 through `verify_workspace_binding`, `placement.py:340`,
  and 24 from `run`'s workspace branch, `tasks.py:2755`), `mise which codex` in
  `inspect_installed_codex` (`placement.py:385`, run at `placement.py:388-389`;
  13, from `test_quota.py`), the default timeout of `native`
  (`placement.py:792`, run at `placement.py:794-795`; 234: 223 through
  `caller_proof`, `placement.py:816`, from `admit_route`, `tasks.py:1449`, 6
  called by `test_worker_placement.py` directly, 3 through `Herdr.call`,
  `placement.py:1523-1525`, and 2 through `Hc.call`, `placement.py:1635-1636`,
  these 5 by way of the test's stand-in `failing`,
  `test_worker_placement.py:4637-4641`), the connection deadline of `Connect`
  (`placement.py:1394`; 5, all in
  `test_connect_newline_protocol_namespace_and_bounds`, whose first connection
  at `test_worker_placement.py:4144` keeps it; see (4)), `mise which` in
  `resolve_mise_shim` (`placement.py:2661`, run at `placement.py:2667-2668`; 27,
  from `test_agy_dispatch.py` and `test_worker_placement.py` through
  `resolve_program_path`, `placement.py:2706`), the `herdr` helper of `closable`
  (`tasks.py:1213-1215`; 261, from `test_pane_lifecycle.py` through `run`,
  `tasks.py:2354`), the `git` helper of `repository_key` (`tasks.py:1311`, run
  at `tasks.py:1314-1315`; 130, from `test_linear.py` and `test_quota.py`), `hc
  get` in `terminal_condition` (run at `watch.py:270-271`, timeout `HC_TIMEOUT`
  at `watch.py:55`; 66, in `watch.py` children of `test_watch.py`) and the `gh
  pr view` deadline of `PrCache#view` (loop at `board.rb:889-899`, timeout
  `GH_TIMEOUT` at `board.rb:44`; 9, in `board.rb`
  children of `test_board.py`). The last two catch an expiry (`watch.py:272-273`
  returns `None`, `board.rb:908` returns `nil`), so a test fails there only when
  it needs that answer. The helpers run in the test process when a test calls
  them or `tasks.run` directly, as for example `test_worker_placement.py`,
  `test_pane_lifecycle.py` (`test_pane_lifecycle.py:91`),
  `test_conditional_review.py` (`test_conditional_review.py:81`) and
  `test_envelopes.py` (`test_envelopes.py:64`) do, and in the `tasks.py`
  children that the test-side `call` helpers start (912 of the
  `codex_repository` calls, 40 of the `read_scope_snapshot` calls and 187 of the
  `native` calls). `test_worker_placement.py`'s
  `test_hc_recipe_each_preflight_binding` (`test_worker_placement.py:4218`)
  reaches two of them in each of its five cases. `codex_trust_evidence`
  (`placement.py:122`, call of `codex_repository` at `placement.py:124`) runs 9
  times per case without a deadline, and each run makes four `git rev-parse`
  calls (`placement.py:88`, `placement.py:90`, `placement.py:93`,
  `placement.py:94`), so 180 calls over the test: once from the attempt's Codex
  branch (`tasks.py:3558`) in the fixture's `attempt` of a Codex
  `repository_read` task on route `hc` (`test_worker_placement.py:2404`,
  `test_worker_placement.py:2429`), which `live_worker`
  (`test_worker_placement.py:3176`) runs for `fresh_worker`
  (`test_worker_placement.py:3245`, called at `test_worker_placement.py:4220`);
  twice from `run` for later commands (`tasks.py:2571`) in `open`
  (`test_worker_placement.py:2629`, `test_worker_placement.py:2634`), called
  from `live_worker` at `test_worker_placement.py:3178`; twice the same way from
  the test's `helper_call` (`test_worker_placement.py:3224`, called at
  `test_worker_placement.py:4224` and `test_worker_placement.py:4230`); and
  four times from `recheck_dispatch` (`placement.py:3280`) inside
  `open_allocation` for that `open`'s `worker-open` (`tasks.py:3470`). The calls
  run at `placement.py:83-84`, and a timeout there is turned into `Codex cwd is
  not a valid local repository` at `placement.py:85-86`. The `read_scope_snapshot` helper
  runs five `git` calls per case, 25 over the test, from the same attempt
  (`tasks.py:3609`), among them `git status --porcelain=v1 -z
  --untracked-files=all` on the fixture repository (`placement.py:222`,
  `placement.py:199`); a timeout there is turned into `read-only scope Git
  status is unavailable` at `placement.py:192-193`. A loaded host can take
  longer than 10 seconds for any of these calls. Also
  `test_worker_placement.py`'s
  `test_auto_worker_start_journals_intent_and_reads_native_process`
  (`test_worker_placement.py:462`) fails when one of two 60-second windows
  runs out. (a) The quota selection lease: its fixture registers a selection
  (`test_worker_placement.py:2482`), and the test then compares the clock with
  that lease in two functions. `verify_current_selection` (`tasks.py:1966`,
  clock read at `tasks.py:1981`, check at `tasks.py:1983-1988`) is reached 14
  times: once from `run`'s `attempt` branch (`tasks.py:3519`, from
  `test_worker_placement.py:2484`); 12 times from `verify_auto_dispatch`
  (`placement.py:632`, call at `placement.py:641`), which `run` calls for
  `launch-command`, `bind`, `worker-open`, `worker-start` and the helper
  commands (`tasks.py:2576-2582`) and `recheck_dispatch` calls again
  (`placement.py:3253`, call at `placement.py:3288`); and once from
  `open_allocation` (`placement.py:3297`, call at `placement.py:3464`) for
  `worker-open` (`tasks.py:3470`, from `test_worker_placement.py:522`). Three
  of the `placement.py:641` calls run inside a block that expects an error:
  two inside the `assertRaisesRegex` of the held `worker-start`
  (`test_worker_placement.py:528-529`), whose message check would still report
  an expiry there, and one inside the `assertRaises(ValueError)` of the last
  `worker-start` (`test_worker_placement.py:649-650`), which hides an expiry
  there. So 13 calls (11 from `placement.py:641`) run outside an
  `assertRaises`, and 11 (9) outside every `assertRaises` or
  `assertRaisesRegex` block. `advance_selection` (`tasks.py:2001`, clock read
  at `tasks.py:2012`, check at `tasks.py:2014-2019`, `selection transition
  lease expired`), which keeps `issued_at` and never extends `expires_at`
  (`tasks.py:2031-2032`), is reached six times, none inside such a block: from
  `open_allocation` for `worker-open` at `placement.py:3439`,
  `placement.py:3482` and `placement.py:3567`; from `run`'s `bind` branch at
  `tasks.py:3750` (from `test_worker_placement.py:524`); and from
  `start_worker` (`placement.py:4763`) for `worker-start` at
  `placement.py:4824` and `placement.py:4858` (from
  `test_worker_placement.py:535`). Since #1399 both checks let an expired
  lease pass when `start_consumed_lease` (`tasks.py:1932`) shows that the
  reserved attempt journaled its native start intent while the lease was
  valid: in `verify_current_selection` only for a call that presents the
  intent token of an allocation whose process has a creation receipt
  (`tasks.py:1985-1987`), in `advance_selection` also once the start is
  receipted (`tasks.py:2016-2018`). In this test only the post-start
  `advance_selection` at `placement.py:4858` qualifies, because the native
  start is already `started` there, so that check passes after the lease runs
  out; every other check of (a), the in-start one at `placement.py:4824`
  included, fails then. The recorded failure, `quota selection lease expired
  or is invalid`, hit the `open_allocation` call at `placement.py:3464` during
  `worker-open`. The lease is the `expires_at` that `quota.selection_proposal`
  sets (`quota.py:325`, `quota.py:331`): at most 60 seconds of wall-clock time
  counted from the selection's issue time (`issued_at`, taken at
  `tasks.py:2809`), earlier when an available quota signal's observation plus
  60 seconds or `valid_until` comes first (`quota.py:319`) or an exhausted
  signal's `reset` comes first (`quota.py:320-321`), counting only the
  candidates up to the selected one (`quota.py:324`). No subprocess timeout
  controls it. (b) The freshness window of `run`'s `quota-interrupt` branch
  (`tasks.py:2957`, clock read at `tasks.py:3036`, check at
  `tasks.py:3045-3046`, `quota interruption requires fresh bound native
  evidence`), reached twice and never exempted. The registered receipt `later`
  (`test_worker_placement.py:748`) is stamped with the native start's
  `intent_at` plus 2 microseconds (`test_worker_placement.py:732-734`) and is
  checked at `test_worker_placement.py:772-774`, after six
  `verify_quota_interruption` calls (five at
  `test_worker_placement.py:754-767`, one at `tasks.py:3025`). The screen that
  `interruption-inspect` captures (`capture_interruption_screen`,
  `placement.py:4343`, stamped at `placement.py:4383`;
  `test_worker_placement.py:781-782`) is checked at
  `test_worker_placement.py:783-785`. Each check fails once 60 seconds have
  passed since its stamp. (2) The AF_UNIX binds of `test_envelope_files.py`
  fail with `AF_UNIX path too long` because a socket path is limited to 107
  bytes: the bind at `test_envelope_files.py:64` adds 19 characters to
  `TMPDIR` (a `tempfile.TemporaryDirectory()`, `test_envelopes.py:19`, plus
  `/socket`) and fails when `TMPDIR` is longer than 88 characters; the bind at
  `test_envelope_files.py:87` adds 22 (`cos-s-XXXXXXXX` plus `/socket`,
  `test_envelope_files.py:85-86`) and fails above 85. (3) Under load,
  `test_remote_dispatch.py`'s
  `test_document_allocator_reuses_saved_target_and_controller_helpers`
  (`test_remote_dispatch.py:205`) fails with `subprocess.TimeoutExpired`: each
  dispatch block runs in `bash` with an 8-second subprocess timeout
  (`test_remote_dispatch.py:107-108`), and a loaded host takes longer. (4)
  Under load, `test_worker_placement.py`'s
  `test_connect_newline_protocol_namespace_and_bounds`
  (`test_worker_placement.py:4126`) failed with `TimeoutError: document
  connection exceeded ten seconds` (`placement.py:1436`) while every mode had
  a connection deadline of 0.25 s or 0.5 s in place of the 10-second default
  (`placement.py:1394`). #1400 keeps 0.25 s only for the `timeout` mode and
  gives the modes that expect another error 8 seconds
  (`test_worker_placement.py:4153`), which was this entry's first step for
  (4); this entry records no load run of (4) since. Seen on main, where the
  suite passes in CI: the timeouts at `test_envelopes.py:52` and
  `test_takeover.py:103`, the two 60-second windows, (2) and (3) (during the fix
  of PR #1383 and in the controller check of PR #1390), the
  `read_scope_snapshot` status timeout (in a local run of the suite for PR
  #1408, whose scripts were main's) and (4) before #1400. In a loaded local run
  of the suite on a copy whose scripts are 4cad980d's, `test_inbox.py:46` ran
  out once and `test_envelopes.py:52` twice. The other timeouts of (1), the
  `codex_repository` `rev-parse` calls among them, are reached but have not been
  seen to run out.
- **Why**: a local run of the suite fails for reasons unrelated to a change,
  so a real failure is easy to dismiss with them.
- **First step**: in `test_envelope_files.py`, create the socket directory with
  `tempfile.mkdtemp(dir="/tmp")` when `len(os.environ.get("TMPDIR", ""))` is
  over 85; add a module `timeouts.py` to the scripts directory, list it as
  `scripts/timeouts.py` in every deploy list that `test_deploy_lists_agree`
  (`test_skill_layout.py:167-177`) keeps equal (the `%w(...)` list at
  `cookbooks/claude-code/chief-of-staff-skill.rb:13`, `expected_cos_files` at
  `bin/test-claude-distribution:193-198` and the set added to `UPSTREAM_DEPLOY`
  at `test_agy_dispatch.py:770`), so the deployed `tasks.py` and `watch.py` can
  import it, and have its `seconds(default=10)` return `COS_TEST_TIMEOUT` as a
  number when that variable is set and `default` otherwise, read at each call,
  and use it in
  place of the literal at every timeout of (1): on the test side at
  `test_envelopes.py:52`, `test_takeover.py:103`, `test_inbox.py:45` (default
  `None`, meaning `seconds()`), `test_inbox.py:227`, `test_inbox.py:239`,
  `test_tasks.py:50`, `test_tasks.py:153`, `test_tasks.py:278`,
  `test_tasks.py:446`, `test_observe_herdr.py:52`, `test_observe_herdr.py:410`,
  `test_observe.py:36`, `test_conditional_review.py:55`,
  `test_agy_dispatch.py:56`, `test_watch.py:331`, `test_watch.py:349`,
  `test_watch.py:360`, `test_watch.py:365`, `test_watch.py:374`,
  `test_watch.py:379`, `test_watch.py:383`, `test_watch.py:390`,
  `test_board.py:1227`, `test_board.py:1230` and `test_board.py:1300`, with
  `seconds(8)` for the 8-second timeout of `test_remote_dispatch.py:108`; on the
  helper side at `placement.py:80`, `placement.py:162`, `placement.py:385`,
  `placement.py:2661` and `tasks.py:1311` (each keeps `min(seconds(), deadline -
  now)`, so a deadline still caps it), at `placement.py:191`,
  `placement.py:1394`, `tasks.py:1215` and `watch.py:55`, and as the default of
  `native` and `Herdr.call` (`placement.py:792`, `placement.py:1523-1524`,
  `timeout=None` meaning `seconds()`; `Hc.call`, `placement.py:1635-1636`,
  passes no timeout and so gets `native`'s); `board.rb:44` reads the same
  variable.
  The runner sets the variable once in the environment: the test process reads
  it from `os.environ`, and every test module that starts `tasks.py`, `watch.py`
  or `board.rb` builds the child's environment from `os.environ` (for example
  `test_envelopes.py:31`, `test_inbox.py:35`, `test_tasks.py:31`,
  `test_takeover.py:76`, `test_watch.py:61`, `test_board.py:370`), so the
  children read the same value. Nothing is assigned or patched, so
  `fresh_worker`'s `patch.stopall()` (`test_worker_placement.py:3243`) cannot
  undo it. On copies of 4cad980d with `COS_TEST_TIMEOUT=30` and one call slowed
  to 11 seconds (a `rev-parse --is-bare-repository` and a `read_scope_snapshot`
  status call in `test_hc_recipe_each_preflight_binding`, a `run_script` child
  in `test_inbox.py`'s `setUp`, and the in-process `read_scope_snapshot` status
  call of `test_conditional_review.py:81`), the unchanged tests failed at
  `placement.py:86`, `placement.py:193`, `test_inbox.py:46-47` and
  `placement.py:193`, and with this change all four passed; and, in
  `test_auto_worker_start_journals_intent_and_reads_native_process`, give
  `tasks` and `placement` a logical clock before the fixture runs: a
  `datetime` subclass, patched the way `shifted_clock`
  (`test_worker_placement.py:5803`) patches them, whose `now()` moves 1 ms per
  read and never with wall-clock time. Every check in (a) and (b) then
  compares two readings of that clock, and the stamps come from it too
  (`intent_at` at `placement.py:4810`, the screen at `placement.py:4383`), so
  no lease or freshness check of the test can fail because of elapsed
  wall-clock time. Also give the test's two fixture processes that end on
  their own after 60 seconds, the native worker
  (`test_worker_placement.py:505`) and the detached process
  (`test_worker_placement.py:668`), 3600 seconds: a slower run outlives the
  worker, and `verify_started_attempt` (`test_worker_placement.py:541`) then
  finds no process. On copies of 50b53942 with and without this change, a real
  61-second delay just before each of the 19 times the test reaches a check of
  (a) or (b) outside every `assertRaises` or `assertRaisesRegex` block failed
  the unchanged test at that check at 18 points; at the post-start
  `advance_selection` (`placement.py:4858`) the check passed after the lease
  had run out, and the unchanged test failed later at `verify_started_attempt`
  (`test_worker_placement.py:541`), because the 60-second worker had exited.
  The changed test passed at all 19 points. Before #1399 to #1401, on a copy
  of PR #1398's branch with this change, in the order unchanged, changed,
  changed, unchanged, under 64 and under 128 busy loops pinned to the test's
  CPU, the changed test passed all four runs (up to 600 seconds) and the
  unchanged test failed all four at a lease or freshness check. Close when, with
  `COS_TEST_TIMEOUT=60` set, the suite passes with a 98-character `TMPDIR` and
  under `stress -c <cores>`.

## chief-of-staff ledger: a merged needs-user task cannot be accepted (Low)

- **Failure class**: `tasks.py update` refuses `needs-user -> accepted`, and
  `reviewing` needs observed evidence from a live worker. A task whose pull
  request merged but whose owner device checks never ran can only end as
  `cancelled`, so Linear goes Done -> Canceled (2026-12-06, SH1-350/226/231/179).
- **Why**: the ledger records a finished piece of work as a cancelled one.
- **First step**: in `tasks.py`, allow `needs-user -> accepted` when every
  recorded pull request is MERGED and `--waived-by-owner` carries an owner
  answer, with a test beside `test_tasks.py`. Close when such a task reaches
  `accepted` without a worker.

## role-equivalence compares a block guard only by its presence (Low)

- **Failure class**: `test/fleet/dump-node.rb` records an `only_if`/`not_if`
  written as a Ruby block as the constant `"<block>"`, so check (e) of
  `test/fleet/equivalence.sh compare` sees that a block guard exists but not
  what it does; a changed or inverted block guard compares EQUAL. String
  guards are compared in full (re-review of setup PR 1356, low 1).
- **Why**: a shim that moves a resource with a block guard could change the
  guard unnoticed.
- **First step**: list the block guards the two reference entries compile
  (`jq '.resources[] | select(.meta.only_if == "<block>" or .meta.not_if ==
  "<block>")'` on a dump), then record each block's source location
  (`Proc#source_location` where mruby provides it, else the declaring
  recipe and line) and a digest of that source text in the dump. Close when
  a mutant that inverts one block guard is reported by compare.

## role-equivalence runs the PR's own harness on both trees (Low)

- **Failure class**: the job steps come from the PR's merge commit, the base
  tree receives head's dump-node.rb and fake-ssh, and compare, fake-aws and
  order-exceptions.json come from the head checkout. A phase 4 PR that also
  edits test/fleet/** or the role-equivalence job could make its own shim
  change compare EQUAL; the Q17 merge rule ("green run") puts no condition on
  such edits (re-review of setup PR 1356, low 2). The controller makes "no
  harness edits in a shim PR" part of the phase 4 merge rule.
- **Why**: the gate a shim PR must pass should not be editable by that PR.
- **First step**: in the filter step, fail the job when the diff touches both
  a converted entry (pve/*.rb with fleet_legacy_entry) or roles/ and any of
  test/fleet/(equivalence.sh|fake-aws|fake-ssh|dump-node.rb|order-exceptions.json)
  or the role-equivalence job block; or run compare from the base tree's
  harness. Close when a shim PR that edits the harness cannot go green.

## self-heal resize: a run cut by the session cap or ending in a post-PUT exit 3 leaves no needs-human signal (Low)

- **Failure class**: the resolve session is capped at 1800 s
  (`cookbooks/self-heal-loops/files/self-heal-resolve-run.sh:36`, rc only
  logged at :181-188), and SKILL.md lets a non-dry `self-heal-infra-apply.sh`
  run (worst case 482 s) start in the session's last minutes with no marker
  before the PUT. A cap that lands between the PUT and the record leaves the
  CT resized and `contracts/devices.json` unrecorded with no exit 6 and no
  label (lows 1 and 12 of the fourth review of setup PR 1352). Exit 3 can
  also follow a PUT that applied (post-PUT verify), but SKILL.md files it
  under the generic "API/verify" path without the label-first --show-live
  reconcile (low 2). SKILL.md shows the dry run and the real run in one code
  block without saying to run them in separate Bash calls; together their
  bound (240 + 482 s) exceeds the 600 s call cap (low 4).
- **Why**: the next `terraform apply` from devices.json would shrink a CT
  that the wrapper resized if a human closes the issue or the next cycle
  does not re-request the same size.
- **First step**: in `cookbooks/claude-code/files/skills/self-heal-resolve/SKILL.md`,
  (1) add `self-heal-needs-human` (or a "resize in progress: <ct> <mb>
  <cores>" bot comment) before the non-dry run and remove it only on exit 0;
  (2) skip a resize when less than about 600 s of the session remains;
  (3) put exit 3 after the PUT ("post-PUT verify failed") in the label-first
  `--show-live` set; (4) say that the dry run and the real run each go in
  their own Bash call with timeout 600000. Optionally have
  `self-heal-resolve-run.sh` label the issue it was working on when the
  session exits 124. Close when each of the four is in SKILL.md.

## self-heal resize: the reconcile read can name the wrong CT or endpoint (Low)

- **Failure class**: `--show-live <ct>` resolves the key to a ct_id from the
  clone's origin/main, which a retry has already fetched; when main
  reassigned the CT's ct_id during the run, it reads the new CT, not the one
  that was resized (lows 3 and 10a). `show_live` also takes the PVE endpoint
  from the shared clone's working copy (DEVICES), while do_resize takes it
  from origin/main (low 10b).
- **Why**: fourth review of setup PR 1352; the label is already set, but the
  reconcile comment can describe the wrong CT or fail on a feature-branch IP.
- **First step**: SKILL.md passes the ct_id from the exit-6 ERROR line
  (`<ct>(<ct_id>)`) or the dry-run line to `--show-live <ct_id>`, and
  `show_live` sets DEVICES from `origin/main:contracts/devices.json` before
  `_pve_curl`; add a self_test case with a moved ct_id. Close when both hold.

## self-heal resize wrapper: a zero bound and the final try's lost ack (Low)

- **Failure class**: GNU `timeout 0` means no limit, so
  `SELF_HEAL_INFRA_GIT_TIMEOUT=0` (WORST_CASE 242 s), `AWS_TIMEOUT=0` (422 s)
  or both (182 s) pass the 540 s check while git or aws run unbounded
  (low 7).
  The landed-push-with-lost-ack fix covers tries 1 and 2 only: on the final
  try record_resize returns 1 without fetching, and the run exits 6 with a
  false "main does not record it" (low 9).
- **Why**: fourth review of setup PR 1352; both end in needs-human, not in a
  silent divergence, but one is a misconfiguration hole and one a false alarm.
- **First step**: in `self-heal-infra-apply.sh`, refuse (exit 2) any of
  LOCK_WAIT, GIT_TIMEOUT, AWS_TIMEOUT or PUBLISH_TRIES below 1 next to the
  WORST_CASE check; after the final failed push, fetch once and return 0
  when the fresh base already records the request. Add a self_test case for
  each (GIT_TIMEOUT=0 refuses; a git shim that lands the third push and
  exits 1). Close when both cases pass and their mutants are caught.

## self-heal resize self-test: (16) and (17) do not set up what they claim (Low)

- **Failure class**: (16) never makes main disagree with live (the x2 clone
  is behind main, so its push is rejected with stderr discarded), holds the
  lock for less time than the read could wait, and its "no PUT" assertion
  compares a count with itself; a show-live that reports origin/main's
  values, fetches or waits on the lock still passes (lows 6 and 8). (17)
  matches one spelling of each network call (`git -C "${HM_DIR}"
  fetch|push`, `aws sts|ssm `, `curl -s`), so a respelled unbounded call
  passes (lows 5 and 11).
- **Why**: fourth review of setup PR 1352; nothing guards the R3-M2 fix.
- **First step**: in (16), `git -C "${x2}" pull -q --ff-only origin main`
  before the push and assert main moved; run show-live under `timeout 3`
  while the lock is held longer; capture the PUT count before (16); add
  one-key bodies. In (17), match `\bgit\b.*\b(fetch|push|pull|ls-remote)\b`
  and any curl without `--max-time`, or add a dynamic test with a hanging
  stub git and small bounds. Close when each defect named above has a
  mutant that the self-test catches.

## check-mirror's entry reader: no mutant covers the search past the first hash, or the unbalanced-brace report (Low)

- **Failure class**: `entry_literal` in `bin/fleet-plan` reads every
  `<hash>: { ... }` of an entry recipe with balanced braces and moves on
  (`pos = stop + 1`) when the key is not in the first one; it reports
  "unbalanced braces" when a hash never closes. No test fails if the loop
  stops after the first hash or if the unbalanced case falls back silently.
- **Why**: the review of setup PR 1354 (role split phase 3, before live
  check 3.3b) found both paths untested; neither shape is in today's entry
  recipes.
- **First step**: in `test/fleet/check_mirror_test.rb`, add an entry whose
  first `pve_host: { ... }` lacks the key and a second one sets it to a
  wrong value (expect a mismatch), and an entry with an unclosed
  `pve_host: {` (expect "unbalanced braces"); add the two mutants
  (`pos = stop + 1` -> `break`; the unbalanced `return` -> `return [nil, nil]`).
  Close when both mutants are caught.

## check-mirror ignores a data_mounts override written in a form the reader does not parse (Low)

- **Failure class**: `check-mirror` reads an entry's parameter only as
  `<hash>: { <key>: <scalar> }`. An override written as
  `node[:pve_host][:data_mounts] = [...]`, with a string key
  (`"data_mounts":`), or as `:pve_host => { ... }` is not seen, so the
  check compares the cookbook fallback and passes while the host uses the
  override.
- **Why**: the review of setup PR 1354 (role split phase 3); the
  `cookbooks/pve-host` comment documents the entry override as the way to
  change data_mounts.
- **First step**: in `entry_params`, after the literal lookup, search the
  comment-stripped entry text for the key in any form
  (`/[:"']#{key}\b/`) inside a mention of the hash; when it is there but no
  literal was read, report "cannot read the entry's <hash>.<key>". Add one
  case and one mutant per form. Close when all three forms are reported.

## Removing the es-memory journald opt-out needs a paired home-monitor data commit (Low)

- **Failure class**: `pve/lxc-es-memory.rb` sets
  `node.reverse_merge!(lxc_journald: { enabled: false })`, and its comment
  schedules the line for removal in the third journald PR. Since role split
  phase 3, home-monitor `contracts/devices.json` (version 3) carries the same
  value as an instance parameter of es-memory (`lxc-base` `params`
  `journald_enabled: false`). Removing only the setup line leaves the
  published inventory asserting the opt-out; `bin/fleet-plan check-mirror`
  then reports `es-memory: lxc_journald.enabled false differs from
  lxc-es-memory.rb's true`, and after phase 5 the inventory value would win.
- **Why**: found by the review of home-monitor PR 199 (H3-B); out of that
  PR's scope.
- **First step**: in the same change that drops the line, open a home-monitor
  data commit that removes es-memory's `lxc-base` `params` entry (apply it
  through the runbook in home-monitor `contracts/README.md`), and run
  `bin/fleet-plan check-mirror --pinned` (or `--inventory` on the rendered
  body) before merging the setup PR. Close when both have landed and
  check-mirror reports OK.

## mcp-fleet-health "External edges OK" stat is green only at 4 of 3 targets (Low)

- **Failure class**: the stat in `mcp-fleet-health.json` has a green threshold of
  4 for 3 targets, so it never shows green.
- **Why**: left over from the McpAuthFailing / McpInitializeFailing rewrite.
- **First step**: set the threshold to the number of targets. Close when the
  stat is green with every edge reachable.

## Memory proxy allow-list has no freshness signal; an old list can stay in force (Medium)

- **Failure class**: `lxc-es-memory` regenerates
  `/opt/es-memory/proxy-allowed-subs.env` from SSM
  `/memory/proxy-allowed-subs` on each converge and keeps the previous file
  when the parameter cannot be read or fails validation. If SSM, the
  `pve-bootstrap-ssm` credentials or the parameter break, an address removed
  from the parameter keeps access indefinitely, and the only trace is a
  `WARN generate-proxy-allowed-subs` line in the runner log. Even when
  everything works, a reduction reaches the proxy only at the next converge
  (reconcile interval 3600 s + jitter up to 3600 s).
- **Why**: the adversarial review of the SSM allow-list PR (2026-11-19)
  required a bound on fail-static for an auth allow-list. The owner chose to
  ship the mechanism first and split the metric into a follow-up PR to keep
  the first one reviewable.
- **First step**: add a node_exporter textfile metric on CT 119 in the
  `memory-keeper-health` pattern (script under `files/` plus a timer, installed
  with `systemd_unit`): file age in seconds, last sync ok (0/1), and the entry
  count of the file and of `/proc/<MainPID>/environ`. Alert when the age
  exceeds 24 h or the two counts differ. Close it when the alert exists and a
  deliberate `aws` failure on CT 119 raises it. Delete this entry in that
  commit.

## memory-v2-proxy takes about 90 s to restart, so every converge that changes it drops the memory endpoint for that long (Medium)

- **Failure class**: after `systemctl restart memory-v2-proxy` the old process
  stayed in `deactivating` for 91 s (2026-11-19, CT 119: restart requested
  17:30:13, new process active 17:31:44) and the new one started only after the
  stop timeout. `proxy.py` ends in `web.run_app(app, host=..., port=...)` with the
  default `shutdown_timeout` of 60 s and serves long-lived `text/event-stream`
  responses (`proxy.py:425`); the unit sets no `TimeoutStopSec`, so systemd waits
  its default 90 s. Every change that restarts the proxy (an ai-memory pin bump,
  a changed allow-list file) is a ~90 s outage of `/memory`. The open stream that
  held the shutdown was not identified, so the cause is the likely one, not a
  proven one.
- **Why**: seen while rolling out the SSM allow-list. It predates that change
  and is outside its scope; the proxy and its unit live in ai-memory
  (`systemd/memory-v2-proxy.service` is agent-protected, so the owner approves).
- **First step**: in ai-memory pass a short `shutdown_timeout` (for example 5 s)
  to `web.run_app` and set `TimeoutStopSec=15` in the unit, then bump
  `ai-memory.pin` and the mirrored unit here. Measure by restarting once on
  CT 119 and subtracting `ActiveEnterTimestamp`s. Close it when a restart takes
  under 20 s. Delete this entry in that commit.

## Commit hooks skip tests for commits behind unmodelled wrappers (Low)

- **Failure class**: `cookbooks/claude-code/files/hooks/git-command.rb`
  marks a `git commit` found only inside an unmodelled wrapper's string
  (`flock -c`, `sg -c`, `watch`, `parallel`, `tmux send-keys`, `trap`,
  `git rebase -x` / `--exec=`, a script's arguments) as uncertain, with no
  directory. The string now starts under the directory its command runs in
  (`scan_nested` roots it at the outer cwd's candidates), so
  `block-co-authored-by.rb` reads its relative message files there, but the
  commit stays uncertain: `pre-commit-test.rb` skips it, also under a
  definite cwd (`cd X && flock L -c 'git commit ...'`), so the commit lands
  without the project tests. The block hook's own residual holes (run-time
  values, files written by programs it does not model, aliases, stdin
  scripts to non-shell programs, `git merge/tag/commit-tree -m`) are listed
  in its header; the three it keeps open by decision are the next entry.
- **Why**: accepted scope of SH1-86 / PR #1130 (2026-11-06). The actor is a
  cooperating Claude following the harness attribution line, so wrapper
  hunting stops at shapes it really emits, and testing a guessed directory
  is worse than skipping.
- **First step**: model `flock [options] LOCK -c S` / `--command S` and `sg
  GROUP -c S` (the unmodelled forms Claude emits) explicitly in
  `GitCommand::Evaluator#wrapped`, running S through `run_shell` like
  `script -c`, so their commits are certain with the inherited directory and
  `pre-commit-test.rb` tests them; then flip the `flock L -c` NOMAKE cases in
  `test-commit-hooks.sh` to tested ones (rc 2 on failrepo).

## Co-Authored-By hook misses three command shapes kept open by decision (Low)

- **Failure class**: `cookbooks/claude-code/files/hooks/block-co-authored-by.rb`
  (through `git-command.rb`) lets a Co-Authored-By trailer through in three
  shapes. (a) `L || R` with a relative `cd` in R: triggers when a failed
  relative cd picks the cwd, as in `cd a 2>/dev/null || cd b; git commit -F
  m` with the trailer in `b/m` (also `-m "$(cat m)"`, `-F - < m`). R is
  evaluated from where L ended, so `m` is looked for under `a`, `a/b` and
  the entry directory, never `b`. (b) a script that is the literal output
  of a command substitution: triggers on `bash -c "$(cat <<'EOF' ... EOF)"`,
  `S=$(cat <<'EOF' ... EOF); bash -c "$S"` and ssh / eval / `flock -c` of
  such output. Only the substitution's body is parsed, where `cat <<EOF` is
  data, so the commit is never seen. (c) an interpreter's program: triggers
  on `python3 -c 'import os; os.system("git commit -m x -m \"Co-Authored-By:
  ...\"")'`, `ruby -e 'system(...)'` or backticks, `perl -e 'system ...'`,
  `node -e 'execSync(...)'`. The -e / -E / -c / -p / --eval program is not
  scanned at all.
- **Why**: accepted by the owner for SH1-86 / PR #1130 (2026-11-06); the
  actor is a cooperating Claude and the CLAUDE.md rule is the enforcement
  there. (a): the naive fix, starting R in the directory before L, turned
  `cd a || exit 1; git commit` into an unknown cwd, which costs
  `pre-commit-test.rb` its most common guard form. (b) and (c) need a model
  the parser does not have; scanning interpreter programs as shell blocked
  `print("...")` one-liners and the hook's own payload builders (`python3 -c
  'print(json.dumps(...))' | ruby block-co-authored-by.rb`).
- **First step**: (a) make a right side that ends in `exit` / `return` drop
  out of the merge in `Evaluator#close_or` (it never reaches the next
  command), then start R from `Flow#origin` (already recorded by
  `flow_op`), with a `cands` case in `test-commit-hooks.sh` showing `cd a ||
  exit 1; git commit` keeps `/w/a` while `cd a 2>/dev/null || cd b` gains
  `/w/b`. (b) where a script word is taken (`Evaluator#shell_script`,
  `ssh_command`, the `eval` branch of `finish`, `scan_nested`), use the
  literal output of a word that is exactly one `$(...)` (`subst_output`,
  also through a variable) as the script, with a `pair` for `bash -c "$(cat
  <<'EOF' ... EOF)"`. (c) scan the string literals passed to known
  shell-out calls (`os.system(`, `subprocess.*(..., shell=True)`, Ruby
  `system(` / backticks / `%x{`, perl `system` / `qx`, node `execSync(`) of
  an `interpreter_programs` word as nested command strings, starting with
  `os.system`, and flip the `python3 -c 'os.system(...)'` case in
  `test-commit-hooks.sh` back to BLOCK.

## session-search Codex follow-ups left after PR #1102 (Low)

- **Failure class**: three residual edges of the Codex ingest/search path.
  (1) An interactive `codex fork` is indexed only from the child's own
  `thread_settings_applied` checkpoint (`session_codex.IndexState`); a fork
  without that event drops the whole session from search silently. Only a
  synthetic fixture covers this — no real `codex fork` rollout existed on
  pro-dev to check against (real subagents were checked: 328→169, 484→73,
  622→95 records kept). (2) While `/status` answers non-200,
  `Shipper.ship_file` re-probes and raises a `ShipError` per Codex file, so
  each sweep logs one WARN per rollout until the server recovers.
  (3) Subagent rollouts have no user message after the inherited prefix, so
  their title is empty in `--all` results.
- **Why**: found while re-reviewing PR #1102 (2026-10-26); none blocked the
  merge.
- **First step**: run one real `codex fork <UUID>` turn on pro-dev, then
  `ccs search` a phrase from the child's own turn and confirm the fork is
  found with the child's title; for (2), cache a failed capability probe for
  the rest of the run and log it once.

## AGENTS.md cites a secondary-summary backing procedure that data-collection.md does not contain (Low)

- **Failure class**: `cookbooks/claude-code/files/AGENTS.md` (Domain term verification bullet and the Detail playbooks row) points to `~/.claude/docs/data-collection.md` for "procedure and verification commands" for backing secondary summaries and cited URLs, but that doc only has Failure Escalation Ladder, Transient Error Retry and Live / Time-Varying Data Research. An agent that follows the pointer finds nothing and falls back to improvising the check.
- **Why**: found by the Phase B compression stream (instruction-layout, 2026-10-25); pre-existing, not introduced by the compression.
- **First step**: recall memory for the 2026-09-10〜12 secondary-summary incidents, write a `## secondary-summary-backing` section in `data-collection.md` (primary-source lookup per fact type, divergence note format, "secondary only" tag), and point AGENTS.md at that anchor through its layer-file sections (`agents-bp-domain-term-verification` in `cookbooks/claude-code/files/instructions/common.md`, `agents-detail-playbooks` in `instructions/dev.md`), then `bin/build-instructions`.

## The `.git/<file>` remedy in git-commit-detail.md fails in a linked worktree (Low)

- **Failure class**: `cookbooks/claude-code/files/docs/git-commit-detail.md` (`cross-sandbox-tmpdir`, remediation step 2) tells a user-run `!` command to read a message from `.git/<topic>-commit-msg.txt`. In a linked worktree `.git` is a file pointing at the real git dir, so that path cannot be written and the `!` command has nothing to read.
- **Why**: found by the review of SH1-104 (2026-11-07); pre-existing, and that change only captures it.
- **First step**: replace `.git/` in that step with the directory from `git rev-parse --git-dir`, which is `<primary>/.git/worktrees/<name>` in a linked worktree, and change the relative `! git commit -F .git/...` form to an absolute path.

## Any fleet LXC can read an account-wide GitHub push key (High)

- **Failure class**: a compromise of ONE fleet LXC becomes a fleet-wide root
  compromise. Every fleet host shares the `pve-bootstrap-ssm` identity, which
  reads every device key under SSM `/ssh-keys/devices/*` and may decrypt them
  (home-monitor `pve-bootstrap-iam.tf:108-124`). Each of those keys is
  registered as a GitHub *user* SSH key (`ssh-devices.tf:117`,
  `github_user_ssh_key`), i.e. push access to every repository of the account.
  setup's `main` had no ruleset and no branch protection (probed 2026-09-28:
  `gh api repos/shin1ohno/setup/rulesets --jq length` → 0,
  `…/branches/main/protection` → 404 "Branch not protected"), and auto-mitamae
  converges every setup `main` SHA onto the fleet as root within minutes.
- **Why now**: found by the adversarial review of the ai-memory extraction
  ADR draft (`docs/adr/0013-ai-memory-own-repo.md`). A new `shin1ohno/ai-memory`
  repo created with default settings would inherit the same exposure for
  CT 119. It is outside that ADR's scope, so it is tracked here.
- **Decided (2026-12-03, supersedes 2026-09-28)**: setup `main` gets the
  ADR 0013 Decision 10 receiving rule: PR, zero approvals, required checks,
  deletion/non-FF protection and admin bypass for PRs only (SH1-473; SH1-469
  D4). Fleet user keys still authenticate as the owner/admin. A green PR's
  local merge push is accepted as that PR's merge; the owner's API credential
  can also bypass failed/pending checks on a PR merge. No-PR direct pushes,
  non-FF updates and deletion of main are refused, while these PR paths remain.
  The owner applies after review; production refusal is not tested. This is
  accident prevention: agents retain administrator reach. It does not remove account-wide
  keys or their feature-branch/other-repository access, so F2/F3 remain open.
  The F1 adversarial review
  (`~/.claude/plans/ai-memory-extraction-2026-09-27/review-f1.md`) chose
  per-host read scope plus separate GitHub keys, not deploy keys: the shared
  principal reads only `/ssh-keys/devices/*/public`; only the four
  interactive dev machines (pro-dev's user, neo, mini) get a GitHub key,
  generated apart from their login keys under `/ssh-keys/github/<k>`; the 24
  `github_user_ssh_key.device` registrations go; service LXCs leave the
  managed `authorized_keys` sections and their seed lines are removed on
  every CT; the keys that stay trusted are rotated. The canary (CT 104 root)
  currently fetches setup over SSH with `tf-device-pro` through a blanket
  `insteadOf`, so that is fixed before any key is withdrawn.
- **First step**: F2 (Linear SH1-63, home-monitor, apply with the user's
  permission) Phase 1 — the additive Terraform (C1-C4, C10 in review-f1.md
  §3.1); then F3 (SH1-64) in setup (ssh-keys role split, real-read gate,
  `insteadOf` retirement on CT 104 root, pro-dev and mini, seed-line removal
  after the user approves the target list).
- **Progress (2026-12-03)**: `cookbooks/ssh-keys` now trusts only operator
  seats (ssh.user + ssh.key_file, or client_only), so the service-host keys
  leave the managed `authorized_keys` section of every host the orchestrator
  converges (PVE root, CT 104 root). Three files have no scheduled converge
  and still trust the seven service keys until an owner-run
  `COOKBOOK=ssh-keys ./bin/mitamae local test-cookbook.rb` at the merge
  commit: mini `/Users/shin1ohno/.ssh/authorized_keys`, work-pro
  `/Users/sh1/.ssh/authorized_keys` and pro-dev
  `/home/shin1ohno/.ssh/authorized_keys`. Still open: the own-CT seed lines
  (each service CT's own key in its root `authorized_keys`, on CT 116, 119
  and 120); every service CT can still read the pro operator-seat private key
  through `pve-bootstrap-ssm` only until PR G (2026-12-15), which set both shared keys
  Inactive after every machine moved to its own `fleet/<key>` principal; the GitHub registrations.

## CT 104 root holds the admin (`sh1admn`) static key (Medium)

- **Failure class**: an unattended fleet LXC carries admin AWS credentials,
  against this repo's rule that fleet LXCs never get `sh1admn` keys (CLAUDE.md,
  AWS profile resolution). A compromise of the canary reaches admin/billing.
  The comment at `cookbooks/memory-mirror/default.rb:129-130` assumes the
  opposite.
- **Why**: found as V-2 by the F1 review verifier (review-f1.md §5), outside
  F1's scope.
- **First step**: on CT 104, list `aws configure list-profiles` and which
  cookbook or bootstrap placed the `sh1admn` profile for root; decide whether
  root needs it at all (the interactive user already has admin), then remove
  it through the owning cookbook, not by hand.

## The orchestrator key's `from="192.168.1.76"` may be spoofable on the LXC bridge (Low, unverified)

- **Failure class**: `pve-firewall` is disabled, so another LXC on the same
  bridge might claim 192.168.1.76 and satisfy the `from=` restriction on the
  orchestrator's forced-command key [unverified].
- **Why**: X-2 from the F1 review (review-f1.md §5, §6 U-13).
- **First step**: on the PVE host read `pve-firewall status` and whether any
  `/etc/pve/firewall/*.fw` sets `ipfilter`; if not, enable per-CT `ipfilter`
  for the fleet CTs before relying on `from=`.

## mac-block-tracker holds the router's shared admin password and trusts a spoofable psi (Medium)

- **Failure class**: `cookbooks/mac-block-tracker` runs unattended on
  housekeeping (CT 103; on pro-dev until pin version 6) with an IAM key
  that reads `/rtx-routers/hnd/admin_password`, i.e. full control of
  rtx-hnd, and it decides what to write from an AirPlay `psi` that
  any LAN device can claim. The 2026-10-02 adversarial review's three blockers
  (router key left behind on the fallback path, password sent without waiting
  for `Password:`, TOFU host key) are fixed, and the write path now needs the
  ip/MAC pair in the router's DHCP table, two consecutive sightings, a reject
  pair on 17/18 and at most 3 moves a day. What remains: (1) a device that
  changes its own MAC to a family member's private MAC and answers with ann's
  psi can still get that MAC blocked at night (mail on every move is the only
  signal); (2) the admin password is the router's single shared one, so the
  key is as strong as full router control. The former (3), a unit-level
  failure before the script runs that nobody mailed, is covered by
  `MacBlockTrackerStopped` in `cookbooks/lxc-monitoring/files/alerts/`, which
  mails when housekeeping's last successful run is over 30 minutes old or has
  no metric at all.
- **Why**: found by the adversarial review of the tracker (items 3, 15, 20);
  out of scope for the first version, which the user wanted live before ann's
  next rotation (about 10-14).
- **First step**: probe whether RTX1210 Rev.14.01 accepts a separate login
  user with `administrator=2` (admin without the shared password) by reading
  `login user ?` / `user attribute ?` on the router; if it does, give the
  tracker its own user and key and drop `admin_password` from the IAM policy.

## mac-block-tracker move, S4: remove the code that only the move needs, on or after 2026-12-28 (Low)

- **What**: pin version 6 moved mac-block-tracker from pro-dev to housekeeping.
  Two pieces exist only for the move: `MOVABLE_EARLY` in `lib/fleet/pin.rb`
  (with its cases in `test/fleet/pin_test.rb` and the mentions in
  `bin/fleet-pin`'s header), and `cookbooks/mac-block-tracker/uninstall.rb`
  with the non-holder branch at the top of `default.rb` that includes it.
- **Why wait**: if the tracker misbehaves on housekeeping during its first 7
  days, the way back is a revert to pro-dev, which needs both pieces. Remove
  them on or after 2026-12-28, 7 days after the pin.
- **First step**: on 2026-12-28 confirm that housekeeping ran the tracker
  without a lasting failure for the 7 days: no `MacBlockTrackerStopped` mail,
  and `journalctl -u mac-block-tracker.service --since 2026-12-21` there shows
  no run of three or more failures in a row. Also confirm on pro-dev that
  `systemctl list-unit-files 'mac-block-tracker*'` lists nothing and
  `getent passwd mac-block-tracker` is empty. Then, in one pull request, delete
  `MOVABLE_EARLY` and its uses and tests, and `uninstall.rb` with its
  include; the hostname guard stays as a plain `return` for non-holders.

## bin/converge's doctor gate, sentinel, and dry-run branch have known correctness gaps (Medium)

- **Failure class**: the ADR 0012 `bin/converge` single-entry wrapper (doctor →
  bootstrap → entry, INCOMPLETE via exit 3) has three real bugs and two design
  gaps found by the ADR 0011/0012 adversarial design review
  (`docs/adr/0011-0012-review-design.md`, G1/G2/G3/G5/G6):
  - (G1) `bin/doctor` always STS-checks a FIXED profile
    (`aws-config.json`), but `ssh-keys` auto-selects any valid profile at
    TTY-time. A host whose only valid profile has a different name passes
    ssh-keys' own gate but fails doctor's pre-check and never reaches entry —
    doctor can block a legitimate first-time auth instead of enabling it.
    Also, `awscli`'s PATH addition (`/usr/local/bin`) only takes effect inside
    the child process that installed it; the parent wrapper shell's `PATH`
    does not see it, so doctor's `aws` presence check can still fail
    immediately after a successful install.
  - (G2) `record_gate_event` records only `tool`/`reason`, with no
    required/optional distinction. SSM permission shortfalls are WARN, gh
    auth is WARN, and a non-TTY `auth_unavailable` can return without ever
    writing a sentinel — so "a required gate did not run" is NOT something
    the sentinel + doctor combination can currently detect, even though the
    ADR's Decision 3 describes exit 3 as covering exactly that case.
  - (G3) `bin/converge`'s `rm -f` (clearing the previous success sentinel)
    executes even under `--dry-run`, and gate-report's write is an `execute`
    resource that dry-run never reaches. `--dry-run --skip-doctor` returning
    0 therefore reports "converged" while having just deleted the evidence of
    the PREVIOUS real convergence.
  - (G5) fleet hosts (`pve/lxc-*.rb`) do not participate in this completion
    contract at all — `bin/bootstrap-lxc-creds` only places a credentials
    file (does not install awscli), and the auto-mitamae runner records
    success/verified-SHA off mitamae's exit code alone, with no sentinel or
    doctor-equivalent check.
  - (G6) the ADR's Decision 2 states bootstrap carries no host configuration;
    in fact `bootstrap.rb` → `functions` → `host-profile` creates
    `~/.setup_shin1ohno` and friends, and the darwin `awscli` branch removes
    an existing Homebrew awscli install and registers a profile file — both
    BEFORE entry's own host-type validation (e.g. the bare-metal container
    refusal in `linux.rb`) runs.
- **When each triggers**: G1 on any host whose valid AWS profile name differs
  from the one hardcoded in `aws-config.json`, or immediately after a fresh
  `awscli` install in the same wrapper invocation; G2 whenever a truly
  required gate hits `auth_unavailable` in a non-TTY run; G3 on any
  `--dry-run` invocation following a real prior convergence; G5 on any new
  fleet LXC's first bootstrap; G6 whenever bootstrap runs against a host type
  entry would have rejected.
- **Why not fixed in the PR that found them**: each needs a real redesign —
  G1/G2 need doctor's gate model reworked to mirror entry's own auth-selection
  contract and to carry required/optional + machine-readable outcome, not a
  one-line patch; G3 needs the dry-run branch to skip both the sentinel
  deletion and the completion judgment; G5 needs an independent fleet
  migration condition (verify fresh-LXC bootstrap, don't advance verified-SHA
  on an incomplete run) that does not disturb the runner's existing flock /
  SHA+role verification / forced-command constraints; G6 is a documentation
  correction already applied to ADR 0012 plus a reordering (host-type
  validation before bootstrap) that is next-step, not this PR's scope.
- **First step**: for G3 (cheapest, most likely to bite first), guard the
  sentinel `rm -f` and the gate-report write path on `$DRY_RUN` in
  `bin/converge`, and add a harness case that runs `--dry-run` after a
  simulated prior success and asserts the sentinel is unchanged. Then work
  G1/G2 (doctor gate model) and G5 (fleet migration condition) as separate
  changes, each starting from the exact repro in
  `docs/adr/0011-0012-review-design.md`. Delete this entry in the resolving
  commit.
## bin/check-memory-v2-manifest's CI-recipe and import-line scanners have known blind spots (Medium)

- **Failure class 0 (`bin/check-memory-v2-manifest`'s file-existence loop)**: the
  MANIFEST-vs-directory listing pipes `find ... | sed | sort` into a
  `while IFS= read -r f` loop and then `grep -qxF "$f"` per line. A committed
  filename containing a literal newline is split into two lines by the loop
  and matched against the MANIFEST as two separate (and possibly already-listed)
  entries, so it can pass without ever being individually verified. Fixing this
  needs a NUL-delimited (`find -print0`) pipeline throughout, which the rest of
  the script (associative dirname/cp logic) would also need to move to. Real-
  world risk is low — this only matters for a developer-committed filename, not
  external input — so it is deferred alongside D2/D4 below rather than folded
  into the symlink-rejection fix this PR did ship (review D3, the symlink half).

- **Failure class 1 (audit condition 5, `bin/audit-cookbook-reachability`)**: the
  CI-embedded-recipe heredoc scanner reads raw workflow-file lines and requires
  the `.rb` filename and the `<<` heredoc marker to appear on the SAME raw
  line. A YAML folded/literal block scalar (`run: >` or `run: |`) can put the
  `cat > x.rb` and the `<<'EOF'` marker on different physical lines while still
  being one shell command after YAML decoding — that heredoc's
  `include_cookbook` lines are never scanned, silently recreating exactly the
  stale-include blind spot ADR 0010 exists to close. Surfaced by the ADR 0010
  diff review (D2, `docs/adr/0010-review-diff.md`).
- **Failure class 2 (`bin/check-memory-v2-manifest`'s server.py import check)**:
  the `grep -hE '^(from|import) (mcp|starlette|httpx|uvicorn)\b'` extraction
  reads matching lines textually, not via Python's grammar. A multi-line
  `from mcp.server.fastmcp import (` breaks (continuation lines are not
  extracted, so the piped `python3 -I -` sees a `SyntaxError`), and any
  additional statement appended to a matching import line executes too
  (`import mcp; print("EXTRA_STATEMENT_EXECUTED")` runs the print). The current
  single-line-import shape in `server.py` is unaffected, but the checker's
  "import time ES を叩かない" guarantee does not extend to a differently
  written import going forward. Surfaced by the same diff review (D4).
- **When each triggers**: D2 the next time a CI real-install step is authored
  with a folded/literal `run:` block instead of the canonical
  `cat > x.rb << 'EOF'` form; D4 the next time `server.py`'s mcp/starlette
  imports are rewritten as multi-line or a statement is appended to one of
  those lines.
- **Why not fixed in the PR that found them**: both need a real re-implementation,
  not a one-line patch — D2 needs the workflow YAML parsed with Psych so the
  `run:` value is recovered before the heredoc scan runs (turning condition 5
  into "scan the decoded script text", not "scan raw file lines"); D4 needs
  `ast.parse` to select the module-level `Import`/`ImportFrom` nodes that name
  the target packages, instead of a textual grep. Both are a different shape of
  checker than the ones the ADR 0010 PR shipped.
- **First step**: for D2, add a `Dir["#{REPO_ROOT}/.github/workflows/*.{yml,yaml}"].each { |wf| YAML.safe_load_file(wf) }`
  pass that walks `jobs.*.steps[].run`, and run the existing heredoc-scan regex
  against each decoded `run:` string (split on `\n`) instead of `File.foreach`
  over the raw file; keep the existing raw-line scan as a fallback for any step
  that is not a heredoc at all. Add the ADR 0010-review-diff.md D2 example as a
  regression case. For D4, replace the `grep -hE` extraction with a small
  `python3 -c 'import ast, sys; ...'` that parses `server.py`, walks
  `ast.iter_child_nodes(tree)` for `ast.Import`/`ast.ImportFrom` nodes whose
  module is one of mcp/starlette/httpx/uvicorn, and re-emits each as a
  standalone one-line import statement for the existing `python3 -I -` pipe.
  Delete this entry in the resolving commit.
## bin/check-host-configs: the FLEET read and the policy schema still accept inputs they should reject (Low)

- **Failure class**: the ADR 0011/0012 design review (`docs/adr/0011-0012-review-design.md`)
  found four gaps. F1 and F2 (the regex read of Prometheus `node-*` jobs) closed
  when Linear SH1-487 retired rules 1-3: node_exporter targets are generated from
  the registry and the push set (`cookbooks/lxc-monitoring/fleet_sd.rb`), and
  "a push-set host nothing scrapes" is reported by `bin/fleet-plan check-scrape
  --ssm` (ssm-validation) and the CT 111 alert `FleetSdPushSetUnscraped`. Two
  remain: (F3) `config/host-policy.json` exceptions are checked by key only, so
  an empty or null reason passes; (F4) the FLEET extraction depends on the exact
  quoting of the Ruby literal in `cookbooks/host-profile/default.rb`, so a
  re-quoted line with a changed IP drops out of the comparison.
- **When it triggers**: an exception added without a reason, or a FLEET entry
  reformatted while its IP changes.
- **First step**: make each policy value `{"reason": "<non-empty>"}` and FAIL on
  an empty reason or an unknown key; move the FLEET IPs into a data file that
  host-profile and the checker both read. Add the F3/F4 examples from the review
  as fixtures first. Delete this entry in the resolving commit.
## A registry republish is checked against the push set only at CT 111's next converge (Low)

- **Failure class**: `bin/fleet-plan check-scrape --ssm` runs in setup's
  advisory ssm-validation job (owner decision Q10-A, SH1-487), so it never runs
  when home-monitor republishes `/host-registry/devices`. The CT 111 render
  catches such a change at its next converge: a republish is not a setup
  commit, so that is the next reconcile (last success + 3,600 s + jitter, up to
  about 7,800 s with the 5-minute orchestrator cycle), and
  `FleetSdPushSetUnscraped` adds `for: 30m`: about 9,600 s from republish to
  mail. While the canary holds the fleet, CT 111 does not converge at all, so
  there is no bound; `FleetSdRenderFailed` (stale) fires after 14,400 s + 30 min.
- **When it triggers**: a home-monitor change to `contracts/devices.json` that
  drops or re-addresses a pushed machine.
- **First step**: in home-monitor, add an apply-time check (a `check` block
  in `host-registry-ssm.tf`, or a script the apply runbook calls) that runs the
  same intersection against setup's `hosts.json` before the parameter is
  published; feasibility not yet probed. Delete this entry in the resolving
  commit.
## auto-mitamae runner has no remote-side apply deadline; a stuck mitamae holds the flock and the canary gate (Medium)

- **Failure class**: orchestrator.sh bounds only the LOCAL `ssh` with `timeout 300`.
  The remote `mitamae-runner` keeps running after the ssh session drops, and
  any child it spawned inherits fd 9 (the `/var/lock/auto-mitamae.lock` flock).
  A mitamae that never exits (e.g. an ES node blocking on a RED-cluster wait)
  therefore answers `lock_held` on every later cycle. Since ADR 0009 the canary
  gate HOLDS the fleet on `lock_held` (it used to fall through and ship an
  unvalidated sha), so a stuck canary now stops rollout until an operator
  intervenes — visible via `AutoMitamaeCanaryHeld` (30m warning). Surfaced by
  the ADR 0009 adversarial design review (F4, `docs/adr/0009-review-design.md`).
- **When it triggers**: an apply on the canary that outlives the orchestrator's
  300s ssh window and does not finish on its own.
- **Not done in ADR 0009's PR**: choosing a runner-side deadline is a fleet
  load / correctness trade-off (a fresh LXC's first converge legitimately runs
  long) and the pre-existing behaviour is unchanged by the PR.
- **First step**: measure real apply durations from
  `auto_mitamae_last_apply_duration_seconds` (p99 per host over 30d), then wrap
  `./bin/mitamae local` in `timeout --kill-after=30s <N>` with N above that p99,
  recording `mitamae_timeout` as a distinct `last_attempt_status` / runner status
  so the gate treats it as fail (retry), not hold. Add a harness case where the
  stub sleeps past the deadline.

## Network fault detection covers thresholds only; the baseline-comparison half is unwritten (Medium)

`expected-network-signals.json` (#948) ships ten `.es-query` rules, all of the
"count crossed a fixed threshold" shape. That catches a device going silent or a
radio crashing, but not the class of fault the 2026-09 6GHz investigation
actually turned up, where nothing is absent and nothing crashes — a client
reconnecting far more than it used to, band steering firing in a burst, a
config change silently disabling CCE. Those only show against the same clock
window on preceding days, and no rule computes that today.

- **Why it was split off**: the DSL rules carry no risk of Kibana rejecting the
  rule body, so #948 could prove the whole path (rule -> observer ->
  `self-heal-state` -> issue) without betting on `searchType: esqlQuery` being
  accepted at creation time. That acceptance is the one thing still unverified;
  the rule type and the Basic license were confirmed.
- **The comparison itself is proven.** Run against live ES, this returns zero
  rows when healthy and one row on a real excursion, which is exactly what an
  `.es-query` rule needs:

  ```esql
  FROM logs-wlx-default
  | WHERE device == "wlx323" AND code == "0113"
  | EVAL d = DATE_TRUNC(1 day, @timestamp), h = DATE_EXTRACT("hour_of_day", @timestamp)
  | WHERE h >= 13 AND h < 16
  | STATS c = COUNT(*) BY d
  | EVAL is_today = d == DATE_TRUNC(1 day, NOW())
  | STATS today = MAX(CASE(is_today, c, null)), base_max = MAX(CASE(is_today, null, c)),
          base_days = COUNT_DISTINCT(d)
  | WHERE today > base_max AND base_days >= 3
  ```

  `base_days >= 3` is load-bearing: both wlx and rtx data streams are on 7-day
  ILM, so the baseline is six days at best and shrinks as ILM deletes — during
  the investigation the oldest index moved forward a full day in three hours. A
  two-day baseline would fire on noise.
- **The four signals**: per-client churn (`0113`), band-steering burst (`0127`),
  CCE accept/reject ratio drift (`0126`/`0101` — this is what caught 6GHz
  disabling CCE, 37.68% -> 0.00%), and DHCP renew storm per MAC on hnd.
- **First step**: create ONE ES|QL rule through the Kibana alerting API by hand
  and confirm the `esqlQuery` params are accepted, before touching the
  generator. If they are rejected, the fallback is a small producer on CT111
  writing straight to `self-heal-state` — the issue path downstream is already
  proven and does not change either way.
- **Wait for**: about a week of the #948 rules running, so the false-positive
  rate of the threshold half is known before adding a noisier class on top.

## Roon process-name toggles re-fire 4 false "Process down" alerts per update (Medium)

`setup-process-alerts.sh` builds one `.es-query` rule per (host, process) pair and
matches `process.name` with an exact `term` query. Roon Server's launcher
alternates between exec'ing `./RoonServer.exe` and
`/opt/RoonServer/Server/RoonServer` across auto-updates, so the comm-derived
`process.name` toggles between the `.exe` and extension-less spellings while the
on-disk file and `process.executable` stay put. Every toggle makes all four Roon
rules (`roon` ×3 + `pro` ×1) match zero docs and fire a false "Process down" that
can never auto-resolve, because the name they query no longer exists.

- **Observed twice in 3 days**: 2026-08-04T17:01Z (extension-less -> `.exe`,
  issues #829-#832, fixed by PR #833) and 2026-08-06T19:04Z (`.exe` ->
  extension-less, issues #848-#850, fixed by the PR that adds this entry). Both
  handovers were gapless in `metrics-system.process-default` — Roon never went
  down. Each occurrence costs 4 false issues plus a name-flip PR.
- **Why the current fix does not close it**: flipping the four values in
  `expected-processes.json` tracks the name Roon happens to use today. It is
  correct until the next toggle and then wrong in exactly the same way. Listing
  both spellings does NOT work either — each list element becomes its own rule,
  so the currently-absent spelling would fire permanently.
- **First step**: teach `setup-process-alerts.sh` to accept a list of
  alternative spellings for ONE rule — let an entry be a nested array
  (`["RoonServer", "RoonServer.exe"]`) built into a `terms` query (OR) instead of
  a `term` query, with a flat string keeping today's exact-match behaviour. Keep
  the rule name keyed on the first spelling so the prune phase stays stable, and
  verify against live ES that the rebuilt rules still match for every existing
  host before rollout (a wrong `terms` shape would silently blind every
  process-liveness rule in the fleet). Delete this entry in the resolving commit.

Status 2026-09-06: unchanged. `cookbooks/lxc-kibana/default.rb` still matches a
single spelling — `{ term: { "process.name": $process } }` at L101, with the KQL at
L76 interpolating one `${process}`. #833 and #852 only chased the spelling of the
day; the list-accepting fix this entry asks for is not in.

## Every Kibana restart resurrects 8 orphaned "Process down" alerts as a false storm (Medium)

`.alerts-stack.alerts-default` still holds 8 alert docs with
`kibana.alert.status: active` that never got their recovered transition — left
over from the 2026-07-06 / 07-11 license storm and the 08-04 / 08-16 roon-mcp and
weave incidents (`kibana.alert.start` 2026-07-06 .. 2026-08-16, `@timestamp` never
refreshed since): es-0/java, es-2/java, es-2/controller, monitoring/vector,
roon-mcp/dockerd, roon-mcp/roon-mcp, weave/mosquitto, weave/weave-server. The
observer's stale-guard (`rule_is_stale` in
`cookbooks/self-heal-observer/files/self-heal-observer.sh`, #522) drops them each
cycle only by asking `GET /api/alerting/rule/<uuid>` whether the rule is `ok`, and
treats any non-200 or timeout as "keep" (fail-safe). So whenever Kibana's API is
down for one observer cycle, all 8 orphans flip to open and self-heal-create
opens 8 issues, which close again on the next cycle.

- **Observed 2026-09-22**: CT 115 (kibana) was rebooted at 05:01:00Z during the
  PVE host upgrade. The observer cycle at 05:02:05Z logged
  `stale_excluded=0 new=9`; the cycles at 05:00:03Z and 05:04:03Z both logged
  `stale_excluded=8`. Issues #1015-#1019, #1021-#1023 opened at 05:04Z and were
  auto-closed at 05:06Z. `metrics-system.process-default` shows 2 docs/min for all
  8 processes throughout 04:44-05:06Z, so none of the processes went down.
- **Why it recurs**: nothing ages these docs out, and the upcoming PVE host
  reboot (and any later Kibana restart or API stall longer than the 10 s curl
  timeout) will produce the same 8 issues again.
- **First step**: (a) a one-off cleanup of the 8 docs — untrack them through
  Kibana (`POST /internal/alerting/alerts/_bulk_untrack` with their
  `kibana.alert.uuid`s) so they stop matching `kibana.alert.status: active`. This
  is a write to a Kibana system index, so the owner runs it; the self-heal loop
  does not. (b) harden `rule_is_stale` so an unanswered rule lookup does not open a
  NEW key: when Kibana does not answer, keep keys that are already open in
  `self-heal-state` but defer keys that are not yet open by one cycle, or
  treat an active doc whose `@timestamp` is hours older than its rule's interval
  as stale. Live active alerts refresh `@timestamp` on every execution (the "Disk
  Usage" alert was current to the minute on 2026-09-22), so staleness can be
  detected without asking Kibana. Delete this entry in the resolving commit.

## mcp.ohno.be opens a by-design TLS-expiry self-heal issue every 60 days (Low)

The Kibana rule "Uptime TLS cert expiry (Phase 2 liveness)"
(`xpack.uptime.alerts.tlsCertificate`, created by
`cookbooks/lxc-kibana/files/setup-alerting.sh` with `params: {}`) takes its
threshold from the space-wide Uptime setting `certExpirationThreshold: 30`
(`GET /api/uptime/settings` on Kibana 9.4.2). certbot 2.6.0 on the EC2 TLS
terminator (`nrt-subnet-router`) renews at its default `renew_before_expiry` of
30 days. Both windows open at the same instant, so every 90-day certificate
opens one self-heal issue that lives from the boundary until the next
`certbot-renew.timer` run (00:00 / 12:00 UTC plus up to 60 min random delay)
and one more hourly rule evaluation.

- **Observed twice**: #988 (fired 2026-09-13 13:28Z, renewed 09-14 00:19Z,
  ES key resolved 01:30Z) and #1192 (fired 2026-11-12 23:47Z, certbot
  `all renewals succeeded` at 11-13 00:27:45Z; the 00:47Z rule run still
  reported the old YE1 cert). Next boundary: 2027-01-11 23:29Z (notAfter
  2027-02-10 23:29:11Z minus 30 days).
- **Cost**: one issue per renewal, open for about two hours. For #1192 the
  resolve loop started four runs; the first three ended at the runner's
  1800 s timeout while waiting for the hourly rule to clear. Renewal itself
  is healthy (ACME account present, `authenticator = webroot`, conf version
  matches the host's certbot), so there is no outage risk behind the alert.
- **Why the loop does not fix it**: both fixes need an owner decision.
  (A) Lower the alert threshold, e.g. to 21 days. Nothing in the cookbook
  manages `certExpirationThreshold` today and `setup-alerting.sh` is
  create-only, so this needs a converge step (`PUT /api/uptime/settings`, which
  applies to every TLS monitor) or a per-rule `params.certExpirationThreshold`
  with an update path. Whether the legacy rule type honours the per-rule param
  on 9.4.2 is unverified. A 21-day threshold still leaves 18 certbot attempts
  between the renewal window opening and the alert.
  (B) Renew earlier on the EC2 side (`renew_before_expiry = 35 days` in the
  renewal conf written by home-monitor `scripts/tailscale-setup/02-tls.sh`).
  This is home-monitor terraform territory, outside the self-heal envelope, and
  covers only this certificate.
- **First step**: choose A or B. For A, first confirm on live Kibana whether
  the rule accepts `params.certExpirationThreshold`; if it does, set it there
  (narrowest blast radius) and teach `setup-alerting.sh` to update an existing
  rule's params. Delete this entry in the resolving commit.

## Elastic CA rotation is not detected by the cert skip_if guards (Medium)

The content-aware `skip_if` migration (PR "content-aware skip_if") changed the
two Elastic CA fetch gates from `File.exist?` to
`file_has_all?(path, ["BEGIN CERTIFICATE"])` —
`cookbooks/lxc-monitoring/default.rb` (`/data/monitoring/vector/elastic-ca.crt`)
and `cookbooks/elastic-agent/linux.rb` (`/etc/elastic-agent/certs/ca.crt` —
the cookbook was split per-OS in #816; the gate lives on the linux side).
That upgrade catches a truncated or error-text file, but **CA rotation is an
explicit non-goal of it**: an OLD but well-formed PEM still satisfies the
needle, so the gate keeps skipping.

- **Trigger**: Terraform rotates the CA in SSM `/monitoring/elastic/ca/cert`
  (ADR 0005 §認証 puts CA validity at 2 years) and every already-converged host
  keeps serving the old PEM. Vector's `[sinks.elasticsearch].tls.ca_file` and
  elastic-agent's `output.default.ssl.certificate_authorities` then fail TLS
  against the re-issued ES certs — a fleet-wide ingest outage that no cookbook
  apply self-heals, because the gate reports "already done".
- **Why the needle cannot fix it**: the guard is a *content-shape* check, not a
  *value-drift* check. Detecting rotation needs a comparison against the
  authoritative SSM copy, which the skip_if deliberately avoids (it would put an
  `aws ssm get-parameter` on every apply's compile path).
- **First step**: add a value-drift check comparing the SSM cert's serial to the
  locally installed PEM's — fetch the param, `openssl x509 -noout -serial` on
  both, and re-fetch when they differ. Put it in the converge-time `execute`
  (where the existing `sudo diff -q` guard already lives) rather than the
  compile-time skip_if, and share one implementation between the two cookbooks.
  Delete this entry in the resolving commit.

Status 2026-09-06: no drift check yet. `rg 'serial'` across `cookbooks/**/*.rb`
returns no cert-related hit, and `git log --grep='cert serial' -i` on main is empty.

## docs/rust.md — apply the estate-lens retro's sandbox-EPERM addendum (Low)

From the 2026-07-24 claude-md-audit removal verification: the estate-lens
session (eefe318b, 2026-06-22〜24 — the only real Rust session in 30 days)
produced a retro proposing a High-priority rust.md addition about the cargo
sandbox-EPERM pattern (cargo build/test hitting `Operation not permitted`
under the Claude Code command sandbox and the correct retry shape). It was
never applied, and the 2026-07 rules→docs demotion of rust.md must not bury
it.

- First step: pull the exact proposed text from the estate-lens retro
  (session eefe318b transcript or its retro output), verify the pattern
  against the current sandbox behavior once, then add the section to
  `cookbooks/claude-code/files/docs/rust.md`. Delete this entry in that
  commit.

Status 2026-09-06: not applied. `~/.claude/docs/rust.md` (4935 B, mtime Aug 1)
matches neither `EPERM` nor `sandbox`; positive control `Rust|cargo` = 14 hits, so
the file is being read and the addendum is genuinely absent.

## auto-mitamae alert delivery — fired but unnoticed for 11 days

- Symptom: auto-mitamae ran silently dead 2026-05-19 → 2026-05-30 (cron
  renamed to `.DISABLED-by-praeco-incident`, never reverted). Fleet frozen
  at SHA 8bc55eb while origin/main moved to c77da39.
- Root of the *invisibility*: `AutoMitamaeApplyStale` and
  `AutoMitamaeOrchestratorStuck` alerts (cookbooks/lxc-monitoring/files/
  alerts/auto-mitamae.yml, `time()-last_apply_timestamp > 900`) EXIST and
  must have been firing the whole 11 days — but no one was notified. The
  rules are fine; the Alertmanager routing / notification pipeline is the gap.
- First step: confirm whether Alertmanager is deployed + has a working
  receiver (Slack/email/etc.). `ssh root@192.168.1.10 'pct exec 111 -- bash -lc
  "docker ps | grep -i alertmanager; cat ~/deploy/monitoring/alertmanager*.yml
  2>/dev/null"'`. If no Alertmanager, Prometheus alerts only show in the UI —
  decide a notification channel and wire it.
- Recovery already done (2026-05-30): cron re-enabled, fleet converged 18/18,
  ES RED cluster fixed; resilience hardening in setup PR #394.

Status 2026-12-06: two delivery paths are on main now — self-heal-observer turns
Prometheus alerts into issues (bbc434d8, #964) and Alertmanager mails through SNS
(6093fad3, #1331) — but `AutoMitamaeApplyStale` is not in the email allowlist
(`cookbooks/lxc-monitoring/files/alertmanager/alertmanager.yml.tmpl:27`), and
Alertmanager stays off until an operator places the `[alertmanager]` creds on CT 111
(`cookbooks/lxc-monitoring/default.rb:419-430`). Live delivery still needs a check on
CT 111.

## auto-mitamae self-deadlock — disabled cron cannot self-heal

- The monitoring apply that recreates `/etc/cron.d/auto-mitamae-orchestrator`
  is itself driven by that cron. Once disabled, nothing restores it.
- Intentional disables (`.DISABLED` rename) must NOT be auto-reverted, so the
  fix is detection, not auto-recreation: the staleness alert above + a working
  delivery pipeline is the correct backstop. No code change until alert
  delivery (above) is confirmed working.

## Automate elastic-billing-reader key rotation (AWS billing → Kibana)

- The `elastic-billing-reader` IAM user (home-monitor `pve-monitoring-aws-billing.tf`)
  uses a SINGLE static access key with no automated rotation. Shipped this way
  deliberately (read-only billing scope; matches the `elasticsearch-snapshot`
  precedent) plus a CloudTrail→SNS audit hook on key changes.
- Two coupled gaps to close when automating rotation:
  1. Adopt the `pve-bootstrap-ssm` primary/secondary 2-key harness
     (`aws_iam_access_key for_each = ["primary","secondary"]` + SSM alias swap +
     `lifecycle { ignore_changes = [value] }`) for `elastic-billing-reader`.
  2. The env file is WRITE-ONCE for VALUE changes. `cookbooks/elastic-agent/
     default.rb` `require_external_auth(skip_if: ...)` is now content-aware for
     key ADDITION (regenerates when `AWS_ACCESS_KEY_ID=` is absent on the
     billing host), but a rotated key VALUE will NOT propagate to CT 111 until
     `/etc/elastic-agent/elastic-agent.yml.env` is regenerated. Manual rotation
     recovery today: `rm /etc/elastic-agent/elastic-agent.yml.env` on CT 111 +
     `mitamae local pve/lxc-monitoring.rb`.
- First step: lift the primary/secondary `for_each` + rotation block from
  `home-monitor/pve-bootstrap-iam.tf` into `pve-monitoring-aws-billing.tf`, then
  add a value-drift check to the elastic-agent env-generation `skip_if`.

## mini always-on power: enforce durability across macOS updates (Low)

Status 2026-07-04: fixed the #603 root cause (mini idle-slept because
`mac-settings` deployed but never executed `pmset -c sleep 0`). Added an
idempotent enforce-execute in `cookbooks/mac-settings/default.rb`, so a
`darwin.rb` apply now converges the always-on power settings.

- RESIDUAL GAP: Macs are outside the auto-mitamae fleet (manual apply only), and
  a macOS **major update** can reset pmset. Between the reset and the next manual
  `darwin.rb` apply, mini would idle-sleep again and #603-class alerts would flap.
- First step when revisiting: decide the enforcement channel — either (a) bring
  mini under a periodic self-apply (a user-mode launchd timer running
  `mitamae local darwin.rb`, per `~/ManagedProjects/setup/.claude/rules/ruby.md` "automating mitamae"),
  or (b) a tiny standalone launchd job that re-asserts `pmset -c sleep 0` on load.
  (a) is broader but keeps mini current with all cookbooks; (b) is minimal.

## auto-memory stale review — Cognee-referencing memories post-#656 (Low)

From the 2026-07-06 claude-md-audit critic pass: project auto-memory dirs
(`~/.claude/projects/*/memory/`, 4 projects) contain entries written before the
Cognee retirement (#656) and the local-es-memory migration — e.g. work-repo's
`loop-engineering-adoption` / `mcp-health-monitor-loop` reference Cognee
pipelines and the old local MCP ports.

- Reason deferred: memories are per-project and self-correcting on next touch
  (the stale-recorded-constraints rule shipped in #695 mandates write-back on
  reversal), but a proactive sweep shortens the stale window.
- First step: `grep -rliE 'cognee|cognify|8001|8002' ~/.claude/projects/*/memory/`
  and update or delete each hit, syncing MEMORY.md index lines in the same pass.

Status 2026-09-06: 8 files still match. `grep -rliE 'cognee|cognify|:8001|:8002'
~/.claude/projects/*/memory/` = 8 hits out of 77 memory files on sh1-cloud.

## remindd daemon — connection/idle-timeout hardening (Low)

From the adversarial review of the `remindd` daemon (cookbooks/remind, added with
the daemon PR). The daemon has no idle/read timeout and no max-concurrent-connection
cap, so a slow or silent LAN client (slowloris) can hold connections and starve the
accept loop. Deferred deliberately: the daemon is LAN-bound on a trusted home network
(Mac mini), single-user, so the exposure is a compromised/buggy LAN device only — out
of scope for the initial PR.

- Reason deferred: trusted-LAN posture makes this low-likelihood; the Hummingbird 2.x
  config API for read/idle timeout + max connections wasn't confirmed at implementation
  time and adding it unverified risked the build.
- First step: confirm the Hummingbird 2.x `Application`/server configuration knobs for
  idle/read timeout and max in-flight connections (swift-nio `ServerBootstrap`
  child-channel options surfaced via HB config), set a modest idle timeout (~30s) and
  connection cap in `cookbooks/remind/files/daemon/Sources/remindd/main.swift`, and
  add a slowloris probe to the verification steps.

## elastic-agent — two Linux defects that abort the whole apply (Medium)

Found by an adversarial review while making `linux.rb` converge on a keyless cloud
VM. The `sh1-cloud` profile now skips `elastic-agent`, so neither defect affects
that host any more — but both still stand for bare-metal / LXC Linux.

(Paths updated after #816 split the cookbook per-OS: both defects moved
verbatim into `cookbooks/elastic-agent/linux.rb`; old default.rb line numbers
no longer apply — locate by resource name.)

1. `execute "render elastic-agent.yml"`'s command string begins with
   `set -euo pipefail` (`cookbooks/elastic-agent/linux.rb`). mitamae runs
   `command` through `/bin/sh`, which is dash on Debian/Ubuntu, so this exits 2
   with `set: Illegal option -o pipefail`. Its `only_if` is
   `test -f <tmpl> && test -d /etc/elastic-agent`, i.e. it fires on any Linux host
   that already has the agent installed. The resource's own `not_if` carries a
   comment about dash lacking process substitution, so the dash constraint was
   known when it was written. The same class was already fixed in
   `cookbooks/{codex-cli,mcp,herdr,terraform}`. This is NOT the last unwrapped
   site — see the `lxc-elasticsearch / lxc-kibana / lxc-monitoring` entry below
   for nine more, and `ssh-keys` for a tenth.
2. The apt block in `linux.rb` (install prerequisites, add key, add repo,
   `apt-get update`, install, `apt-mark hold`) runs privileged commands with no
   `user` attribute and no `sudo` in the command string. Fine where
   `mitamae-runner` applies as root; fails on a Linux host applying as a regular
   login user. The darwin recipe (`darwin.rb`) already uses `user "root"` for
   its privileged installs, so the idiom is in place.

- Reason deferred: both fixes are one-liners, but neither is verifiable from the
  work Mac — the affected hosts (ES LXCs, bare-metal `pro`) are on the home LAN and
  unreachable from here (`ssh pro` → DNS failure, `neo.local` → connect timeout).
  Shipping an unverified change to the cookbook that feeds the monitoring cluster
  is worse than leaving a recorded defect. Also out of scope for the PR that
  surfaced it, which is about cloud-VM convergence.
- First step: from a host on the home LAN, run `./bin/mitamae local linux.rb
  --dry-run` and confirm whether the render resource is reached (that settles
  whether defect 1 is live fleet-wide or its `only_if` is simply unsatisfied). Then
  wrap the command in `bash -c '...'` per the herdr/terraform pattern, add
  `user node[:setup][:system_user]` to the six apt resources, and verify by
  dispatching `test-setup.yml` at `all-cookbooks`, which runs a non-sudo
  `./bin/mitamae local linux.rb` — exactly the non-root Linux profile defect 2
  fails under.

## ssh-keys — known_hosts keyscan is dash-fatal on Linux (Medium)

`cookbooks/ssh-keys/default.rb`'s step 5 builds `github_known_hosts_script` as a
heredoc beginning `set -euo pipefail` and passes it as a bare `command`
(`execute "register github.com host keys in known_hosts"`). mitamae runs `command`
through `/bin/sh`, which is dash on Debian/Ubuntu, so this exits 2 with
`set: Illegal option -o pipefail` and — no `ignore_failure` — aborts the rest of
`ssh-keys` and everything after it. Same class as the `elastic-agent` entry above
and as the already-fixed `cookbooks/{codex-cli,mcp,herdr,terraform}`.

Whether it is *live* is genuinely unclear and worth settling before touching it:
its `not_if` is `test -f known_hosts && grep -q '^github.com '`, so on any host
whose `known_hosts` already carries a github entry the resource never runs. A
Linux host that has been converging successfully for a long time may simply have
been seeded before the `pipefail` line was introduced.

The overlay's `cookbooks/gcp-ssh-keys` (work-org/work-repo) deliberately carries its
own `bash -c`-wrapped copy of this script rather than reusing this one, and
records why in a comment — so the cloud box is unaffected either way.

- Reason deferred: unverifiable from the work Mac. The hosts that run `ssh-keys`
  past its AWS auth gate are the home-LAN LXCs and bare-metal `pro`, and neither
  resolves from here (`ssh pro` → DNS failure, `neo.local` → connect timeout).
  Changing the cookbook that distributes SSH keys to the whole fleet on an
  unverified hypothesis is the wrong trade.
- First step: on a home-LAN Linux host, `mv ~/.ssh/known_hosts{,.bak}` and run
  `./bin/mitamae local linux.rb --dry-run` to force the resource to be reached —
  that distinguishes "already seeded, never runs" from "live abort". If live, wrap
  in `bash -c '...'`; note the script uses `awk '{print $2}'`, which needs
  rewriting to `cut -d' ' -f2` under a single-quoted `bash -c` wrapper (bash would
  otherwise expand `$2` as a positional parameter), exactly as done in the
  overlay's copy.

Status 2026-09-06: still present. `cookbooks/ssh-keys/default.rb:383` runs
`ssh-keyscan -t rsa,ecdsa,ed25519 -T 10 github.com 2>/dev/null > "$TMP"`, and no fix
commit exists on main (`--grep` for keyscan returns only #786, which filed this
entry, and #353). The end-to-end check still needs a home-LAN Linux host.

## lxc-elasticsearch / lxc-kibana / lxc-monitoring — nine dash-fatal pipefail sites (Medium)

Found by auditing every commit of the 2026-07-30..08-02 window against its diff.
The `elastic-agent` entry above claimed to be the last unwrapped `pipefail` site
in the repo; it was already wrong when written (the very next PR recorded
`ssh-keys` as a second), and a full classification finds nine more. All nine are
the FIRST line of a bare `execute … command`, so on a Debian/Ubuntu host — where
mitamae runs `command` through `/bin/sh` = dash — they exit 2 with
`set: Illegal option -o pipefail`, and with no `ignore_failure` that aborts the
rest of the run:

| Site | Enclosing resource |
|---|---|
| `cookbooks/lxc-elasticsearch/default.rb:268` | `execute "render elasticsearch.yml"` |
| `cookbooks/lxc-elasticsearch/default.rb:294` | `execute "ensure elasticsearch.yml exists"` |
| `cookbooks/lxc-kibana/default.rb:330` | `execute "install Synthetics alerting (connector + Status + TLS rules)"` |
| `cookbooks/lxc-kibana/default.rb:346` | `execute "install process-liveness rules (~31 .es-query rules)"` |
| `cookbooks/lxc-kibana/default.rb:367` | `execute "install Stack Monitoring integration packages (EPM)"` |
| `cookbooks/lxc-monitoring/default.rb:430` | `execute "download dbip-city-lite GeoIP DB"` |
| `cookbooks/lxc-monitoring/default.rb:552` | `execute "fetch elastic CA cert from SSM"` |
| `cookbooks/lxc-monitoring/default.rb:586` | `execute "generate snmp.yml"` |
| `cookbooks/lxc-monitoring/default.rb:604` | `execute "ensure snmp.yml exists"` |

Firing conditions, read off the guards rather than assumed. The `render …` sites
are notify-driven and carry a `not_if` that diffs the freshly-rendered output
against the installed file, so a converged host skips them on every apply and
they fire the NEXT TIME THE TEMPLATE CHANGES. The `ensure … exists` sites carry
`only_if "… ! test -f <path>"`, so they fire on a FRESH LXC's first apply. That
is why a working cluster is not evidence against this: both classes are latent on
exactly the hosts that already converged.

`cookbooks/lxc-elasticsearch/default.rb:275-279` is the sharpest instance — its
comment correctly explains that mitamae evaluates `not_if` through dash and
rewrites the guard for dash compatibility, three lines below a `command` that
still opens with `set -euo pipefail`.

Detection: use `git grep -n pipefail`, NOT a `set -euo pipefail` literal. The
string `set -euo pipefail` does not contain the substring `-o pipefail` (the `-`
and the `o` are not adjacent), and `lxc-monitoring:430` uses the `set -uo
pipefail` variant, so both narrower patterns silently under-report. Classify each
hit by its enclosing construct before believing it: `cookbooks/gpg-backup:40,546`,
`cookbooks/s3-backup:56` and `cookbooks/lxc-pro-router:91` sit inside
`file … content` heredocs (shipped scripts with their own interpreter, not
mitamae `command` strings), and `cookbooks/tailscale:37` is inside a darwin-only
block where `/bin/sh` is bash in sh-mode and accepts the option. Those five are
NOT defects.

- Reason deferred: unverifiable and unfixable from this machine. All nine live on
  the home-LAN ES / Kibana / monitoring LXCs, which do not resolve from the cloud
  box (`air`, `ohnos-macbook` and `pro` all fail name resolution). Shipping an
  unverified change to the cookbooks that feed the monitoring cluster is the same
  trade already refused for the `elastic-agent` entry above.
- First step: from a home-LAN host, `pct exec <ct> -- /bin/sh -c 'set -euo
  pipefail'` to confirm dash rejects it on the actual template, then for each site
  wrap the command in `bash -c '...'` per the herdr/terraform pattern. Check each
  wrapped body for `awk '{print $N}'` first — bash eats `$N` as a positional
  parameter inside a single-quoted `bash -c`, so those need `cut -d' ' -fN`
  (same substitution the `ssh-keys` entry above records). Verify by touching a
  template input so the notify fires, and by applying to a fresh CT for the
  `ensure … exists` pair.

Status 2026-12-06: the count is now 10 code sites, all still a bare
`command <<~SH.strip` opening with `pipefail`: lxc-elasticsearch 269/295, lxc-kibana
343/359/375/396, lxc-monitoring 561/704/738/756 (536 is a comment). lxc-kibana:375
(`install network-fault rules`) is new and not in the table above.

## sh1-cloud — every owner/group resource re-chowns on every apply (Low)

On the GCE OS Login box `sh1-cloud`, mitamae reports `owner will change from
'UNKNOWN' to 'sh1_work_example_com'` for EVERY resource carrying `owner`/`group`, on
every apply. The account resolves through NSS with no literal `/etc/passwd`
line, so mitamae cannot map the existing file's uid back to a name, always reads
`UNKNOWN`, always sees a mismatch, and always re-chowns. Observed 2026-08-05 on
a `COOKBOOK=zed-remote-server` apply, but it is NOT specific to that cookbook —
`cookbooks/host-profile`'s own `~/.setup_shin1ohno`, `profile.d` and `bin`
directories show the identical line in the same run, so this is repo-wide on
this host and predates the Zed work.

- **Impact today**: cosmetic and non-fatal. The chown succeeds (the files are
  already owned by that user), so nothing breaks — but no resource on this host
  is ever reported as up to date, which makes an apply's output unreadable for
  spotting a REAL change, and it is the same root condition that check 7 exists
  to catch in its failing form (`owner` without `group` → literal
  `chown <user>:UNKNOWN` → resource failure).
- **Trigger for it to become real**: any resource on this host whose chown
  target is NOT already correct (a root-owned path, a file created by another
  account). The chown then fails, and mitamae has no `ignore_failure`, so it
  aborts the whole run and silently skips every cookbook after it.
- **Reason deferred**: the fix is a repo-wide policy decision, not a local edit.
  `cookbooks/zsh` already omits `owner`/`group` on its `~/.bash_profile`
  resource for exactly this reason (comment at `cookbooks/zsh/default.rb`,
  `.bash_profile` block) — mitamae runs AS the target user, so a $HOME resource
  is correctly owned on creation and naming an owner buys nothing. Extending
  that to every $HOME-scoped resource touches dozens of cookbooks and needs a
  lint check to hold the line, which is its own PR.
- **First step**: count the blast radius with
  `git grep -c 'owner node\[:setup\]\[:user\]' cookbooks/ | wc -l`, then decide
  between (a) dropping `owner`/`group` on resources whose path is under
  `node[:setup][:home]` and adding a lint check that forbids re-adding them, or
  (b) leaving them and accepting the noise on NSS hosts. Note that (a) must NOT
  touch resources placed into system paths via `execute "sudo install ..."` —
  those legitimately name an owner.

Status 2026-09-06: the blast-radius count is still unrun, and the target is not in
this repo — sh1-cloud is built by the `gcp-*` cookbooks in the work-repo overlay
(`projects/work-overlay/cookbooks/gcp-{aws-federation,cli-tools,es-memory,
metadata-route-guard,ssh-keys,tailscale,ubuntu-slim}`), so the grep has to run there.

Status 2026-12-06: narrowed — owner now resolves (`/etc/passwd` has a
`sh1_mercari_com:` line), but `/etc/group` has none, so a `--dry-run` of a
`directory` with `group "sh1_mercari_com"` still prints `group will change from
'UNKNOWN' to 'sh1_mercari_com'`. The repo-wide policy decision is still open.

## Vector drops 94% of RTX DHCP lease events on the floor (Low)

`transforms.parse` Stage 3 in `cookbooks/lxc-monitoring/files/vector.toml` matches
`\[DHCPD\] (?P<dhcp_event>Extends|Assigns|Releases) (?P<lease_ip>[\d.]+): (?P<mac>[0-9a-f:]+)`
— the event word has to follow `[DHCPD] ` immediately. HND's RTX1210 puts the
serving interface in between and ITM's RTX830 does not:

```
[DHCPD] LAN1(port4) Extends 192.168.1.69: 9c:58:84:16:a5:b2   <- hnd, unparsed
[DHCPD] Extends 192.168.1.156: 12:e6:07:0f:e1:ec              <- itm, parsed
```

- **Measured 2026-08-23**: 474 `[DHCPD]` events in 24h, of which only 30 carry
  `dhcp_event` — every one of those 30 is from itm. All 444 hnd lease events land
  with no `dhcp_event` / `lease_ip` / `mac`, so "which MAC held which lease when"
  is unanswerable for the site that actually has the device churn. Found while
  verifying the IPv6 parser work in PR #915; unrelated to it and older than it.
- **First step**: allow an optional interface token —
  `\[DHCPD\] (?:(?P<dhcp_interface>\S+) )?(?P<dhcp_event>Extends|Assigns|Releases) ...`
  — and add `dhcp_interface` to `logs-rtx-mappings.json` if it is captured, since
  that mapping is `dynamic: strict` and a new field is otherwise a whole-document
  rejection. Cover both spellings with a `[[tests]]` case each; the harness and
  its `vector test` invocation are already in the file.

Status 2026-09-06: unchanged. No commit since #916 touches the lease parser; #962
(today) rewrote parts of `vector.toml` for wlx313's syslog mapping only.

Status 2026-10-02: the verb list is wrong as well, so the first step above is not
enough on its own. The routers log `Allocates` and `Released`, not `Assigns` /
`Releases`: over 2026-09-25 → 10-02, hnd had 3,776 `[DHCPD]` documents (207
Allocates, 3,568 Extends, 1 Released) with 0 parsed, and itm had 304 (97
Allocates, 207 Extends) with exactly the 207 Extends parsed. New leases — the
event that shows a rotated Private Wi-Fi Address — are therefore unparsed on
both routers. Use `(?P<dhcp_event>Allocates|Extends|Released|Assigns|Releases)`
together with the optional interface token. Found while tracing ann's Mac's MAC
rotation (cookbooks/mac-block-tracker).

## pve-host holds the ULA /64 on both bridges, so v6 source selection is asymmetric (Low)

`cookbooks/pve-host` now pins `fd97:b085:767d::10/64` on vmbr0 so that
`pve.home.local`'s AAAA resolves to an address this host actually answers. But
vmbr1 already autoconfigures an address from that same /64 (it has
`forwarding=0`, so it honours the RTX lan1 RA), which leaves two connected
routes to `fd97:b085:767d::/64`:

```
fd97:b085:767d::/64 dev vmbr0  proto kernel   <- added by this cookbook
fd97:b085:767d::/64 dev vmbr1  proto ra       <- pre-existing SLAAC
```

- **Why it is not broken today**: both NICs sit on the same L2 (192.168.1.0/24 —
  vmbr0 = enp25s0, vmbr1 = enp12s0, and the CTs are on vmbr0), so frames reach
  their destination either way. Inbound to `::10` always lands on vmbr0, which
  is all the AAAA needs.
- **What is actually wrong**: pve's SOURCE address selection for ULA
  destinations can pick vmbr1's SLAAC address, so a flow this host originates to
  a CT's ULA leaves with a source on the other bridge. That is invisible until
  something filters or logs on source address, and it makes `::10` a
  receive-only identity rather than this host's v6 identity on that LAN.
- **Why the obvious fix was not taken**: dropping vmbr1 to `accept_ra=0` would
  also drop this host's only v6 default route (it is learned on vmbr1,
  `proto ra`), taking away hypervisor v6 egress. The dual-homing itself predates
  this change — `cookbooks/arp-flux` exists because the same two bridges already
  collide on IPv4.
- **First step**: decide whether vmbr1 should be on this LAN's ULA /64 at all.
  Probe what actually depends on vmbr1's v6 (`ss -6 -tunap` on the PVE host, and
  which source the default route picks with
  `ip -6 route get <a CT ULA>`); if nothing needs it, add `token`/`accept_ra`
  handling so only vmbr0 carries the /64 while vmbr1 keeps just the default
  route. Verify with `ip -6 route get` returning `src fd97:b085:767d::10`.

## CT 103 (housekeeping): its two sync jobs still do nothing (Medium)

**Since pin version 6 (2026-12-21) the CT holds mac-block-tracker**, which
rewrites rtx-hnd's MAC block filters and has no other machine. Deleting the CT
is therefore no longer an option; what follows concerns only s3-backup and
obsidian-sync. A sync that fills the disk would also stop the tracker from
writing its state, so the bisync guard below matters for the tracker too.

**Started 2026-08-26.** The blocker was `mp0` binding `/mnt/data/obsidian-vault`
from the host while that directory did not exist, so `lxc.hook.pre-start`
failed. Creating it (`install -d -m 0755 -o 100000 -g 100000` -- 100000 because
the CT is `unprivileged: 1`) and `pct start 103` fixed it. The container is
`running`, `systemctl is-system-running` reports `running` with no failed units,
the bind-mount appears inside as `root:root` and is writable, and the permanent
`HTTP 500 - Reason: no options specified` diff on
`proxmox_virtual_environment_container.lxc["housekeeping"]` is gone
(`terraform plan` -> no differences).

**Neither of its two services does anything yet.** That was true while it was
stopped and it is still true now:

- `obsidian_file_sync` — observed live at 2026-08-26 18:24:53: the timer fires
  and exits at the `rclone listremotes` guard, because `~/.config/rclone/` is
  empty (no `rclone.conf`, no remotes at all). No `~/.cache/rclone/bisync/`
  state exists, so `rclone bisync` has still never run. Its source is
  `${HOME}/obsidian` (`/root/obsidian`, empty) -- NOT the `mp0` path, so the
  mount and the sync source point at different directories.
- `s3-backup` — two independent reasons, not one. There is no
  `~/.config/s3-backup/config` (only `config.sample`), so the script would die
  at "S3_BUCKET is not configured". AND `s3-backup.timer` is `disabled` /
  `inactive` and absent from `timers.target.wants/`, so it would not fire even
  with a config. `cookbooks/s3-backup/default.rb:443` says
  "systemctl --user requires D-Bus session, cannot run in mitamae context" and
  leaves enabling to a manual step that has not happened in ~4 months.
  **That comment is wrong**: the sibling `cookbooks/obsidian_file_sync`
  (`default.rb:136-142`) arms its timer from mitamae with exactly that command
  and it works -- `obsidian-sync.timer` is armed and firing.

**Before configuring the `icloud:` remote, add a guard.** `obsidian_file_sync`
runs `rclone bisync` (bidirectional) and `mkdir -p`s its source if absent. The
local side is empty, so pointing it at a populated remote is a
deletion-propagation hazard. It is harmless today only because no remote is
configured -- that accident is the only thing standing in for a guard. Replace
it with a deliberate one (`--resync` on first run, `--max-delete`) rather than
just filling in `rclone config`.

**First step**: decide whether the two sync jobs still have a purpose. If the
vault now lives elsewhere, removing both roles from `pve/lxc-housekeeping.rb`
and deleting their cookbooks is more honest than repairing a sync that was
never wired up; the CT stays for mac-block-tracker. If they should work, three
things are missing and all three are needed: the `icloud:` remote (with the
bisync guard above), a real `s3-backup` config (S3_BUCKET + GPG_RECIPIENT),
and an `execute` in `cookbooks/s3-backup` that enables its timer the way the obsidian cookbook does.
Also reconcile `mp0` with `SOURCE_DIR` -- they currently disagree.

## wlx313 syslog depends on a DHCP lease that nothing reserves (Medium)

wlx313 (ITM) started shipping syslog on 2026-09-06 (#949): `syslog host
192.168.1.76` was set on the AP, and `192.168.1.155` — the address a 300s
tcpdump on the PVE bridge showed it actually sending from — was added to the
Vector source map in `cookbooks/lxc-monitoring/files/vector.toml`. That entry
is keyed on an address the AP does not own.

- **Why it matters**: the AP runs `ip route default gateway dhcp` with no
  static address, and the ITM RTX830 hands out `192.168.1.150-192.168.1.225`
  (`dhcp scope 1`, expire 12:00) with **no `dhcp scope bind`** for
  `ac:44:f2:5a:d7:20`. If the AP ever takes a different lease, every packet
  falls through to the map's `abort` and wlx313 goes silently back to zero
  events — exactly the failure that hid the wlx323 fault for weeks while `.41`
  was declared and the AP was sending from `.27`. The `syslog_silent_wlx313`
  rule does fire on it, so it is detected, but the address is a fresh guess
  each time.
- **First step**: add a `dhcp scope bind` for `ac:44:f2:5a:d7:20 -> .155` to
  `config/rtx-routers/itm/config.txt.tftpl` in home-monitor, the way
  `rtx-hnd.tf` binds the HND devices. Verify with `show status dhcp` on the ITM
  RTX830 that the bind is in the running config, since the ITM router is
  configured by SFTP push to `/system/config0` and the template has drifted
  from the device before (home-monitor #139).
- **Alternative**: give the AP a static address outside `.150-.225`, mirroring
  how wlx402 sits at `.5` and wlx323 was moved to `.6` for this same reason
  (setup #887 / home-monitor #123). That also needs the Vector map updated in
  the same change.
- **Why not done here**: both touch home-monitor terraform / a network device's
  running config, which is outside the self-heal loop's autonomous envelope
  (network gear is read-only to it, and home-monitor TF is needs-human).

## No AP-liveness signal exists; "is wlx402 alive" is inferred from log volume (Medium)

- **Failure class**: `Net: syslog silent (<ap>)` is a document-count absence
  rule, so on an AP whose log stream is entirely client-driven it cannot
  separate "the AP is dead" from "nobody is using the WiFi". wlx402 has no
  client-independent floor except one scheduled burst per day, so the window
  has to exceed 24 h to stop flapping (setup#965 30 -> 360 min, setup#975
  360 -> 1560 min). Each widening buys quiet at the cost of detection latency,
  and 26 h is where that curve ends — the rule is now a pipeline-liveness
  check, and a genuinely dead wlx402 stays undetected for about a day.
- **When it triggers**: any AP loses power, wedges, or drops off the bridge.
  Nothing pages until its once-daily scheduled message fails to arrive.
  wlx313 (ITM) is in the same shape with a 30 min window it has not yet
  earned, because there is still too little history to measure its gaps.
- **First step**: pick the delivery path, because both candidates are outside
  the self-heal loop's autonomous envelope and neither is obviously better:
  (a) blackbox_exporter already ships a `tcp_connect` module
  (`cookbooks/lxc-monitoring/files/blackbox.yml`) and the alert-rule pattern
  exists (`files/alerts/rtx-snmp.yml`), so a `wlx-liveness` job probing
  `.5:80`, `.6:80`, `.155:80` plus a `probe_success == 0 for: 5m` rule is a
  small diff — but the Prometheus alert family is shipped DISABLED
  (`SELF_HEAL_PROM_URL=""` in `cookbooks/self-heal-observer/default.rb`), so
  it reaches nobody until that is switched on, which turns every `critical`
  Prometheus alert into a GitHub issue at once; or (b) a Kibana synthetics TCP
  monitor, which already has a working delivery path (the `Uptime monitor
  down` family) but lives in home-monitor terraform = needs-human.
- **Then**: once a liveness signal exists, drop the syslog-silence windows back
  to something short, since their job reverts to catching a Vector/ingest drop
  rather than a dead AP.

## wlx402's clock has been wrong since its 2026-08-29 reboot (Low)

- **Failure class**: `show environment` on wlx402 (192.168.1.5) reports boot
  time `2020/01/01 09:00:17` and current time in 2020, i.e. the AP has been
  free-running from its power-on default for its whole uptime. It runs
  `schedule at 1 startup * ntpdate ntp.nict.jp syslog` and
  `schedule at 2 */* 00:00 * ntpdate ntp.nict.jp syslog`, so ntpdate has
  failed every attempt since the reboot. wlx323 (192.168.1.6) booted in the
  same power event (`2026/08/29 17:39:36`, elapsed within an hour of wlx402's)
  and holds a correct clock, so this is specific to wlx402, not to the site.
- **Why it matters**: `show log` is the only source for the window ES has
  already aged out, and its timestamps are unusable without first deriving the
  offset from `show environment` — 2432 days in the setup#975 investigation.
  Anyone reading that log during an incident will mis-order events.
- **First step**: on wlx402, check whether `ntp.nict.jp` resolves and whether
  the reply is reachable — the AP is configured with `dns server 192.168.1.253`
  and the name currently returns AAAA records, so an AP without usable IPv6
  egress would fail there. Compare against wlx323's `show config` NTP/DNS
  lines, which work. Fixing it is a device config change = needs-human; the
  self-heal loop is read-only on network gear.

## Project-scoped always-loaded rules have never been audited (Medium)

- **Failure class**: the 2026-09-16 `claude-md-audit` measured and audited the
  1,241-line global always-loaded set (`~/.claude/CLAUDE.md` + `rules/` + the
  `@`-imported `docs/knowledge-persistence.md`) and never looked at the
  project-scoped set this repo adds on top: `CLAUDE.md` 169 lines +
  `.claude/rules/{ruby,shell,infrastructure}.md` 530 lines = 699 lines
  (measured 2026-09-17). None of it has been checked for staleness, for rules
  the model now does natively, or for detail that belongs in on-demand `docs/`.
- **Why it matters**: a session opened in this repo carries 1,940 always-loaded
  lines, and the audit's headline conclusion — that only three levers actually
  reduce the cost — was derived from the global half alone. The audit's own
  Critic named this as its largest gap.
- **First step**: run the same three sieves over `.claude/rules/infrastructure.md`
  (the largest of the three) — per section, is it (a) stale against the current
  fleet, (b) native model behaviour now, or (c) detail whose body can move to
  `~/.claude/docs/infrastructure-detail.md`, which already exists and already
  receives pointers from that file.
- Status 2026-11-22: partly done. #1100 (bb621992, 2026-10-25) moved detail
  out of `.claude/rules/infrastructure.md` and `shell.md` into the on-demand
  docs (setup project always-loaded 38KB → 18KB), which covers sieve (c).
  Sieves (a) stale and (b) native were not run: its snapshot check kept every
  `##` / `###` heading, so no section was removed.

## The 90 file memories have never been cross-checked against the rules files (Low)

- **Failure class**: `~/.claude/projects/*/memory/` holds 90 markdown memories
  totalling 2,463 lines (measured 2026-09-17). They are auto-mirrored to the
  memory MCP, surface through `recall` at session start, and overlap the
  always-loaded rules by an unmeasured amount. No inventory exists, so a rule
  and a memory can assert the same thing — or contradict each other — with no
  mechanism that would notice.
- **Why it matters**: duplication splits the correction path.
  `docs/knowledge-persistence.md` already records the measured case where a
  hand-written duplicate outranked the corrected canonical mirror in `recall`.
  A rules-versus-memory contradiction has the same shape, and nothing is
  looking for it.
- **First step**: list the title and first line of all 90, group each by the
  rules file it most overlaps, and report two sets — memories that restate
  always-loaded text (deletion candidates) and memories that contradict it
  (correction candidates). Read-only for the first pass; no edits.

## self-heal-resolve prose still describes the is_bot condition #963 removed (Medium)

- **Failure class**: #963 (`d80c330`) changed exactly one line of
  `cookbooks/claude-code/files/skills/self-heal-resolve/SKILL.md` — the jq
  `is_bot` definition — dropping the unanchored
  `test("self-heal-(resolve|create)")`. The surrounding prose was not updated:
  the numbered list still names that substring match as condition 2 of three,
  the two lines under it still explain a migration safeguard (#587/#588's
  unmarked `🔧 着手` / `🔬 診断` comments) the code no longer provides, and the
  inline comment above the jq still reads
  `marker OR resolve/create を含む OR 旧 create プレフィックス` while the code
  implements two conditions.
- **Why it matters**: this file IS the loop's instructions, so the divergence is
  between what the loop is told and what it does. A reader following the prose
  expects an unmarked legacy bot comment to be filtered out; the code now reads
  it as an operator signal. #963's commit message states that fail-open
  direction was deliberate and costs one redundant cycle — but nothing in the
  file says so, so the next editor is as likely to "restore" the removed
  pattern and rebuild the permanent lock #963 removed.
- **First step**: cut the numbered list to two conditions, delete the
  migration-safeguard explanation, fix the inline comment, and carry #963's
  fail-open rationale into the file as one sentence naming what it trades.
  `skills/linear-resolve/linear_queue.py`'s module docstring already states the
  lesson in the right shape — reuse its framing.

## linear-resolve is deployed with no runner, timer, or dedicated IAM (Medium)

- **Failure class**: `skills/linear-resolve/` reached this host in the
  2026-09-17 apply (3 files, verified executable). Its own closing line says the
  runner, the systemd timer and the read-only `linear-probe` IAM profile are a
  separate PR, so the loop runs only on manual invocation — and a manual run
  stops at step 2: the GraphQL poll to `api.linear.app` returns `HTTP 401`
  because `LINEAR_API_KEY` is not in the environment and nothing on this host
  supplies it. A repo-wide grep finds the variable named only in the skill's own
  SKILL.md.
- **Why it matters**: the skill exists to cut the measured escalation latency
  (261 h and 305 h on the GitHub loop) down to one poll interval, which requires
  running unattended. The deterministic half is already verified working — the
  selector picks the least-recently-updated actionable issue and correctly
  classifies the #963 GO-comment case, checked against a 4-case fixture on
  2026-09-17 — so only the plumbing is missing.
- **First step**: decide where the API key lives; the SSM-gated pattern
  `probe.sh` already uses for its own credentials is the existing facility, so
  probe that before designing anything new. Then the runner script and a
  `systemd` user timer at the 10-minute default, verified by next-elapse rather
  than `is-active` per the timer gate in `.claude/rules/infrastructure.md`.


## cookbooks/rust does not install rust-analyzer, which rustup is now the only source of (Medium)

- **Failure class**: `rust-analyzer` reached this host through a mise shim,
  because `~/.config/mise/config.toml` declared `rust = "latest"`. That entry is
  gone as of 2026-09-19 (reason below), so rustup is the only supplier — and
  `cookbooks/rust` installs rustup with the default profile, which does not
  include the `rust-analyzer` component. A rebuilt host therefore gets a
  `rust-analyzer` that resolves to rustup's shim, answers "unavailable for the
  active toolchain", and has no later PATH entry to fall through to.
- **Why the mise entry went away**: while it was there, mise ran
  `rustup component list --installed --toolchain 1.96.0` on every shim
  activation — measured at ~1 rustup per shim call. The coralline statusline
  refreshes once a second and calls `jq`, which on this host resolves only to a
  mise shim (`/usr/bin/jq` does not exist), so every live Claude Code session
  produced about one rustup per second. rustup unlinks
  `$CARGO_HOME/bin/rustup-init` on every invocation (`cleanup_self_updater`,
  `self_update.rs` 1416-1425) and `prepare_update` downloads the new rustup into
  that exact path, so the self-update's target was deleted mid-transfer every
  time and `rustup update stable` aborted the whole apply with a misleading
  `failed to set permissions ... (os error 2)`. Removing `rust` from the mise
  config took the measured churn from 29 rustup processes per 4 s to 0 per 12 s;
  `rustup self update` then completed (1.29.0 → 1.29.1) and
  `rustup update stable` exits 0 with auto-self-update back on.
- **What is host-local on pro-dev**: `rustup component add rust-analyzer` for
  both the default (stable) and the 1.96.0 toolchain. No cookbook adds it.
  `~/.config/mise/config.toml` is not cookbook-managed either — no
  `mise_tool "rust"` exists anywhere under `cookbooks/` — so that tool list is
  hand-maintained per host and `rust = "latest"` can reappear on another one.
- **First step**: add `rustup component add rust-analyzer` to
  `cookbooks/rust/default.rb`, guarded by a `not_if` on
  `rustup component list --installed | grep -q rust-analyzer`, so the LSP
  survives a rebuild. Separately decide whether the hand-maintained mise tool
  list belongs under cookbook management at all — the failure it caused here is
  fixed, but nothing stops it recurring on a host where someone runs
  `mise use -g rust`. Delete this entry in the resolving commit.

Origin: 2026-09-19 pro-dev. Supersedes the entry filed earlier the same day in
#1002, which recorded `rustup set auto-self-update disable` as the fix. That
workaround has since been reverted: the driver is gone, so it was no longer
load-bearing and would have read as a setting with no surviving reason.

## pro-dev's /home/shin1ohno/.claude never converges under auto-mitamae (Medium)

- **Failure class**: auto-mitamae applies pro-dev as root (`hosts.json` user
  root, canary), so `cookbooks/claude-code` writes `node[:setup][:home]` =
  `/root/.claude`. The operator's `/home/shin1ohno/.claude` only moves on a
  manual `./bin/mitamae local` run as shin1ohno. Observed 2026-09-27: the
  deployed `CLAUDE.md` was the 2026-09-08 version and `hooks/mirror-file-memory.rb`
  the 2026-08-21 one, weeks behind main.
- **Why it matters**: every hook and rule fix merged to main (e.g. #1043's
  UTF-8 shim) silently does not reach the host where most sessions run.
  `cookbooks/memory-mirror` already resolves the real user under root; the
  claude-code cookbook does not.
- **First step**: apply the same target-user resolution to `cookbooks/claude-code`
  when running as root on pro-dev (see `cookbooks/memory-mirror/default.rb`),
  dry-run it as root, and confirm owner/mode of the rendered files.

## mcp-probe's memory e2e has been red since 2026-08-29 and sends its secret over LAN HTTP (Medium)

- **Failure class**: `cookbooks/mcp-probe/files/probe.py` probes
  `/memory/mcp/` with a trailing slash, which returns 307 after auth, so the
  memory e2e metric has read 0 since 2026-08-29. `fetch-secrets.sh` also points
  `HYDRA_TOKEN_URL` at `http://192.168.1.71:4444`, so the client secret crosses
  the LAN in plaintext. Separately, the live Hydra registration of
  `monitoring-prober` still lists the retired `cognee` audience while
  `bin/register-mcp-prober` does not.
- **First step**: drop the trailing slash, switch the token URL to
  `https://mcp.ohno.be/oauth2/token`, and re-register the prober's audience;
  verify the textfile metric turns 1.

Status 2026-12-06: the path half is fixed — `cookbooks/mcp-probe/files/probe.py:65`
is `/memory/mcp` (comment at :54-58 re-verified 2026-11-28). Still open: the token URL
is plaintext LAN HTTP (`cookbooks/mcp-probe/files/fetch-secrets.sh:35`,
`probe.py:426`), and the Hydra audience re-registration cannot be checked from
sh1-cloud.

## claude-code's settings.json merge drops live-only `env` and `hooks` entries on every apply (Low)

- **Failure class**: `cookbooks/claude-code` writes `existing.merge(managed)`,
  a shallow merge, so the managed `env` and `hooks` maps replace the live ones
  wholesale. An env var or hook added to the live `~/.claude/settings.json`
  (Claude Code's own settings UI, the update-config skill) is removed by the
  next apply — unattended on pro-dev. `permissions` and `enabledPlugins`
  already get an explicit per-field merge for exactly this reason.
- **Why it matters**: the removal is silent. `sensitive true` (check 15) now
  keeps the removed values out of the runner log, but the loss itself remains.
  Switching `env` to a per-field merge also changes semantics: an entry
  deleted from `files/settings.json` would then stay in the live file.
- **First step**: decide per field (env, hooks) between "managed set wins
  wholesale" and "live-only entries survive"; for the latter, add
  `merged["env"] = existing.fetch("env", {}).merge(managed["env"])` next to the
  enabledPlugins merge and dry-run it against a live file carrying an extra key.

## LXC journald never reaches Elasticsearch (Medium)

- **Failure class**: `logs-system.journal` holds only host `pro` (the PVE host,
  468,527 docs as of 2026-09-27); none of the 17 LXCs ship journald, and the
  `system.syslog` / `system.auth` data streams do not exist. Only elastic-agent's
  own logs arrive from the LXCs. Found while checking whether mitamae diffs had
  leaked secrets into ES (they had not).
- **Why it matters**: service failures inside an LXC (unit crashes, auth
  rejections, OOM) are invisible to Kibana and to the self-heal observer unless
  a metric happens to cover them.
- **First step**: on one LXC, compare `elastic-agent inspect` output against
  `cookbooks/elastic-agent/files/elastic-agent.linux.yml.tmpl`'s journald input
  and check whether the unprivileged container can read `/var/log/journal`
  (persistent storage may be off: CT119 has no journal files).

## auto-mitamae orchestrator log grows without rotation (Low)

- **Failure class**: CT111 `/var/log/auto-mitamae-orchestrator.log` is appended
  by three cron jobs with no logrotate rule (4.5 MB / 53,922 lines on
  2026-09-27, mode 0644). It carries status lines only, no mitamae output.
- **First step**: add a logrotate drop-in in `cookbooks/auto-mitamae-orchestrator`
  (weekly, rotate 4, compress, copytruncate) and verify with
  `logrotate -d /etc/logrotate.d/auto-mitamae-orchestrator`.

## Every Ruby hook pays ~140 ms of rbenv shim start-up (Low)

- **What**: `cookbooks/claude-code/files/hooks/ruby-shim` puts `~/.rbenv/shims` first on PATH, and the rbenv
  bash shim adds about 140 ms per hook run on hosts with rbenv (measured 150-170 ms per `session-ingest.rb`
  run there, against 16-21 ms on the real binary with `--disable-gems`; setup #1071 report).
- **Why deferred**: `ruby-shim` is shared by every hook, so the change is fleet-wide and was out of scope for the
  session-search hook stream. The 50 ms budget in `docs/design/claude-session-search.md` §6.4 is not met on
  rbenv hosts until this lands; Stop hooks run at every turn end.
- **First step**: resolve the interpreter once at deploy time (`rbenv which ruby` in the claude-code cookbook,
  written into the shim) and fall back to the PATH lookup only when that path is missing; re-measure with
  `test-session-ingest.sh` timing on an rbenv host.

## lxc-es-memory comment says the server answers `archive:"skipped"` (Low)

- **What**: `cookbooks/lxc-es-memory/default.rb:345` says that without the `es-memory-ct119-bootstrap` profile the
  server answers `archive:"skipped"`. The code answers 503 `archive_unavailable` on every main-segment ingest
  (`sessions_app.py`, the `kind == "main"` branch).
- **Why deferred**: the script half of the old "re-seed erases CT 119's session-archive profile" entry was fixed by
  1c9b0e42 (#1338), which makes a bare `<CT>` call of `bin/bootstrap-lxc-creds` die (`bin/bootstrap-lxc-creds:202`);
  phase 1 (SH1-500) is closed, so the comment is all that is left. A cookbook edit needs its own dry run.
- **First step**: change the comment to "ingest answers 503" and run
  `COOKBOOK=lxc-es-memory ./bin/mitamae local test-cookbook.rb --dry-run`.

## Chief-of-staff polling reduction after PR #1165 is unmeasured (Low)

- **Failure class**: the polling change has no measured before/after result across comparable tasks. The baseline
  is 155 API turns out of 696 (22%); the target is polling at 10% or less over five comparable tasks.
- **Why deferred**: PR #1165 shipped the change, but its effect needs a consistent sample of later tasks and was
  outside that implementation's scope.
- **First step**: collect API-turn and polling-turn counts for five comparable tasks using the same counting rule,
  then compare the combined polling share with the 155/696 baseline and 10% target.

## Remote delegation routes remain unverified on real hardware (Low)

- **Failure class**: remote Codex, the ready remote plan, and the `blocked`, `gone`, and transport branches have
  not been verified end to end on their target hardware. `sh1-cloud` was not tested; it is a work host and is
  unreachable from pro-dev.
- **Why deferred**: the available test path did not reach `sh1-cloud`, and the other routes still need real-host
  observations beyond simulated cases.
- **First step**: run the remote Codex and ready-plan routes on reachable target hardware, then exercise and record
  each `blocked`, `gone`, and transport branch; arrange an authorized probe from a path that can reach `sh1-cloud`.

## hc test terminal t24 exited 1 without saved output (Low)

- **Failure class**: during PR #1166, hc test terminal `t24` exited 1 and no stdout or stderr was saved, leaving
  the cause unknown.
- **Why deferred**: the terminal output was not preserved before cleanup, so the original failure cannot be
  diagnosed from that run.
- **First step**: reproduce the hc check in a fresh test terminal and save stdout, stderr, and exit status before
  inspecting or cleaning up the terminal.

## herdr agent start can lose the agent name (Low)

- **Failure class**: `herdr agent start` can return `agent_name_not_found`; this was observed with both Claude and
  Codex, while the documented start step recovers from the error. The cause is unidentified.
- **Why deferred**: the recovery path makes starts complete, and identifying the underlying name loss was outside
  the follow-up implementation scope.
- **First step**: capture the Herdr state and start command output at the first `agent_name_not_found` on both
  backends, then trace where the requested name disappears before the documented recovery step.

## dev.md "never cd for git context" disagrees with what pre-commit-test.rb accepts (Low)

- **Failure class**: instruction text and hook behaviour describe the same shape differently.
  `cookbooks/claude-code/files/instructions/dev.md:272` says never use `cd` to set git
  context, while `cookbooks/claude-code/files/hooks/pre-commit-test.rb:9` lists
  `cd X && git commit` among the forms it resolves and tests as a normal commit. Found by the
  instruction audit (task 61be2475915d43c6, audit.md section 5 item 5; Linear SH1-707).
- **Why deferred**: the audit-fix task SH1-708 owns only the instruction layers and project
  rules, not the hooks; whether the hook should warn on the `cd` form or the rule should say
  the hook tolerates it is a design choice.
- **First step**: decide which side is the rule. If the rule stands, add a warning for a
  `cd X && git ...` invocation to pre-commit-test.rb (or a sibling PreToolUse hook) with a
  test in its regression suite; otherwise reword dev.md:272 to say the hook resolves `cd`
  but sessions still use `git -C`.

## Two steps of job generators cannot fail (Medium)

- **Failure class**: a check that reports success whatever it finds. In `.github/workflows/test-setup.yml`,
  `find . -name "*.rb" -exec ruby -c {} \;` and the `python3 -m json.tool` step for `*.json` end with the
  status of `find`, which is 0 when the command it runs fails. A syntax error only turns the required check red
  when another step loads the file.
- **Why deferred**: the split of `syntax-check` moved the steps unchanged; making them fail can turn main red
  for files nobody has checked.
- **First step**: run both with `-exec ... {} +` (ruby -c takes several files; json.tool takes one, so use
  `jq empty`) on main, fix or exclude what fails, then change the steps and add a broken fixture as the
  negative control.

## macOS jobs that a pull request does not need (Low)

- **What**: `.github/workflows/cos-procid-macos.yml` checks out deskstack and tests its files, and `test-macos`
  of `test-setup.yml` runs on every pull request. Both wait for a hosted macOS runner, which the account shares with yebisu; neither is required.
- **Why deferred**: found in the CI study of 2026-12-24; its plan covers only the Linux jobs.
- **First step**: move `cos-procid-macos` to deskstack's `cos.yml`, and list the paths that `test-macos` reads
  to decide when a pull request can skip it.

## home-monitor's runbook describes syntax-check as one job (Low)

- **What**: `docs/runbooks/setup-main-guard.md` in home-monitor says that the required jobs have no skip gate.
  `syntax-check` is now a verdict on other jobs and has `if: always()`; without it a failing job would skip the
  verdict, and GitHub counts that as passed.
- **Why deferred**: home-monitor is a repository of its own and the ruleset does not change.
- **First step**: add that sentence to the paragraph on the required jobs, with a link to
  `test/fleet/verdict_test.rb`.

## AWS CLI signing key expires 2027-07-01, and the macOS pkg is not verified (Low)

- **Failure class**: `cookbooks/awscli/files/aws-cli-team.asc` expires; a fresh
  Linux install then depends on AWS signing with a key this repo does not hold.
  `cookbooks/awscli/darwin.rb` installs AWSCLIV2.pkg without checking who
  signed it.
- **Why**: the Linux signature check was added first.
- **First step**: replace the key from the AWS CLI install guide before
  2027-06-01; on macOS, require `pkgutil --check-signature` to name Amazon's
  team id before `installer -pkg`. Close when both are in place.

## obsidian-vault has no restore test and is not in the machine backup (Low)

- **What**: `roles/obsidian-sync/role.json` declares `/data/obsidian-vault`, which held 4.0K on 2026-12-24.
- **Why**: the owner left it out of the S3 backup on 2026-12-24.
- **First step**: check whether obsidian-sync still writes there; if it does not, drop the state entry from the role.
