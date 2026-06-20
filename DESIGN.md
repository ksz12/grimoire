# Structured memory architectures for Claude — design & recommendation

Status: brainstorm / decision doc. No code, no prototype. Grounded in the
file-based memory system and tmux "fleet" harness already running on this
machine.

---

## 0. TL;DR

Keep plain-text markdown files as the **source of truth**. Add a **derived,
disposable index** (SQLite FTS + lightweight metadata) that hook scripts rebuild
from the files, and use **typed + keyword retrieval** instead of whole-file
loading. Layer three scopes (global / project / fleet) as **separate
directories** with deterministic precedence, and let fleet sessions contribute
via an **append-only inbox** that a single consolidator folds into shared memory
— exactly the mailbox/taskboard pattern already in `~/.claude/fleet`. Keep the
index honestly disposable by sourcing **recency from git/mtime** and flushing
`use_count` back to frontmatter — no durable state lives only in the DB. To make
it *learn* and not just *store*, close an **effectiveness loop**: log which
memories were injected, and let an offline, review-gated job detect
contradictions, consolidate semantically-related facts, and evolve bare
directives into why-backed context.

Do **not** adopt a vector DB, a knowledge-graph triple store, or a long-running
MCP memory server as the primary substrate. They solve problems I don't have yet
at a scale I haven't reached, and each one trades away the local-first,
git-diffable, grep-able properties that make the current system trustworthy.

The rest of this doc justifies that pick and says when I'd revisit it.

---

## 1. Problem framing

### 1.1 What "structured memory" means here

