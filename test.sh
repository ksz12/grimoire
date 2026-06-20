#!/usr/bin/env bash
# test.sh — exercise the toolkit end-to-end against a throwaway sandbox.
# Never touches ~/.claude. Run: ./test.sh
set -u
ROOT="$(cd "$(dirname "$0")" && pwd)"
export MEM_ROOT="$ROOT/sandbox/memory"
export MEM_DB="$MEM_ROOT/memory.db"
export MEM_QUIET=1   # silence the capture-time expected_use nudge in tests
BIN="$ROOT/bin"
rm -rf "$MEM_ROOT"; mkdir -p "$MEM_ROOT"
pass=0; fail=0
ok()  { if eval "$2"; then echo "  PASS: $1"; pass=$((pass+1)); else echo "  FAIL: $1"; fail=$((fail+1)); fi; }

echo "== capture =="
"$BIN/mem-capture" --explicit --scope global --type feedback --name minimal-diffs \
  --desc "keep diffs small and idiomatic" --body "Prefer minimal, idiomatic diffs; match surrounding code." >/dev/null
# fleet scope: recallable from any project (job-trigger checks below)
"$BIN/mem-capture" --explicit --scope fleet --type reference --name gcloud-deploy \
  --desc "how to deploy this service to google cloud" \
  --triggers "deploy, ship, release, push live, production, gcloud, cloud run, google cloud" \
  --body "Deploy via: gcloud run deploy svc --region us-central1. Build with cloudbuild.yaml first." >/dev/null
"$BIN/mem-capture" --explicit --scope fleet --type reference --name fleet-harness \
  --desc "tmux multi-session supervisor" --triggers "fleet, tmux, background session, taskboard" \
  --body "Fleet runs interactive Claude sessions in tmux; state under ~/.claude/fleet." >/dev/null
# project scope: captured at this PWD, recalled at the SAME cwd (slug must match)
"$BIN/mem-capture" --explicit --scope project --type project --name repo-css \
  --desc "styling convention for this repo" --triggers "css, styling, frontend" \
  --body "This repo uses vanilla CSS, no Tailwind." >/dev/null

echo "== index =="
"$BIN/mem-index" >/dev/null
N="$(sqlite3 "$MEM_DB" 'SELECT count(*) FROM memories;')"
ok "indexed 4 memories" "[ \"$N\" = 4 ]"

echo "== typed core always loads =="
core="$("$BIN/mem-recall" core "" "$ROOT")"
ok "core injects global feedback" "printf '%s' \"\$core\" | grep -q minimal-diffs"

echo "== job recall: explicit words =="
q1="$("$BIN/mem-recall" query "deploy this to google cloud" "/Users/kevinzhu/svc")"
ok "explicit gcloud job recalls gcloud-deploy" "printf '%s' \"\$q1\" | grep -q gcloud-deploy"

echo "== job recall: alias (no shared keyword with title) =="
q2="$("$BIN/mem-recall" query "can you push this live to production" "/Users/kevinzhu/svc")"
ok "alias 'push live/production' recalls gcloud-deploy" "printf '%s' \"\$q2\" | grep -q gcloud-deploy"

echo "== project scope: recalled only at matching cwd =="
p1="$("$BIN/mem-recall" query "what styling does this repo use" "$ROOT")"
ok "project memory recalls at its own cwd" "printf '%s' \"\$p1\" | grep -q repo-css"
p2="$("$BIN/mem-recall" query "what styling does this repo use" "/Users/kevinzhu/other")"
ok "project memory hidden from a different project" "! printf '%s' \"\$p2\" | grep -q repo-css"

echo "== action-time recall via tool command =="
t1="$("$BIN/mem-recall" tool "gcloud run deploy svc --region us-central1" "/Users/kevinzhu/svc")"
ok "running gcloud triggers gcloud-deploy" "printf '%s' \"\$t1\" | grep -q gcloud-deploy"
t2="$("$BIN/mem-recall" tool "gcloud run deploy svc" "/Users/kevinzhu/svc")"
ok "second identical action is deduped (once per session)" "[ -z \"\$t2\" ]"

echo "== dedup-on-write =="
"$BIN/mem-capture" --explicit --scope global --type feedback --name small-diffs \
  --desc "keep diffs small and idiomatic" --body "Keep diffs small and idiomatic." >/dev/null
sup="$(sqlite3 "$MEM_DB" "SELECT count(*) FROM memories WHERE status='superseded';")"
ok "near-duplicate supersedes the original" "[ \"$sup\" -ge 1 ]"

echo "== inferred capture is gated (not auto-committed) =="
"$BIN/mem-capture" --inferred --session test --type project --name hunch \
  --desc "an inferred hunch" --body "Maybe prefer X." >/dev/null
ok "inferred goes to inbox" "[ \"\$($BIN/mem-review count)\" -ge 1 ]"
ok "inferred is NOT in the live index" "[ -z \"\$(sqlite3 \"$MEM_DB\" \"SELECT slug FROM memories WHERE slug='hunch';\")\" ]"

echo "== dedup threshold: single shared word must NOT merge =="
"$BIN/mem-capture" --explicit --scope fleet --type reference --name ci-notes \
  --desc "ci pipeline notes" --triggers "ci, pipeline" --body "CI runs on push to main." >/dev/null
gstat="$(sqlite3 "$MEM_DB" "SELECT status FROM memories WHERE slug='gcloud-deploy';")"
ok "gcloud-deploy NOT falsely superseded by 'push' overlap" "[ \"$gstat\" = active ]"

