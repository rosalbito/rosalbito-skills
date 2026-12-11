#!/usr/bin/env bash
# inbox.sh — what is waiting on Pedro, and what is waiting on upstream (see references/inbox.md)
#
#   inbox.sh add --kind <k> --title "<t>" [--link <url>] [--repo <owner/name>]
#                [--priority P0..P3] [--area <name>] [--source <path>] [--session <name>]
#                                          body (what Pedro must do) from stdin
#   inbox.sh watch [<id> | --title "<t>" [--repo r] [--source p]] [--then "<plan>"] <url>...
#                                          follow someone else's PR/issue instead of competing:
#                                          archived when it closes, an @mention -> inbox; with
#                                          --then, its closing raises a decide item for the plan
#   inbox.sh list [--outbox|--watch|--archive|--all] [--area <name>] [--tsv]
#                                          default: inbox (waiting on Pedro), grouped by project
#                                          (most urgent group first), by priority inside a group
#   inbox.sh posted <id> <url>...          posted upstream: move to outbox, watch the threads
#   inbox.sh close <id> <outcome>          finished: move to archive (outcome e.g. merged,
#                                          closed, answered, dropped, expired)
#   inbox.sh refresh [--dry-run]           check GitHub: archive what was merged/closed, turn
#                                          replies on our posts into inbox items, expire reads
#   inbox.sh clean [--dry-run]             tidy outbox/ only: archive duplicates, closed threads and
#                                          comments nobody answered in OUTBOX_STALE_DAYS (default 7);
#                                          keeps our open PRs and anything with an unread reply
#   inbox.sh clean --install-timer | --remove-timer
#                                          run clean weekly (macOS launchd), log in $ROSALBITO_HOME
#   inbox.sh areas                         fill in the project group (config/oss.yaml areas:) on
#                                          items without one, file inbox items in inbox/<area>/
#   inbox.sh set <id> <key> <value> | show <id> | path
#
# Folders (siblings): inbox/ waiting on Pedro · outbox/ posted, waiting on upstream ·
# watch/ others' threads we follow · archive/ finished. Only inbox/ has project subfolders. kinds: review-comment | ship-pr | decide | read. An inbox item with the
# same --link is updated in place. ROSALBITO_INBOX overrides the inbox directory.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

INBOX_DIR="${ROSALBITO_INBOX:-$HOME/Projects/obsidian-vault/oss/inbox}"
OUTBOX_DIR="$(dirname "$INBOX_DIR")/outbox"
WATCH_DIR="$(dirname "$INBOX_DIR")/watch"
ARCHIVE_DIR="$(dirname "$INBOX_DIR")/archive"
KINDS="review-comment ship-pr decide read"
READ_TTL_DAYS="${ROSALBITO_READ_TTL_DAYS:-14}"
OUTBOX_STALE_DAYS="${ROSALBITO_OUTBOX_STALE_DAYS:-7}"

cmd="${1:-list}"; shift || true
[ "$cmd" = "--help" ] && { sed -n '2,30p' "$0"; exit 0; }
[ "$cmd" = "path" ] && { echo "$INBOX_DIR"; exit 0; }

# frontmatter value verbatim: unlike yaml_scalar, keeps '#' (titles say "#8484") and unescapes \"
field() {
  sed -n "s/^$2:[[:space:]]*//p" "$1" | head -1 | sed -e 's/^"\(.*\)"$/\1/' -e 's/\\"/"/g'
}