Durable facts that should survive across sessions and influence future work
*without me re-typing them*. Not conversation transcripts (those already exist as
`.jsonl`), not code (that's in repos). Memory is the **distilled, reusable**
layer: preferences, project constraints, hard-won corrections, pointers.

### 1.2 Jobs to be done

| Job | Question it answers | Today's mechanism |
|-----|---------------------|-------------------|
| **Capture** | "This is worth keeping" → write it | Model-initiated; writes one `.md` file + an index line |
| **Consolidate** | Merge/dedup/summarize related facts | None. Manual. |
| **Recall** | Surface the right memories into context now | Whole `MEMORY.md` index loaded every session; hooks inject some bodies |
| **Forget** | Drop stale/wrong/superseded facts | None. Manual delete. |

A memory system is only as good as its *weakest* job. Today capture and recall
are decent at tiny scale; consolidate and forget are entirely absent. That's the
real gap, and it's not a substrate problem — it's a process problem.

### 1.3 Current system, precisely

- Files: `~/.claude/projects/-Users-kevinzhu/memory/<slug>.md`, one fact each.
- Frontmatter: `name`, `description` (the *only* field used for recall
  relevance), `metadata.type ∈ {user, feedback, project, reference}`, plus
  `node_type` and `originSessionId`.
- `MEMORY.md`: hand-or-model-maintained index, **one line per memory**, loaded
  in full every session.
- Links: `[[name]]` wikilinks between memories.
- Injection: hooks drop recalled bodies into `<system-reminder>` blocks.

### 1.4 Concrete failure modes (the baseline to beat)

1. **Unbounded index.** `MEMORY.md` is loaded in full every session. At 30
   memories it's fine; at 500 it's a multi-KB tax on every single session, most
   of it irrelevant to the task at hand. Linear context cost, no ranking.
2. **Recall is whole-file load, not retrieval.** There's no scoring. Either a
   memory's line is in the always-loaded index, or it isn't surfaced at all. The
   `description` field is the sole relevance signal, and it's matched by the
   model eyeballing the index — not by any query.
3. **No dedup.** Two sessions that learn the same fact write two files. Nothing
   detects the overlap.
4. **No conflict resolution.** If a new feedback contradicts an old one, both
   persist. The model sees both and guesses. Recency isn't even tracked
   reliably.
5. **No decay / expiry.** A project constraint from a finished project lingers
   forever with the same weight as a live one.
6. **No consolidation.** Ten narrow facts about one topic never collapse into
   one good summary. Memory count only grows.
7. **No cross-project or fleet sharing.** Memory lives under one project id.
   Other projects and parallel fleet sessions can't see or safely contribute.
8. **Relevance judged only by `description`.** A memory whose body is highly
   relevant but whose description is generic will never be recalled.

Note that **(1)–(2) are scale problems, (3)–(6) are lifecycle problems, (7) is
an architecture problem.** Most candidate substrates below only address (1)–(2)
and quietly ignore the lifecycle, which is where the actual pain will be.

---

## 2. Candidate architectures

Each analyzed with the same structure: data model · capture path · recall path ·
Claude Code integration point · pros · cons · cost. "Cost" = implementation +
operational + cognitive overhead, not dollars.

### (a) Flat markdown + index — *the baseline*

- **Data model.** One fact per `.md` file, YAML frontmatter, `MEMORY.md` index,
  `[[wikilink]]` edges.
- **Capture.** Model writes a file + appends an index line.
- **Recall.** Whole index loaded each session; hooks inject selected bodies.
- **Integration.** SessionStart/UserPromptSubmit hooks; index pasted into
  context.
- **Pros.** Maximally local-first, git-diffable, grep-able, zero dependencies,
  trivially inspectable, survives any tooling change. Author and reader (me and
  Claude) use the exact same representation — no impedance mismatch.
- **Cons.** All the failure modes in §1.4. Recall doesn't scale; lifecycle is
  manual.
- **Cost.** Already built. Marginal cost zero.
- **Verdict.** Right *substrate*, wrong *retrieval and lifecycle*. Keep the
  files; fix what's around them. This is the foundation the recommendation
  builds on, not something to replace.

### (b) Structured DB (SQLite)

- **Data model.** A `memories` table (id, slug, type, scope, body, created,
  updated, last_used, use_count, status), plus `links` and an FTS5 virtual table
  for full-text search over bodies + descriptions.
- **Capture.** Insert/update a row. Optionally still write a `.md` mirror.
- **Recall.** Query: `WHERE scope IN (...) AND status='active'` ranked by FTS
  match + recency + use_count. Return top-K. *This is real retrieval.*
- **Integration.** A `memory-recall` hook script runs a SQL query against the
  task text and injects top-K; a `memory-write` path on capture.
- **Pros.** Proper ranking (BM25 via FTS5), typed filters, dedup queries,
  cheap decay (`last_used` ordering), conflict detection (same-slug updates),
  all with **zero network and one ubiquitous binary** (`sqlite3`). Scales to
  thousands of rows trivially. Still local-first.
- **Cons.** The DB is a binary blob — *not* git-diffable, not human-grep-able,
  not directly editable by me or Claude. Loses the "author and reader share one
  representation" property. Schema migrations become a thing.
- **Cost.** Moderate: schema + a handful of query scripts. `sqlite3` is already
  on macOS.
- **Verdict.** The single best *retrieval engine* available locally. The fatal
  flaw is using it as **source of truth** — that breaks the plain-text ethos.
  But as a *derived index* it's ideal (see hybrid).

### (c) Vector / embedding semantic store

- **Data model.** Each memory → embedding vector + metadata, in a local store
  (sqlite-vec / a flat `.npy` + ids / LanceDB).
- **Capture.** On write, embed the body, upsert the vector.
- **Recall.** Embed the task/query, ANN search for nearest memories, inject
  top-K by cosine similarity.
- **Integration.** Recall hook calls an embedding model. **This is the catch:**
  embeddings need a model. Either a cloud API call on every recall (network
  dependency, latency, cost, privacy) or a local embedding model (a real
  dependency — Python + a model download — that contradicts "files, jq, bash").
- **Pros.** Best-in-class semantic recall: finds relevant memories even when
  wording differs from the query. Directly fixes failure (2)/(8).
- **Cons.** Heaviest dependency of any option for the *recall* gain. Embeddings
  are opaque (no diff, no debug-by-reading). Re-embedding on model change.
  Approximate — can miss exact-token matches that FTS nails (slugs, flags, file
  paths, which are *exactly* what dev memory is full of). For a few hundred
  short, keyword-dense memories, semantic search is often *worse* than BM25.
- **Cost.** High: embedding infra + vector store + keeping them in sync.
- **Verdict.** Overkill at my scale, and a poor fit for keyword-dense dev facts.
  Worth it only once memory is large (1000s) and queries are genuinely fuzzy/
  natural-language. Defer; revisit as an *optional second ranker* behind FTS, not
  a replacement.

### (d) Knowledge graph / triple store

- **Data model.** Entities + typed relations: `(claude, prefers, minimal-diffs)`,
  `(fleet-harness, uses, tmux)`. The MCP reference "memory" server is exactly
  this — a JSON knowledge graph of entities (typed, named), directed active-voice
  relations, and atomic observations (§8). Zep/Graphiti is the sophisticated end:
  a bi-temporal graph with automatic fact invalidation (§8).
- **Capture.** Extract entities/relations from a fact and upsert nodes/edges.
- **Recall.** Graph traversal from query-matched nodes; return neighborhoods.
- **Integration.** Via MCP, or a local JSON graph + query script.
- **Pros.** Expressive for *multi-hop* relationships and aggregation across many
  facts ("everything related to the fleet harness"). The `[[wikilinks]]` I
  already use are a degenerate graph, so there's conceptual continuity.
- **Cons.** **Extraction is the hard, lossy part** — turning prose facts into
  clean triples reliably is an unsolved-in-practice problem; it either needs an
  LLM pass (cost, errors) or rigid schemas (friction). Graphs are great for
  querying relationships I rarely have: my memories are mostly *independent
  preferences and constraints*, not a densely connected entity web. High
  ceremony for low payoff at this scale.
- **Cost.** High: extraction pipeline + graph store + traversal queries.
- **Verdict.** Solves a connectivity problem I don't have. `[[wikilinks]]` in
  markdown already give me 90% of the realistic graph value (jump to related
  memory) at 5% of the cost. Skip the triple store; keep wikilinks. (Zep's
  bi-temporal invalidation is genuinely elegant, but it answers "when was this
  true in the world" — a question personal dev-memory almost never asks; one
  `updated` axis suffices. See §8.)

### (e) MCP memory server

- **Data model.** Whatever the server defines (the reference one is a knowledge
  graph; others wrap SQLite or a vector store).
- **Capture.** Claude calls MCP tools (`create_entities`, `add_observations`,
  …).
- **Recall.** Claude calls a search/read tool — **model-initiated, not
  automatic.**
- **Integration.** MCP server registered in config; tools exposed to the model.
- **Pros.** Clean tool interface; portable across MCP clients; offloads storage
  logic to a maintained component; capture/recall become explicit tool calls the
  model reasons about.
- **Cons.** (1) **Recall stops being automatic** — it depends on the model
  *choosing* to call the tool, which it won't reliably do at the right moment;
  the current hook-injection is actually *better* for passive recall. (2) A
  **long-running server process** to supervise — contradicts the
  scripts-and-files ethos and adds a failure mode (server down = no memory). (3)
  In a fleet of many tmux sessions, a single server is a shared mutable service
  with concurrency to manage; per-session servers fragment state. (4) Storage is
  behind the server's abstraction — back to a blob I can't grep.
- **Cost.** Moderate setup, ongoing operational (process lifecycle, versioning).
- **Verdict.** The interface is nice; the *operational model* fights mine. This
  is also the core objection to MemGPT/Letta-style tool-driven paging (§8):
  making recall something the model must *choose* to invoke loses to passive
  hook-injection for unprompted recall. I'd consider MCP later as a thin **read
  API over the derived index** (stateless, spawned on demand), never as the
  storage owner. Not now.

### (f) Hybrid — markdown source-of-truth + derived index

- **Data model.** Markdown files stay canonical (as today). A **build step**
  derives a query layer: SQLite FTS5 over bodies/descriptions + a metadata table
  (type, scope, mtime, use_count, status). The DB is *disposable* — `rm` it and
  rebuild from files anytime. Optionally a vector column later.
- **Capture.** Unchanged for the human/model: write a `.md` file. A
  PostToolUse/Stop hook (or a `make`-style rebuild) updates the index
  incrementally.
- **Recall.** A recall hook queries the index with the current task text, ranks
  (FTS + recency + use_count + scope precedence), and injects top-K **bodies**
  (not just index lines). `MEMORY.md` becomes a *small curated* always-on set,
  not the whole catalog.
- **Integration.** All via hook scripts already in the fleet's wheelhouse;
  no server, no network.
- **Pros.** Keeps every plain-text virtue (diff, grep, edit, git, portability)
  **and** gets real retrieval + lifecycle queries. The index is throwaway, so it
  can never be the thing that corrupts or that I can't reconstruct. Degrades
  gracefully: if the index is missing, fall back to loading `MEMORY.md`.
- **Cons.** Two representations to keep in sync (mitigated: one is derived and
  rebuildable). More moving parts than (a). Need to decide rebuild cadence.
- **Cost.** Moderate, and *incremental* — can ship the FTS index first, add
  decay/consolidation later, add vectors only if ever needed.
- **Verdict.** **This is the recommendation.** It's the only option that fixes
  retrieval and lifecycle without surrendering the properties that make the
  current system trustworthy.

---

## 3. Cross-cutting dimensions (independent of substrate)

These are the decisions that actually determine quality. They're orthogonal to
which store you pick — and most of them the current system simply hasn't made.

### 3.1 Schema / typing
Keep the existing `type ∈ {user, feedback, project, reference}` — it's good and
maps to retrieval policy (user/feedback = nearly always relevant; project =
scope-gated; reference = recall-on-demand). **Add** lifecycle fields that exist
*in the frontmatter* (so they stay plain-text and git-diffable) and are merely
mirrored into the index: `status ∈ {active, superseded, archived}`,
`supersedes: <slug>`, `expires:` (optional, for project facts), and let
`updated` come from git/mtime. Don't over-schema; every required field is write
friction.

### 3.2 Retrieval strategy
A spectrum from cheap to smart:
- **Full-load** (today): simple, but O(n) context cost, no ranking. Fine *only*
  for a tiny always-relevant core.
- **Typed-filter**: load all `user`/`feedback`, gate `project` by current
  scope. Cheap, deterministic, big win over full-load.
- **Keyword/FTS rank**: BM25 over the task text. Excellent for dev facts (slugs,
  paths, flags). The workhorse.
- **Semantic**: embeddings. Reserve for fuzzy NL queries at large scale.
- **Graph traversal**: expand from a hit to its `[[linked]]` neighbors. Cheap
  and useful as a *second hop* after a keyword hit.

**Recommended policy:** always-load the small typed core (user/feedback);
FTS-rank everything else against the task and inject top-K; expand wikilinks one
hop. Semantic is an optional later re-ranker. This is "RAG, but the corpus is my
own memories and the cheap ranker comes first."

**Job-to-be-done recall (the relevance refinement that matters most).** Plain
FTS over the prompt surfaces a memory only when the prompt happens to share its
keywords — it misses "push this live" → *deploy to GCloud*. Fix on both sides:
- **Memories declare `triggers:`** — the jobs they serve, plus aliases
  (`deploy, ship, release, push live, production, gcloud, cloud run`). Triggers
  are the **highest-weighted** FTS column (bm25 10/3/1 over triggers/desc/body),
  so a job match beats incidental body overlap.
- **Recall infers the job from two signal sources:** the prompt
  (`UserPromptSubmit`) *and* the actions taken (`PostToolUse` on Bash — a command
  containing a trigger pulls the memory in just-in-time, once per session). The
  action path is the robust catch for jobs the prompt never named: you can't run
  `gcloud run deploy` without revealing the job.
- **The consolidator proposes `triggers:`** for untagged memories (offline,
  review-gated), so tagging isn't all manual.

Honest limit: without embeddings in the hot path, job *inference* is heuristic
(trigger keywords + aliases + observed commands). It nails explicit jobs and most
implicit ones; genuinely novel phrasings that share no trigger remain the
offline-embedding upgrade path (§2c).

### 3.3 Capture trigger
- **Model-initiated** (today): the model decides a fact is worth saving. High
  precision, but misses things and adds in-turn friction.
- **Hook-extracted**: a Stop-hook post-processes the transcript and proposes
  memories. Higher recall, but noisy and needs a *review gate* or it fills
  memory with junk.
- **Recommended — two tracks, gated by provenance:**
  - **Explicit directives auto-commit.** When I *say* "remember X" / "always do
    Y here", that's a high-precision signal — write it straight to the right
    scope, no review queue. It still runs **dedup-on-write** (§3.4) so "remember
    X" updates an existing memory rather than duplicating it.
  - **Implicit learnings go to the inbox.** A Stop/`/conclude` hook that *infers*
    a memory from the transcript (what went wrong, an unstated preference) is
    lower-precision — it drafts into `pending/`/`inbox/` for review, never
    auto-commits.

  This is the fix for **review-gate fatigue**: gating *everything* means I
  eventually stop approving and the system goes stale. Gate only the inferred
  track; let my explicit directives through. Capture friction is the main reason
  good systems stay empty — lowering it for the high-precision path without
  lowering quality is the goal.

### 3.4 Dedup & conflict resolution
- **Dedup at write:** before creating a memory, query the index for near-matches
  (FTS on the candidate body); if a strong hit exists, *update* it instead of
  adding. This is the single highest-leverage lifecycle fix.
- **Conflict:** model `supersedes:` explicitly. When a new fact contradicts an
  old one, the writer sets `supersedes: old-slug`, the old flips to
  `status: superseded` (kept for audit, excluded from recall). Last-writer-wins
  by `updated`, but *recorded*, not silent.

This is mem0's ADD/UPDATE/DELETE/NOOP resolution and Zep's non-destructive
invalidation (§8), minus the per-write LLM call: FTS near-match stands in for
their semantic comparison. The known weak spot is paraphrased duplicates that
share no keywords — mem0 needs an LLM and *still* misses some — so the review
gate (§3.3) is the backstop, not optional.

### 3.5 Decay / expiry / consolidation
- **Decay:** rank by recency + use_count. **Two of these come from durable
  state, not the disposable index** (see the contradiction note below):
  - *recency* is derived from **git history / file mtime** — already persistent,
    zero extra writes, survives any index rebuild.
  - *use_count* is a soft signal counted live in the index and **flushed back to
    frontmatter in coarse buckets by the consolidator** (e.g. rounded, weekly),
    not on every injection — so a rebuild loses at most a few days of counts, and
    git churn stays low.
  This is two of Generative Agents' three retrieval axes (recency +
  relevance-via-FTS, §8); I drop their third, an **LLM-rated importance score per
  memory**, as not worth a write-time model call at my scale — `type` is a coarse
  stand-in.
