#!/usr/bin/env bash
# peers-hook.sh — make a session aware of its peers (references/peers.md). Never blocks: any
# failure is silent and the session goes on as if the hook were not there.
#   SessionStart: under a root in config/peers.yaml, inject the peer brief (peers.sh brief)
#   PostToolUse (Write|Edit|MultiEdit|NotebookEdit): when the edited file was also written by
#     another session in the last notice_hours, say who, once per file per session
# Registered by the plugin (hooks/hooks.json) or by `peers.sh install-hooks`. Reads the hook
# JSON on stdin.
set -uo pipefail
command -v jq >/dev/null 2>&1 || exit 0
P="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/scripts/peers.sh"
IN="$(cat)"
get() { printf '%s' "$IN" | jq -r "$1 // empty" 2>/dev/null; }
EVENT=$(get .hook_event_name); SID=$(get .session_id); CWD=$(get .cwd)
[ -n "$SID" ] || exit 0
emit() { jq -n --arg e "$EVENT" --arg c "$1" '{hookSpecificOutput: {hookEventName: $e, additionalContext: $c}}'; }

case "$EVENT" in
  SessionStart)
    root=$(cd "${CWD:-$PWD}" 2>/dev/null && bash "$P" root) || exit 0
    brief=$(cd "${CWD:-$PWD}" && bash "$P" brief --root "$root" --self "$SID" 2>/dev/null) || exit 0
    [ -n "$brief" ] || exit 0
    emit "Rosalbito peers: other Claude Code sessions worked under this folder recently.
$brief

Before acting on Pedro's first message: if it overlaps what a session above is doing, say which
one (id, title) and offer to continue there instead, to read it (peers.sh show <id>), or to ask
it directly if it is still open (ListAgents, then SendMessage). Before editing a file another
session writes, read it and keep to its owner's structure. Once this session's job is clear,
name it: peers.sh role <name>. peers.sh is $P; references/peers.md has the rest."
    ;;
  PostToolUse)
    file=$(get '.tool_input.file_path // .tool_input.notebook_path')
    [ -n "$file" ] || exit 0
    (cd "$(dirname "$file")" 2>/dev/null && bash "$P" root "$(dirname "$file")" >/dev/null) || exit 0
    HOMEDIR="${ROSALBITO_HOME:-$HOME/.rosalbito}/peers/noticed"; mark="$HOMEDIR/$SID"
    grep -qxF "$file" "$mark" 2>/dev/null && exit 0
    who=$(bash "$P" who "$file" --self "$SID" 2>/dev/null) || exit 0
    [ -n "$who" ] || exit 0
    mkdir -p "$HOMEDIR" && echo "$file" >> "$mark"
    lines=$(printf '%s\n' "$who" | awk -F'\t' '{ printf "- %s %s (%s)\n", substr($1, 1, 8), $2, $3 }')
    emit "Rosalbito peers: $file is also written by other sessions:
$lines
If one of them owns this file, keep to its structure and say what you changed; peers.sh show <id> shows what that session is doing. (Said once per file.)"
    ;;
esac
exit 0
