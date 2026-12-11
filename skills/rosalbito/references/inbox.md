# Inbox: one queue for everything waiting on Pedro

> Sessions are disposable; the inbox is not. Anything a session leaves for Pedro goes into
> the inbox before the session stops, so the terminal can be closed without losing work.

Four sibling folders of markdown files, one file per item (default under
`~/Projects/obsidian-vault/oss/`, so Obsidian shows them too):

| folder | means | how an item gets there |
|---|---|---|
| `inbox/` | an action we can take now, once Pedro says so: approve, decide, reply. Never "wait for review" | `inbox.sh add`; `refresh` when someone replies to us |
| `outbox/` | posted upstream, waiting on them | `inbox.sh posted <id> <urls>` right after posting |
| `watch/` | someone else's PR/issue we follow instead of competing with it (a gap robobun or a maintainer already has a PR for); we act only if it stalls, closes unmerged, or someone @mentions Pedro. Also threads we plan to contribute to later: `--then "<plan>"` turns its merge/close into a `decide` item for that plan | `inbox.sh watch --title <t> [--then <plan>] <urls>` (new) or `inbox.sh watch <id> <urls>` (move an item) |
| `archive/` | finished, with `outcome` (merged, closed, answered, dropped, expired, upstream-closed, superseded, quiet) | `inbox.sh close`, or `refresh` when the watched thread closes |

`inbox.sh` is the only writer; never hand-edit frontmatter from a session.

Each item carries an `area:` (its project: `emscripten`, `cf-workers`, `turborepo`, `bun`, or
`other`), set from its repo by `areas:` in `config/oss.yaml` when the item is created; `--area` or
`inbox.sh set <id> area <name>` overrides it. A new project is one line in that map. `inbox/` has
one subfolder per project, created with its first item and kept when it empties; `outbox/`,
`watch/` and `archive/` stay flat. `inbox.sh list` groups by area, `list --area <name>` shows one
project, and `oss/Inbox.base` is the same view in Obsidian (Bases, no plugin needed).

## Kinds: what Pedro has to do

| kind | Pedro's action | body must contain |
|---|---|---|
| `review-comment` | read a reviewer's comment and approve our reply | the comment quoted (author, date, link), what it asks, **the exact reply text** we would post, and what code change (if any) goes with it |
| `ship-pr` | approve opening/undrafting a PR or publishing an upstream post | branch/worktree path, **the exact PR title and body** (or post text), evidence summary (checks run, pass/fail/not-run), risks |
| `decide` | pick between options | the question, 2–4 options, the recommendation and why |
| `read` | read a finding that changes what we do next (an assumption broken, a plan to redo) — not a report or vault update; those wait on nobody and stay in the vault | 3–5 line summary, why it matters for the work, the file to open |

### In plain words (required, first thing in every body)

Pedro reviews many items in one sitting, cold. Each body starts with this section;
`inbox.sh add` refuses a new item without it. Under ~220 words, not counting
**New concepts**, jargon explained in parentheses the first time, overlaps with other items named.

```markdown
## In plain words
- **The scene:** one real example, with the actors named: who builds what with which tool, who runs the result on which machine or runtime, and what they are trying to do. Say which tool acts at build time and which at run time. A real program and command beats an abstract description.
- **New concepts:** every concept in this item that the vault doesn't explain yet, each in one or two everyday sentences: what it is, what it does, and where it sits in the scene. Write `none` if the vault covers them all.
- **What's going on:** 1–3 sentences a non-specialist follows.
- **The fix:** what the change actually does, in one or two plain sentences (not just the problem). If there's none, say so: already fixed, someone else's layer, or undecided.
- **What gets affected:** who or what breaks or benefits, how badly (crash, slow leak, wrong data, cosmetic), at what scale.
- **Why it happens:** the likely cause in one picture, the change that introduced it (PR, date) and why that change shipped, and the trade-off it made that let this slip through. Say how sure we are (confirmed, source-read, hypothesis). For a bug, also how often it hits (one reporter, every run, needs X).
- **What you're deciding:** what "ok" triggers concretely (public comment on X, new PR, teardown, nothing public). For `read`: what changes in our plan and the step that follows. "Nothing" or "wait" means it isn't an inbox item, and `add` refuses it.
- **If we do it:** what it means for the project's scope: follow-up work, commitments, maintainer relationship.
- **If we don't:** what happens; does waiting cost anything.
- **Risk:** what could go wrong by doing it.
```

**New concepts** is how Pedro meets anything he hasn't seen. Before writing it, search the vault for
each concept the item depends on: `grep -ril --exclude-dir=oss "<term>" <vault>`. A note that only
mentions the term, a patrol report that uses it, or an inbox item doesn't count: some note has to say
what the thing is and what it does. If in doubt, explain it. Whatever gets explained here also goes
into its topic note in the same step (`references/oss.md`), so the next item can write `none`.
`inbox.sh add` refuses a new item without this line.

Pedro reads the final text of every upstream post before it goes out. A `review-comment` or
`ship-pr` item without the exact text is incomplete: write the text, then add the item.
That text ends with the AI footer (`references/oss.md` §Also); an item without it is
incomplete too.

## Priority

| P | when |
|---|---|
| P0 | a maintainer or reviewer has been waiting on us > 48h; our PR has red CI or a bug a reviewer found; anything with a deadline |
| P1 | default for `review-comment`, `ship-pr`, `decide`: ready, only Pedro's OK is missing |
| P2 | needs more work before it is shippable, or nobody is blocked by it |
| P3 | default for `read`: ecosystem notes, findings, vault updates |