# "<glob> <area>" lines from config/oss.yaml areas:, in file order
AREAS=$(awk '/^[^[:space:]#][^:]*:/ { on = ($0 ~ /^areas:/); next }
  on && /^[[:space:]]+[^#[:space:]]/ { k = $1; sub(/:$/, "", k); print k, $2 }' "$(config_file oss.yaml)" 2>/dev/null || true)

area_of() {  # area_of <repo>: first matching glob wins; no match or no repo is "other"
  local pat area
  while read -r pat area; do
    [ -n "$pat" ] || continue
    case "$1" in $pat) echo "$area"; return ;; esac
  done <<<"$AREAS"
  echo other
}

# the item's own area, else derived (items written before the field existed still group)
item_area() { local a; a=$(field "$1" area); echo "${a:-$(area_of "$(field "$1" repo)")}"; }

id_taken() {
  local d
  for d in "$INBOX_DIR" "$INBOX_DIR"/* "$OUTBOX_DIR" "$WATCH_DIR" "$ARCHIVE_DIR"; do [ -e "$d/$1.md" ] && return 0; done
  return 1
}

# an area is a folder name under inbox/
check_area() { case "$1" in ""|*[!a-z0-9-]*) die "area must be lowercase letters, digits and dashes: '$1'" ;; esac; }

item_file() {
  local d
  for d in "$INBOX_DIR" "$INBOX_DIR"/* "$OUTBOX_DIR" "$WATCH_DIR" "$ARCHIVE_DIR"; do [ -f "$d/$1.md" ] && { echo "$d/$1.md"; return; }; done
  die "no item '$1' in $INBOX_DIR, $OUTBOX_DIR, $WATCH_DIR or $ARCHIVE_DIR"
}

# set a frontmatter scalar in an item (same approach as state.sh)
set_key() {
  local file="$1" key="$2" value="$3" tmp="$1.tmp.$$" esc
  esc=$(printf '%s' "$value" | sed -e 's/[\/&|]/\\&/g')
  awk -v key="$key" -v val="$esc" '
    BEGIN{fm=0; done=0}
    /^---$/ {fm++; if(fm==2 && !done){print key": "val; done=1} print; next}
    fm==1 && !done && $0 ~ "^"key":" {print key": "val; done=1; next}
    {print}
  ' "$file" > "$tmp"
  mv "$tmp" "$file"
}

move_to() { mkdir -p "$2"; [ "$(dirname "$1")" = "$2" ] || mv "$1" "$2/"; }

# open items live in inbox/<area>/; anything else stays where it is
file_in_area() { case "$1" in "$INBOX_DIR"/*) move_to "$1" "$INBOX_DIR/$(item_area "$1")" ;; esac; }

close_item() {  # close_item <file> <outcome>
  set_key "$1" status "$([ "$2" = dropped ] && echo dropped || echo done)"
  set_key "$1" outcome "$2"; set_key "$1" closed "$(now_iso)"; set_key "$1" updated "$(now_iso)"
  move_to "$1" "$ARCHIVE_DIR"
}

default_priority() {
  case "$1" in review-comment|ship-pr|decide) echo P1 ;; *) echo P3 ;; esac
}

kind_rank() {  # tie-break inside a priority: someone waiting on a reply beats our own shipping
  case "$1" in review-comment) echo 1 ;; ship-pr) echo 2 ;; decide) echo 3 ;; *) echo 4 ;; esac
}

# https://github.com/o/r/pull/12#x -> "o/r 12" (issues too); nothing for other urls
thread_of() { printf '%s\n' "$1" | sed -En 's#^https://github\.com/([^/]+/[^/]+)/(pull|issues)/([0-9]+).*#\1 \3#p'; }

# urls -> deduplicated thread urls, fragments stripped (non-GitHub urls dropped)
watch_urls() {
  local u t w watch=""
  for u in "$@"; do
    t=$(thread_of "$u"); [ -n "$t" ] || continue
    w="https://github.com/${t% *}/$(case "$u" in */pull/*) echo pull ;; *) echo issues ;; esac)/${t#* }"
    case " $watch " in *" $w "*) ;; *) watch="${watch:+$watch }$w" ;; esac
  done
  echo "$watch"
}

# sessions that worked on a thread (session.sh records), as a section for a new item's body
session_context() {
  local s; s=$(bash "$(dirname "$0")/session.sh" find --brief "$1" 2>/dev/null | head -3) || true
  [ -z "$s" ] || printf '\n**Earlier sessions on this thread** (read the record before drafting; resume it for the full context):\n%s\n' "$s"
}

# replies on a thread since <since>, not by us, not by bots: time, login, url, mentions-us (tsv)
thread_replies() {  # thread_replies <owner/repo> <n> <pr|issue> <since>; needs $me
  local q='.[] | select(((.created_at // .submitted_at) // "") > "'"$4"'") | select(.user.login != "'"$me"'") | select(.user.login | endswith("[bot]") | not)
     | [(.created_at // .submitted_at), .user.login, .html_url, ((.body // "") | test("@'"$me"'\\b"; "i") | tostring)] | @tsv'
  { gh api --paginate "repos/$1/issues/$2/comments" --jq "$q" 2>/dev/null
    if [ "$3" = pr ]; then gh api --paginate "repos/$1/pulls/$2/reviews" --jq "$q" 2>/dev/null
                           gh api --paginate "repos/$1/pulls/$2/comments" --jq "$q" 2>/dev/null; fi; } | sort
}

# which of those replies are for us: all of them on our own thread, only mentions elsewhere
for_us() {  # for_us <thread author> <replies>; needs $me
  if [ "$1" = "$me" ]; then printf '%s\n' "$2"; else printf '%s\n' "$2" | awk -F'\t' '$4=="true"'; fi
}

case "$cmd" in
  add)
    kind="" title="" link="" repo="" area="" prio="" src="" session="${CLAUDE_SESSION_NAME:-}"
    while [ $# -gt 0 ]; do
      case "$1" in
        --kind) kind="$2"; shift 2 ;;
        --title) title="$2"; shift 2 ;;
        --link) link="$2"; shift 2 ;;
        --repo) repo="$2"; shift 2 ;;
        --area) area="$2"; shift 2 ;;
        --priority) prio="$2"; shift 2 ;;
        --waiting) shift 2 ;;  # accepted for old callers; the folder says who is waiting now
        --source) src="$2"; shift 2 ;;
        --session) session="$2"; shift 2 ;;
        *) die "add: unknown flag $1" ;;
      esac
    done
    [ -n "$kind" ] && [ -n "$title" ] || die "add: --kind and --title are required"
    case " $KINDS " in *" $kind "*) ;; *) die "add: kind must be one of: $KINDS" ;; esac
    prio="${prio:-$(default_priority "$kind")}"
    case "$prio" in P0|P1|P2|P3) ;; *) die "add: priority must be P0..P3" ;; esac
    [ -z "$area" ] || check_area "$area"
    body=""; [ -t 0 ] || body="$(cat)"
    mkdir -p "$INBOX_DIR"

    # same link already in the inbox -> refresh it instead of adding a duplicate
    if [ -n "$link" ]; then
      for f in "$INBOX_DIR"/*/*.md "$INBOX_DIR"/*.md; do
        [ -f "$f" ] || continue
        [ "$(field "$f" link)" = "$link" ] || continue
        set_key "$f" title "$title"; set_key "$f" priority "$prio"; set_key "$f" updated "$(now_iso)"
        [ -n "$body" ] && printf '\n## Update %s\n\n%s\n' "$(now_iso)" "$body" >> "$f"
        if [ -n "$area" ]; then set_key "$f" area "$area"; file_in_area "$f"; fi
        basename "$f" .md; exit 0
      done
    fi

    # every new item explains itself to a non-expert first (references/inbox.md §In plain words)
    printf '%s\n' "$body" | grep -q '^## In plain words' \
      || die "add: body must start with an '## In plain words' section (see references/inbox.md)"
    printf '%s\n' "$body" | grep -q '\*\*New concepts:\*\*' \
      || die "add: '## In plain words' needs a '**New concepts:**' line, 'none' if the vault covers them all (see references/inbox.md)"
    # an item names something we can do now; waiting on someone belongs in outbox/ or watch/
    printf '%s\n' "$body" | grep -iqE "\*\*What you.re deciding:\*\* *(nothing|none|no decision|no action|wait)" \
      && die "add: an inbox item needs an action, not 'nothing' or 'wait'. Passive items go in outbox/, watch/ or the vault (see references/inbox.md)"

    slug=$(printf '%s' "$title" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9]\{1,\}/-/g' -e 's/^-//' -e 's/-$//' | cut -c1-50 | sed 's/-$//')
    id="$(date -u +%Y%m%d)-$slug"; n=2
    while id_taken "$id"; do
      id="$(date -u +%Y%m%d)-$slug-$n"; n=$((n+1))
    done
    area="${area:-$(area_of "$repo")}"
    mkdir -p "$INBOX_DIR/$area"
    {
      echo "---"
      echo "kind: $kind"
      echo "status: open"
      echo "priority: $prio"
      echo "title: \"$(printf '%s' "$title" | sed 's/"/\\"/g')\""
      echo "repo: $repo"
      echo "area: $area"
      echo "link: $link"
      echo "source: $src"
      echo "session: $session"
      echo "created: $(now_iso)"
      echo "updated: $(now_iso)"
      echo "---"
      echo
      [ -n "$body" ] && echo "$body"
    } > "$INBOX_DIR/$area/$id.md"
    echo "$id"
    ;;

  list)
    dirs="$INBOX_DIR" tsv=0 label="inbox" only=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --outbox) dirs="$OUTBOX_DIR" label="outbox" ;;
        --watch) dirs="$WATCH_DIR" label="watch" ;;
        --archive) dirs="$ARCHIVE_DIR" label="archive" ;;
        --all) dirs="$INBOX_DIR $OUTBOX_DIR $WATCH_DIR $ARCHIVE_DIR" label="all" ;;
        --area) [ $# -ge 2 ] || die "list: --area needs a name"; only="$2"; label="$label/$2"; shift ;;
        --tsv) tsv=1 ;;
        *) die "list: unknown flag $1" ;;
      esac
      shift
    done
    rows=$(for d in $dirs; do for f in "$d"/*/*.md "$d"/*.md; do
      [ -f "$f" ] || continue
      ar=$(item_area "$f")
      [ -z "$only" ] || [ "$ar" = "$only" ] || continue
      k=$(yaml_scalar "$f" kind)
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$(yaml_scalar "$f" priority)" "$(kind_rank "$k")" "$(yaml_scalar "$f" created)" \
        "$(basename "$f" .md)" "$k" "$(yaml_scalar "$f" status)" "$(field "$f" activity)" "$(field "$f" title)" \
        "$(field "$f" posted)$( [ -z "$(field "$f" posted)" ] && field "$f" link)" "$ar"
    done; done | sort -t$'\t' -k1,1 -k2,2n -k3,3)
    [ -n "$rows" ] || { [ $tsv -eq 1 ] || echo "$label empty"; exit 0; }
    if [ $tsv -eq 1 ]; then
      printf '%s\n' "$rows" | cut -f1,4-10
    else
      # rows are priority-sorted, so first-seen order puts the most urgent group on top
      printf '%s\n' "$rows" | awk -F'\t' '
        { if (!($10 in n)) order[++g] = $10
          n[$10]++
          row[$10] = row[$10] sprintf("%s  %-15s %-7s %s\n      id=%s%s%s\n", $1, $5, ($6=="open"?"":$6), $8, $4, ($9!=""?"  "$9:""), ($7!=""?"\n      activity: "$7:"")) }
        END { for (i = 1; i <= g; i++) printf "%s%s (%d)\n%s", (i > 1 ? "\n" : ""), order[i], n[order[i]], row[order[i]] }'
    fi
    ;;

  posted)
    [ $# -ge 2 ] || die "usage: inbox.sh posted <id> <url>..."
    f=$(item_file "$1"); shift
    set_key "$f" status posted; set_key "$f" posted "$*"; set_key "$f" posted_at "$(now_iso)"; set_key "$f" watch "$(watch_urls "$@")"
    set_key "$f" last_seen "$(now_iso)"; set_key "$f" updated "$(now_iso)"
    move_to "$f" "$OUTBOX_DIR"
    ;;

  watch)
    title="" repo="" src="" session="${CLAUDE_SESSION_NAME:-}" f="" plan=""
    case "${1:-}" in ""|--*|http*) ;; *) f=$(item_file "$1"); shift ;; esac
    while [ $# -gt 0 ]; do
      case "$1" in
        --title) title="$2"; shift 2 ;;
        --repo) repo="$2"; shift 2 ;;
        --source) src="$2"; shift 2 ;;
        --session) session="$2"; shift 2 ;;
        --then) plan="$2"; shift 2 ;;
        --*) die "watch: unknown flag $1" ;;
        *) break ;;
      esac
    done
    watch=$(watch_urls "$@")
    [ -n "$watch" ] || die "usage: inbox.sh watch [<id> | --title <t>] <github pr/issue url>..."
    if [ -z "$f" ]; then
      [ -n "$title" ] || die "watch: --title is required for a new watch"
      body=""; [ -t 0 ] || body="$(cat)"
      mkdir -p "$WATCH_DIR"
      for g in "$WATCH_DIR"/*.md; do  # already watching that thread -> refresh the title
        [ -f "$g" ] || continue
        [ "$(field "$g" link)" = "${watch%% *}" ] || continue
        set_key "$g" title "$title"; set_key "$g" updated "$(now_iso)"; basename "$g" .md; exit 0
      done
      slug=$(printf '%s' "$title" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9]\{1,\}/-/g' -e 's/^-//' -e 's/-$//' | cut -c1-50 | sed 's/-$//')
      id="$(date -u +%Y%m%d)-$slug"; n=2
      while id_taken "$id"; do
        id="$(date -u +%Y%m%d)-$slug-$n"; n=$((n+1))
      done
      f="$WATCH_DIR/$id.md"
      {
        echo "---"
        echo "kind: watch"
        echo "status: watching"
        echo "priority: P3"
        echo "title: \"$(printf '%s' "$title" | sed 's/"/\\"/g')\""
        echo "repo: $repo"
        echo "area: $(area_of "$repo")"
        echo "link: ${watch%% *}"
        echo "source: $src"
        echo "session: $session"
        echo "created: $(now_iso)"
        echo "updated: $(now_iso)"
        echo "---"
        echo
        [ -n "$body" ] && echo "$body"
      } > "$f"
    fi
    set_key "$f" status watching; set_key "$f" watch "$watch"
    [ -z "$plan" ] || set_key "$f" then "$plan"
    set_key "$f" last_seen "$(now_iso)"; set_key "$f" updated "$(now_iso)"
    move_to "$f" "$WATCH_DIR"
    basename "$f" .md
    ;;

  close)
    [ $# -eq 2 ] || die "usage: inbox.sh close <id> <outcome>"
    close_item "$(item_file "$1")" "$2"
    ;;

  refresh)
    dry=0; [ "${1:-}" = "--dry-run" ] && dry=1
    me="${ROSALBITO_GH_LOGIN:-$(gh api user --jq .login)}"
    now="$(now_iso)"; ttl=$((READ_TTL_DAYS * 86400)); now_s=$(iso_to_epoch "$now")
    say() { echo "$*"; }

    # inbox: expire old reads; drop items whose thread upstream is already closed
    for f in "$INBOX_DIR"/*/*.md "$INBOX_DIR"/*.md; do
      [ -f "$f" ] || continue
      id=$(basename "$f" .md); k=$(yaml_scalar "$f" kind)
      c_s=$(iso_to_epoch "$(yaml_scalar "$f" created)" || echo "$now_s")
      if [ "$k" = read ] && [ $((now_s - c_s)) -gt $ttl ]; then
        say "expire  $id (read, older than ${READ_TTL_DAYS}d)"; [ $dry -eq 1 ] || close_item "$f" expired; continue
      fi
      t=$(thread_of "$(field "$f" link)"); [ -n "$t" ] || continue
      st=$(gh api "repos/${t% *}/issues/${t#* }" --jq '.state + " " + (.pull_request.merged_at // "")' 2>/dev/null) || continue
      case "$st" in closed*)
        o=$([ -n "${st#closed }" ] && echo upstream-merged || echo upstream-closed)
        say "close   $id ($o before we posted)"; [ $dry -eq 1 ] || close_item "$f" "$o" ;;
      esac
    done

    # outbox and watch: archive when the first watched thread closes; replies to us -> inbox
    for f in "$OUTBOX_DIR"/*.md "$WATCH_DIR"/*.md; do
      [ -f "$f" ] || continue
      id=$(basename "$f" .md); since=$(yaml_scalar "$f" last_seen); title=$(field "$f" title)
      where=$([ "$(dirname "$f")" = "$WATCH_DIR" ] && echo "a thread we watch," || echo "where we posted")
      primary=1 closed_as="" others=0
      for w in $(field "$f" watch); do
        t=$(thread_of "$w"); or="${t% *}"; n="${t#* }"
        info=$(gh api "repos/$or/issues/$n" --jq '[.state, (.pull_request.merged_at // "-"), .user.login, (if .pull_request then "pr" else "issue" end)] | @tsv' 2>/dev/null) || { primary=0; continue; }
        IFS=$'\t' read -r state merged author typ <<<"$info"
        if [ $primary -eq 1 ] && [ "$state" = closed ]; then closed_as=$([ "$merged" != "-" ] && echo merged || echo closed); fi
        new=$(thread_replies "$or" "$n" "$typ" "$since")
        if [ -n "$new" ]; then
          to_us=$(for_us "$author" "$new")
          other=$(( $(printf '%s\n' "$new" | grep -c .) - $(printf '%s' "$to_us" | grep -c . || true) ))
          others=$((others + other))
          if [ -n "$to_us" ]; then
            say "reply   $or#$n: $(printf '%s\n' "$to_us" | grep -c .) new for us -> inbox"
            [ $dry -eq 1 ] || printf '## In plain words\n- **New concepts:** not checked yet, the coordinator does that with the draft.\n- **What'"'"'s going on:** someone answered on %s#%s, %s "%s".\n- **What you'"'"'re deciding:** whether and how to reply. The coordinator reads the thread and drafts the exact reply first.\n\nNew replies since %s:\n\n%s\n%s' \
              "$or" "$n" "$where" "$title" "$since" "$(printf '%s\n' "$to_us" | awk -F'\t' '{print "- " $1 " @" $2 ": " $3}')" "$(session_context "$w")" \
              | bash "$0" add --kind review-comment --priority P1 --repo "$or" --link "$w" --source "$f" \
                  --title "Reply on $or#$n (re: $title)" >/dev/null
          fi
        fi
        primary=0
      done
      if [ $dry -eq 0 ]; then
        [ $others -gt 0 ] && set_key "$f" activity "$others new comment(s) not addressed to us since $since"
        set_key "$f" last_seen "$now"
      fi
      if [ -n "$closed_as" ]; then
        plan=$([ "$(dirname "$f")" = "$WATCH_DIR" ] && field "$f" then || true)
        if [ -n "$plan" ]; then
          w1=$(field "$f" link); t1=$(thread_of "$w1")
          say "plan    $id ($closed_as) -> inbox: $plan"
          [ $dry -eq 1 ] || printf '## In plain words\n- **New concepts:** not checked yet, the coordinator does that with the draft.\n- **What'"'"'s going on:** %s, which we were waiting on ("%s"), was %s.\n- **What you'"'"'re deciding:** whether to go ahead with what we planned for this moment: %s\n%s' \
            "${t1% *}#${t1#* }" "$title" "$closed_as" "$plan" "$(session_context "$w1")" \
            | bash "$0" add --kind decide --priority P2 --repo "${t1% *}" --link "$w1" --source "$f" \
                --title "${t1% *}#${t1#* } $closed_as: $plan" >/dev/null
        fi
        say "archive $id ($closed_as)"; [ $dry -eq 1 ] || close_item "$f" "$closed_as"
      fi
    done
    ;;

  clean)
    label="com.rosalbito.outbox-clean"; plist="$HOME/Library/LaunchAgents/$label.plist"
    svc="${ROSALBITO_HOME:?}/outbox-clean"; mark=".rosalbito-outbox-clean"; log="$ROSALBITO_HOME/outbox-clean.log"
    case "${1:-}" in
      --install-timer)
        command -v launchctl >/dev/null || die "launchd not available (macOS only)"
        [ ! -e "$svc" ] || [ -f "$svc/$mark" ] || die "$svc exists and was not created by rosalbito; leaving it alone"
        mkdir -p "$(dirname "$plist")" "$ROSALBITO_HOME"
        rm -rf "$svc" && mkdir -p "$svc" && touch "$svc/$mark"   # a copy: a branch switch in the skill repo must not break the job
        cp -R "$SKILL_DIR/scripts" "$SKILL_DIR/config" "$svc/"
        cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$svc/scripts/inbox.sh</string><string>clean</string></array>
  <key>EnvironmentVariables</key><dict>
    <key>PATH</key><string>$PATH</string>
    <key>ROSALBITO_INBOX</key><string>$INBOX_DIR</string>
    <key>ROSALBITO_HOME</key><string>$ROSALBITO_HOME</string>
  </dict>
  <key>StartCalendarInterval</key><dict><key>Weekday</key><integer>1</integer><key>Hour</key><integer>9</integer><key>Minute</key><integer>0</integer></dict>
  <key>StandardOutPath</key><string>$log</string>
  <key>StandardErrorPath</key><string>$log</string>
</dict></plist>
EOF
        launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
        launchctl bootstrap "gui/$(id -u)" "$plist" || die "launchctl bootstrap failed"
        echo "timer $label installed: Mondays 09:00 (log $log)"; exit 0 ;;
      --remove-timer)
        launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
        rm -f "$plist"
        if [ -f "$svc/$mark" ]; then rm -rf "$svc"; elif [ -e "$svc" ]; then echo "note: $svc was not created by rosalbito; left in place" >&2; fi
        echo "timer $label removed"; exit 0 ;;
    esac
    dry=0; [ "${1:-}" = "--dry-run" ] && dry=1
    me="${ROSALBITO_GH_LOGIN:-$(gh api user --jq .login)}"
    now="$(now_iso)"; now_s=$(iso_to_epoch "$now"); seen="" moved=0 kept=0
    keep() { echo "keep    $1 ($2)"; kept=$((kept+1)); }
    drop() { echo "archive $(basename "$1" .md) ($2)"; moved=$((moved+1)); [ $dry -eq 1 ] || close_item "$1" "$2"; }
    # newest first, so of two items on one thread the latest post is the one that stays
    while IFS=$'\t' read -r _ f; do
      id=$(basename "$f" .md); watch=$(field "$f" watch); since=$(yaml_scalar "$f" last_seen || true)
      [ -n "$watch" ] || { keep "$id" "no thread to check"; continue; }
      case "$seen" in *"|$watch|"*) drop "$f" superseded; continue ;; esac
      seen="$seen|$watch|"
      closed_as="" open=0 own=0 unknown=0 unread="" primary=1
      for w in $watch; do
        t=$(thread_of "$w"); or="${t% *}"; n="${t#* }"
        if ! info=$(gh api "repos/$or/issues/$n" --jq '[.state, (.pull_request.merged_at // "-"), .user.login, (if .pull_request then "pr" else "issue" end)] | @tsv' 2>/dev/null); then
          unknown=1 primary=0; continue
        fi
        IFS=$'\t' read -r state merged author typ <<<"$info"
        if [ "$state" = closed ]; then
          [ $primary -eq 0 ] || closed_as=$([ "$merged" != "-" ] && echo merged || echo closed)
        else
          open=1; [ "$author" != "$me" ] || own=1
        fi
        new=$(thread_replies "$or" "$n" "$typ" "$since") || unknown=1
        [ -z "$new" ] || unread="$unread$(for_us "$author" "$new")"
        primary=0
      done
      if [ $unknown -eq 1 ]; then keep "$id" "could not read a thread"
      elif [ -n "$unread" ]; then keep "$id" "unread reply, /rosalbito inbox picks it up"
      elif [ $open -eq 0 ]; then drop "$f" "$closed_as"
      elif [ $own -eq 1 ]; then keep "$id" "our open PR or issue"
      else
        t0=$(yaml_scalar "$f" posted_at || true); t0="${t0:-$(yaml_scalar "$f" created || true)}"
        age=$(( (now_s - $(iso_to_epoch "$t0" || echo "$now_s")) / 86400 ))
        if [ "$age" -ge "$OUTBOX_STALE_DAYS" ]; then drop "$f" quiet
        else keep "$id" "${age}d of ${OUTBOX_STALE_DAYS}d, may still get a reply"; fi
      fi
    done < <(for f in "$OUTBOX_DIR"/*.md; do [ -f "$f" ] || continue; printf '%s\t%s\n' "$(yaml_scalar "$f" created || true)" "$f"; done | sort -r)
    echo "$now outbox: $moved archived, $kept kept$([ $dry -eq 0 ] || echo ' (dry run, nothing moved)')"
    ;;

  areas)
    n=0 m=0
    for d in "$INBOX_DIR" "$OUTBOX_DIR" "$WATCH_DIR" "$ARCHIVE_DIR"; do for f in "$d"/*/*.md "$d"/*.md; do
      [ -f "$f" ] || continue
      if [ -z "$(field "$f" area)" ]; then set_key "$f" area "$(area_of "$(field "$f" repo)")"; n=$((n+1)); fi
      case "$f" in "$INBOX_DIR/$(item_area "$f")/"*) ;; "$INBOX_DIR"/*) file_in_area "$f"; m=$((m+1)) ;; esac
    done; done
    echo "$n item(s) updated, $m moved"
    ;;

  set)
    [ $# -eq 3 ] || die "usage: inbox.sh set <id> <key> <value>"
    [ "$2" != area ] || check_area "$3"
    f=$(item_file "$1"); set_key "$f" "$2" "$3"; set_key "$f" updated "$(now_iso)"
    [ "$2" != area ] || file_in_area "$f"
    ;;

  show)
    [ $# -eq 1 ] || die "usage: inbox.sh show <id>"
    cat "$(item_file "$1")"
    ;;

  *) die "unknown command '$cmd' (see --help)" ;;
esac
