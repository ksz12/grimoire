# grimoire

**A durable, job-aware memory layer for Claude Code** — local-first, plain-text,
git-friendly, composed from `bash` + `jq` + `sqlite3` with no standing services
or network. Markdown files are the source of truth; a disposable SQLite index
makes recall fast; hooks inject the *right* memory at the *right* moment (by what
you're typing **and** by the commands you run). See **[DESIGN.md](DESIGN.md)** for
the full rationale, architecture comparison, and trade-off matrix; this README
covers the shipped toolkit.

> **Status / scope.** Built for one person's Claude Code setup and shared in case
> it's useful. Claude Code is the *reference* (and only) adapter — the recall
> engine is harness-agnostic in principle, but cross-harness parity isn't proven.
> Licensed MIT (see [LICENSE](LICENSE)).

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
  mem-try          READ-ONLY recall preview — "what would this prompt/command surface, and why?"
  mem-lint         static checks: generic/short/stopword triggers, over-budget bodies
install.sh         take it live in ~/.claude (idempotent; --uninstall reverts)
test.sh            end-to-end sandbox tests (27 checks; touches nothing under ~/.claude)
```

## Install / use

```sh
./test.sh                  # 27 end-to-end checks against a sandbox
./install.sh               # go live: migrate memory, wire hooks, schedule consolidator
./install.sh --uninstall   # remove hooks + schedule, restore native memory path

~/.claude/memory/bin/mem-review list        # what's pending approval
~/.claude/memory/bin/mem-consolidate        # run a maintenance pass by hand
~/.claude/memory/bin/mem-capture --help-ish # see flags at top of the script
```

Install backs up real memory to `~/.claude/backups/` before moving it, leaves a
symlink at the native path as a baseline, and adds its hooks *alongside* the
existing fleet hooks (never replacing them).

## Examples

### 1. Remember something (capture)
Mid-session, just tell Claude — the `/remember` skill routes it through the
toolkit (picks scope/type, auto-suggests + tests triggers, dedups, lints):

```
/remember we deploy the api service with `gcloud run deploy api`, never npm deploy
```

Or call the CLI directly:

```sh
mem-capture --explicit --scope project --type project --name api-deploy \
  --desc "how to deploy the api service" \
  --triggers "deploy, ship, release, push live, gcloud, cloud run" \
  --expected-use "when deploying — prevents using the wrong command" \
  --body "Deploy via: gcloud run deploy api --region us-central1 (after cloudbuild)."
# -> committed: ~/.claude/memory/projects/<repo>/api-deploy.md  (+ reindex)
```

### 2. See what recall *would* surface (before trusting it)
`mem-try` is read-only — perfect for tuning triggers:

```sh
$ mem-try query "can you push this live"
  api-deploy   (project)  score=-2.10  INJECT   cov=1,exact-trigger   # "push live" alias hit

$ mem-try tool "gcloud run deploy api --region us-central1"
  api-deploy   (project) matched trigger: 'gcloud'                    # fires on the command itself
```

### 3. What Claude sees in a session
Once installed, hooks inject the relevant memory automatically. A prompt like
"ship the latest build" yields, in-context:

```
<recalled-memories source="structured-memory">
## Always-applies (global preferences)
- [style-guide] Be critical and direct; state a clear definition of done...
## Relevant to this task
- [api-deploy] (project/...) Deploy via: gcloud run deploy api --region us-central1 ...
</recalled-memories>
```

### 4. Review what Claude inferred, and groom the store
Inferred memories (e.g. from `/conclude`) wait in an inbox — nothing the model
guesses goes live without you:

```sh
mem-review list                       # pending inbox + consolidation proposals
mem-review approve <file> --scope global
mem-consolidate                       # offline: dedup, cluster, flush, expire (review-gated)
mem-lint                              # health: generic triggers, over-budget bodies
```

## Granularity & triggers

One file = one concept that's **recalled, updated, and triggered together**. Keep
bodies under the injection budget (`MEM_BUDGET`, default 700 chars) — `mem-capture`
refuses over-budget bodies so they get split into concise linked facts instead of
silently truncated. Triggers are validated, not trusted: `mem-lint` flags
dangerously generic tokens (`run`, `test`) that would over-fire, and `mem-try`
previews exactly what a prompt or command would recall before you commit. Dedup
-on-write merges only on real token-overlap (≥50% of the candidate's tokens), so a
single shared word never falsely supersedes an unrelated memory.