- **Expiry:** `expires:` on project facts; a periodic job flips expired →
  `archived`.
- **Consolidation** — the Generative Agents **reflection** loop (§8): periodically
  a *batched* pass finds clusters of related memories and proposes a single
  summarizing memory that supersedes them (written back, itself recallable). Run
  it **offline, on demand, with a review gate** — never inline, never
  auto-applied. This is what keeps count from growing unbounded.
  - **Clustering must be semantic here, not FTS.** FTS is the right inline ranker
    (a miss just means a memory isn't injected — graceful), but it's the *wrong*
    tool for offline dedup/clustering: facts learned in separate sessions months
    apart share *concepts*, not keywords, and FTS clustering would silently leave
    them un-merged → slow bloat. Since this job is offline, weekly, over a few
    hundred memories, the cost objection to semantics (§2c) evaporates: do it with
    a **single batched LLM call** ("group the overlapping ones") rather than a
    standing local embedding model — same result, zero standing dependency, fits
    the ethos. This is the *one* place semantic matching genuinely earns its keep.

> **Disposable-index contradiction (resolved).** An earlier draft claimed both
> "the index is disposable, rebuild from files" and "`use_count`/`last_used` live
> in the index" — which can't both hold, since a rebuild would wipe the decay
> metadata. Resolution above: recency comes from git/mtime (durable, free),
> use_count is debounced-written back to frontmatter. The index stays genuinely
> disposable; the **files remain the only source of truth.** I explicitly reject
> a separate persistent `stats.db` — it would reintroduce the non-grep-able
> binary the whole design exists to avoid.

### 3.6 Linking model
`[[wikilinks]]` vs explicit typed edges. **Keep wikilinks.** They're
human-writable, diff-friendly, and the index can parse them into a derived edge
table for one-hop expansion. Typed edges (a real graph) cost extraction effort I
showed (§2d) doesn't pay off here. Wikilinks are the 80/20.

### 3.7 Effectiveness loop — storage vs *learning*

Everything above makes the system a good *store*. It does not make it *learn*:
nothing yet measures whether a recalled memory changed behavior. This is a scope
expansion beyond the original capture→consolidate→recall→forget jobs — it turns
"forget" into "evaluate → adapt" — and it's the right one given the fleet/
self-improvement goal. Three cheap pieces close the loop:

1. **Injection log.** When the recall hook injects memories, it records *which
   slugs* it injected into `sessions/<name>.json`. This is needed for honest
   `use_count` anyway, and it's the substrate for evaluation. Pure data, no
   judgment — adopt unconditionally.
2. **Contradiction detection (not generic scoring).** At `/conclude`, the
   retrospective compares injected directives against what actually happened.
   **Crucial scoping:** evaluate only for *contradiction* (the agent did the
   opposite of an injected directive — rare, high-signal), **not** for "was it
   followed?" An injected memory that was simply *not applicable* to this task is
   the common case and carries **no** signal — auto-penalizing it would demote
   good memories for being irrelevant once. So: detect contradictions, surface
   them for review; never auto-demote on absence. (This is where I disagree with
   a naive "failure count per ignored memory" — it would punish the wrong thing.)
3. **Directive → context evolution.** Bare directives age into *why-backed
   context*: "Never use Tailwind" → "We use vanilla CSS for zero deps
   (`supersedes: never-use-tailwind`)." Models follow the *why* better than the
   *what*. This isn't net-new machinery — the schema **already** mandates **Why:**
   / **How to apply:** lines on `feedback` memories (§1.3); the consolidator's job
   is to *enforce* that convention, upgrading terse directives into reasons during
   the reflection pass.

These run **offline and review-gated**, same as consolidation — the loop proposes
revisions; I approve them. No automatic mutation of memory based on a noisy
transcript judgment.

### 3.8 Hardening (from an adversarial design debate)

A cross-model debate (claude vs codex, 3 rounds) stress-tested the shipped system
and produced a maximal "v4". Most of v4 is open-source-maturity work deferred as
premature for a single local store (warm-resident daemon, counterfactual-replay
eval harness, scope fingerprints, full contract schema, on-hot-path embeddings,
migration framework). The changes that *were* adopted — cheap, high-leverage,
ethos-fitting — supersede the relevant v1 details above:

- **Admission control (supersedes "inject top-K").** A query hit is injected only
  if it covers **≥2 distinct query tokens OR matches a trigger exactly** — weak
  single-common-word body matches are dropped ("inject nothing rather than
  noise"). A **hard per-event char ceiling** (`MEM_EVENT_BUDGET`, default 1600)
  caps the whole block; the always-on core is exempt but counts toward it.
- **`use_count` removed from ranking.** It rewarded *exposure*, not usefulness —
  a junk-amplifying loop (every injection bumped it, raising its own future rank).
  Ranking is now bm25 + scope bias + recency tie-break only. The injection log +
  `/conclude` carry the real signal.
- **Word-boundary tool matching (supersedes substring).** Action recall matches a
  trigger against command *tokens*, so `ship` no longer fires on `relationship`.
- **Guardrail rendering.** A `confidence: low` memory renders under "**Verify
  before acting**" as a question-shaped guardrail, not an asserted card.
- **Negative-storage admission.** Capture takes `expected_use` (the failure a
  memory prevents); `mem-lint` warns when it's missing. Trivia that can't justify
  itself stays out of the corpus.

The debate's headline lesson, recorded here: **silence is the cheapest correct
default** — inject less, and only when it clears a bar. What was *not* adopted is
as important as what was; see the deferred list above.

---

## 4. Scoping model (global / project / fleet)

Three scopes must coexist. Design them as **separate directories with one
precedence rule**, mirroring how the fleet harness already separates per-session
JSON from shared `tasks/` and `index.json`.

### 4.1 Namespaces (directories)

```
~/.claude/memory/
  global/        scope=global   — user + feedback, apply everywhere
  projects/<id>/ scope=project  — constraints/goals for one repo
  fleet/
    shared/      scope=fleet    — consolidated, readable by all sessions
    inbox/       append-only    — per-session contributions, pre-consolidation
```

(Today's `projects/-Users-kevinzhu/memory/` becomes `global/` — it's really
user-global, not project-scoped. That rename *is* the migration's first step.)

### 4.2 Precedence / override
On conflict, **more specific wins for application, but all are visible**:
`project > fleet > global`. A project-scoped feedback overrides a global one for
that repo; the global one still applies everywhere else. Precedence is resolved
at **recall time** by the ranking layer (specific scope gets a rank boost and,
on a true slug/topic conflict, shadows the broader one), and is *logged in the
injected block* so the model can see what was overridden and why. Never delete
across scopes to resolve a conflict.

### 4.3 Shared vs private
- **Global**: private to me, all sessions read it. Rarely written mid-task.
- **Project**: tied to a repo, read by any session in that repo.
- **Fleet/shared**: the cross-session common ground (e.g. "we decided X about
  the harness"). Read by all; **written only by the consolidator** (below).
- **Fleet/inbox**: write-heavy, append-only, per-session.

### 4.4 Concurrent contribution without clobbering (the crux)
This is the multi-agent problem, and the fleet already has the answer: the
**mailbox/taskboard pattern**. Apply it directly:

- A background session never edits `fleet/shared/` directly. It **appends** a
  candidate memory as its own uniquely-named file in `fleet/inbox/`
  (`<session-name>-<seq>.md`) — append-only, per-author filename, so two
  sessions *cannot* collide. Same discipline as `fleet-send` writing to a
  mailbox and the per-session `sessions/<name>.json`.
- A single **consolidator** (a periodic job, or the next `/conclude`) drains the
  inbox: dedups against `shared/`, resolves conflicts via `supersedes`, merges,
  and writes the result into `fleet/shared/` — the *one writer* to shared state.
- Writes use the harness's existing safety idioms: write to `tmp.$$` then atomic
  `mv`, and a `.lock` for the consolidator (the taskboard already uses
  `tasks/.lock`). The fleet hook's **nested-session guard** (ignore foreign
  session ids) is the same class of safeguard we need so a sub-agent doesn't
  write memory as its parent.

Net: many writers, append-only, single reconciler. No distributed locking on the
shared store, no lost updates, fully inspectable.

---

## 5. Trade-off matrix

Ratings: ●●● strong · ●● ok · ● weak. Read **down the columns** to compare.

| Architecture | Recall quality | Low write friction | Local-first / git | Scale 10s→1000s | Fleet-shareable | Impl cost (●●●=cheap) | Observability |
|---|---|---|---|---|---|---|---|
| (a) Flat markdown + index | ● | ●●● | ●●● | ● | ● | ●●● | ●●● |
| (b) SQLite (as truth) | ●●● | ●● | ● | ●●● | ●● | ●● | ● |
| (c) Vector store | ●●● | ●● | ● | ●●● | ●● | ● | ● |
| (d) Knowledge graph | ●● | ● | ●● | ●● | ●● | ● | ● |
| (e) MCP memory server | ●● | ●● | ● | ●●● | ●● | ●● | ● |
| **(f) Hybrid (md + derived index)** | **●●●** | **●●●** | **●●●** | **●●●** | **●●●** | **●●** | **●●●** |

Why hybrid sweeps: it inherits markdown's local-first/observability/low-friction
columns (the files are unchanged) and borrows SQLite's recall/scale columns (the
derived index), while the index being *disposable* keeps the git/observability
properties that pure-SQLite loses. Its only non-top mark is impl cost — it's more
than zero — and that's the price of fixing the two things the baseline can't.

---

## 6. Recommendation

### 6.1 The pick: **markdown source-of-truth + disposable SQLite-FTS index + hook-driven typed/keyword recall + tri-scope dirs with an inbox/consolidator**

This is architecture (f), specialized to my setup.

### 6.2 Structural sketch (in prose)

- **Storage.** Memories stay as one-fact markdown files with the current
  frontmatter, plus a few lifecycle fields (`status`, `supersedes`, `expires`).
  Three scope roots under `~/.claude/memory/`: `global/`, `projects/<id>/`,
  `fleet/{shared,inbox}/`. This is the canonical, git-tracked, grep-able truth.
- **Derived index.** A `memory.db` (SQLite, FTS5) sits beside the files,
  rebuildable from them at any time. It holds searchable text + metadata +
  parsed wikilink edges + a **live `use_count`** that the consolidator flushes
  back to frontmatter in coarse buckets (§3.5). It is in `.gitignore`; it owns no
  durable state — recency comes from git/mtime, so a rebuild loses nothing that
  matters. Never the source of anything.
- **Build.** A small `memory-index` script rebuilds (or incrementally updates on
  a Stop/PostToolUse hook). If the DB is absent/stale, recall falls back to
  loading the curated `MEMORY.md`. Nothing breaks if the index disappears.
- **Recall (split by hook).** `SessionStart` injects only the small typed core
  (global user/feedback) — there's no task text yet. `UserPromptSubmit` does the
  task-ranked work: FTS-rank the rest against the prompt, scope-filtered with
  precedence boost; expand one wikilink hop; inject top-K *bodies* into the
  `<system-reminder>` block (the existing channel), with a one-line note when
  something was scope-overridden. The hook also **logs the injected slugs** into
  `sessions/<name>.json` and bumps `use_count` (§3.7).
- **Capture (two tracks, §3.3).** Explicit "remember X" directives auto-commit
  (still dedup-on-write). Inferred learnings from a Stop/`/conclude` hook draft
  into `inbox/` for review — never auto-commit. Dedup-on-write FTS-queries for
  near-duplicates and updates instead of adding on a strong hit.
- **Fleet.** Background sessions append candidates to `fleet/inbox/` under
  per-session filenames (no collisions). A consolidator (scheduled, or at
  `/conclude`) is the *single writer* to `fleet/shared/`: it dedups, resolves
  `supersedes`, merges, and clears the inbox, using `tmp+mv` and a `.lock` like
  the taskboard.
- **Consolidation / decay / effectiveness.** One offline, review-gated job
  (its own scheduled task — **not** bolted onto `fleet-watchdog`, which owns
  liveness on a different cadence): semantically clusters related memories via a
  batched LLM call (§3.5), proposes summaries that `supersede` originals, evolves
  bare directives into why-backed context (§3.7), flips expired project facts to
  `archived`, surfaces injected-then-contradicted memories for review (§3.7), and
  lets recency/use_count sink stale items. The `claude-dashboard` grows one
  element: an **inbox counter** for pending memories awaiting approval.

### 6.3 Mapping to the three scopes
Covered structurally by §4: directories = scopes, ranking layer = precedence,
inbox+consolidator = safe concurrent contribution. The key insight is that
**scope is a directory and a rank boost, not a new data model** — which is why
it composes cleanly with the rest.

### 6.4 Migration sketch (from today)
1. **Rename** `projects/-Users-kevinzhu/memory/` → `memory/global/`. (It's
   user-global, not project-scoped.) Pure `git mv`; nothing else changes yet.
2. **Add lifecycle fields** to frontmatter as optional (`status` defaults
   active). Backward-compatible; current recall still works.
3. **Ship the index + recall hook** behind a fallback to `MEMORY.md`. Validate
   that ranked injection beats whole-index load on a few real tasks.
4. **Add dedup-on-write** (FTS near-match check). This alone fixes the worst
   lifecycle gap.
5. **Add the injection log** (recall hook records injected slugs into
   `sessions/<name>.json`). Cheap, and it's the prerequisite for both honest
   `use_count` and the effectiveness loop.
6. **Add `fleet/{inbox,shared}` + consolidator** reusing taskboard locking. Wire
   one background session to contribute via inbox; add the dashboard inbox
   counter.
7. **Add the offline consolidation / decay / effectiveness job** last (its own
   schedule), once there's enough volume to matter: semantic clustering,
   directive→context evolution, contradiction surfacing.

Each step is independently shippable and reversible. Nothing requires touching
real memory data destructively, and every step keeps the files as truth.

### 6.5 What I would explicitly NOT do, and why
- **No vector DB as primary store.** My memories are short and keyword-dense
  (slugs, paths, flags); BM25 beats embeddings here, with zero deps. Revisit
  only at 1000s of fuzzy NL memories, and then as a *second* ranker.
- **No knowledge-graph triple store.** Extraction is lossy and high-ceremony;
  `[[wikilinks]]` already capture the realistic relationship value.
- **No long-running MCP memory server as storage owner.** It makes recall
  model-initiated (worse than passive injection), adds a process to babysit, and
  hides storage behind an abstraction I can't grep. A stateless MCP *read* API
  over the index is a maybe-later, not a now.
- **No SQLite as source of truth.** A blob I can't diff or hand-edit forfeits the
  trust the plain-text system earns. SQLite earns its keep only as the
  *disposable* index.
- **No auto-committed *inferred* memories.** Precision matters more than recall
  for a personal store; auto-capturing transcript-inferred memories without a
  review gate fills memory with noise. (Explicit "remember X" directives *do*
  auto-commit — they're high-precision; §3.3.)
- **No separate persistent `stats.db` for decay metadata.** It would reintroduce
  a non-grep-able binary as durable state — the exact thing this design avoids.
  Recency comes from git/mtime; use_count is debounced back into frontmatter
  (§3.5).
- **No automatic demotion of "ignored" memories.** A memory injected but not
  applicable to a task is the common, no-signal case; only *contradiction* is
  evaluated, and only as a review signal, never an automatic mutation (§3.7).

---

## 7. Open questions, risks, assumptions

### Assumptions
- Memory stays personal-scale and keyword-dense (10s→low 100s near-term, maybe
  1000s eventually). If it became huge and natural-language, the vector calculus
  changes.
- Hooks can run a recall script and inject its stdout into context at
  session/prompt time (the current system already does exactly this).
- `sqlite3` is acceptable as a "simple tool" (it ships with macOS, is a single
  binary, no server). If even that's too much, the FTS layer can degrade to a
  `jq`/`grep` ranked scan — slower, same shape.
- I'm willing to maintain a review gate for capture/consolidation. If not, the
  system should stay model-initiated only and skip auto-drafting.

### Risks
- **Index/file drift.** Mitigated by making the index derived + rebuildable and
  falling back to `MEMORY.md`. Needs a cheap staleness check.
- **Consolidation eats nuance.** Summarizing many memories into one can lose
  edge cases. Mitigation: keep superseded originals (`status`, not delete) so
  consolidation is reversible/auditable.
- **Recall still depends on a relevance judgment.** FTS helps, but a memory with
  poor body wording can still be missed. Decay/use_count partially self-corrects
  (used memories rank up).
- **Fleet consolidator is a single point of contention.** It's intentionally the
  only shared-state writer; if it never runs, the inbox grows. Mitigation: run
  it at `/conclude` (already a teardown checkpoint) and on a timer.
- **Scope precedence surprises.** Silent overrides erode trust; mitigated by
  *logging* overrides in the injected block rather than hiding them.

### Open questions
1. **Rebuild cadence:** incremental-on-hook vs lazy-on-recall vs periodic? Start
   lazy + cached; measure.
2. **`use_count` semantics:** count "injected" or "demonstrably used"? The
   latter is better signal but harder to detect. Probably approximate with
   injected-and-session-succeeded.
3. **How big should the always-loaded typed core be?** There's a context-budget
   knob (full-load core vs ranked top-K) that needs a real number.
4. **Cross-project leakage:** when is a project fact actually global? Needs a
   promotion path (project → global) and a heuristic for proposing it.
5. **Does fleet-shared memory want versioning/provenance** (which session
   contributed what) beyond the inbox filename? Maybe a `contributed_by` field.
6. **Embedding fallback trigger:** what concrete scale/precision metric flips the
   "add a semantic re-ranker" decision? Define it before, not after, the pain.

---

## 8. Prior art (verified June 2026) — what to steal, what's overkill

Each system below was checked against its source this session, not recalled from
memory. The pattern: **every mature system converged on the same lifecycle moves
(dedup-on-write, non-destructive supersession, periodic consolidation, scored
recall) — and got there by spending an LLM call per write.** My design steals the
moves and skips the per-write LLM cost by leaning on FTS + explicit `supersedes`.

### Generative Agents (Park et al., 2023) — *the retrieval and reflection model*
A **memory stream** of natural-language observations, retrieved by a score that
sums three axes, each normalized, equally weighted (α=1): **recency**
(exponential decay), **importance** (an LLM-rated 1–10 salience score stored at
write time), and **relevance** (cosine similarity of embeddings to the query).
**Reflection** runs periodically: the agent synthesizes recent memories into
higher-level meta-observations and writes them *back* into the stream, where they
can be retrieved and even feed further reflections.
- **Steal:** the three-axis scored recall and the reflection→consolidation loop.
- **Adapt:** I replace **relevance=embeddings** with **relevance=FTS/BM25** (my
  facts are keyword-dense; see §3c) and **importance=LLM-rating** with the cheaper
  proxies **type + use_count** — explicitly trading a bit of ranking nuance to
  avoid an LLM call on every write. That's a known downgrade, taken on purpose.
- **Overkill:** per-memory LLM importance scoring at my scale.
([paper](https://ar5iv.labs.arxiv.org/html/2304.03442))

### MemGPT / Letta (2023) — *the tiered-context model*
An **OS virtual-memory metaphor**: **main context** (in the prompt: system
instructions + a FIFO of recent history + a writable scratchpad) vs **external
context** (out of prompt: *recall storage* for conversation, *archival storage*
for long-term facts), with the agent **paging** between them via explicit tools
(`archival_memory_insert`, `conversation_search`, `memory_replace`).
- **Steal:** the tiered split — it's exactly my "always-load a small typed core +
  retrieve the rest on demand" (§3.2). The core is main context; the index is
  archival storage; the recall hook is the pager.
- **Overkill / reject:** making paging **model-driven via tools**. MemGPT has the
  agent decide what to page in; my hook does it **passively** at session start.
  For unprompted recall, passive injection beats tool-calls the model must
  remember to make — the same reason I reject the MCP server as primary (§3e).
([paper](https://arxiv.org/pdf/2310.08560))

### mem0 (2024) — *the dedup/conflict pipeline*
A two-phase **extract → update** pipeline. Extraction pulls discrete facts; the
update phase compares each against semantically-similar existing memories and
emits one of **ADD / UPDATE / DELETE / NOOP** — an LLM decides. The graph variant
(mem0g) marks conflicting relations *invalid* rather than deleting them.
- **Steal:** ADD/UPDATE/DELETE/NOOP is precisely my dedup-on-write + `supersedes`
  (§3.4) — validation that the move is right.
- **Cautionary data point:** mem0's own tracker has an open issue that the
  ADD-path doesn't reliably catch semantically-similar duplicates
  ([issue #4896](https://github.com/mem0ai/mem0/issues/4896)) — i.e. *even with an
  LLM in the loop, semantic dedup is hard*. My FTS-based near-match check will be
  weaker on paraphrases, so the **review gate stays non-negotiable**.
([paper](https://arxiv.org/html/2504.19413v1))

### Zep / Graphiti (2025) — *the temporal model, mostly aspirational for me*
A **bi-temporal knowledge graph**: every edge carries both when a fact was *true*
(`t_valid`/`t_invalid`) and when the system *learned/invalidated* it
(`t_created`/`t_expired`), enabling automatic fact invalidation with full audit
and episode-level provenance. Reports beating MemGPT on the DMR benchmark
(94.8% vs 93.4%).
- **Steal (lightly):** non-destructive invalidation = my `status: superseded`
  (keep the old, exclude from recall). Zep formalizes what I do with one flag.
- **Overkill:** the **full bi-temporal graph**. I need *one* time axis
  (`updated`/"when I learned it"); reasoning about when a fact *was* true in the
  world is a problem personal dev-memory basically never has. The graph
  substrate's extraction cost is the §3d objection.
([paper](https://arxiv.org/abs/2501.13956))

### MCP reference memory server — *the interface, not the store*
Confirmed this session: a local-JSON **knowledge graph** of **entities** (named,
typed, with a list of observations), **relations** (directed, active-voice), and
**observations** (atomic facts attached to an entity). Capture/recall happen via
model-called tools.
- **Steal:** the atomic-observation discipline (one fact per unit) — which my
  one-fact-per-file convention already follows.
- **Reject as primary:** it's a model-initiated, graph-shaped store behind a tool
  interface — three things §2d and §3e argue against. Fine *later* as a thin
  stateless read API over my index; not the owner of state.
([source](https://github.com/modelcontextprotocol/servers/tree/main/src/memory))

### Net
The convergent lessons — scored recall, dedup-on-write, supersede-don't-delete,
periodic consolidation — are real and worth adopting. The convergent *mechanism*
(an LLM call per memory write, plus embeddings) is what I'm deliberately not
buying at personal scale: FTS + `supersedes` + a review-gated offline
consolidation pass get most of the value at a fraction of the cost and keep
everything plain-text. The one place I'm knowingly weaker than the SOTA is
**semantic dedup of paraphrased facts** — mitigated by the review gate, and the
designated upgrade path (§3c) if it bites.