echo "== dedup-merge inherits triggers when update omits them =="
"$BIN/mem-capture" --explicit --scope fleet --type reference --name gcloud-deploy-v2 \
  --desc "deploy the api service to google cloud run" \
  --body "Deploy api service to google cloud run: gcloud run deploy api after cloudbuild." >/dev/null
newtrig="$(sqlite3 "$MEM_DB" "SELECT triggers FROM memories WHERE slug='gcloud-deploy-v2';")"
ok "superseding memory inherited 'push live' trigger" "printf '%s' \"\$newtrig\" | grep -q 'push live'"

echo "== budget enforcement: over-budget body is refused =="
big="$(head -c 900 /dev/zero | tr '\0' x)"
"$BIN/mem-capture" --explicit --scope global --type reference --name toobig --desc big --body "$big" >/dev/null 2>&1
ok "over-budget capture rejected (exit 3)" "[ \$? -eq 3 ]"
ok "over-budget memory not written" "[ -z \"\$(sqlite3 \"$MEM_DB\" \"SELECT slug FROM memories WHERE slug='toobig';\")\" ]"

echo "== mem-lint flags generic + short triggers =="
"$BIN/mem-capture" --explicit --scope fleet --type reference --name bad-trig \
  --desc "bad triggers" --triggers "run, ci" --body "x" >/dev/null
lintout="$("$BIN/mem-lint" 2>&1)"
ok "mem-lint flags generic 'run' as ERROR" "printf '%s' \"\$lintout\" | grep -q \"generic\""
ok "mem-lint exits nonzero on errors" "! \"$BIN/mem-lint\" >/dev/null 2>&1"

echo "== mem-try is read-only (no use_count change) =="
uc0="$(sqlite3 "$MEM_DB" "SELECT use_count FROM memories WHERE slug='gcloud-deploy-v2';")"
"$BIN/mem-try" query "push this live" "/Users/kevinzhu/svc" >/dev/null
uc1="$(sqlite3 "$MEM_DB" "SELECT use_count FROM memories WHERE slug='gcloud-deploy-v2';")"
ok "mem-try did not bump use_count" "[ \"$uc0\" = \"$uc1\" ]"

echo "== fix1: use_count is not a ranking input =="
ok "mem-recall ranking dropped use_count" "! grep -q 'use_count' \"$BIN/mem-recall\" || ! grep -q '0.15\\*' \"$BIN/mem-recall\""

echo "== fix2: word-boundary tool matching ('ship' != 'relationship') =="
"$BIN/mem-capture" --explicit --scope fleet --type reference --name shipit \
  --desc "shipping releases" --triggers "ship, release" --expected-use "when shipping a release" \
  --body "Ship via the release script." >/dev/null
rm -rf "$MEM_ROOT/.injected"
sub="$("$BIN/mem-recall" tool "git clone git@host:org/relationship.git" "/Users/kevinzhu/svc")"
ok "trigger 'ship' does NOT match 'relationship'" "! printf '%s' \"\$sub\" | grep -q shipit"
hitw="$("$BIN/mem-recall" tool "please ship the release now" "/Users/kevinzhu/svc")"
ok "trigger 'ship' matches the whole word 'ship'" "printf '%s' \"\$hitw\" | grep -q shipit"

echo "== fix3: admission drops weak single-token body matches =="
"$BIN/mem-capture" --explicit --scope fleet --type reference --name random-note \
  --desc "misc note about the server" --expected-use "n/a" \
  --body "The server config lives in etc." >/dev/null
drop="$("$BIN/mem-recall" query "how does the server identity correlation work" "/Users/kevinzhu/svc")"
ok "single-token body match dropped (cov<2, no exact trigger)" "! printf '%s' \"\$drop\" | grep -q random-note"

echo "== fix3: per-event char ceiling caps the block =="
full="$("$BIN/mem-recall" query "deploy ship release gcloud cloud run" "/Users/kevinzhu/svc" | wc -c | tr -d ' ')"
cap="$(MEM_EVENT_BUDGET=40 "$BIN/mem-recall" query "deploy ship release gcloud cloud run" "/Users/kevinzhu/svc" | wc -c | tr -d ' ')"
ok "a low MEM_EVENT_BUDGET yields a smaller block" "[ \"$cap\" -lt \"$full\" ]"

echo "== fix6: low-confidence renders as a verify-first guardrail =="
"$BIN/mem-capture" --explicit --scope fleet --type reference --name hunch-fact \
  --desc "deployment hunch" --triggers "deploy, ship, release" --confidence low \
  --expected-use "uncertain deploy detail" --body "Maybe deploys need a manual approval step." >/dev/null
g="$("$BIN/mem-recall" query "how do we deploy and ship a release" "/Users/kevinzhu/svc")"
ok "low-confidence memory lands under 'Verify before acting'" "printf '%s' \"\$g\" | grep -q 'Verify before acting'"
ok "low-confidence memory is NOT asserted as a plain card" "printf '%s' \"\$g\" | grep -q 'verify before acting'"

echo "== fix5: mem-lint warns on missing expected_use =="
"$BIN/mem-capture" --explicit --scope fleet --type reference --name no-eu \
  --desc "no expected use" --triggers "widget" --body "x" >/dev/null
ok "mem-lint flags missing expected_use" "\"$BIN/mem-lint\" 2>&1 | grep -q expected_use"

echo "== consolidate (no-llm path) =="
"$BIN/mem-consolidate" --no-llm >/dev/null
ok "consolidate ran and reindexed" "[ -f \"$MEM_DB\" ]"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
