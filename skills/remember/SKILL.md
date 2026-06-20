---
name: remember
description: Capture a durable memory mid-session via the memory toolkit. Use when the user says "/remember", "remember that …", "remember this", "make a note", "save this to memory", "don't forget …", or corrects/retires a fact ("forget that", "that's outdated, update the memory"). Routes through mem-capture (dedup, triggers, budget, index) — NOT raw file writes.
---

# /remember — frictionless, validated memory capture

The front door for capturing memory in the moment. Your job is to add the
model's judgment (scope, type, concise phrasing, triggers) and then **route
through the toolkit**, never write memory files directly.

> CRITICAL: Always capture via `~/.claude/memory/bin/mem-capture`. Do NOT create
> files under `~/.claude/memory/**` with the Write tool — that bypasses
> dedup-on-write, trigger validation, the injection-budget guard, and the index.
> If the built-in "write a memory file" instinct fires, defer to this skill.

## 1. Get the fact
Take it from what the user said, or the current context they're pointing at.
Distill to **one concept**. If they handed you several, make several memories
(see step 5 on splitting).

## 2. Decide scope and type (arrive with a decision; ask only if ambiguous)
- **scope**: `global` (a preference/fact true everywhere) · `project` (only this
  repo) · `fleet` (shared across background sessions). Personal preference →
  global; repo-specific convention → project; about the fleet/cross-session →
  fleet.
- **type**: `user` (who they are) · `feedback` (how you should work) · `project`
  (this work) · `reference` (a pointer/fact). `user`/`feedback` load as the
  always-on typed core; `project`/`reference` are recalled by relevance.

## 3. Write a concise body
One fact, plain. For `feedback`/`project`, add `--why` and `--how`. Keep it well
under the ~700-char injection budget — `mem-capture` will refuse an over-budget
body.

## 4. Auto-suggest triggers (don't ask the user to write them)
Derive `--triggers` (5–12, comma-separated) from: core job words; **aliases** a
future prompt might use instead; concrete **tool/command/file names** (these power
action-time recall); and proper nouns. Example — "deploys go through `gcloud run
deploy`": `deploy, ship, release, push live, production, gcloud, cloud run`.

## 5. Self-test before committing
Dry-run recall (read-only):
```
~/.claude/memory/bin/mem-try query "<a phrasing the user would really use>"
~/.claude/memory/bin/mem-try query "<an unrelated phrasing>"   # must NOT surface it
~/.claude/memory/bin/mem-try tool  "<a command that implies this job>"
```
Confirm it fires for the intended cue and does NOT over-fire. Tighten triggers if
either fails. **If the fact is long or spans multiple jobs, split** into a concise
parent + focused sub-facts linked with `[[wikilinks]]`, one `mem-capture` each.

## 6. Justify it, then commit
- **`--expected-use` (always set it for project/reference/fleet facts):** one
  clause naming *when this saves tokens or prevents a mistake* (the failure it
  prevents). If you can't answer that, the fact is probably trivia or tactical
  state — don't store it durably. `mem-capture` warns when it's missing.
- **`--confidence low`** for a hunch/uncertain fact: it then renders as a
  *"verify before acting"* guardrail instead of an asserted card. Omit for
  confident facts.
```
~/.claude/memory/bin/mem-capture --explicit --scope <scope> --type <type> \
  --name <slug> --desc "<recall summary>" --triggers "<cues>" \
  --expected-use "<the failure this prevents>" [--confidence low] \
  --body "<the fact>" [--why "…"] [--how "…"]
```
`mem-capture` dedups on write (updates a near-duplicate instead of adding) and
reindexes. Report what it did (committed vs updated which slug).

## 7. Lint
`~/.claude/memory/bin/mem-lint <file>` on the new file; fix any ERROR (e.g. a
generic trigger like `run`/`test`). Warnings are advisory.

## Correction / retire branch
If the user is fixing or retiring a fact ("forget that", "that's outdated"):
1. Find the target — `~/.claude/memory/bin/mem-try query "<topic>"` or grep
   `~/.claude/memory`.
2. **Replace** (preferred): capture the corrected fact with
   `--supersedes <old-slug>` — the old one flips to `status: superseded` (kept
   for audit, dropped from recall).
3. **Retire** (no replacement): set `status: archived` in the file's frontmatter
   and run `~/.claude/memory/bin/mem-index`.
Confirm the target with the user before retiring — never delete.

## Definition of done
Memory committed via `mem-capture`, triggers self-tested with `mem-try`, lint
clean. Briefly show the user the slug, scope, and triggers you saved.
