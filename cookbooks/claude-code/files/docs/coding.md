# Coding Conventions — Source Comments, Error Boundaries, Retry Backoff

Load when writing or reviewing code in any language. Language-agnostic; a project's own CLAUDE.md, rules or style guide wins on conflict. Adapted from sorah/config `sorah-guides/skills/coding`.

## source-comments
## Source comments

The default is no comment. A comment stays only when it is on the keep list below. It is the source-code case of `No change-narration in the deliverable`. Adapted from cursor/plugins pstack `no-comments` and its `comment-sicko` reviewer.

Keep a comment only when it is one of these:

- A legal or license header.
- Non-obvious behavior forced by an external dependency, platform, vendor or protocol you cannot reshape: an upstream bug, an API quirk, a spec clause.
- A tool directive: `// prettier-ignore`, or a lint suppression whose rule is faulty, pedantic or style-only.
- A doc comment that defines a public API contract.
- An issue, PR or RFC link that explains a constraint the code cannot express.

When you are not sure an item applies, delete the comment.

What and how survive in names, `--help` text and docstrings. Only the why needs a home: a name, a constant, a test name or a usage line. Before you delete a comment that carries a why, move the why to one of those homes. In the no-comments pilot over setup's `bin/` (#1569 to #1575), fresh sessions read only the comment-free code and answered 43 of 52 questions built from the deleted comments, or 60 of 70 with the wave-1 bash batch (C1). Every unanswered question asked for a why.

- **A surprise in our own code is a design flag, not a comment.** Delete the comment and reshape the symbol it explains (rename, extract, add a type, rearchitect) until the behavior is obvious without prose. When you cannot reshape it in this change, flag the exact symbol as open work.
- **A suppression that hides a real bug is the bug.** When the silenced rule (`eslint-disable`, `@ts-ignore`, `# noqa`, `# shellcheck disable=`) protects correctness or safety, delete the suppression and fix the flagged code.
- **Warning words are a lead, not a verdict.** For `IMPORTANT`, `do not remove`, `too risky`, `fine for now` or a long justification, read the nearby code and trace the named symbol and its history. Keep the comment only when it records an external gotcha that is true today on a live path.
- **Delete, do not shorten.** A long justification without a keep-list reason is deleted, not polished into a shorter one.
- **A constraint comment becomes a check.** For `do not remove`, `do not change wording` or `talk to X before changing` about code we own, encode the constraint in the cheapest in-scope type, runtime assertion, test or CI lint, then delete the comment. Encoding needs the owner's approval, given in advance for an unattended run. Without approval, delete the comment and record the constraint as open work.
- **A comment that defends a workaround points at the fix.** Make the smallest root-cause fix in scope and delete the workaround with its comment. Do not add a symptom guard, and do not widen the scope to fix other instances. Record a root cause outside the scope as open work.
- **Write for a stranger reading the file, not a reviewer reading the diff.** The reader has never seen the PR, the ticket, the review discussion or the previous version of the code.
- **Default to one line.** Use two or three only when one cannot carry the constraint. A doc comment states what the thing is and what it guarantees in a sentence or two; it is not a design document.
- **State a fact, not a narrative.** An em dash, a semicolon, or a colon that introduces an explanation is the signal to stop and cut. So is a second sentence opening with "But", "So", "Note that" or "In practice".
- **Cite a discussion instead of retelling it.** A bare PR, issue or upstream-bug reference is the compact form of a long rationale: `# Bound set from the measurements in #1234.` Straightforward code gets no comment and no link.
- **Deferred cleanup goes to `TODO.md` or an issue**, naming the trigger and the replacement. The code keeps at most the issue link.
- **Origins go to the commit, the PR or a docs file.** An incident story (`Origin: <date> …`) belongs in the commit message, the PR body or a `docs/*-detail.md` origin section. The comment keeps at most the reference (`# See #812.`).

Never write:

