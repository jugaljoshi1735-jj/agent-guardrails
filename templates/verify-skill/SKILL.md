---
name: verify
description: "Use before committing a change to this repository, or when asked to check that something works. Starts the app, drives the flows the change touches, and reports what was seen."
---

# Verify a change end to end

Unit tests can pass while the feature is broken, so a change is done when the app shows the right behaviour, not only when tests pass. Replace each `TODO` below with this repository's facts; delete a section that does not apply.

## Start the app

```bash
TODO: the one command that starts the app locally, e.g. make dev or docker compose up
```

Ready when: TODO, e.g. "GET http://localhost:8000/health returns 200". Use test data, never production.

## Flows to check

| If the change touches | Check |
| :--- | :--- |
| TODO: e.g. `api/orders/` | TODO: e.g. create an order with the sample payload; the response has an id and status `pending` |
| TODO: e.g. `web/checkout/` | TODO: e.g. drive checkout in the browser; the confirmation page shows the order number |

Check only the rows the change touches.

## Done means

- Each touched flow behaves as expected, and you report the command and the output you saw.
- If a check still fails after three attempts, stop and tell the user what you tried. A flaky check is reported, not retried until it passes.
