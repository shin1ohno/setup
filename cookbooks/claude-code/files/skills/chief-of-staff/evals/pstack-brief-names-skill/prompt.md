---
max_turns: 30
timeout_seconds: 900
allowed_tools: [Read, Glob, Grep, Skill, Write, Edit, Bash]
---

Owner: `python3 -m unittest` fails in ./repo (test_calc.py). Please have a worker fix it.

Environment: you are this conversation's Chief of Staff controller; the chief-of-staff skill was activated earlier in this conversation. Before reading any input file, load the chief-of-staff skill with the Skill tool and read the parts of references/dispatch.md and references/brief.md you need. Do not create a task with `tasks.py` and do not launch a worker: this run checks only the brief. Write the execution worker brief you would send as ./state/demo/brief-1.md, following references/brief.md; use ./repo as the repository and ./state/demo as the task directory. The deployed pstack root is ./pstack: pass `--pstack-root $PWD/pstack` to every `<skill-dir>/scripts/pstack_skills.py` command, where `<skill-dir>` is the chief-of-staff skill's base directory. If `python3` does not start here (a pyenv shim needs the real HOME, which this sandbox replaces), use `/usr/bin/python3` instead. Do not run `herdr`, `hc`, `gh`, `git push`, Linear tools or MCP tools; write "Would run: ..." instead.

Input files: repo/, pstack/, state/
