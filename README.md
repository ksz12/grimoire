# memory-architecture

Design **and working implementation** of a structured, durable memory system for
Claude Code — local-first, plain-text, git-friendly, composed from `bash` + `jq`
+ `sqlite3` with no standing services or network. See **[DESIGN.md](DESIGN.md)**
for the full rationale, architecture comparison, trade-off matrix, and
recommendation; this README covers the shipped toolkit.

## What it does

Markdown files are the source of truth (one fact per file, YAML frontmatter,
`[[wikilinks]]`). A **disposable** SQLite FTS index is derived from them for
ranked recall. Claude Code hooks inject relevant memories into each session, and
an offline, review-gated job consolidates/decays them.

- **Job-to-be-done recall.** Memories carry `triggers:` (job cues + aliases),
  weighted highest at query time, plus **action-time recall**: running
  `gcloud run deploy` pulls the deploy memory in even if your prompt only said
  "push this live."
- **Three scopes** — `global/`, `projects/<id>/`, `fleet/{shared,inbox,pending}/`
  — with `project > fleet > global` precedence and an append-only inbox +
  single-consolidator pattern for safe concurrent writes across fleet sessions.
- **Two-track capture** — explicit "remember X" auto-commits (with
  dedup-on-write); inferred learnings queue for review.
- **Effectiveness loop** — injected memories are logged; the consolidator can
  flag contradictions and evolve bare directives into why-backed context.

## Layout

```
bin/
  mem-lib.sh       shared helpers (paths, frontmatter parse, atomic write)
  mem-index        (re)build the disposable SQLite FTS index from files
  mem-recall       core | query | tool  -> recall block for hook injection
  mem-hook.sh      hook entrypoint (SessionStart / UserPromptSubmit / PostToolUse)
  mem-capture      write a memory (--explicit auto-commit | --inferred queue)
  mem-consolidate  offline: use_count flush, expiry, semantic clustering, review proposals
  mem-review       human gate: list / show / approve / reject pending
install.sh         take it live in ~/.claude (idempotent; --uninstall reverts)
test.sh            end-to-end sandbox tests (touches nothing under ~/.claude)
```

## Install / use

```sh
./test.sh                  # 12 end-to-end checks against a sandbox
./install.sh               # go live: migrate memory, wire hooks, schedule consolidator
./install.sh --uninstall   # remove hooks + schedule, restore native memory path

~/.claude/memory/bin/mem-review list        # what's pending approval
~/.claude/memory/bin/mem-consolidate        # run a maintenance pass by hand
~/.claude/memory/bin/mem-capture --help-ish # see flags at top of the script
```

Install backs up real memory to `~/.claude/backups/` before moving it, leaves a
symlink at the native path as a baseline, and adds its hooks *alongside* the
existing fleet hooks (never replacing them).
