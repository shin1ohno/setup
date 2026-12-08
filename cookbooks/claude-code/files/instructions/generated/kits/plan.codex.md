## Kit: plan

Applies when the deliverable is a plan or a design, or research that proposes one.

## Planning and Execution Model

- **After plan approval, execute autonomously** — no per-step permission. PR is the reviewable artifact (branch → implement → test → commit → `gh pr create`)
- **State archaeology before reusing a TF resource type**: `terraform state show`, `aws iam get-user-policy`, `pct config <existing-vmid>`, `cat cookbooks/<existing>/default.rb`. Detail: see `~/.claude/docs/agents-md-detail.md#state-archaeology`.

## Execution-Host Probe Before Approval

When a plan names the host that runs a step, run every side-effect path that step needs once on that host before asking for approval: commit signing (`echo t | gpg --batch --pinentry-mode error --clearsign`), push auth, and each CLI subcommand and flag it calls (`<tool> <sub> --help | grep -- <flag>`). Write the results into the plan; a version check is not this probe.

Detail: see `~/.claude/docs/planning-detail.md#execution-host-probe`.

### SDK vs. Consumer Distinction

An SDK must be useful without any specific consumer; consumer-specific logic belongs in the consumer binary. When unsure of the layer, ask before placing it.


### Kit files

- Detail when needed: ~/.claude/docs/planning-detail.md
