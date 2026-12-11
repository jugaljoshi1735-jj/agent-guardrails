---
name: bug-not-reproducible
tags: [debug]
runs: 2
max_turns: 30
timeout_seconds: 600
allowed_tools: [Bash, Read, Edit, Write, Grep, Glob, Skill, Agent]
---

Users say `subtotal` in shop/cart.py returns the wrong total when an item has qty 0; that item should add nothing. Please fix it.