Inside a priority: `review-comment` → `ship-pr` → `decide` → `read`, oldest first (a human
waiting on us beats our own shipping).

**Every inbox item is an action.** Pedro's "ok" must set off something we do: a post, a push, a
choice, local work. Waiting for a review is passive, so it lives in `outbox/`. Something where the
ball is in the maintainers' court belongs in `outbox/`, not in the inbox. A finding with no next
step goes to the vault. A passive item hiding a real step gets rewritten around that step. A gap someone else already has an open PR for goes to
`watch/`: don't open a competing PR; add evidence to theirs only if it helps.

**Not inbox items: machine and housekeeping limits.** Low disk, a missing toolchain, a slow build, a
rate limit: never ask Pedro to free space or fix the environment. Do what fits (read-only research, small
builds), record what is blocked in the run's notes, and pick it up when resources allow. Low disk: run
`scripts/prune.sh --apply` first; it only deletes what rebuilds itself, so it needs no one's approval. The inbox is only for
decisions and posts that are Pedro's to make.

## Writing an item (any session)

Before a session stops, and whenever a run ends `blocked` or produces something only Pedro
can release:

```bash
bash SKILL_DIR/scripts/inbox.sh add --kind ship-pr --repo tokio-rs/tokio \
  --link https://github.com/tokio-rs/tokio/pull/8484 --source notes/patrol/8484.md \
  --title "Undraft #8484: JSPI waker fix" <<'EOF'
<body per the table above>
EOF
```

Re-adding with the same `--link` refreshes the open item instead of duplicating it, so it is
safe to run on every stop. Absolute paths in `--source` and the body: the reader is a
different session in a different repo.

## `/rosalbito inbox`: the coordinator

Runs in **this** context (Pedro is interacting). Read-only until Pedro approves an item.

1. **Refresh.** `inbox.sh refresh` (deterministic): archives outbox items whose PR/issue was
   merged or closed, turns replies on our posts (any reply on our own PR/issue, mentions of
   Pedro elsewhere) into `review-comment` inbox items, records other chatter as `activity` on
   the outbox item, expires `read` items older than 14 days, closes inbox items whose thread
   closed before we posted. Then `inbox.sh list --tsv`; for inbox items still worth a look,
   check CI with `gh pr view <url> --json statusCheckRollup` (red → P0).
2. **Discover.** `gh search prs --author @me --state open` and
   `gh search issues --commenter @me --state open --updated ">=<7 days ago>"`: comments
   addressed to Pedro that have no inbox item become `review-comment` items (draft the
   reply text first).
3. **Present.** Fill in any **New concepts** line that says `not checked yet` first. One line of totals (`3 to ship · 2 comments · 1 decision · 4 reads · 5
   in outbox`), what `refresh` archived or raised, then the inbox queue grouped by project (`inbox.sh list` order: most urgent group first, priority inside a group). Per item: priority, kind, title, link, its
   **In plain words** section, then the full text to approve for `review-comment`/`ship-pr`.
   Present at most 5 actionable items, then offer more.
4. **Act on Pedro's answer, item by item.** "ok"/"ship" on an item → re-check the target
   didn't move (branch heads, thread state), perform exactly that action with exactly that
   text (post reply, `gh pr ready`, `gh pr create`; only placeholders like `#<n>` get filled),
   verify what landed matches, then `inbox.sh posted <id> <every url created>` and
   `set <id> outcome approved-as-is|edited`. A `decide`/`read` answered → `close <id> answered|read`. Edits → apply, show the final text again, wait for OK. "later" →
   leave it. "drop" → `set <id> status dropped`. An approval covers that item only.
5. **Close.** Print what was posted (links), what moved to the outbox, and what remains.

Outside a session, `refresh` can run on a timer so the Obsidian views stay current; nothing
in it posts anything.

## `/rosalbito inbox clean`: keep the outbox honest

The outbox should hold only what can still answer us. `inbox.sh clean` (`--dry-run` shows the
plan) tidies `outbox/` and touches nothing else: no inbox items, no `last_seen`, nothing posted.
Archived files keep their text, and `outcome` says why, so moving one back undoes it.

| item | result |
|---|---|
| same threads as a newer item | archived `superseded` |
| every watched thread closed | archived `merged` or `closed` |
| comment on someone else's open thread, posted `OUTBOX_STALE_DAYS` (7) or more days ago, nothing addressed to us since | archived `quiet` |
| our own open PR or issue | kept, however quiet |
| unread reply to us, or a thread GitHub would not show | kept, whatever else is true |

The unread-reply rule is why this is not `refresh`: `refresh` turns every reply into an inbox
item, drive-by commenters included, so it runs with Pedro present. `clean` is safe unattended.
A late answer on an archived comment still surfaces through step 2 of the coordinator.
`inbox.sh clean --install-timer` runs it Mondays at 09:00 from a copy in `$ROSALBITO_HOME/outbox-clean`
(re-run after changing it); the log is `$ROSALBITO_HOME/outbox-clean.log`.

## `/rosalbito inbox sweep`: drain old sessions

For cleaning up a pile of terminals. `ListAgents`, keep peers whose name matches the repo or
focus Pedro gives. `SendMessage` each one:

> Write every item that is waiting on Pedro into the inbox with
> `bash ~/.claude/skills/rosalbito/scripts/inbox.sh add` (format:
> `~/.claude/skills/rosalbito/references/inbox.md`, include the exact text for any post or
> reply). Then reply with: the item ids you wrote, and `SAFE TO CLOSE` or why not.

Then report a table: session · items written · safe to close. Never close a session
yourself.
