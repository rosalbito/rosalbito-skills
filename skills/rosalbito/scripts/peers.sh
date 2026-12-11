#!/usr/bin/env bash
# peers.sh — the other Claude Code sessions working on the same ground, read from their
# transcripts (see references/peers.md)
#
#   peers.sh list [--root <dir>] [--days N]  sessions under <root>, newest first: id, role, title,
#                                          last active, first and last prompt, files written; then
#                                          the files more than one session writes
#   peers.sh brief [--root <dir>]          the same, short: what the session-start hook injects
#   peers.sh show <id> [--n N]             a peer's last N prompts and replies, and how to resume it
#   peers.sh who <file> [--hours H]        sessions that wrote <file>, newest write first
#   peers.sh role <name> [--session <id>]  name a session's role (reviewer, notetaker, iteration...)
#   peers.sh role                          print this session's role
#   peers.sh root [<dir>]                  the workstream root <dir> is under (config/peers.yaml)
#   peers.sh install-hooks | uninstall-hooks
#                                          (un)register hooks/peers-hook.sh in ~/.claude/settings.json:
#                                          the brief at session start, a notice after editing a
#                                          file another session writes
#
# Every command takes --self <id> (default $CLAUDE_CODE_SESSION_ID): that session is left out.
# Transcripts: $CLAUDE_PROJECTS_DIR (default ~/.claude/projects), only ever read. Roles:
# $ROSALBITO_HOME/peers/roles.tsv. One summary per transcript is cached in
# $ROSALBITO_HOME/peers/cache, keyed by the transcript's size and mtime.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

PROJ="${CLAUDE_PROJECTS_DIR:-$HOME/.claude/projects}"
PDIR="$ROSALBITO_HOME/peers"; CACHE="$PDIR/cache"; ROLES="$PDIR/roles.tsv"
CONF="$(config_file peers.yaml)"
cfg() { local v; v=$(yaml_scalar "$CONF" "$1" 2>/dev/null); echo "${v:-$2}"; }
DAYS=$(cfg days 14); BRIEF_MAX=$(cfg brief_max 8); ACTIVE_MIN=$(cfg active_minutes 60)
MAX_ACTIVE=$(cfg max_active 4); NOTICE_HOURS=$(cfg notice_hours 24)
SELF="${CLAUDE_CODE_SESSION_ID:-}"

command -v jq >/dev/null || die "peers.sh needs jq"

