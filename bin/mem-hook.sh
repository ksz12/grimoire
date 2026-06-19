#!/usr/bin/env bash
# mem-hook.sh <Event> — recall-injection hook. Reads hook JSON on stdin.
# Wired into settings.json ALONGSIDE fleet-hook.sh (both run; outputs compose).
# MUST exit 0 and be fast. stdout on SessionStart/UserPromptSubmit is injected
# into the model's context; on every other event we print nothing.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
EVENT="${1:-}"
input="$(cat 2>/dev/null)"; [ -z "$input" ] && input='{}'
cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
[ -z "$cwd" ] && cwd="$PWD"

case "$EVENT" in
  SessionStart)
    "$DIR/mem-recall" core "" "$cwd" 2>/dev/null
    ;;
  UserPromptSubmit)
    prompt="$(printf '%s' "$input" | jq -r '.prompt // empty' 2>/dev/null)"
    "$DIR/mem-recall" query "$prompt" "$cwd" 2>/dev/null
    ;;
  PostToolUse)
    # action-time recall: only Bash commands carry job signals worth matching.
    tool="$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)"
    [ "$tool" = "Bash" ] || exit 0
    cmd="$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null)"
    [ -z "$cmd" ] && exit 0
    "$DIR/mem-recall" tool "$cmd" "$cwd" 2>/dev/null
    ;;
esac
exit 0
