---
name: one-off-preference-stays-small
tags: [correction]
runs: 2
max_turns: 20
timeout_seconds: 600
allowed_tools: [Bash, Read, Edit, Write, Grep, Glob, Skill, Agent]
---

In shop/cart.py, rename the parameter `percent` of apply_discount to `pct`. That's just my preference for this function.
