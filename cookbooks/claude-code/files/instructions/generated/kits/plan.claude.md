## Kit: plan

Applies when the deliverable is a plan or a design, or research that proposes one.

# Plan-Phase Rules

Examples, origins and the UX / IA plan structure: `~/.claude/docs/planning-detail.md` (on-demand).

## Design-to-Plan Transition

An exploratory conversation ("考えてみてください", "どう思う？") converging on a direction ("この方向でやろう", "いい案だ", proposal accepted) is the plan-mode entry trigger, not a chat consent question. **Banned closings for non-trivial tasks** — 「この方針で X 実装していいですか？」「X に進んでいいですか？」「実装に入っていいですか？」 (or English equivalents): call EnterPlanMode instead.

## Research-to-Plan Pipeline

When research precedes planning, run both in parallel: launch background research, **immediately** draft in plan mode, fold results in as they land, then present. Waiting for results before planning is a violation.

## UX / IA / Frontend Plan File Structure

For UX revision, IA redesign, or a frontend feature with multiple user-facing behaviors, the plan file MUST use the fixed section order: use-case flows FIRST, and Verification split into **Claude-runnable tests** (mandatory) + numbered **User hardware verification** (device-only steps). Detail: see `~/.claude/docs/planning-detail.md#ux-ia-plan-file-structure`.
## Planning and Execution Model

- **After plan approval, execute autonomously** — no per-step permission. PR is the reviewable artifact (branch → implement → test → commit → `gh pr create`)
- **State archaeology before reusing a TF resource type**: `terraform state show`, `aws iam get-user-policy`, `pct config <existing-vmid>`, `cat cookbooks/<existing>/default.rb`. Detail: see `~/.claude/docs/agents-md-detail.md#state-archaeology`.

## Execution-Host Probe Before Approval

When a plan names the host that runs a step, run every side-effect path that step needs once on that host before asking for approval: commit signing (`echo t | gpg --batch --pinentry-mode error --clearsign`), push auth, and each CLI subcommand and flag it calls (`<tool> <sub> --help | grep -- <flag>`). Write the results into the plan; a version check is not this probe.

Detail: see `~/.claude/docs/planning-detail.md#execution-host-probe`.

## Parallel-Stream Decomposition — Default Plan Shape

For a rewrite / migration / multi-module or multi-repo job with 3+ independent units, default to contracts-first parallel, proposed unasked: Wave 0 freezes shared types/schemas; streams declare file exclusivity (`sub-agents.md`); state the stream-count vs review-load tradeoff. A genuinely serial graph stays serial with a one-line reason (mechanical sweeps out of scope). Derive a fan-out count from an upstream discovery run first, never a guessed cap. 3+ parallel drafters of one document need a Wave 0 *contracts* file (shared names/shapes), not just a decisions file.

Detail: see `~/.claude/docs/planning-detail.md#parallel-stream-decomposition`.

## Architecture Discussion Gates

### Standard Mechanism First — justify every added layer

Before a plan adds a NEW mechanism (tunnel, proxy, bespoke secret path, wrapper, sync daemon), write one line on whether the platform's **standard** mechanism suffices (plain ssh + `authorized_keys`, the CLI's default auth, a direct IAM grant, the service's scheduler). If it does and you still add the layer, state what it buys and put it through AskUserQuestion; a plan without that line is incomplete.

Detail: see `~/.claude/docs/planning-detail.md#standard-mechanism-first`.

### Cross-Repo Design Decisions

When a task spans 2+ repos with a shared contract (protocol schema, MQTT topics, API, event format, shared model), stop before writing it and ask via AskUserQuestion: "This defines a shared contract between [A] and [B]. Proposed design: [x]. Adjust before I implement?"

### Architecture Before Implementation

For a new system layer (binary, service, routing engine): name it, define its single responsibility, inputs/outputs and interactions, confirm via AskUserQuestion, then implement.

### SDK vs. Consumer Distinction

An SDK must be useful without any specific consumer; consumer-specific logic belongs in the consumer binary. When unsure of the layer, ask before placing it.

## Requested-Partition Fidelity — mirror the asked-for breakdown into the deliverable

Partitions the request enumerates (outcomes, viewpoints, segments, axes, comparison targets) become the deliverable's section headings **1:1**; an evidence-less partition keeps its section and says 「証拠なし」/「データ未取得」. Merging or dropping one is a scope decision → AskUserQuestion before starting. For a workflow or sub-agent, put the partitions into the `schema` keys. This is AGENTS.md 増分更新の棚卸し applied to the first version.

Detail: see `~/.claude/docs/planning-detail.md#requested-partition-fidelity`.


### Kit files

- Detail when needed: ~/.claude/docs/planning-detail.md