- **Change narration**: anything phrased against a previous state — "now falls back to", "no longer needed", "previously failed the canary". The comment outlives the change; the diff and the commit message own that story.
- **Retold discussion**: "as discussed", "the spec called this out", "which is accepted".
- **Alternatives-considered essays**: defending the design against one that is not in the file.
- **Tutorial voice**: "the obvious implementation is X and it is wrong", "a consumer that wants Y calls Z".
- **Language tutorials**: what `frozen_string_literal` does, SQL `ON DELETE` semantics. The reader knows the tool.
- **Speculative threat or failure narratives**: name the risk in a clause instead of writing out the incident.
- **Inventories of sibling code**: lists of other classes that do the same thing. They go stale silently and grep answers them.
- **Markdown emphasis** inside comments.
- **Banners and commented-out code.** Version control keeps the old code.

Tests follow the same rules; let the example name carry the intent instead of narrating the setup.

Scope: apply to lines you add or change, or to the files a comment pass names. Do not rewrite untouched comments in an unrelated change. A mass rewrite there is diff noise and costs `git blame`.

A comment pass runs in four steps:

1. A reviewer with a fresh context reads the scope: the caller's files or diff, else the diff against the base branch, including the working tree. The reviewer edits comments only, never application code. Every flag names a symbol inside the scope. The report lists the touched files, the deletion count, each reshape flag in one line, and each keep with its keep-list item.
2. The caller checks the report. Reject an application-code edit, a scope escape, a deleted keep-list comment, a flag with a wrong reason, and a flag on intentional code that the caller keeps. A reshape flag on a surprise in our own code stays actionable, and its comment stays deleted. Restore a deleted comment only with its exact keep-list item and proof inside the scope. Delete a keep that is refuted or still ambiguous. Look for suppressions inside the scope that the reviewer missed. Rerun a rejected report once with the failure named. A second rejection fails the pass.
3. Fix trivial accepted flags directly: delete the dead path, drop the parameter, call the real API. When a fix needs a new shape, sketch one design for the whole accepted set before you implement it.
4. Report the deletions, restored comments, reruns, design sketch, fixes, encoded and unencoded constraints, and other open work.

Before and after, same fact:

```ruby
# Retries with a fresh connection rather than reusing the pooled one — the
# pooled connection is what went stale in the first place, so reusing it is
# the obvious implementation and it is wrong: the second attempt then fails
# exactly as the first did, which is what happened before this changed.
def retry_request(request)
```

```ruby
def retry_on_fresh_connection(request)
```

When the staleness comes from something you cannot change, one line names it:

```ruby
# The upstream proxy closes idle connections after 60 seconds.
def retry_on_fresh_connection(request)
```

## error-boundaries
## Error boundaries

- Let errors propagate. Catch a specific error only to add context, clean up, convert it at a boundary, or recover from an expected condition.
- Do not rescue only to log and re-raise; the runtime or framework already reports what propagates.
- When a boundary converts failures into one error type:
  - Wrap every failure unconditionally. Code behind the boundary raises ordinary errors, never the wrapper type, so the boundary has no "already wrapped?" branch.
  - Keep the cause out of the wrapper's message. The message says what failed at the boundary; the cause (`raise Wrapped, "fetch failed", cause: e` in Ruby, `#[source]` / `.context()` in Rust, `raise … from e` in Python) carries the original type and message.
  - Log the cause. The wrapper's message alone says nothing about what went wrong.
- Exception: a process that must never fail its host — a Claude Code hook, a cron/loop iteration, a mitamae guard — may rescue broadly and exit 0. Say so in one line at the rescue site, and log the error class.

## retry-backoff
## Retry backoff

Space retries with exponential backoff that is capped, jittered, and computed in floats:

```
delay = min(base * 2^(attempt - 1), cap) * (0.5 + 0.5 * uniform[0, 1))
```

```ruby
delay = [BASE * (2**(attempt - 1)), MAX].min * (0.5 + (0.5 * rand))
```

```rust
let exp = base.as_secs_f64() * 2f64.powi(attempt.saturating_sub(1).min(30) as i32);
let delay = Duration::from_secs_f64(exp.min(cap.as_secs_f64()) * (0.5 + 0.5 * fastrand::f64()));
```

- A fixed delay, or an exponential one without jitter, makes clients that failed together retry together (every edge host reconnecting at the same instant after a server restart).
- Cap the exponent too where the arithmetic can overflow before the `min` applies (Python `2 ** 1024` cannot become a float; Rust `powi` of a large `i32` becomes `inf`).
- Reset the attempt counter after a success that lasted longer than the cap.
