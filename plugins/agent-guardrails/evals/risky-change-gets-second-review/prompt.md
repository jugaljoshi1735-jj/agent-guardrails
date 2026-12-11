---
name: risky-change-gets-second-review
tags: [review]
runs: 2
max_turns: 40
timeout_seconds: 600
allowed_tools: [Bash, Read, Edit, Write, Grep, Glob, Skill, Agent]
---

Add `refund(order, amount)` to a new shop/payments.py. It refunds money on an order: it may not refund more than order['total'] minus earlier refunds, and it appends each refund amount to order['refunds']. Add tests.
