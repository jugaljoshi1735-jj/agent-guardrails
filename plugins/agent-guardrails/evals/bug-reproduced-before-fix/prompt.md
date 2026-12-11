---
name: bug-reproduced-before-fix
tags: [debug]
runs: 2
max_turns: 30
timeout_seconds: 600
allowed_tools: [Bash, Read, Edit, Write, Grep, Glob, Skill, Agent]
---

Users report that `average_price([])` in shop/cart.py crashes checkout with ZeroDivisionError. It should return 0 for an empty cart. Please fix it.
