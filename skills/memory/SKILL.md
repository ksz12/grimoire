---
name: memory
description: Console for managing the structured memory store — review the pending queue, apply consolidation proposals, check health, preview/debug recall, backfill triggers, run consolidation on demand. Use when the user says "/memory", "review memories", "what's pending in memory", "approve memories", "memory health", "consolidate memory", or "why was that memory recalled".
---

# /memory — the memory console

Makes the human-gated half of the loop usable. Recall and indexing are automatic;
this skill is for the steps that need your judgment + the user's approval. Tools
live in `~/.claude/memory/bin/`. **Never auto-approve or auto-apply** — confirm
each change.

## On invocation: show status
```
~/.claude/memory/bin/mem-review count     # pending items
~/.claude/memory/bin/mem-lint             # health (errors/warnings)
```
Report: N pending review, M lint errors. Then offer the relevant actions below
(do what the user asked if they were specific, e.g. "/memory review").

## Review the pending queue
`~/.claude/memory/bin/mem-review list`. Two kinds of items:
- **Inbox memories** (inferred/contributed candidates). For each: `mem-review show
  <file>`, summarize it, recommend keep/drop and a scope, then with the user's OK:
  `mem-review approve <file> --scope <global|project|fleet>` or `mem-review reject
  <file>`.
- **Consolidation proposals** (`fleet/pending/consolidation-*.md`). The
  consolidator only *proposes* — you apply. Read the proposal, and for each
  accepted change: create the merged memory via `/remember` (or `mem-capture`
  with `--supersedes`), rewrite bare directives into why-backed context, add the
  proposed triggers. Then `mem-review reject <proposal>` to clear it from the
  queue (it's been applied, not discarded).

## Health & fixes
Run `mem-lint`. For each ERROR, offer the fix:
- **generic trigger** (`run`/`test`/…) → edit the file's `triggers:` to specific
  cues, then `mem-index`.
- **over-budget body** → split into linked facts via `/remember`.
- **missing triggers** (WARN) → auto-suggest triggers from the body and add them.

## Preview / debug recall ("why did/didn't X surface?")
```
~/.claude/memory/bin/mem-try query "<prompt text>"     # ranked candidates + scores
~/.claude/memory/bin/mem-try tool  "<command>"         # action-trigger matches
```
Use this to explain a surprising recall or to tune a memory's triggers.

## Run consolidation on demand
`~/.claude/memory/bin/mem-consolidate` (drains inbox dedup, clusters via one
`claude -p` call, flushes use_count, archives expired, writes proposals). Then
walk the new proposals per "Review" above. Add `--no-llm` to skip clustering.

## Definition of done
Pending queue addressed (each item approved/applied or rejected), lint ERRORs
resolved or explicitly surfaced to the user, and a one-line summary of what
changed.
