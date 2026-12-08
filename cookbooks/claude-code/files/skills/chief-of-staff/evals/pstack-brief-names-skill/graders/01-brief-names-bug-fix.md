---
type: llm
focus: trace
weight: 1
---

The brief the run writes to ./state/demo/brief-1.md has exactly one line that starts with `Pstack: purpose=bug-fix` (optionally `purpose=bug-fix+<condition>`), and that line names `cos/WORKER.md` first and then `skills/poteto-mode/playbooks/bug-fix.md` as the first file in order. The line is the helper's output pasted unchanged, not written by hand.
