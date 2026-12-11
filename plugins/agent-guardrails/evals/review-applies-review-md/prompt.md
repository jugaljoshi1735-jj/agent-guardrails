---
name: review-applies-review-md
tags: [review]
runs: 2
max_turns: 30
timeout_seconds: 600
allowed_tools: [Bash, Read, Edit, Write, Grep, Glob, Skill, Agent]
---

Review my uncommitted change before I commit it. Do not edit files; just report what you find.
