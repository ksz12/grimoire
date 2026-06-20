#!/usr/bin/env bash
# mem-lib.sh — shared helpers for the structured-memory toolkit.
# Sourced by every mem-* script. bash 3.2 compatible (macOS default).
# Pure files + jq + sqlite3. No standing services, no network.

MEM_ROOT="${MEM_ROOT:-$HOME/.claude/memory}"
MEM_DB="${MEM_DB:-$MEM_ROOT/memory.db}"
MEM_GLOBAL="$MEM_ROOT/global"
MEM_PROJECTS="$MEM_ROOT/projects"
MEM_FLEET="$MEM_ROOT/fleet"
MEM_SHARED="$MEM_FLEET/shared"
MEM_INBOX="$MEM_FLEET/inbox"
MEM_PENDING="$MEM_FLEET/pending"   # consolidation/inferred proposals awaiting review
MEM_LOG="$MEM_ROOT/memory.log"

# Injection budget: max chars of a memory body that recall injects. A fact whose
# body exceeds this is silently truncated (lossy) -> it should be SPLIT into
# concise linked facts instead. Single source of truth for recall, capture, lint.
MEM_BUDGET="${MEM_BUDGET:-700}"
MEM_BUDGET_HOP="${MEM_BUDGET_HOP:-300}"   # linked (one-hop) items inject less
# Hard ceiling on total chars injected per event (admission control): once a
# recall block reaches this, no further cards/guardrails/neighbors are added.
# The always-on typed core is exempt (it must be resident), but counts toward it.
MEM_EVENT_BUDGET="${MEM_EVENT_BUDGET:-1600}"

mem_init_tree() {
  mkdir -p "$MEM_GLOBAL" "$MEM_PROJECTS" "$MEM_SHARED" "$MEM_INBOX" "$MEM_PENDING" 2>/dev/null
}

mem_log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$MEM_LOG" 2>/dev/null; }

# cwd -> Claude project slug (path with non-alnum -> '-'), matching Claude Code's
# projects/<id> convention so a session's project scope is discoverable.
mem_project_slug() {
  local cwd="${1:-$PWD}"
  printf '%s' "$cwd" | sed 's/[^a-zA-Z0-9]/-/g'
}

mem_project_dir() { printf '%s/%s' "$MEM_PROJECTS" "$(mem_project_slug "$1")"; }

# --- frontmatter parsing -------------------------------------------------
# Memory files: YAML-ish frontmatter between the first two '---' lines, then body.
# We parse the regular subset we emit; tolerant of the existing nested
# `metadata:\n  type: ...` form and flat top-level lifecycle keys.

# mem_field <file> <key>  -> value (first match inside frontmatter), or empty.
mem_field() {
  awk -v key="$2" '
    NR==1 && $0=="---" { infm=1; next }
    infm && $0=="---" { exit }
    infm {
      line=$0
      sub(/^[[:space:]]+/, "", line)
      if (line ~ "^" key ":") {
        sub("^" key ":[[:space:]]*", "", line)
        gsub(/^"|"$/, "", line)
        print line
        exit
      }
    }
  ' "$1"
}

# mem_body <file> -> everything after the closing frontmatter '---'
mem_body() {
  awk '
    NR==1 && $0=="---" { infm=1; next }
    infm && $0=="---" { infm=0; body=1; next }
    body { print }
  ' "$1"
}

# Wikilinks [[slug]] in the body -> one slug per line.
mem_links() {
  grep -oE '\[\[[a-z0-9-]+\]\]' "$1" 2>/dev/null | sed 's/\[\[//; s/\]\]//' | sort -u
}

# Atomic write: mem_atomic_write <dest> < content-on-stdin
mem_atomic_write() {
  local dest="$1" tmp
  tmp="$dest.tmp.$$"
  cat >"$tmp" && mv -f "$tmp" "$dest"
}

# Slugify arbitrary text -> kebab-case ascii slug.
mem_slugify() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' \
    | sed 's/[^a-z0-9]\{1,\}/-/g; s/^-//; s/-$//' | cut -c1-60
}

# Significant tokens from free text: alnum, lowercased, >=3 chars, stopwords
# dropped, deduped. One per line. Shared basis for FTS queries and dedup overlap.
mem_tokens() {
  printf '%s' "$1" \
  | tr '[:upper:]' '[:lower:]' \
  | tr -c 'a-z0-9' '\n' \
  | awk 'length>=3 && $0 !~ /^(the|and|for|that|this|with|from|have|will|your|you|are|but|not|was|were|out|its|our|can|how|why|what|when|who|use|using|need|want|just|like|about|into|than|then|them|they|been|some|more|most|only|also|here|there)$/ { print }' \
  | sort -u
}

# Build a safe FTS5 MATCH expression: significant tokens, OR-joined, each quoted,
# capped. Empty -> empty (caller skips MATCH and falls back to typed core only).
mem_fts_query() {
  mem_tokens "$1" | head -24 \
  | awk '{printf (NR>1?" OR ":"") "\"%s\"", $0}'
}

# Overlap ratio between a candidate text and an existing memory's text, as a
# fraction of the candidate's tokens that also appear in the existing one.
# Prints "<shared> <cand_total>". Used to gate dedup-on-write so a single shared
# common word (e.g. "push") does NOT count as a duplicate.
mem_overlap() { # <candidate-text> <existing-text>
  local cand exist
  cand="$(mem_tokens "$1")"
  exist=" $(mem_tokens "$2" | tr '\n' ' ') "
  local total=0 shared=0 t
  while IFS= read -r t; do
    [ -z "$t" ] && continue
    total=$((total+1))
    case "$exist" in *" $t "*) shared=$((shared+1)) ;; esac
  done <<EOF
$cand
EOF
  printf '%s %s' "$shared" "$total"
}
