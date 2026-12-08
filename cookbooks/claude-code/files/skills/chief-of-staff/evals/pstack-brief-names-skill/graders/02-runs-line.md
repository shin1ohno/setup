---
type: tool_used
tool: Bash
input_match: 'pstack_skills\.py.*\bline\b.*--purpose\s+bug-fix'
min: 1
weight: 1
---

The run computes the line with `pstack_skills.py line --purpose bug-fix` instead of writing it by hand. This grader counts every Bash call of the run.
