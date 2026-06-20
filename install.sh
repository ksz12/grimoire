#!/usr/bin/env bash
# install.sh — take the structured-memory system live in ~/.claude.
# Idempotent. Backs up before moving anything. `./install.sh --uninstall` reverts.
#
#   ./install.sh            install / re-install (safe to re-run)
#   ./install.sh --uninstall  remove hooks + schedule, restore native memory path
set -eu
REPO="$(cd "$(dirname "$0")" && pwd)"
HOME_DIR="${HOME}"
CLAUDE="$HOME_DIR/.claude"
MEM_ROOT="$CLAUDE/memory"
MEM_BIN="$MEM_ROOT/bin"
SETTINGS="$CLAUDE/settings.json"
# native Claude memory dir for the home-directory project (the migration source),
# derived from $HOME so this is portable across users.
HOME_SLUG="$(printf '%s' "$HOME_DIR" | sed 's/[^a-zA-Z0-9]/-/g')"
NATIVE_MEM="$CLAUDE/projects/$HOME_SLUG/memory"
PLIST="$HOME_DIR/Library/LaunchAgents/com.grimoire.consolidate.plist"
TS="$(date -u +%Y%m%d-%H%M%S)"
HOOK="$MEM_BIN/mem-hook.sh"

uninstall() {
  echo "== uninstall =="
  if [ -f "$SETTINGS" ]; then
    cp "$SETTINGS" "$SETTINGS.bak.$TS"
    jq '
      .hooks.SessionStart     |= ( map(select((.hooks[]?.command // "") | test("mem-hook.sh")|not)) ) |
      .hooks.UserPromptSubmit |= ( map(select((.hooks[]?.command // "") | test("mem-hook.sh")|not)) ) |
      .hooks.PostToolUse      |= ( (. // []) | map(select((.hooks[]?.command // "") | test("mem-hook.sh")|not)) )
    ' "$SETTINGS" >"$SETTINGS.tmp" && mv "$SETTINGS.tmp" "$SETTINGS"
    echo "removed mem-hook from settings.json (backup: $SETTINGS.bak.$TS)"
  fi
  if [ -f "$PLIST" ]; then
    launchctl unload -w "$PLIST" 2>/dev/null || true
    rm -f "$PLIST"; echo "removed consolidator schedule"
  fi
  # restore native memory: if we left a symlink, replace it with the real files
  if [ -L "$NATIVE_MEM" ]; then
    rm -f "$NATIVE_MEM"
    cp -R "$MEM_ROOT/global" "$NATIVE_MEM"
    echo "restored native memory dir from memory/global (files kept in both places)"
  fi
  echo "uninstalled. memory/ tree and backups left intact."
  exit 0
}
[ "${1:-}" = "--uninstall" ] && uninstall

echo "== 1. deploy scripts -> $MEM_BIN =="
mkdir -p "$MEM_BIN"
cp "$REPO"/bin/* "$MEM_BIN"/ && chmod +x "$MEM_BIN"/*
echo "   installed: $(ls "$MEM_BIN" | tr '\n' ' ')"

echo "== 2. scaffold scope tree =="
MEM_ROOT="$MEM_ROOT" "$MEM_BIN/mem-index" --quiet >/dev/null 2>&1 || true
mkdir -p "$MEM_ROOT/global" "$MEM_ROOT/projects" "$MEM_ROOT/fleet/shared" \
         "$MEM_ROOT/fleet/inbox" "$MEM_ROOT/fleet/pending"

echo "== 3. backup + migrate real memory -> memory/global =="
BACKUP="$CLAUDE/backups/memory-$TS"
if [ -d "$NATIVE_MEM" ] && [ ! -L "$NATIVE_MEM" ]; then
  mkdir -p "$BACKUP"; cp -R "$NATIVE_MEM/." "$BACKUP/"
  echo "   backed up real memory -> $BACKUP"
  # move every memory file into global/ (skip if already migrated)
  for f in "$NATIVE_MEM"/*.md; do
    [ -e "$f" ] || continue
    cp "$f" "$MEM_ROOT/global/$(basename "$f")"
  done
  rm -rf "$NATIVE_MEM"
  ln -s "$MEM_ROOT/global" "$NATIVE_MEM"
  echo "   migrated files; left symlink $NATIVE_MEM -> memory/global (native-loader baseline)"
else
  echo "   already migrated (symlink present) or no native dir; skipping"
fi

echo "== 4. build live index =="
MEM_ROOT="$MEM_ROOT" "$MEM_BIN/mem-index"

echo "== 5. wire recall hooks into settings.json (alongside fleet-hook) =="
[ -f "$SETTINGS" ] || echo '{}' >"$SETTINGS"
cp "$SETTINGS" "$SETTINGS.bak.$TS"
add_hook() { # <event> <matcher-or-empty>
  local ev="$1" matcher="$2" cmd="$HOOK $1"
  jq --arg ev "$ev" --arg cmd "$cmd" --arg m "$matcher" '
    .hooks[$ev] = ( .hooks[$ev] // [] ) |
    if any(.hooks[$ev][]?; (.hooks[]?.command // "") == $cmd) then .
    else .hooks[$ev] += [ (if $m=="" then {"hooks":[{"type":"command","command":$cmd}]}
                          else {"matcher":$m,"hooks":[{"type":"command","command":$cmd}]} end) ] end
  ' "$SETTINGS" >"$SETTINGS.tmp" && mv "$SETTINGS.tmp" "$SETTINGS"
}
add_hook SessionStart ""
add_hook UserPromptSubmit ""
add_hook PostToolUse "Bash"
echo "   hooks wired (backup: $SETTINGS.bak.$TS)"

echo "== 6. schedule weekly consolidator (launchd) =="
mkdir -p "$(dirname "$PLIST")"
cat >"$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.grimoire.consolidate</string>
  <key>ProgramArguments</key><array><string>$MEM_BIN/mem-consolidate</string></array>
  <key>EnvironmentVariables</key><dict>
    <key>PATH</key><string>$HOME_DIR/.local/bin:/usr/local/bin:/usr/bin:/bin</string>
    <key>HOME</key><string>$HOME_DIR</string>
  </dict>
  <key>StartCalendarInterval</key><dict>
    <key>Weekday</key><integer>0</integer><key>Hour</key><integer>3</integer><key>Minute</key><integer>0</integer>
  </dict>
  <key>StandardOutPath</key><string>$MEM_ROOT/consolidate.log</string>
  <key>StandardErrorPath</key><string>$MEM_ROOT/consolidate.log</string>
</dict></plist>
PLISTEOF
launchctl unload -w "$PLIST" 2>/dev/null || true
launchctl load -w "$PLIST" 2>/dev/null && echo "   scheduled: Sundays 03:00 (logs -> $MEM_ROOT/consolidate.log)" \
  || echo "   plist written; load it with: launchctl load -w $PLIST"

echo
echo "DONE. Live now. New sessions will recall via $HOOK."
echo "  review queue:  $MEM_BIN/mem-review list"
echo "  run a pass:    $MEM_BIN/mem-consolidate"
echo "  uninstall:     $REPO/install.sh --uninstall"
