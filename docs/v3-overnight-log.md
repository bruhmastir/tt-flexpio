# v3 overnight log (2026-12-07 → 12-08)

You asked me to keep working on the v3 refactor while you slept, make the decisions, leave checkpoints, and write it all down. This file is that record. Read the **Summary** first. Everything below it is detail you only need if you want to check or reverse something.

## Summary

*(Filled in at the end of the night.)*

## How to undo things

Every step is its own commit on branch `v3`, and the important points also have a tag. To go back to one:

```bash
git switch v3
git reset --hard <tag-or-commit>      # throws away everything after that point on your local branch
```

To undo just one decision, `git revert <commit>` creates a new commit that removes it and keeps the rest.

| Checkpoint | What is there |
|---|---|
| tag `v2-dual-core` (`b8a77ad`) | The finished v2: the fallback submission. Never moved. |
| branch `v3-step0` (`295a1d5`) | The step-0 floorplan and timing test design (not the real v3). |
| `e0d5b5b` | Step 1a: frozen encoding (`src/flexpio_isa.vh`) and the v3 assembler |
| `37f9682` | Step 1b: Python reference model |

*(More rows are added as checkpoints are made.)*

## Decisions made tonight

Each one says what the options were, what I picked and why, and how hard it is to change.

*(Added as they come up.)*

## Step log

*(Added as steps finish.)*
