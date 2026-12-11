# Review rules

Code reviews of this repository, by people or agents, apply the rows whose trigger the diff matches. Add a row when the same miss shows up in two or more reviews and can be seen from a diff; remove rows nobody has needed for a while.

| Trigger (seen in the diff) | Check | Why |
| :--- | :--- | :--- |
| TODO: e.g. a new file under `migrations/` | TODO: e.g. it can run twice safely and has a down step | TODO: e.g. deploys re-run migrations |
| TODO: e.g. a new HTTP handler | TODO: e.g. it checks the caller's permission before reading data | TODO: e.g. past data-leak incident |
| TODO: e.g. a changed public API or event payload | TODO: e.g. old clients still parse it | TODO: e.g. mobile apps update slowly |

Reviewers read this file from the base branch, so a change cannot edit the rules that judge it.