# configured roots, ~ expanded, one per line
roots() {
  [ -f "$CONF" ] || return 0
  awk '/^[^[:space:]#][^:]*:/ { on = ($0 ~ /^roots:/); next }
       on && /^[[:space:]]*-[[:space:]]+/ { sub(/^[[:space:]]*-[[:space:]]+/, ""); sub(/[[:space:]]+#.*$/, ""); print }' "$CONF" \
    | sed -e "s#^~/#$HOME/#" -e 's#/*$##'
}

# root_of <dir>: the longest configured root that is <dir> or contains it; nothing if none
root_of() {
  local d="${1%/}" best="" r
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    case "$d/" in "$r/"*) [ ${#r} -gt ${#best} ] && best="$r" ;; esac
  done < <(roots)
  [ -n "$best" ] && echo "$best"
}

abspath() { case "$1" in /*) echo "$1" ;; *) echo "$PWD/$1" ;; esac; }
fsig() { stat -c '%s-%Y' "$1" 2>/dev/null || stat -f '%z-%m' "$1"; }

# one transcript -> one summary line (JSON). Subagent transcripts add their writes.
SUMMARY='
def text: if type == "string" then . elif type == "array"
  then ([.[]? | select(type == "object" and .type == "text") | .text] | join(" ")) else "" end;
def clean: gsub("</?pasted_content[^>]*>"; " ") | gsub("\\s+"; " ") | sub("^ "; "");
reduce (inputs | fromjson? | select(type == "object")) as $d
  ({title: null, custom: null, cwds: {}, first: null, last: null, prompts: [], writes: {}};
   ($d.isSidechain // false) as $side
   | if $d.type == "custom-title" then .custom = ($d.customTitle // .custom)
     elif $d.type == "ai-title" then .title = ($d.aiTitle // .title)
     elif $d.type == "user" or $d.type == "assistant" then
       (if $side then . else
          .first = (.first // $d.timestamp) | .last = ($d.timestamp // .last)
          | if ($d.cwd | type) == "string" then .cwds[$d.cwd] = true else . end end)
       | if $d.type == "user" then
           if $side or ($d.isMeta // false) then . else
             ($d.message.content | text | clean) as $t
             | if ($t | length) > 0 and ($t | startswith("<") | not) then .prompts += [$t[0:240]] else . end
           end
         else
           reduce ($d.message.content[]? | select(type == "object" and .type == "tool_use"
                     and ((.name // "") | IN("Write", "Edit", "MultiEdit", "NotebookEdit")))) as $u (.;
             ($u.input.file_path // $u.input.notebook_path) as $p
             | if ($p | type) == "string"
               then .writes[$p] = {n: ((.writes[$p].n // 0) + 1), last: $d.timestamp} else . end)
         end
     else . end)
| {id: $id, file: $file, title: (.custom // .title // ""), cwds: (.cwds | keys), first, last,
   nprompts: (.prompts | length),
   prompts: (if (.prompts | length) > 1 then [.prompts[0], .prompts[-1]] else .prompts end),
   writes}'

summary() {  # summary <transcript>: cached summary line
  local f="$1" id sig c
  id=$(basename "$f" .jsonl); sig=$(fsig "$f"); c="$CACHE/$id.json"
  if [ -f "$c" ] && [ "$(head -1 "$c")" = "$sig" ]; then sed -n 2p "$c"; return; fi
  mkdir -p "$CACHE"
  local s a files=("$f")
  for a in "${f%.jsonl}"/subagents/agent-*.jsonl; do [ -f "$a" ] && files+=("$a"); done
  s=$(cat "${files[@]}" \
      | grep -E '"type":"(user|assistant|ai-title|custom-title)"' \
      | jq -nRc --arg id "$id" --arg file "$f" "$SUMMARY" 2>/dev/null) || return 0
  [ -n "$s" ] || return 0
  printf '%s\n%s\n' "$sig" "$s" > "$c.tmp.$$" && mv "$c.tmp.$$" "$c"
  echo "$s"
}

# summaries of transcripts touched in the last <minutes> that mention <needle>
summaries() {  # summaries <minutes> <needle>
  local f
  find "$PROJ" -mindepth 2 -maxdepth 2 -name '*.jsonl' -mmin "-$1" 2>/dev/null | while IFS= read -r f; do
    [ -z "${SKIP_SELF:-}" ] || [ "$(basename "$f" .jsonl)" != "$SELF" ] || continue
    grep -qF -- "$2" "$f" 2>/dev/null || continue
    summary "$f"
  done
}

roles_json() {
  [ -f "$ROLES" ] || { echo '{}'; return; }
  jq -Rn '[inputs | split("\t") | select(length >= 2) | {(.[0]): .[1]}] | add // {}' < "$ROLES"
}

# shared jq: scope, ages, short paths
JQ_LIB='
def ts: (. // "1970-01-01T00:00:00Z") | sub("\\.[0-9]+Z$"; "Z") | fromdate;
def ago: (now - ts) as $s | if $s < 3600 then "\($s / 60 | floor)m ago"
  elif $s < 86400 then "\($s / 3600 | floor)h ago" else "\($s / 86400 | floor)d ago" end;
def under($r): . == $r or startswith($r + "/");
def inscope: any(.cwds[]; under($root)) or any(.writes | keys[]; under($root));
def rel: if $root != "" and startswith($root + "/") then .[($root | length) + 1:]
  elif startswith($home + "/") then "~" + .[($home | length):] else . end;
def short: rel | split("/") | if length > 3 then ".../" + (.[-2:] | join("/")) else join("/") end;
def sid: .id[0:8];
def tag($roles): if $roles[.id] then "[\($roles[.id])] " else "" end;
def who($roles): if .self then "this session" else sid + (if $roles[.id] then " [\($roles[.id])]" else "" end) end;
def active: (now - (.last | ts)) < ($active_min * 60);
'

scoped() {  # scoped <root>: in-scope summaries as a JSON array, newest first (self included, flagged)
  summaries $((DAYS * 1440)) "$1" | jq -sc --arg root "$1" --arg home "$HOME" --arg self "$SELF" \
    --argjson active_min "$ACTIVE_MIN" "$JQ_LIB"'
    [.[] | select(inscope) | .self = (.id == $self)] | sort_by(.last | ts) | reverse'
}

need_root() {  # need_root <given>: the root to use, from --root, config, git or $PWD
  if [ -n "$1" ]; then abspath "$1" | sed 's#/*$##'; return; fi
  root_of "$PWD" || repo_root
}

cmd="${1:-}"; shift || true
ARGS=(); while [ $# -gt 0 ]; do
  case "$1" in --self) SELF="$2"; shift 2 ;; *) ARGS+=("$1"); shift ;; esac
done
set -- ${ARGS[@]+"${ARGS[@]}"}

case "$cmd" in
  ""|-h|--help) sed -n '2,22p' "$0" ;;

  root)
    root_of "$(abspath "${1:-$PWD}")" || exit 1 ;;

  list|brief)
    root=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --root) root="$2"; shift 2 ;;
        --days) DAYS="$2"; shift 2 ;;
        *) die "$cmd: unknown argument $1" ;;
      esac
    done
    root=$(need_root "$root")
    all=$(scoped "$root")
    jq -r --arg root "$root" --arg home "$HOME" --argjson roles "$(roles_json)" --arg mode "$cmd" \
      --argjson max "$BRIEF_MAX" --argjson active_min "$ACTIVE_MIN" --argjson max_active "$MAX_ACTIVE" \
      --argjson days "$DAYS" "$JQ_LIB"'
      . as $all | [.[] | select(.self | not)] as $peers
      | ($all | [.[] | . as $s | .writes | keys[] | select(under($root)) | {f: ., s: $s}]
          | group_by(.f) | map(select(length > 1))) as $shared
      | ([$peers[] | select(active)] | length) as $nact
      | if ($peers | length) == 0 then empty
        elif $mode == "brief" then
          "Peer sessions under \($root | rel) (last \($days)d: \($peers | length), \($nact) active in the last \($active_min)m):",
          ($peers[:$max][] | "- \(sid) \(tag($roles))\"\(.title)\" · \(.last | ago)"
             + (if .nprompts > 0 then " · last asked: \"\(.prompts[-1][0:90])\"" else "" end)
             + (if any(.writes | keys[]; under($root)) then " · writes: "
                  + ([.writes | to_entries | map(select(.key | under($root))) | sort_by(.value.last) | reverse | .[:3][] | .key | short] | join(", ")) else "" end)),
          (if ($peers | length) > $max then "- … \(($peers | length) - $max) more: peers.sh list" else empty end),
          (if ($shared | length) > 0 then "Files more than one session writes:" else empty end),
          ($shared[] | "- \(.[0].f | rel) ← " + ([.[] | .s | who($roles)] | join(", "))),
          (if $nact > $max_active then "\($nact) sessions are active here: prefer resuming one of them to opening another." else empty end)
        else
          "Sessions under \($root) in the last \($days) days (\($peers | length), \($nact) active in the last \($active_min)m):",
          ($peers[] | "",
             "\(.id)  \(tag($roles))\(.title)",
             "  last active \(.last | ago) · started \(.first | ago) · \(.nprompts) prompts · cwd \(.cwds | map(rel) | .[:3] | join(", "))\(if (.cwds | length) > 3 then " +\((.cwds | length) - 3) more" else "" end)",
             (if .nprompts > 0 then "  first: \(.prompts[0][0:160])" else empty end),
             (if .nprompts > 1 then "  last:  \(.prompts[-1][0:160])" else empty end),
             (.writes | to_entries | sort_by(.value.last) | reverse | .[:8][]
               | "  wrote \(.value.n)x \(.key | rel)  (\(.value.last | ago))")),
          (if ($shared | length) > 0 then "", "Files more than one session writes:" else empty end),
          ($shared[] | "  \(.[0].f | rel)", (.[] | "    \(.s | who($roles))\(if .s.self then "" else " " + .s.title end)  \(.s.writes[.f].n)x, last \(.s.writes[.f].last | ago)"))
        end' <<<"$all"
    ;;

  who)
    [ $# -ge 1 ] || die "who: which file?"
    file=$(abspath "$1"); hours="$NOTICE_HOURS"; shift
    while [ $# -gt 0 ]; do case "$1" in --hours) hours="$2"; shift 2 ;; *) die "who: unknown argument $1" ;; esac; done
    SKIP_SELF=1 summaries $((hours * 60)) "$file" | jq -sr --arg f "$file" --arg self "$SELF" --argjson roles "$(roles_json)" \
      --arg root "" --arg home "$HOME" --argjson active_min "$ACTIVE_MIN" --argjson hours "$hours" "$JQ_LIB"'
      [.[] | select(.id != $self and .writes[$f] and ((now - (.writes[$f].last | ts)) < $hours * 3600))]
      | sort_by(.writes[$f].last | ts) | reverse
      | .[] | "\(.id)\t\(tag($roles))\(.title)\t\(.writes[$f].n)x, last \(.writes[$f].last | ago)"'
    ;;

  show)
    [ $# -ge 1 ] || die "show: which session id (or its first characters)?"
    pre="$1" n=6; shift
    while [ $# -gt 0 ]; do case "$1" in --n) n="$2"; shift 2 ;; *) die "show: unknown argument $1" ;; esac; done
    case "$pre" in *[!0-9a-f-]*|"") die "show: '$pre' is not a session id" ;; esac
    hits=$(find "$PROJ" -mindepth 2 -maxdepth 2 -name "$pre*.jsonl" 2>/dev/null)
    [ -n "$hits" ] || die "show: no transcript starts with $pre"
    [ "$(printf '%s\n' "$hits" | wc -l | tr -d ' ')" -eq 1 ] || die "show: $pre matches several sessions; give more characters"
    s=$(summary "$hits"); id=$(basename "$hits" .jsonl)
    role=$(roles_json | jq -r --arg id "$id" '.[$id] // empty')
    jq -r --arg role "$role" --arg home "$HOME" --arg root "" --argjson active_min "$ACTIVE_MIN" "$JQ_LIB"'
      "\(.id)  \(if $role != "" then "[\($role)] " else "" end)\(.title)",
      "last active \(.last | ago) · started \(.first | ago) · \(.nprompts) prompts",
      "resume: cd \(.cwds[0] // "~") && claude --resume \(.id)",
      (.writes | to_entries | sort_by(.value.last) | reverse | .[:10][] | "wrote \(.value.n)x \(.key | rel)  (\(.value.last | ago))")' <<<"$s"
    echo
    echo "Last $n exchanges:"
    grep -E '"type":"(user|assistant)"' "$hits" | jq -nRr --argjson n "$n" '
      def text: if type == "string" then . elif type == "array"
        then ([.[]? | select(type == "object" and .type == "text") | .text] | join(" ")) else "" end;
      [inputs | fromjson? | select(type == "object" and ((.isSidechain // false) | not) and ((.isMeta // false) | not))
       | {who: .type, t: (.message.content | text | gsub("\\s+"; " "))}
       | select((.t | length) > 0 and (.t | startswith("<") | not))] as $m
      | ([$m[] | select(.who == "user")] | length) as $u
      | [foreach $m[] as $x (0; if $x.who == "user" then . + 1 else . end; {i: ., m: $x})]
      | map(select(.i > ($u - $n))) | .[] | .m
      | if .who == "user" then "\n> \(.t[0:400])" else "  \(.t[0:700])" end'
    ;;

  role)
    sid="$SELF" name=""
    while [ $# -gt 0 ]; do
      case "$1" in --session) sid="$2"; shift 2 ;; *) name="$1"; shift ;; esac
    done
    [ -n "$sid" ] || die "role: no session id (run inside Claude Code, or pass --session <id>)"
    if [ -z "$name" ]; then
      [ -f "$ROLES" ] && awk -F'\t' -v s="$sid" '$1 == s { r = $2 } END { if (r != "") print r }' "$ROLES"
      exit 0
    fi
    case "$name" in *[!A-Za-z0-9._-]*) die "role: one word, letters, digits, . _ -" ;; esac
    mkdir -p "$PDIR"; touch "$ROLES"
    { awk -F'\t' -v s="$sid" '$1 != s' "$ROLES"; printf '%s\t%s\t%s\n' "$sid" "$name" "$(now_iso)"; } > "$ROLES.tmp.$$" \
      && mv "$ROLES.tmp.$$" "$ROLES"
    echo "${sid:0:8} is $name"
    ;;

  install-hooks|uninstall-hooks)
    SETTINGS="$HOME/.claude/settings.json"
    HOOK="$SKILL_DIR/hooks/peers-hook.sh"; HOOK_CMD="\"$HOOK\""
    mkdir -p "$(dirname "$SETTINGS")"; [ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
    jq -e 'type == "object" and ((.hooks // {}) | type) == "object"' "$SETTINGS" >/dev/null 2>&1 \
      || die "$SETTINGS is not valid JSON or has an unexpected hooks shape; untouched"
    STRIP='def mine: (if type == "object" then .command else null end) | type == "string" and contains("peers-hook.sh");
      def strip($e): if (.hooks[$e] | type) == "array" then .hooks[$e] |= map(
          if type == "object" and (.hooks | type) == "array" and any(.hooks[]; mine)
          then (.hooks |= map(select(mine | not))) | select((.hooks | length) > 0) else . end)
          | if .hooks[$e] == [] then del(.hooks[$e]) else . end else . end;
      strip("SessionStart") | strip("PostToolUse")'
    if [ "$cmd" = install-hooks ]; then
      F="$STRIP"' | .hooks.SessionStart = ((.hooks.SessionStart // []) + [{hooks: [{type: "command", command: $cmd, timeout: 20}]}])
        | .hooks.PostToolUse = ((.hooks.PostToolUse // []) + [{matcher: "Write|Edit|MultiEdit|NotebookEdit", hooks: [{type: "command", command: $cmd, timeout: 15}]}])'
    else F="$STRIP"; fi
    tmp=$(mktemp)
    jq --arg cmd "$HOOK_CMD" "$F" "$SETTINGS" > "$tmp" && jq -e 'type == "object"' "$tmp" >/dev/null 2>&1 \
      || { rm -f "$tmp"; die "jq failed; $SETTINGS untouched"; }
    if [ "$(jq -S . "$tmp")" = "$(jq -S . "$SETTINGS")" ]; then rm -f "$tmp"; echo "nothing to change in $SETTINGS"; exit 0; fi
    cp "$SETTINGS" "$SETTINGS.bak.$(date +%Y%m%d%H%M%S)" && mv "$tmp" "$SETTINGS"
    if [ "$cmd" = install-hooks ]; then echo "registered $HOOK_CMD for SessionStart and PostToolUse in $SETTINGS (backup kept next to it)"
    else echo "removed peers-hook.sh from $SETTINGS (backup kept next to it)"; fi
    echo "Restart Claude Code sessions for the change to take effect."
    ;;

  *) die "peers.sh: unknown command '$cmd' (see --help)" ;;
esac
