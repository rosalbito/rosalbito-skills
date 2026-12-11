#!/usr/bin/env bash
# tests/run.sh — deterministic tests for the rosalbito scripts and the guard hook.
# Creates a throwaway git repo, exercises every script, checks exit codes and files.
# Note: greps consume all input (no -q) because pipefail would turn a SIGPIPE into a failure.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SKILL_DIR="$HERE/skills/rosalbito"
S="$SKILL_DIR/scripts"
HOOK="$SKILL_DIR/hooks/rosalbito-guard.sh"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ✓ $1"; }
fail() { FAIL=$((FAIL+1)); echo "  ✗ $1"; }
check() { if eval "$2"; then ok "$1"; else fail "$1"; fi; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export ROSALBITO_HOME="$TMP/.rosalbito" CLAUDE_PROJECTS_DIR="$TMP/.projects"   # never touch the real index or transcripts
export ROSALBITO_PRUNE=0   # init-run must not prune the real machine's caches
unset CLAUDE_CODE_SESSION_ID
cd "$TMP" && git init -q -b main . 2>/dev/null || git init -q .
git config user.email t@t; git config user.name t
echo hi > README.md; git add . && git commit -qm init

echo "state / init-run"
check "state.sh show fails without a run"       '! bash "$S/state.sh" show >/dev/null 2>&1'
out="$(bash "$S/init-run.sh" --task "Add CI badge to README" --risk low 2>&1)"; rc=$?
check "init-run exits 0"                        '[ $rc -eq 0 ]'
check "creates context + runs tree"             '[ -d .agent/context/adr ] && [ -d .agent/context/telemetry ] && [ -L .agent/runs/current ] && [ -f .agent/runs/current/state.md ]'
check "LOW run gets no acceptance file"          '[ ! -f .agent/runs/current/acceptance.yaml ]'
check "CONTEXT.md and docs/adr redirected"       '[ -L CONTEXT.md ] && [ -L docs/adr ] && grep >/dev/null "^CONTEXT.md$" .git/info/exclude && grep >/dev/null "^docs/adr$" .git/info/exclude'
check "creates feature branch"                  '[ "$(git rev-parse --abbrev-ref HEAD)" = "feature/add-ci-badge-to-readme" ]'
check "state has run_id"                        '[ -n "$(bash "$S/state.sh" get run_id)" ]'
check "risk recorded"                           '[ "$(bash "$S/state.sh" get risk)" = "LOW" ]'
check "refuses a second active run"             '! bash "$S/init-run.sh" --task x --risk low >/dev/null 2>&1'
check "rejects risk below floor"                '! (git checkout -q main && bash "$S/init-run.sh" --task y --risk low --floor high >/dev/null 2>&1)'
git checkout -q feature/add-ci-badge-to-readme
bash "$S/state.sh" set status implementing
check "set/get scalar"                          '[ "$(bash "$S/state.sh" get status)" = "implementing" ]'
bash "$S/state.sh" set next_action "Run the tests & fix /paths|pipes/"
check "set handles special chars"               '[ "$(bash "$S/state.sh" get next_action)" = "Run the tests & fix /paths|pipes/" ]'
bash "$S/state.sh" bump >/dev/null
check "bump increments iteration"               '[ "$(bash "$S/state.sh" get iteration)" = "2" ]'
bash "$S/state.sh" log "hello log"
check "log appends"                             'grep >/dev/null "hello log" .agent/runs/current/state.md'
check "frontmatter still well-formed"           '[ "$(grep -c "^---$" .agent/runs/current/state.md)" -eq 2 ]'
check "driver state file excluded from git"     'grep >/dev/null ".claude/\*.local.md" .git/info/exclude'
check ".agent/ excluded from git by default"    'grep >/dev/null "^.agent/$" .git/info/exclude && [ -z "$(git status --porcelain | grep .agent)" ]'

echo "verify / evidence"
RUN="$(bash "$S/state.sh" get run_id)"
bash "$S/verify.sh" echo-ok 'echo fine' >/dev/null; rc=$?
check "verify passes through exit 0"            '[ $rc -eq 0 ]'
bash "$S/verify.sh" boom 'echo bad >&2; exit 7' >/dev/null; rc=$?
check "verify passes through exit 7"            '[ $rc -eq 7 ]'
check "two evidence lines"                      '[ "$(wc -l < .agent/runs/$RUN/evidence.jsonl | tr -d " ")" -eq 2 ]'
check "evidence is valid JSON with fields"      'jq -e ".label==\"boom\" and .exit==7 and (.output_tail|contains(\"bad\")) and .iteration==2" <(tail -1 .agent/runs/$RUN/evidence.jsonl) >/dev/null'
check "evidence-summary lists both"             '[ "$(bash "$S/evidence-summary.sh" | wc -l | tr -d " ")" -eq 2 ]'
check "evidence-summary --md rows"              'bash "$S/evidence-summary.sh" --md | grep >/dev/null "^| boom |"'

echo "caps-check"
check "caps ok initially"                       'bash "$S/caps-check.sh" | grep >/dev/null "^ok"'
bash "$S/verify.sh" boom 'exit 1' >/dev/null; bash "$S/verify.sh" boom 'exit 1' >/dev/null
bash "$S/caps-check.sh" >/dev/null; rc=$?
check "same failure x3 => LOOP_DETECTED (3)"    '[ $rc -eq 3 ]'
bash "$S/verify.sh" boom 'exit 0' >/dev/null
check "a pass resets the streak"                'bash "$S/caps-check.sh" | grep >/dev/null "^ok"'
bash "$S/state.sh" set iteration 26
bash "$S/caps-check.sh" >/dev/null; rc=$?
check "iteration cap => CAP_HIT (2)"            '[ $rc -eq 2 ]'
bash "$S/state.sh" set iteration 3
bash "$S/state.sh" set started_at 2020-01-01T00:00:00Z
bash "$S/caps-check.sh" >/dev/null; rc=$?
check "wall clock cap => CAP_HIT (2)"           '[ $rc -eq 2 ]'
bash "$S/state.sh" set started_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf 'max_iterations_per_run: 2\nmax_wall_clock_hours: 8\nmax_same_failure: 3\n' > .agent/context/caps.yaml
bash "$S/caps-check.sh" >/dev/null; rc=$?
check "per-repo caps override honored"          '[ $rc -eq 2 ]'
rm .agent/context/caps.yaml

echo "classify-paths"
check "auth path => HIGH"                       'bash "$S/classify-paths.sh" src/auth/login.rs | grep >/dev/null "MIN_TIER=HIGH"'
check "payments path => HIGH"                   'bash "$S/classify-paths.sh" app/billing/invoice.ts | grep >/dev/null "MIN_TIER=HIGH"'
check "migration => HIGH"                       'bash "$S/classify-paths.sh" db/migrations/001_init.sql | grep >/dev/null "MIN_TIER=HIGH"'
check ".env => HIGH"                            'bash "$S/classify-paths.sh" .env.production | grep >/dev/null "MIN_TIER=HIGH"'
check "CI => HIGH"                              'bash "$S/classify-paths.sh" .github/workflows/ci.yml | grep >/dev/null "MIN_TIER=HIGH"'
check "Dockerfile => HIGH"                      'bash "$S/classify-paths.sh" Dockerfile | grep >/dev/null "MIN_TIER=HIGH"'
check "plain src => TRIVIAL floor"              'bash "$S/classify-paths.sh" src/engine.rs README.md | grep >/dev/null "MIN_TIER=TRIVIAL"'
check "author.rs does not match auth"           'bash "$S/classify-paths.sh" src/author.rs | grep >/dev/null "MIN_TIER=TRIVIAL"'
check "diff mode works"                         'echo x > src.txt && git add src.txt && bash "$S/classify-paths.sh" | grep >/dev/null "MIN_TIER="'
printf 'rules:\n  - match: '"'"'(^|/)engine\\.rs$'"'"'\n    tier: CRITICAL\n    reason: ledger core\n' > .agent/context/risk-overrides.yaml
check "per-repo override => CRITICAL"           'bash "$S/classify-paths.sh" src/engine.rs | grep >/dev/null "MIN_TIER=CRITICAL"'
rm .agent/context/risk-overrides.yaml

echo "detect-checks"
printf '[package]\nname="x"\nversion="0.1.0"\n' > Cargo.toml
check "cargo detected"                          'bash "$S/detect-checks.sh" 2>/dev/null | grep >/dev/null "^test	cargo test"'
rm Cargo.toml

echo "start-loop / finish-run / metrics"
out="$(CLAUDE_CODE_SESSION_ID=test-session bash "$S/start-loop.sh" 2>&1)"; rc=$?
check "start-loop exits 0"                      '[ $rc -eq 0 ]'
if [ -f .claude/ralph-loop.local.md ]; then
  check "ralph state has promise"               'grep >/dev/null "completion_promise: \"ROSALBITO RUN FINISHED\"" .claude/ralph-loop.local.md'
  check "ralph state has session id"            'grep >/dev/null "session_id: test-session" .claude/ralph-loop.local.md'
  check "ralph state max_iterations from caps"  'grep >/dev/null "max_iterations: 25" .claude/ralph-loop.local.md'
  check "loop prompt names the real SKILL_DIR"   'grep -F >/dev/null "bash \"$SKILL_DIR/scripts/caps-check.sh\"" .claude/ralph-loop.local.md && ! grep >/dev/null "SKILL_DIR = the rosalbito" .claude/ralph-loop.local.md'
  check "driver recorded"                       '[ "$(bash "$S/state.sh" get driver)" = "ralph-loop" ]'
else
  echo "  (ralph-loop not installed here: driver degraded path exercised)"
  check "driver none recorded"                  '[ "$(bash "$S/state.sh" get driver)" = "none" ]'
fi
check "metrics line is JSON"                    'bash "$S/metrics.sh" | jq -e ".iterations==3 and .checks_run==5 and .checks_failed==3" >/dev/null'
# fix cycles are fail -> pass transitions; exit null is unknown; "x-2" links to "x" only when "x" exists
FC="$TMP-fc"; mkdir -p "$FC/.agent/runs/fc"
printf -- '---\nrun_id: fc\nstatus: done\nstarted_at: 2021-01-01T00:00:00Z\nupdated_at: 2021-01-01T00:10:00Z\n---\n' > "$FC/.agent/runs/fc/state.md"
for e in 'a 1 A' 'a 0 A' 'a 1 A' 'a 1 A' 'a 0 B' 'b 1 X' 'b null X' 'b 0 X' 'c null X' 'c 0 X' 'd 1 X' 'e 0 X' 'e-2 1 X' 'e-2 0 X' 'f-2 1 X' 'f-2 0 X'; do
  set -- $e; printf '{"label":"%s","exit":%s,"command":"%s"}\n' "$1" "$2" "$3"
done > "$FC/.agent/runs/fc/evidence.jsonl"
fcm="$(cd "$FC" && ROSALBITO_NO_USAGE=1 bash "$S/metrics.sh" --run "$FC/.agent/runs/fc")"
check "metrics: fix cycles count fail->pass transitions" 'jq -e ".fix_cycles==5 and .fix_cycles_command_changed==1 and .fix_cycle_labels==[\"a\",\"b\",\"e\",\"f-2\"]" <<< "$fcm" >/dev/null'
check "metrics: exit null is unknown, not a failure" 'jq -e "(.check_labels[] | select(.label==\"b\") | .failed==1 and .runs==3) and (.check_labels[] | select(.label==\"c\") | .failed==0)" <<< "$fcm" >/dev/null'
rm -rf "$FC"
check "metrics: fail-then-pass label is a fix cycle" 'bash "$S/metrics.sh" | jq -e ".fix_cycles==1 and .fix_cycle_labels==[\"boom\"] and (.check_labels|map(select(.label==\"boom\"))[0] | .runs==4 and .failed==3 and .last_exit==0)" >/dev/null'
bash "$S/finish-run.sh" done --pr https://example.com/pr/1 >/dev/null; rc=$?
check "finish-run done"                         '[ $rc -eq 0 ] && [ "$(bash "$S/state.sh" get status)" = "done" ]'
check "pr recorded"                             '[ "$(bash "$S/state.sh" get pr)" = "https://example.com/pr/1" ]'
check "metrics.jsonl appended"                  '[ -s .agent/runs/metrics.jsonl ] && jq -e ".status==\"done\"" .agent/runs/metrics.jsonl >/dev/null'
check "loop disarmed"                           '[ ! -f .claude/ralph-loop.local.md ]'
check "new run re-points current, keeps the old" 'bash "$S/init-run.sh" --task "second task" --risk medium >/dev/null 2>&1 && [ -d .agent/runs/$RUN ] && [ "$(bash "$S/state.sh" get task)" = "second task" ]'
check "MEDIUM run gets an acceptance file"       '[ -f .agent/runs/current/acceptance.yaml ]'

echo "usage / collect / dashboard"
source "$SKILL_DIR/scripts/common.sh"
RUN2="$(bash "$S/state.sh" get run_id)"; ST2="$(bash "$S/state.sh" get started_at)"
TS="$(epoch_to_iso $(( $(iso_to_epoch "$ST2") + 2 )) | sed 's/Z$/.250Z/')"
OLD_TS="2020-01-01T00:00:00.000Z"
P="$CLAUDE_PROJECTS_DIR/-tmp-repo"; mkdir -p "$P/sess-a/subagents"
U='{"input_tokens":1000,"output_tokens":1000,"cache_read_input_tokens":1000000,"cache_creation_input_tokens":1000,"cache_creation":{"ephemeral_5m_input_tokens":1000,"ephemeral_1h_input_tokens":0}}'
{
  printf '{"type":"user","timestamp":"%s","message":{"role":"user","content":"run_id=%s"}}\n' "$TS" "$RUN2"
  printf '{"type":"assistant","timestamp":"%s","message":{"id":"m1","model":"claude-opus-5-5","stop_reason":"tool_use","usage":%s,"content":[{"type":"thinking","thinking":""}]}}\n' "$TS" "$U"
  printf '{"type":"assistant","timestamp":"%s","message":{"id":"m1","model":"claude-opus-5-5","stop_reason":"tool_use","usage":%s,"content":[{"type":"tool_use","name":"Agent","input":{}}]}}\n' "$TS" "$U"
  printf '{"type":"assistant","timestamp":"%s","message":{"id":"m0","model":"claude-opus-5-5","stop_reason":"end_turn","usage":%s,"content":[]}}\n' "$OLD_TS" "$U"
} > "$P/sess-a.jsonl"
TXT="$(printf 'x%.0s' $(seq 1 400))"
printf '{"type":"assistant","isSidechain":true,"agentId":"abc","timestamp":"%s","message":{"id":"s1","model":"claude-opus-5-5","stop_reason":null,"usage":{"input_tokens":0,"output_tokens":3,"cache_read_input_tokens":1000000},"content":[{"type":"text","text":"%s"}]}}\n' "$TS" "$TXT" > "$P/sess-a/subagents/agent-abc.jsonl"
echo '{"agentType":"general-purpose","description":"[review:security] Security review of the diff","spawnDepth":1}' > "$P/sess-a/subagents/agent-abc.meta.json"
u="$(bash "$S/usage.sh" --run-id "$RUN2" --start "$ST2")"
check "usage finds the session by run_id"       'jq -e ".sessions==[\"sess-a\"]" <<< "$u" >/dev/null'
check "one subagent, depth 1"                   'jq -e ".totals.agents_spawned==1 and .totals.max_depth==1" <<< "$u" >/dev/null'
check "role tag honored"                        'jq -e "([.agents[].role]|sort)==[\"orchestrator\",\"review:security\"]" <<< "$u" >/dev/null'
check "streamed chunks deduped, old msg outside window" 'jq -e "(.agents[] | select(.agent_id==\"main\") | .messages==1 and .tools.Agent==1)" <<< "$u" >/dev/null'
check "partial subagent output estimated"       'jq -e "(.agents[] | select(.agent_id==\"abc\") | .output_tokens==100 and .output_estimated_messages==1)" <<< "$u" >/dev/null'
check "cost from pricing.json"                  'jq -e "(.totals.cost_usd * 1000 | round) == 431" <<< "$u" >/dev/null'
# effort, thinking time and context sizes: a separate session, picked by --sessions only
mkdir -p "$P/sess-b/subagents"
am() {  # am <ts> <id> <uuid> <model> <effort|null> <thinking_ms|null> <input> <cache_write> <cache_read> <output>
  local e='null'; [ "$5" = null ] || e="\"$5\""
  printf '{"type":"assistant","timestamp":"%s","uuid":"%s","effort":%s,"perTurnEffort":%s,"thinkingDurationMs":%s,"message":{"id":"%s","model":"%s","stop_reason":"end_turn","usage":{"input_tokens":%s,"cache_creation_input_tokens":%s,"cache_read_input_tokens":%s,"output_tokens":%s},"content":[]}}\n' \
    "$1" "$3" "$e" "$e" "$6" "$2" "$4" "$7" "$8" "$9" "${10}"
}
{
  am 2021-01-01T00:00:01.000Z e1 u1 claude-opus-5-5 high 1000 10 100 1000 50
  am 2021-01-01T00:00:01.000Z e1 u2 claude-opus-5-5 high null 10 100 1000 50      # 2nd chunk of e1
  am 2021-01-01T00:00:02.000Z e2 u3 claude-opus-5-5 high 500 20 0 3000 30
  am 2021-01-01T00:00:03.000Z e3 u4 claude-opus-5-5 medium 700 5 0 2000 10
  am 2021-01-01T00:00:03.000Z e3 u4 claude-opus-5-5 medium 700 5 0 2000 10       # duplicated line: thinking counted once
  am 2021-01-01T00:00:04.000Z e4 u5 claude-sonnet-5-5 null null 1 0 100 1
} > "$P/sess-b.jsonl"
am 2021-01-01T00:00:02.000Z x1 v1 claude-opus-5-5 xhigh 250 0 0 500 4 | sed 's/^{/{"isSidechain":true,"agentId":"def",/' > "$P/sess-b/subagents/agent-def.jsonl"
echo '{"agentType":"general-purpose","description":"[implementer] fixture","spawnDepth":1}' > "$P/sess-b/subagents/agent-def.meta.json"
ue="$(bash "$S/usage.sh" --run-id fixture-effort --start 2021-01-01T00:00:00Z --end 2021-01-01T00:01:00Z --sessions sess-b)"
check "usage: effort per message, dominant per agent" 'jq -e "(.agents[] | select(.agent_id==\"main\") | .effort==\"high\" and .effort_messages=={\"high\":2,\"medium\":1,\"unknown\":1}) and (.agents[] | select(.agent_id==\"def\") | .effort==\"xhigh\")" <<< "$ue" >/dev/null'
check "usage: thinking ms summed, duplicate lines once" 'jq -e "(.agents[] | select(.agent_id==\"main\") | .thinking_ms==2200) and .totals.thinking_ms==2450" <<< "$ue" >/dev/null'
check "usage: first and peak context per agent" 'jq -e "(.agents[] | select(.agent_id==\"main\") | .first_context_tokens==1110 and .peak_context_tokens==3020) and (.agents[] | select(.agent_id==\"def\") | .first_context_tokens==500)" <<< "$ue" >/dev/null'
check "usage: total tokens per agent and run"   'jq -e "(.agents[] | select(.agent_id==\"main\") | .total_tokens==6327) and .totals.total_tokens==6831" <<< "$ue" >/dev/null'
check "usage: effort mix and model mix totals"  'jq -e ".totals.effort_mix=={\"high\":2,\"medium\":1,\"unknown\":1,\"xhigh\":1} and .totals.model_mix=={\"claude-opus-5-5\":6729,\"claude-sonnet-5-5\":102}" <<< "$ue" >/dev/null'
check "usage: existing fields unchanged"         'jq -e ".totals.messages==5 and .totals.input_tokens==36 and .totals.cache_write_tokens==100 and .totals.cache_read_tokens==6600 and .totals.output_tokens==95 and (.agents|map(has(\"_model_tokens\"))|any|not)" <<< "$ue" >/dev/null'
# fork subagents replay their parent's lines (same uuid) and re-log the fork-point message: counted once
mkdir -p "$P/sess-c/subagents"
{ echo '{"type":"user","timestamp":"2020-12-31T23:00:00.000Z","message":{"role":"user","content":"earlier work"}}'   # session began an hour before the run
  am 2021-01-01T00:00:01.000Z c1 k1 claude-opus-5-5 high 100 10 0 1000 10
  am 2021-01-01T00:00:02.000Z c2 k2 claude-opus-5-5 high 100 10 0 1000 10; } > "$P/sess-c.jsonl"
{ am 2021-01-01T00:00:01.000Z c1 k1 claude-opus-5-5 high 100 10 0 1000 10
  am 2021-01-01T00:00:02.000Z c2 k9 claude-opus-5-5 high 100 10 0 1000 10
  am 2021-01-01T00:00:03.000Z f1 k3 claude-opus-5-5 high 100 10 0 1000 10; } | sed 's/^{/{"isSidechain":true,"agentId":"fk",/' > "$P/sess-c/subagents/agent-fk.jsonl"
echo '{"agentType":"fork","description":"fork of main","spawnDepth":1}' > "$P/sess-c/subagents/agent-fk.meta.json"
uf="$(bash "$S/usage.sh" --run-id fixture-fork --start 2021-01-01T00:00:00Z --end 2021-01-01T00:01:00Z --sessions sess-c)"
check "usage: fork replay counted once, for its owner" 'jq -e ".totals.messages==3 and .totals.thinking_ms==300 and (.agents[] | select(.agent_id==\"fk\") | .messages==1) and (.agents[] | select(.agent_id==\"main\") | .messages==2)" <<< "$uf" >/dev/null'
check "usage: mid-session start flagged on the orchestrator" 'jq -e "(.agents[] | select(.agent_id==\"main\") | .mid_session==true and .session_started_at==\"2020-12-31T23:00:00.000Z\")" <<< "$uf" >/dev/null && jq -e "(.agents[] | select(.agent_id==\"main\") | .mid_session==false) and (.agents[] | select(.agent_id==\"def\") | .mid_session==null)" <<< "$ue" >/dev/null'
check "usage: run-level peak context"           'jq -e ".totals.peak_context_tokens==3020" <<< "$ue" >/dev/null'
check "metrics line carries usage + version"   'bash "$S/metrics.sh" | jq -e ".usage.totals.agents_spawned==1 and (.harness_version|type)==\"string\" and .finished_at==null" >/dev/null'
# +4 -1 in 2 files on the run branch, committed (by date) after the second run started
CD="$(epoch_to_iso $(( $(iso_to_epoch "$ST2") + 5 )))"
printf 'a\nb\nc\n' > feature.txt && echo bye > README.md && git add feature.txt README.md \
  && GIT_COMMITTER_DATE="$CD" GIT_AUTHOR_DATE="$CD" git commit -qm feat feature.txt README.md
bash "$S/collect.sh" "$TMP" >/dev/null
check "collect indexes done and open runs"      '[ "$(jq -s "length" "$ROSALBITO_HOME/runs.jsonl")" -eq 2 ] && jq -se "map(.status)|sort==[\"classifying\",\"done\"]" "$ROSALBITO_HOME/runs.jsonl" >/dev/null'
check "repo registered by init/finish"          'grep >/dev/null -xF "$(pwd -P)" "$ROSALBITO_HOME/repos"'
IX() { jq -c --arg r "$1" "select(.run_id==\$r)" "$ROSALBITO_HOME/runs.jsonl"; }
check "collect: input size from task and first context" 'IX "$RUN2" | jq -e ".input_size.task_chars==11 and .input_size.first_context_tokens==1002000" >/dev/null'
check "collect: real branch diff since the run started" 'IX "$RUN2" | jq -e ".input_size.diff | .files==2 and .added==4 and .removed==1 and .branch==\"feature/add-ci-badge-to-readme\" and .base_branch==.branch and .head==\"$(git rev-parse HEAD)\" and .base==\"$(git rev-parse HEAD~1)\"" >/dev/null'
check "collect: fix cycles carried into the index" 'IX "$RUN" | jq -e ".fix_cycles==1 and .fix_cycle_labels==[\"boom\"]" >/dev/null'
jq -c 'if .input_size.diff then .input_size.diff.files=99 else . end' "$ROSALBITO_HOME/runs.jsonl" > "$TMP/ix" && mv "$TMP/ix" "$ROSALBITO_HOME/runs.jsonl"
check "collect: numstat reused while base and head are unchanged" 'bash "$S/collect.sh" "$TMP" >/dev/null && IX "$RUN2" | jq -e ".input_size.diff.files==99" >/dev/null'
sed -i.bak 's#^branch: .*#branch: feature/gone#' ".agent/runs/$RUN/state.md" && rm -f ".agent/runs/$RUN/state.md.bak"
check "collect: missing branch gives diff null, not a guess" 'bash "$S/collect.sh" --full "$TMP" >/dev/null && IX "$RUN" | jq -e ".input_size.diff==null and .input_size.task_chars==22" >/dev/null'
rm -f "$ROSALBITO_HOME/runs.jsonl" && bash "$S/collect.sh" "$TMP" >/dev/null
check "collect: a fresh index measures the diff again" 'IX "$RUN2" | jq -e ".input_size.diff.files==2" >/dev/null'
# diff edge cases in a second throwaway repo, indexed into its own ROSALBITO_HOME
G="$TMP-git"; mkdir -p "$G" && git -C "$G" init -q -b main 2>/dev/null || git -C "$G" init -q "$G"
git -C "$G" config user.email t@t; git -C "$G" config user.name t
gc() {  # gc <iso date> <file> <lines>: commit <lines> lines to <file> at that date
  mkdir -p "$G/$(dirname "$2")"; seq 1 "$3" >> "$G/$2"; git -C "$G" add "$2"
  GIT_COMMITTER_DATE="$1" GIT_AUTHOR_DATE="$1" git -C "$G" commit -qm "$2"
}
mkrun() {  # mkrun <id> <branch> <base> <started> <finished>
  mkdir -p "$G/.agent/runs/$1"
  printf -- '---\nrun_id: %s\ntask: "%s"\nstatus: done\nbranch: %s\nbase_branch: %s\nstarted_at: %s\nupdated_at: %s\nfinished_at: %s\n---\n' "$1" "$1" "$2" "$3" "$4" "$5" "$5" > "$G/.agent/runs/$1/state.md"
}
gc 2021-01-01T00:00:00Z init.txt 1
git -C "$G" checkout -q -b feat/earlier; gc 2021-01-01T01:00:00Z earlier.txt 10     # work already on the branch the run was cut from
git -C "$G" checkout -q -b feature/cut; gc 2021-01-01T02:30:00Z tests/x.test.sh 2   # the run's own work
mkrun r-cut feature/cut main 2021-01-01T02:00:00Z 2021-01-01T03:00:00Z               # state says main: wrong base
git -C "$G" checkout -q main; git -C "$G" checkout -q -b feature/rewritten; gc 2021-01-01T00:30:00Z old.txt 3
git -C "$G" checkout -q -b tmp-run; gc 2021-01-01T04:30:00Z run.txt 5
mkrun r-rewritten feature/rewritten main 2021-01-01T04:00:00Z 2021-01-01T05:00:00Z
git -C "$G" checkout -q feature/rewritten; git -C "$G" merge -q --ff-only tmp-run        # the run's commit is on the branch...
mkrun r-idle main main 2021-01-01T06:00:00Z 2021-01-01T07:00:00Z                       # branch == base, nothing committed
GH="$TMP/.rosalbito-git"; gx() { ROSALBITO_HOME="$GH" ROSALBITO_NO_USAGE=1 bash "$S/collect.sh" --full "$G" >/dev/null; jq -c --arg r "$1" 'select(.run_id==$r) | .input_size.diff' "$GH/runs.jsonl"; }
check "collect: a branch cut from another branch counts only the run's work" '[ "$(gx r-cut | jq -c "[.files, .added, .removed, .test_files, .basis]")" = "[1,2,0,1,\"since run start\"]" ]'
check "collect: test_files_touched comes from the run's diff" 'jq -e "select(.run_id==\"r-cut\") | .test_files_touched==1" "$GH/runs.jsonl" >/dev/null'
check "collect: the run's commit on its branch is measured" '[ "$(gx r-rewritten | jq -c "[.files, .added]")" = "[1,5]" ]'
git -C "$G" reset -q --hard HEAD~1                                                     # ...until the branch is rewritten
check "collect: a branch rewritten after the run gives diff null" '[ "$(gx r-rewritten)" = null ] && jq -e "select(.run_id==\"r-rewritten\") | .test_files_touched==null" "$GH/runs.jsonl" >/dev/null'
check "collect: branch == base with nothing committed gives null, not 0" '[ "$(gx r-idle)" = null ]'
# origin/ ahead of the local branch: the fresher copy is measured
git -C "$G" checkout -q feature/cut && gc 2021-01-01T02:45:00Z tests/y.test.sh 3
git -C "$G" update-ref refs/remotes/origin/feature/cut HEAD && git -C "$G" reset -q --hard HEAD~1 && git -C "$G" checkout -q main
check "collect: origin/ ahead of the local branch is measured" '[ "$(gx r-cut | jq -c "[.files, .added, .test_files]")" = "[2,5,2]" ]'
# runs reading the same session over overlapping windows: flagged, identical usage counted once
{ am 2021-01-01T08:10:00.000Z sh1 q1 claude-opus-5-5 high 0 10 0 1000 10
  am 2021-01-01T09:30:00.000Z sh2 q2 claude-opus-5-5 high 0 10 0 2000 10; } > "$P/sess-shared.jsonl"
for r in 'r-s1 08:00 09:00' 'r-s2 08:00 09:00' 'r-s3 08:30 10:00'; do
  set -- $r; mkrun "$1" main main "2021-01-01T$2:00Z" "2021-01-01T$3:00Z"
  sed -i.bak 's/^status: done$/status: done\nsessions: "sess-shared"/' "$G/.agent/runs/$1/state.md" && rm -f "$G/.agent/runs/$1/state.md.bak"
done
ROSALBITO_HOME="$GH" bash "$S/collect.sh" --full "$G" >/dev/null
SH() { jq -c --arg r "$1" 'select(.run_id==$r) | [.usage.totals.messages, .usage_overlaps, .usage_duplicate_of]' "$GH/runs.jsonl"; }
check "collect: shared-session runs flagged, identical usage marked duplicate" '[ "$(SH r-s1)" = "[1,[\"r-s2\",\"r-s3\"],null]" ] && [ "$(SH r-s2)" = "[1,[\"r-s1\",\"r-s3\"],\"r-s1\"]" ] && [ "$(SH r-s3)" = "[1,[\"r-s1\",\"r-s2\"],null]" ]'
check "collect: runs in other sessions or windows are not flagged" '[ "$(jq -c "select(.run_id==\"r-cut\") | [.usage_overlaps, .usage_duplicate_of]" "$GH/runs.jsonl")" = "[[],null]" ]'
rm -rf "$G"
bash "$S/dashboard.sh" --no-collect >/dev/null
check "dashboard renders with data inlined"     'grep >/dev/null "$RUN2" "$ROSALBITO_HOME/dashboard.html" && ! grep >/dev/null "__ROSALBITO_DATA__" "$ROSALBITO_HOME/dashboard.html"'
check "dashboard has Tokens and Verification, Tool calls folded" 'grep >/dev/null "data-section=\"tokens\"" "$ROSALBITO_HOME/dashboard.html" && grep >/dev/null "data-section=\"verification\"" "$ROSALBITO_HOME/dashboard.html" && grep >/dev/null "data-section=\"tools\" data-default=\"closed\"" "$ROSALBITO_HOME/dashboard.html"'
if command -v node >/dev/null; then   # the dashboard's check-kind heuristic, extracted and run as is
  cat > "$TMP/kinds-test.js" <<'JS'
const html = require('fs').readFileSync(process.argv[2], 'utf8');
const block = html.split('// <check-kinds>')[1].split('// </check-kinds>')[0].replace(/^[^\n]*\n/, '');
const kindOf = new Function(block + '; return kindOf;')();
const cases = [
  ['adr-002', 'test -f docs/adr/002.md && ! grep -rni tiktok README.md', 'other'],
  ['compat-link', 'test -L skill && test -x skill/x.sh && echo ok', 'other'],
  ['hooks-json', `jq -e '.hooks[] | select(.command|test("X"))' hooks/hooks.json`, 'other'],
  ['orch-tiktok', 'bash -c ! grep -rni tiktok src tests README.md', 'other'],
  ['prepush:full-suite', `grep -q '^exit=0' push.log && awk '{print}' push.log`, 'other'],
  ['prepush:full-suite-2', `grep -E '^ [0-9]+ (pass|fail)' push.log | awk '{s[$2]+=$1} END {print s["pass"]}'`, 'other'],
  ['quoted-runner', `bash -c 'cd /x && bun test src/'`, 'test'],
  ['grep-tests', 'grep -r foo tests/x.test.ts', 'other'],
  ['if-test', '[ -f a ] && [[ -d b ]] && echo ok', 'other'],
  ['suite', 'bash tests/run.sh', 'test'],
  ['gate', 'scripts/test.sh --keep', 'test'],
  ['db', 'DATABASE_URL=postgres://x cargo test --features db', 'test'],
  ['guards', 'yarn test:guards', 'test'],
  ['final-run-many', 'npx nx run-many -t lint,test,build -p api', 'test'],
  ['cli', 'cd packages/cli && bun test', 'test'],
  ['unreachable', 'bash -c ! DATABASE_URL=x cargo test', 'test'],
  ['red-green-new-tests', 'bash /tmp/redgreen.sh', 'test'],
  ['review-test', 'cargo test', 'test'],
  ['lint', 'cargo clippy --all-targets', 'lint'],
  ['fix1:biome-changed', 'bunx biome check src', 'lint'],
  ['ui-tsc', 'npx tsc --noEmit', 'typecheck'],
  ['dash-render', 'node check.mjs', 'e2e'],
  ['review:security', 'git diff main', 'review'],
  ['xml-valid', 'for f in a.svg; do xmllint --noout $f; done', 'other'],
  ['build', 'cargo build', 'build'],
];
const bad = cases.filter(([l, c, k]) => kindOf(l, c) !== k).map(([l, c, k]) => `${l}: ${kindOf(l, c)} != ${k}`);
console.log(bad.length ? bad.join('; ') : 'ok');
JS
  kinds="$(node "$TMP/kinds-test.js" "$SKILL_DIR/templates/dashboard.html" 2>&1)"
  check "dashboard: check kinds ignore test -f, [ ], jq test(), grep over tests/" '[ "$kinds" = ok ] || { echo "    $kinds"; false; }'
fi
check "dashboard loads nothing remote"          '! grep -E >/dev/null "(src|href)=\"https?:" "$ROSALBITO_HOME/dashboard.html"'
check "incremental collect reuses unchanged runs" 'bash "$S/collect.sh" "$TMP" >/dev/null && [ "$(jq -s "length" "$ROSALBITO_HOME/runs.jsonl")" -eq 2 ]'
if command -v node >/dev/null && command -v curl >/dev/null; then
  PORT=$(( 20000 + RANDOM % 20000 ))
  ROSALBITO_PORT=$PORT ROSALBITO_REFRESH=3600 node "$S/dashboard-server.mjs" >/dev/null 2>&1 & SRV=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do curl -s "localhost:$PORT/api/runs" >/dev/null 2>&1 && break; perl -e 'select(undef,undef,undef,0.3)'; done
  check "live server: /api/runs serves the index" 'curl -s "localhost:$PORT/api/runs" | jq -e ".live==true and (.runs|length)==2 and (.version|length)==12" >/dev/null'
  check "live server: page has live data inlined"  'curl -s "localhost:$PORT/" | grep >/dev/null "\"live\":true"'
  check "live server: rejects non-local Host"      '[ "$(curl -s -o /dev/null -w "%{http_code}" -H "Host: evil.example" "localhost:$PORT/api/runs")" = 403 ]'
  kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
  # --install-service against a throwaway HOME and a stub launchctl: nothing real is installed
  mkdir -p "$TMP/bin" "$TMP/svchome"; printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/launchctl"; chmod +x "$TMP/bin/launchctl"
  PL="$TMP/svchome/Library/LaunchAgents/com.rosalbito.dashboard.plist"
  HOME="$TMP/svchome" PATH="$TMP/bin:$PATH" bash "$S/dashboard.sh" --install-service >/dev/null 2>&1
  check "install-service runs a copy, not the skill dir" 'grep -F >/dev/null "<string>$ROSALBITO_HOME/service/scripts/dashboard-server.mjs</string>" "$PL" && ! grep -F >/dev/null "$SKILL_DIR" "$PL" && [ -f "$ROSALBITO_HOME/service/templates/dashboard.html" ] && [ -f "$ROSALBITO_HOME/service/config/pricing.json" ]'
  PORT=$(( 20000 + RANDOM % 20000 ))
  ROSALBITO_PORT=$PORT ROSALBITO_REFRESH=3600 node "$ROSALBITO_HOME/service/scripts/dashboard-server.mjs" >/dev/null 2>&1 & SRV=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do curl -s "localhost:$PORT/api/runs" >/dev/null 2>&1 && break; perl -e 'select(undef,undef,undef,0.3)'; done
  check "copied server serves the index"          'curl -s "localhost:$PORT/api/runs" | jq -e ".live==true and (.runs|length)==2" >/dev/null'
  kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
  HOME="$TMP/svchome" PATH="$TMP/bin:$PATH" bash "$S/dashboard.sh" --uninstall-service >/dev/null 2>&1
  check "uninstall-service removes plist and copy" '[ ! -e "$PL" ] && [ ! -e "$ROSALBITO_HOME/service" ]'
  mkdir -p "$ROSALBITO_HOME/service" && echo keep > "$ROSALBITO_HOME/service/user-file"
  check "install-service refuses a service dir it did not create" '! HOME="$TMP/svchome" PATH="$TMP/bin:$PATH" bash "$S/dashboard.sh" --install-service >/dev/null 2>&1 && [ -f "$ROSALBITO_HOME/service/user-file" ]'
  HOME="$TMP/svchome" PATH="$TMP/bin:$PATH" bash "$S/dashboard.sh" --uninstall-service >/dev/null 2>&1
  check "uninstall-service leaves a dir it did not create" '[ -f "$ROSALBITO_HOME/service/user-file" ]'
  rm -rf "$ROSALBITO_HOME/service"
fi
bash "$S/state.sh" set risk HIGH
check "HIGH run cannot finish done without report.md" '! bash "$S/finish-run.sh" done >/dev/null 2>&1 && [ "$(bash "$S/state.sh" get status)" = "classifying" ]'
echo "# report" > .agent/runs/current/reports/report.md
check "HIGH run finishes done with report.md"   'bash "$S/finish-run.sh" done >/dev/null 2>&1 && [ -n "$(bash "$S/state.sh" get finished_at | tr -d \"\")" ]'

echo "guard hook"
g() { printf '{"tool_name":"Bash","tool_input":{"command":%s},"cwd":"%s"}' "$(printf '%s' "$1" | jq -Rs .)" "$TMP" | bash "$HOOK" >/dev/null 2>&1; echo $?; }
denied() { [ "$(g "$1")" -ne 0 ]; }
allowed() { [ "$(g "$1")" -eq 0 ]; }
check "deny git push --force"                   'denied "git push --force origin feature/x"'
check "deny git push -f"                        'denied "git push -f"'
check "deny git push origin main"               'denied "git push origin main"'
check "deny git push -u origin master"          'denied "git push -u origin master"'
check "deny push HEAD:main"                     'denied "git push origin HEAD:main"'
check "deny rtk git push origin main"           'denied "rtk git push origin main"'
check "deny chained push to main"               'denied "git commit -m x && git push origin main"'
check "allow push feature branch"               'allowed "git push -u origin feature/issue-3-thing"'
check "allow push feature named main-ish"       'allowed "git push origin feature/maintenance"'
git checkout -q main 2>/dev/null
check "deny bare git push on main"              'denied "git push"'
git checkout -q feature/add-ci-badge-to-readme 2>/dev/null
check "allow bare git push on feature branch"   'allowed "git push"'
check "deny gh pr merge"                        'denied "gh pr merge 12 --squash"'
check "allow gh pr create"                      'allowed "gh pr create --title x --body y"'
check "deny vercel --prod"                      'denied "vercel deploy --prod"'
check "deny terraform apply"                    'denied "terraform apply -auto-approve"'
check "deny DROP TABLE"                         'denied "psql -c \"DROP TABLE users\""'
check "deny rm -rf /"                           'denied "rm -rf /"'
check "deny rm -rf ~"                           'denied "rm -rf ~"'
check "deny rm -rf .git"                        'denied "rm -rf .git"'
check "allow rm -rf target"                     'allowed "rm -rf target node_modules"'
check "deny prod credential env"                'denied "PROD_DATABASE_URL=postgres://x ./migrate"'
check "deny --profile prod"                     'denied "aws s3 rm s3://bucket --profile prod"'
check "allow cargo test"                        'allowed "cargo test"'
check "allow git push --force-with-lease? no"   'denied "git push --force-with-lease origin feature/x"'
check "deny git branch -D main"                 'denied "git branch -D main"'
check "ignores non-Bash tool input"             '[ "$(printf "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"x\"}}" | bash "$HOOK" >/dev/null 2>&1; echo $?)" -eq 0 ]'

echo "inbox"
export ROSALBITO_INBOX="$TMP/inbox"   # never touch the real vault
I="$S/inbox.sh"
prio() { sed -n "s/^priority: //p" "$ROSALBITO_INBOX/other/$1.md"; }
pw() { printf "## In plain words\n- **New concepts:** none\n- %s\n" "$1"; }   # every new item needs this section
check "add refuses plain words without new concepts" '! printf "## In plain words\n- x\n" | bash "$I" add --kind read --title x >/dev/null 2>&1'
check "add refuses an item with nothing to do" '! printf "## In plain words\n- **New concepts:** none\n- **What you'"'"'re deciding:** Nothing. Takeaway: x\n" | bash "$I" add --kind read --title passive1 >/dev/null 2>&1'
check "add refuses an item that only waits" '! printf "## In plain words\n- **New concepts:** none\n- **What you'"'"'re deciding:** Wait for review.\n" | bash "$I" add --kind decide --title passive2 >/dev/null 2>&1'
check "empty inbox lists cleanly"               'bash "$I" list | grep >/dev/null "inbox empty"'
check "add rejects unknown kind"                '! bash "$I" add --kind nope --title x >/dev/null 2>&1'
check "add refuses a body without plain words" '! echo "jargon only" | bash "$I" add --kind read --title x >/dev/null 2>&1 && ! bash "$I" add --kind read --title x </dev/null >/dev/null 2>&1'
check "add rejects bad priority"                '! bash "$I" add --kind read --title x --priority P9 >/dev/null 2>&1'
r1=$(pw "read me" | bash "$I" add --kind read --title "Ecosystem note")
r2=$(pw "ship it" | bash "$I" add --kind ship-pr --title "Undraft #1" --link https://x/pull/1)
r3=$(pw "reply" | bash "$I" add --kind review-comment --title "Reply on #2" --link https://x/pull/2)
r4=$(pw "hot" | bash "$I" add --kind read --title "Red CI" --priority P0)
check "default priorities by kind"              '[ "$(prio "$r1")$(prio "$r2")$(prio "$r3")" = "P3P1P1" ]'
check "list orders P0, comment, ship, read"     '[ "$(bash "$I" list --tsv | cut -f2 | tr "\n" " ")" = "$r4 $r3 $r2 $r1 " ]'
r2b=$(pw "new body" | bash "$I" add --kind ship-pr --title "Undraft #1 (v2)" --link https://x/pull/1 --priority P0)
check "same open link updates, no duplicate"    '[ "$r2b" = "$r2" ] && [ "$(ls "$ROSALBITO_INBOX/other" | wc -l | tr -d " ")" -eq 4 ] && grep >/dev/null "new body" "$ROSALBITO_INBOX/other/$r2.md"'
check "raised priority reorders by kind"        '[ "$(bash "$I" list --tsv | cut -f2 | tr "\n" " ")" = "$r2 $r4 $r3 $r1 " ]'
bash "$I" close "$r3" dropped
check "closed items move to archive"            '! bash "$I" list --tsv | cut -f2 | grep >/dev/null "^$r3$" && bash "$I" list --archive --tsv | cut -f2 | grep >/dev/null "^$r3$" && [ -f "$TMP/archive/$r3.md" ]'
check "dropped outcome recorded"                'grep >/dev/null "^status: dropped$" "$TMP/archive/$r3.md" && grep >/dev/null "^outcome: dropped$" "$TMP/archive/$r3.md"'
check "frontmatter intact after close"          '[ "$(grep -c "^---$" "$TMP/archive/$r3.md")" -eq 2 ]'
check "set finds items in any folder"           'bash "$I" set "$r3" note x && grep >/dev/null "^note: x$" "$TMP/archive/$r3.md"'
r6=$(bash "$I" add --kind read --title "Comment on emscripten #27831: \"leak\"" < <(pw x))
check "titles keep '#' and unescaped quotes"    'bash "$I" list --tsv | grep >/dev/null "	Comment on emscripten #27831: \"leak\"	"'
bash "$I" close "$r6" read
check "set on unknown id fails"                 '! bash "$I" set nope status done >/dev/null 2>&1'
r5=$(bash "$I" add --kind decide --title "Quote \"this\" & that/one" < <(pw x))
check "titles with quotes and specials survive" 'bash "$I" list | grep >/dev/null "this" && [ "$(grep -c "^---$" "$ROSALBITO_INBOX/other/$r5.md")" -eq 2 ]'

echo "inbox: posted / outbox / refresh (fake gh)"
GHFIX="$TMP/ghfix"; mkdir -p "$GHFIX" "$TMP/fakebin"; export GHFIX
cat > "$TMP/fakebin/gh" <<'EOF'
#!/usr/bin/env bash
# fake gh: `gh api [--paginate] <path> --jq <expr>` answered from $GHFIX/<path with / as _>.json
p="" q="."
while [ $# -gt 0 ]; do case "$1" in api|--paginate) shift ;; --jq) q="$2"; shift 2 ;; *) p="$1"; shift ;; esac; done
f="$GHFIX/$(printf '%s' "$p" | tr / _).json"
if [ -f "$f" ]; then jq -r "$q" "$f"; elif [[ "$p" == */comments || "$p" == */reviews ]]; then jq -r "$q" <<<'[]'; else exit 1; fi
EOF
chmod +x "$TMP/fakebin/gh"
G() { PATH="$TMP/fakebin:$PATH" ROSALBITO_GH_LOGIN=pedro bash "$I" "$@"; }
fx() { printf '%s' "$2" > "$GHFIX/$(printf '%s' "$1" | tr / _).json"; }
fx repos/me/x/issues/7 '{"state":"open","pull_request":{"merged_at":null},"user":{"login":"pedro"}}'
fx repos/me/x/issues/7/comments '[{"created_at":"2000-01-01T00:00:00Z","user":{"login":"guy"},"html_url":"u0","body":"old"},
  {"created_at":"2999-01-01T00:00:00Z","user":{"login":"guy"},"html_url":"u1","body":"looks good, one nit"},
  {"created_at":"2999-01-01T00:00:01Z","user":{"login":"pedro"},"html_url":"u2","body":"mine"},
  {"created_at":"2999-01-01T00:00:02Z","user":{"login":"ci[bot]"},"html_url":"u3","body":"green"}]'
fx repos/up/y/issues/9 '{"state":"open","pull_request":{"merged_at":null},"user":{"login":"guy"}}'
fx repos/up/y/issues/9/comments '[{"created_at":"2999-01-01T00:00:00Z","user":{"login":"dark"},"html_url":"v1","body":"to guy"},
  {"created_at":"2999-01-01T00:00:01Z","user":{"login":"dark"},"html_url":"v2","body":"@pedro could you rebase?"}]'
p1=$(bash "$I" add --kind ship-pr --title "Fix thing" < <(pw x))
G posted "$p1" https://github.com/me/x/pull/7 "https://github.com/up/y/pull/9#issuecomment-1"
check "posted moves to outbox"                  '[ -f "$TMP/outbox/$p1.md" ] && [ ! -f "$ROSALBITO_INBOX/other/$p1.md" ] && bash "$I" list --outbox --tsv | cut -f2 | grep >/dev/null "^$p1$"'
check "watch = thread urls, fragment stripped"  'grep >/dev/null "^watch: https://github.com/me/x/pull/7 https://github.com/up/y/pull/9$" "$TMP/outbox/$p1.md"'
G refresh >/dev/null
check "reply on our PR -> review-comment item"  'grep -l "^link: https://github.com/me/x/pull/7$" "$ROSALBITO_INBOX"/*/*.md | xargs grep >/dev/null "^kind: review-comment$"'
check "refresh items carry plain words"      'grep -l "^link: https://github.com/me/x/pull/7$" "$ROSALBITO_INBOX"/*/*.md | xargs grep >/dev/null "^## In plain words"'
check "reply lists guy, not us, bots or old"    'f=$(grep -l "^link: https://github.com/me/x/pull/7$" "$ROSALBITO_INBOX"/*/*.md); grep >/dev/null "@guy: u1" "$f" && ! grep >/dev/null "u0\|u2\|u3" "$f"'
check "mention on their thread -> inbox item"   'grep -l "^link: https://github.com/up/y/pull/9$" "$ROSALBITO_INBOX"/*/*.md | xargs grep >/dev/null "@dark: v2"'
check "other chatter is activity, not an item"  'grep >/dev/null "^activity: 1 new comment" "$TMP/outbox/$p1.md" && ! grep -rl "v1" "$ROSALBITO_INBOX" >/dev/null'
check "open PR stays in outbox"                 '[ -f "$TMP/outbox/$p1.md" ]'
n_before=$(ls "$ROSALBITO_INBOX/other" | wc -l)
G refresh >/dev/null
check "second refresh does not duplicate"       '[ "$(ls "$ROSALBITO_INBOX/other" | wc -l)" -eq "$n_before" ]'
fx repos/me/x/issues/7 '{"state":"closed","pull_request":{"merged_at":"2026-10-26T00:00:00Z"},"user":{"login":"pedro"}}'
G refresh >/dev/null
check "merged PR archives the outbox item"      '[ -f "$TMP/archive/$p1.md" ] && grep >/dev/null "^outcome: merged$" "$TMP/archive/$p1.md"'
old=$(bash "$I" add --kind read --title "Old note" < <(pw x)); sed -i.bak "s/^created: .*/created: 2000-01-01T00:00:00Z/" "$ROSALBITO_INBOX/other/$old.md" && rm "$ROSALBITO_INBOX/other/$old.md.bak"
fx repos/up/z/issues/3 '{"state":"closed","pull_request":null,"user":{"login":"x"}}'
gone=$(bash "$I" add --kind review-comment --title "Answer z" --link https://github.com/up/z/issues/3 < <(pw x))
G refresh --dry-run >/dev/null
check "dry run changes nothing"                 '[ -f "$ROSALBITO_INBOX/other/$old.md" ] && [ -f "$ROSALBITO_INBOX/other/$gone.md" ]'
G refresh >/dev/null
check "old reads expire to archive"             'grep >/dev/null "^outcome: expired$" "$TMP/archive/$old.md"'
check "closed upstream thread closes inbox item" 'grep >/dev/null "^outcome: upstream-closed$" "$TMP/archive/$gone.md"'
fx repos/up/w/issues/5 '{"state":"open","pull_request":{"merged_at":null},"user":{"login":"robobun"}}'
fx repos/up/w/issues/5/comments '[{"created_at":"2999-01-01T00:00:00Z","user":{"login":"dark"},"html_url":"w1","body":"lgtm"},
  {"created_at":"2999-01-01T00:00:01Z","user":{"login":"dark"},"html_url":"w2","body":"@pedro does yours overlap?"}]'
w1=$(G watch --title "robobun fix for listen" --repo up/w "https://github.com/up/w/pull/5#discussion_r1" </dev/null)
check "watch creates a watch item"              '[ -f "$TMP/watch/$w1.md" ] && grep >/dev/null "^kind: watch$" "$TMP/watch/$w1.md" && grep >/dev/null "^watch: https://github.com/up/w/pull/5$" "$TMP/watch/$w1.md"'
check "watch dedupes by thread"                 '[ "$(G watch --title "renamed" https://github.com/up/w/pull/5 </dev/null)" = "$w1" ] && [ "$(ls "$TMP/watch" | wc -l | tr -d " ")" -eq 1 ] && grep >/dev/null "renamed" "$TMP/watch/$w1.md"'
check "list --watch shows it, inbox does not"   'bash "$I" list --watch --tsv | cut -f2 | grep >/dev/null "^$w1$" && ! bash "$I" list --tsv | cut -f2 | grep >/dev/null "^$w1$"'
r7=$(bash "$I" add --kind read --title "Gap already has a PR" < <(pw x))
G watch "$r7" https://github.com/up/w/issues/6 >/dev/null
check "watch <id> moves an inbox item"          '[ -f "$TMP/watch/$r7.md" ] && [ ! -f "$ROSALBITO_INBOX/other/$r7.md" ] && grep >/dev/null "^status: watching$" "$TMP/watch/$r7.md"'
G refresh >/dev/null
check "mention on a watched thread -> inbox"    'grep -l "^link: https://github.com/up/w/pull/5$" "$ROSALBITO_INBOX"/*/*.md | xargs grep >/dev/null "@dark: w2"'
check "watch chatter is activity"               'grep >/dev/null "^activity: 1 new comment" "$TMP/watch/$w1.md" && ! grep -rl "w1$" "$ROSALBITO_INBOX" >/dev/null'
fx repos/up/v/issues/8 '{"state":"open","pull_request":{"merged_at":null},"user":{"login":"guy"}}'
w2=$(G watch --title "Guy's event loop" --then "send our waker fix PR" https://github.com/up/v/pull/8 </dev/null)
check "--then is stored on the watch"           'grep >/dev/null "^then: send our waker fix PR$" "$TMP/watch/$w2.md"'
fx repos/up/w/issues/5 '{"state":"closed","pull_request":{"merged_at":"2026-10-28T00:00:00Z"},"user":{"login":"robobun"}}'
fx repos/up/v/issues/8 '{"state":"closed","pull_request":{"merged_at":"2026-10-28T00:00:00Z"},"user":{"login":"guy"}}'
G refresh >/dev/null
check "merged watched PR archives the item"     '[ -f "$TMP/archive/$w1.md" ] && grep >/dev/null "^outcome: merged$" "$TMP/archive/$w1.md"'
check "no plan -> no inbox item on close"       '! grep -l "^link: https://github.com/up/w/pull/5$" "$ROSALBITO_INBOX"/*/*.md | xargs grep >/dev/null "^kind: decide$"'
check "plan fires a decide item when it lands"  'f=$(grep -l "^link: https://github.com/up/v/pull/8$" "$ROSALBITO_INBOX"/*/*.md) && grep >/dev/null "^kind: decide$" "$f" && grep >/dev/null "send our waker fix PR" "$f" && [ -f "$TMP/archive/$w2.md" ]'
echo "inbox: clean the outbox (fake gh)"
export ROSALBITO_INBOX="$TMP/cl/inbox"; C="$TMP/cl"; mkdir -p "$C/inbox"
fx repos/me/x/issues/1 '{"state":"open","user":{"login":"pedro"},"pull_request":{"merged_at":null}}'
fx repos/up/c/issues/2 '{"state":"open","user":{"login":"guy"},"pull_request":{"merged_at":null}}'
fx repos/up/c/issues/3 '{"state":"closed","user":{"login":"guy"},"pull_request":{"merged_at":"2026-01-01T00:00:00Z"}}'
fx repos/up/c/issues/4 '{"state":"closed","user":{"login":"guy"}}'
fx repos/me/x/issues/5 '{"state":"closed","user":{"login":"pedro"}}'
fx repos/me/x/issues/5/comments '[{"created_at":"2999-01-01T00:00:00Z","user":{"login":"sbc"},"html_url":"c5","body":"thanks"}]'
item() { local i; i=$(pw x | G add --kind ship-pr --title "$1"); shift; G posted "$i" "$@"; echo "$i"; }
old() { G set "$1" posted_at 2000-01-01T00:00:00Z; }
outc() { sed -n "s/^outcome: //p" "$C/archive/$1.md" 2>/dev/null; }
c_old=$(item "dup older" https://github.com/up/c/pull/2); c_new=$(item "dup newer" https://github.com/up/c/pull/2)
sed -i.bak "s/^created: .*/created: 2000-01-01T00:00:00Z/" "$C/outbox/$c_old.md"; rm -f "$C/outbox/$c_old.md.bak"
c_merged=$(item "merged" https://github.com/up/c/pull/3)
c_half=$(item "one thread open" https://github.com/up/c/pull/3 https://github.com/up/c/pull/2 https://github.com/me/x/pull/1); old "$c_half"
c_issue=$(item "closed issue" https://github.com/up/c/issues/4)
c_reply=$(item "unread reply" https://github.com/me/x/pull/5)
c_own=$(item "our open pr" https://github.com/me/x/pull/1); old "$c_own"
c_stale=$(item "nobody answered" "https://github.com/up/c/issues/4#issuecomment-1" https://github.com/up/c/pull/2); old "$c_stale"
c_fresh=$(item "fresh comment" "https://github.com/up/c/pull/2#issuecomment-2" https://github.com/up/c/issues/4)
c_gone=$(item "thread unreadable" https://github.com/up/nope/pull/9); old "$c_gone"
c_nothread=$(pw x | G add --kind read --title "no thread"); G posted "$c_nothread" https://example.com/post
check "posted records when"                     'grep >/dev/null "^posted_at: 20" "$C/outbox/$c_fresh.md"'
seen_before=$(sed -n "s/^last_seen: //p" "$C/outbox/$c_reply.md")
G clean --dry-run > "$C/dry.txt"
check "dry run moves nothing"                   '[ ! -e "$C/archive" ] && grep >/dev/null "^archive $c_merged (merged)$" "$C/dry.txt" && grep >/dev/null "dry run" "$C/dry.txt"'
G clean > "$C/run.txt"
check "duplicate keeps the newest post"         '[ "$(outc "$c_old")" = superseded ] && [ -f "$C/outbox/$c_new.md" ]'
check "merged and closed threads are archived"  '[ "$(outc "$c_merged")" = merged ] && [ "$(outc "$c_issue")" = closed ]'
check "an open thread of ours keeps the item"   '[ -f "$C/outbox/$c_half.md" ] && [ -f "$C/outbox/$c_own.md" ]'
check "unread reply holds a closed thread"      '[ -f "$C/outbox/$c_reply.md" ] && grep >/dev/null "keep    $c_reply (unread reply" "$C/run.txt"'
check "clean leaves last_seen for refresh"      '[ "$(sed -n "s/^last_seen: //p" "$C/outbox/$c_reply.md")" = "$seen_before" ]'
check "unanswered old comment is archived"      '[ "$(outc "$c_stale")" = quiet ]'
check "a recent comment waits"                  '[ -f "$C/outbox/$c_fresh.md" ]'
check "unreadable thread is kept"               '[ -f "$C/outbox/$c_gone.md" ] && grep >/dev/null "keep    $c_gone (could not read" "$C/run.txt"'
check "item with no thread is kept"             '[ -f "$C/outbox/$c_nothread.md" ]'
check "clean raises no inbox items"             '[ -z "$(find "$C/inbox" -name "*.md")" ]'
check "archived items keep their body"          'grep >/dev/null "^## In plain words" "$C/archive/$c_stale.md"'
check "a second clean changes nothing"          '[ "$(G clean | grep -c "^archive ")" = 0 ]'
check "stale days can be set"                   'ROSALBITO_OUTBOX_STALE_DAYS=0 G clean --dry-run | grep >/dev/null "^archive $c_fresh (quiet)$"'
[ -d "$TMP/bin" ] || { mkdir -p "$TMP/bin"; printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/launchctl"; chmod +x "$TMP/bin/launchctl"; }
mkdir -p "$TMP/clhome"; CP="$TMP/clhome/Library/LaunchAgents/com.rosalbito.outbox-clean.plist"; CS="$TMP/clhome/rh/outbox-clean"
T() { HOME="$TMP/clhome" ROSALBITO_HOME="$TMP/clhome/rh" PATH="$TMP/bin:$PATH" bash "$I" clean "$@" >/dev/null 2>&1; }
T --install-timer
check "timer is weekly and runs a copy"         'grep >/dev/null "<key>Weekday</key>" "$CP" && grep -F >/dev/null "<string>$CS/scripts/inbox.sh</string>" "$CP" && grep -F >/dev/null "<string>$ROSALBITO_INBOX</string>" "$CP" && [ -f "$CS/config/oss.yaml" ]'
T --remove-timer
check "remove-timer removes plist and copy"     '[ ! -e "$CP" ] && [ ! -e "$CS" ]'
mkdir -p "$CS" && echo keep > "$CS/user-file"
check "timer refuses a dir it did not create"   '! T --install-timer && [ -f "$CS/user-file" ]'

echo "inbox project groups"
export ROSALBITO_INBOX="$TMP/areas/inbox"
AF="$TMP/areas"
area() { cat "$AF/$2/$1.md" "$AF/$2"/*/"$1.md" 2>/dev/null | sed -n "s/^area: //p"; }
a1=$(pw x | bash "$I" add --kind read --title "Em" --repo emscripten-core/emscripten --priority P2)
a2=$(pw x | bash "$I" add --kind read --title "Wr" --repo cloudflare/workers-rs --priority P0)
a3=$(pw x | bash "$I" add --kind read --title "Lo" --repo local/tokio-workers-research --priority P3)
a4=$(pw x | bash "$I" add --kind read --title "Un" --repo nobody/nothing --priority P1)
a5=$(pw x | bash "$I" add --kind read --title "Bl" --priority P3)
a6=$(pw x | bash "$I" add --kind read --title "Ov" --repo nobody/nothing --area turborepo --priority P3)
check "area comes from the repo"                '[ "$(area "$a1" inbox) $(area "$a2" inbox) $(area "$a3" inbox)" = "emscripten cf-workers cf-workers" ]'
check "no match or no repo is other"            '[ "$(area "$a4" inbox) $(area "$a5" inbox)" = "other other" ]'
check "--area overrides the repo"               '[ "$(area "$a6" inbox)" = turborepo ]'
check "groups with counts, most urgent first"   '[ "$(bash "$I" list | grep -v "^P[0-3]\|id=\|^$" | tr "\n" ";")" = "cf-workers (2);other (2);emscripten (1);turborepo (1);" ]'
check "priority holds inside a group"           'bash "$I" list | grep -A4 "^cf-workers" | grep "^P" | cut -c1-2 | tr "\n" " " | grep >/dev/null "^P0 P3 $"'
check "list --area shows one project"           '[ "$(bash "$I" list --area emscripten --tsv | cut -f2)" = "$a1" ]'
check "list --area on nothing is empty"         'bash "$I" list --area nope | grep >/dev/null "inbox/nope empty"'
check "tsv ends with the area, order unchanged" '[ "$(bash "$I" list --tsv | head -1 | cut -f2,8 | tr "\t" " ")" = "$a2 cf-workers" ]'
check "watch items get an area"                 'w3=$(G watch --title "em watch" --repo emscripten-core/emscripten https://github.com/up/w/pull/70 </dev/null) && [ "$(area "$w3" watch)" = emscripten ]'
check "new items land in their project folder"  '[ -f "$AF/inbox/emscripten/$a1.md" ] && [ -f "$AF/inbox/cf-workers/$a3.md" ] && [ -f "$AF/inbox/other/$a5.md" ] && [ -f "$AF/inbox/turborepo/$a6.md" ]'
check "show finds an item inside a folder"      'bash "$I" show "$a1" | grep >/dev/null "title: \"Em\""'
check "an id is not reused across folders"      'a7=$(pw x | bash "$I" add --kind read --title "Em" --repo nobody/nothing) && [ "$a7" != "$a1" ] && [ -f "$AF/inbox/other/$a7.md" ]'
check "same link matches across folders"        'a8=$(pw x | bash "$I" add --kind read --title "Li" --link https://x/pull/80 --repo cloudflare/workerd) && [ "$(pw y | bash "$I" add --kind read --title "Li2" --link https://x/pull/80)" = "$a8" ] && [ "$(grep -l "^link: https://x/pull/80$" "$AF"/inbox/*/*.md | wc -l | tr -d " ")" -eq 1 ]'
check "--area refuses a path"                   '! pw x | bash "$I" add --kind read --title "Tr" --area ../evil >/dev/null 2>&1 && [ ! -e "$AF/evil" ]'
check "set area refuses a path"                 '! bash "$I" set "$a1" area ../evil 2>/dev/null && [ -f "$AF/inbox/emscripten/$a1.md" ]'
a9=$(pw x | bash "$I" add --kind read --title "Mv" --repo oven-sh/bun)
check "set area moves it, keeps the old folder"  'bash "$I" set "$a9" area cf-workers && [ -f "$AF/inbox/cf-workers/$a9.md" ] && [ -d "$AF/inbox/bun" ]'
b1=$(pw x | bash "$I" add --kind read --title "Ps" --repo oven-sh/bun)
check "posting keeps the project folder"        'G posted "$b1" https://github.com/up/w/pull/71 && [ -f "$AF/outbox/$b1.md" ] && [ -d "$AF/inbox/bun" ]'
check "only inbox gets project folders"         '[ -z "$(find "$AF/outbox" "$AF/watch" -mindepth 1 -type d)" ]'
mv "$AF/inbox/other/$a4.md" "$AF/inbox/$a4.md"
sed -i.bak "/^area:/d" "$AF/inbox/emscripten/$a1.md" "$AF/inbox/$a4.md"; rm -f "$AF"/inbox/*.bak "$AF"/inbox/*/*.bak
sed -i.bak "s/^area: .*/area: turborepo/" "$AF/inbox/cf-workers/$a2.md"; rm -f "$AF"/inbox/*/*.bak
before=$(sed -n "s/^updated: //p" "$AF/inbox/emscripten/$a1.md")
check "old items without the field still group" 'bash "$I" list --area emscripten --tsv | cut -f2 | grep >/dev/null "^$a1$"'
check "areas fills missing ones, files strays"  '[ "$(bash "$I" areas)" = "2 item(s) updated, 2 moved" ] && [ "$(area "$a1" inbox) $(area "$a2" inbox)" = "emscripten turborepo" ] && [ -f "$AF/inbox/other/$a4.md" ] && [ -f "$AF/inbox/turborepo/$a2.md" ]'
check "areas leaves updated alone, stays valid" '[ "$(sed -n "s/^updated: //p" "$AF/inbox/emscripten/$a1.md")" = "$before" ] && [ "$(grep -c "^---$" "$AF/inbox/emscripten/$a1.md")" -eq 2 ]'
check "areas is idempotent"                     '[ "$(bash "$I" areas)" = "0 item(s) updated, 0 moved" ]'
check "the areas block does not disturb oss-detect" '(cd "$TMP" && bash "$S/oss-detect.sh" >/dev/null 2>&1; [ $? -le 1 ])'
check "--help stops at the header"              '! bash "$I" --help | grep >/dev/null "set -euo" && bash "$I" --help | grep >/dev/null "ROSALBITO_INBOX overrides"'
export ROSALBITO_INBOX="$TMP/inbox"
echo "session records"
SS="$S/session.sh"
SD="$TMP/sessions"
check "save needs a session id"                 '! (unset CLAUDE_CODE_SESSION_ID; pw x | bash "$SS" save --title t >/dev/null 2>&1)'
check "save refuses a body without plain words" '! echo "jargon" | CLAUDE_CODE_SESSION_ID=s1 bash "$SS" save --title t >/dev/null 2>&1'
o1=$(bash "$I" add --kind ship-pr --title "Waker fix" < <(pw x)); G posted "$o1" "https://github.com/up/t/issues/33#issuecomment-9" >/dev/null
s1=$(pw "worked on the waker bug" | CLAUDE_CODE_SESSION_ID=sess-1 bash "$SS" save --title "Tokio waker issue" --repo up/t --items "$o1")
check "save writes a record with resume info"   '[ -f "$SD/$s1.md" ] && grep >/dev/null "^session_id: sess-1$" "$SD/$s1.md" && grep >/dev/null "claude --resume sess-1" "$SD/$s1.md" && grep >/dev/null "^cwd: $PWD$" "$SD/$s1.md"'
check "items link back to the record"           'grep >/dev/null "^context: $SD/$s1.md$" "$TMP/outbox/$o1.md"'
check "items add their threads to the watch"    'grep >/dev/null "^watch: https://github.com/up/t/issues/33$" "$SD/$s1.md"'
s1b=$(pw "later: fix PR exists" | CLAUDE_CODE_SESSION_ID=sess-1 bash "$SS" save --title "Tokio waker issue" --watch https://github.com/up/t/pull/37)
check "same session saves in place, lists merge" '[ "$s1b" = "$s1" ] && [ "$(ls "$SD" | wc -l | tr -d " ")" -eq 1 ] && grep >/dev/null "later: fix PR" "$SD/$s1.md" && grep >/dev/null "^watch: https://github.com/up/t/issues/33 https://github.com/up/t/pull/37$" "$SD/$s1.md" && grep >/dev/null "^repo: up/t$" "$SD/$s1.md"'
s2=$(pw "other work" | CLAUDE_CODE_SESSION_ID=sess-2 bash "$SS" save --title "Bun net gaps" --repo oven/bun)
check "find by thread (pull vs issues, fragment)" '[ "$(bash "$SS" find "https://github.com/up/t/pull/33#x" | cut -f1)" = "$s1" ]'
check "find does not match a longer number"     '[ -z "$(bash "$SS" find https://github.com/up/t/issues/3)" ]'
check "find by repo and by text"                '[ "$(bash "$SS" find oven/bun | cut -f1)" = "$s2" ] && [ "$(bash "$SS" find "fix PR exists" | cut -f1)" = "$s1" ]'
check "resume prints the command"               'bash "$SS" resume "$s1" | grep >/dev/null "claude --resume sess-1$"'
fx repos/up/t/issues/33 '{"state":"open","pull_request":null,"user":{"login":"pedro"}}'
fx repos/up/t/issues/33/comments '[{"created_at":"2999-01-01T00:00:00Z","user":{"login":"dark"},"html_url":"t1","body":"can you test the fix?"}]'
G refresh >/dev/null
check "a reply item points at the old session"  'f=$(grep -l "^link: https://github.com/up/t/issues/33$" "$ROSALBITO_INBOX"/*/*.md) && grep >/dev/null "Earlier sessions on this thread" "$f" && grep >/dev/null "claude --resume sess-1" "$f"'
unset ROSALBITO_INBOX GHFIX

echo "oss-detect"
O="$S/oss-detect.sh"
mkdir -p "$TMP/oss/fork" "$TMP/oss/plain" "$TMP/oss/research/sub"
(cd "$TMP/oss/fork" && git init -q . && git remote add origin https://github.com/someone/turborepo.git && git remote add upstream git@github.com:vercel/turborepo.git)
(cd "$TMP/oss/plain" && git init -q . && git remote add origin https://github.com/someone/app.git)
out="$(bash "$O" "$TMP/oss/fork")"; rc=$?
check "fork with upstream remote is OSS"        '[ $rc -eq 0 ] && echo "$out" | grep >/dev/null "^upstream=vercel/turborepo$" && echo "$out" | grep >/dev/null "^vault_dir=$HOME/Projects/obsidian-vault/turborepo$"'
check "owner/* pattern matches"                 '(cd "$TMP/oss/plain" && git remote add up2 https://github.com/cloudflare/workerd) && bash "$O" "$TMP/oss/plain" | grep >/dev/null "^upstream=cloudflare/workerd$"'
(cd "$TMP/oss/plain" && git remote remove up2)
check "unrelated repo is not OSS"               '[ "$(bash "$O" "$TMP/oss/plain")" = "oss=0" ] && ! bash "$O" "$TMP/oss/plain" >/dev/null'
mkdir -p .agent/context && printf 'vault: %s\ninbox: oss/inbox\ngit_identity: P <p@x>\nrepos:\n  x/y: z\npaths:\n  %s: research  # a workspace\n' "$TMP/v" "$TMP/oss/research" > .agent/context/oss.yaml
check "context override + path match (subdir)" 'bash "$O" "$TMP/oss/research/sub" | grep >/dev/null "^vault_dir=$TMP/v/research$"'
check "identity mismatch reported"              'bash "$O" "$TMP/oss/research/sub" | grep >/dev/null "^identity_ok=0$"'
rm .agent/context/oss.yaml

echo "prune (artifacts and tmp only: caches are the real machine's)"
# outside $TMP (a git repo, so every project in it would look fresh); resolved, as --root resolves
PRB="$(cd "$(mktemp -d)" && pwd -P)"; trap 'rm -rf "$TMP" "$PRB"' EXIT
P="$S/prune.sh"; PR="$PRB/prune"; export ROSALBITO_CLAUDE_TMP="$TMP/ctmp"
old() { find "$@" -exec touch -t 202001010000 {} +; }
mkdir -p "$PR/old/node_modules/x" "$PR/old/target/debug" "$PR/new/node_modules/y" "$PR/notcargo/target" "$PR/fixture/node_modules/z"
for p in old new fixture; do echo '{}' > "$PR/$p/package.json"; done
echo bin > "$PR/old/node_modules/x/i.js"; echo o > "$PR/old/target/debug/a.o"; touch "$PR/old/target/CACHEDIR.TAG"
echo bin > "$PR/new/node_modules/y/i.js"; echo o > "$PR/notcargo/target/out.txt"; echo f > "$PR/fixture/node_modules/z/i.js"
(cd "$PR/fixture" && git init -q . && git add . && git -c user.email=t@t -c user.name=t commit -qm fixture)
old "$PR/old" "$PR/notcargo" "$PR/fixture"
mkdir -p "$TMP/ctmp/old-sess" "$TMP/ctmp/new-sess"; echo x > "$TMP/ctmp/old-sess/f"; echo y > "$TMP/ctmp/new-sess/f"; old "$TMP/ctmp/old-sess"
out="$(bash "$P" --only artifacts --root "$PR" 2>&1)"
check "dry run lists stale node_modules and target" 'echo "$out" | grep >/dev/null "would free .*$PR/old/node_modules$" && echo "$out" | grep >/dev/null "would free .*$PR/old/target$"'
check "dry run deletes nothing"                 '[ -d "$PR/old/node_modules" ] && [ -d "$PR/old/target" ]'
check "fresh, non-cargo and git-tracked are not listed" '! echo "$out" | grep >/dev/null -e "$PR/new/" -e "$PR/notcargo/" -e "$PR/fixture/"'
bash "$P" --apply --only artifacts --root "$PR" >/dev/null 2>&1
check "--apply removes only the stale artifacts" '[ ! -e "$PR/old/node_modules" ] && [ ! -e "$PR/old/target" ] && [ -f "$PR/old/package.json" ] && [ -d "$PR/new/node_modules" ] && [ -d "$PR/notcargo/target" ] && [ -d "$PR/fixture/node_modules" ]'
check "--apply logs and stamps"                 'jq -e ".mode==\"apply\" and .items==2 and .freed_kb>0" <(tail -1 "$ROSALBITO_HOME/prune.jsonl") >/dev/null && [ -s "$ROSALBITO_HOME/prune.last" ]'
bash "$P" --apply --only tmp >/dev/null 2>&1
check "tmp: old Claude scratch goes, recent stays" '[ ! -e "$TMP/ctmp/old-sess" ] && [ -f "$TMP/ctmp/new-sess/f" ]'
reset_old_sess() { mkdir -p "$TMP/ctmp/old-sess" && echo x > "$TMP/ctmp/old-sess/f" && old "$TMP/ctmp/old-sess"; }
reset_old_sess; date +%s > "$ROSALBITO_HOME/prune.last"
ROSALBITO_PRUNE=1 bash "$P" --auto --only tmp >/dev/null 2>&1
check "--auto: no-op right after a prune"        '[ -e "$TMP/ctmp/old-sess" ]'
echo $(( $(date +%s) - 8*86400 )) > "$ROSALBITO_HOME/prune.last"
bash "$P" --auto --only tmp >/dev/null 2>&1
check "--auto: ROSALBITO_PRUNE=0 is off"         '[ -e "$TMP/ctmp/old-sess" ]'
ROSALBITO_PRUNE=1 bash "$P" --auto --only tmp >/dev/null 2>&1
check "--auto: prunes once interval_days passed" '[ ! -e "$TMP/ctmp/old-sess" ] && [ "$(tail -1 "$ROSALBITO_HOME/prune.jsonl" | jq -r .mode)" = auto ]'
printf 'min_free_gb: 999999999\n' > "$ROSALBITO_HOME/prune.yaml"
reset_old_sess; echo $(( $(date +%s) - 3600 )) > "$ROSALBITO_HOME/prune.last"
ROSALBITO_PRUNE=1 bash "$P" --auto --only tmp >/dev/null 2>&1
check "--auto: low disk still waits 6h"          '[ -e "$TMP/ctmp/old-sess" ]'
echo $(( $(date +%s) - 7*3600 )) > "$ROSALBITO_HOME/prune.last"
ROSALBITO_PRUNE=1 bash "$P" --auto --only tmp >/dev/null 2>&1
check "--auto: low disk prunes before interval"  '[ ! -e "$TMP/ctmp/old-sess" ]'
rm "$ROSALBITO_HOME/prune.yaml"
git init -q --bare "$TMP/prune-remote.git"
(cd "$PR" && git clone -q "$TMP/prune-remote.git" main 2>/dev/null && cd main && echo a > a \
  && git add a && GIT_COMMITTER_DATE=2020-01-01T00:00:00 git -c user.email=t@t -c user.name=t commit -qm a --date=2020-01-01T00:00:00 \
  && git push -q -u origin HEAD 2>/dev/null && git worktree add -q -b wt "$PR/wt" && git -C "$PR/wt" push -q -u origin wt 2>/dev/null)
out="$(bash "$P" --apply --only tmp --root "$PR" 2>&1)"
check "idle clean pushed worktree is only suggested" 'echo "$out" | grep >/dev/null "worktree remove $PR/wt$" && [ -f "$PR/wt/a" ]'
check "--only rejects an unknown class"         '! bash "$P" --only everything >/dev/null 2>&1'
check "init-run starts the auto prune unless off" 'grep >/dev/null "ROSALBITO_PRUNE:-1}\" = 0 ] || (nohup bash \"\$SKILL_DIR/scripts/prune.sh\" --auto" "$S/init-run.sh"'
unset ROSALBITO_CLAUDE_TMP

echo "peer sessions (fake transcripts)"
PS="$S/peers.sh"; PH="$SKILL_DIR/hooks/peers-hook.sh"
PW="$TMP/work"; mkdir -p "$PW" "$TMP/other" "$TMP/.agent/context"
printf 'roots:\n  - %s\ndays: 14\nbrief_max: 8\nactive_minutes: 60\nmax_active: 1\nnotice_hours: 24\n' "$PW" > "$TMP/.agent/context/peers.yaml"
PJ="$CLAUDE_PROJECTS_DIR/-tmp-work"; mkdir -p "$PJ/bbbb2222-0000-0000-0000-000000000002/subagents"
NOW=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
pu() { jq -nc --arg c "$1" --arg w "$2" --arg t "$NOW" '{type:"user",timestamp:$t,cwd:$w,isSidechain:false,message:{role:"user",content:$c}}'; }
pa() { jq -nc --arg c "$1" --arg w "$2" --arg t "$NOW" '{type:"assistant",timestamp:$t,cwd:$w,isSidechain:false,message:{role:"assistant",content:[{type:"text",text:$c}]}}'; }
pw_() { jq -nc --arg p "$1" --arg w "$2" --arg n "${3:-Write}" --argjson s "${4:-false}" --arg t "$NOW" '{type:"assistant",timestamp:$t,cwd:$w,isSidechain:$s,message:{role:"assistant",content:[{type:"tool_use",name:$n,input:{file_path:$p}}]}}'; }
A="$PJ/aaaa1111-0000-0000-0000-000000000001.jsonl"; B="$PJ/bbbb2222-0000-0000-0000-000000000002.jsonl"
{ jq -nc '{type:"ai-title",aiTitle:"Reviewer of the eval"}'; pu "review the rubric" "$PW"; echo 'not json {'
  pu "<command-name>/x</command-name>" "$PW"; pw_ "$PW/notes.md" "$PW"; pa "I reviewed it" "$PW"; pu "now the tests" "$PW"; pa "tests look fine" "$PW"; } > "$A"
{ jq -nc '{type:"ai-title",aiTitle:"zzz"}'; jq -nc '{type:"custom-title",customTitle:"Notetaker"}'
  pu "take notes" "$TMP/elsewhere"; pw_ "$PW/notes.md" "$TMP/elsewhere" Edit; } > "$B"
pw_ "$PW/sub.md" "$TMP/elsewhere" Write true > "$PJ/bbbb2222-0000-0000-0000-000000000002/subagents/agent-1.jsonl"
{ pu "other work" "$TMP/other"; pw_ "$TMP/other/x.md" "$TMP/other"; } > "$PJ/cccc3333-0000-0000-0000-000000000003.jsonl"
{ pu "old work" "$PW"; } > "$PJ/dddd4444-0000-0000-0000-000000000004.jsonl"; touch -t 202001010000 "$PJ/dddd4444-0000-0000-0000-000000000004.jsonl"
{ pu "me" "$PW"; pw_ "$PW/notes.md" "$PW"; } > "$PJ/eeee5555-0000-0000-0000-000000000005.jsonl"
export CLAUDE_CODE_SESSION_ID=eeee5555-0000-0000-0000-000000000005
L=$(cd "$PW" && bash "$PS" list)
check "list: peers under the root, by cwd or by a file written" 'echo "$L" | grep >/dev/null "^aaaa1111" && echo "$L" | grep >/dev/null "^bbbb2222"'
check "list: other roots, old sessions and self left out" '! echo "$L" | grep >/dev/null "^cccc3333\|^dddd4444\|^eeee5555"'
check "list: custom title wins over the generated one" 'echo "$L" | grep >/dev/null "Notetaker" && ! echo "$L" | grep >/dev/null zzz'
check "list: subagent writes count for their session" 'echo "$L" | grep >/dev/null "wrote 1x sub.md"'
check "list: first/last prompt, commands and bad lines skipped" 'echo "$L" | grep >/dev/null "first: review the rubric" && echo "$L" | grep >/dev/null "last:  now the tests" && ! echo "$L" | grep >/dev/null "command-name"'
check "list: shared file names every writer, self included" 'echo "$L" | grep -A3 "^  notes.md" | grep >/dev/null "this session" && echo "$L" | grep -A3 "^  notes.md" | grep >/dev/null "aaaa1111 Reviewer"'
check "summaries are cached by size and mtime" '[ -f "$ROSALBITO_HOME/peers/cache/aaaa1111-0000-0000-0000-000000000001.json" ] && [ "$(cd "$PW" && bash "$PS" list)" = "$L" ]'
check "role: none yet, then set, then shown to peers" '[ -z "$(bash "$PS" role)" ] && bash "$PS" role reviewer --session aaaa1111-0000-0000-0000-000000000001 >/dev/null && (cd "$PW" && bash "$PS" brief) | grep >/dev/null "aaaa1111 \[reviewer\] \"Reviewer of the eval\""'
check "role: one line per session, replaced"  'bash "$PS" role lead --session aaaa1111-0000-0000-0000-000000000001 >/dev/null && [ "$(grep -c ^aaaa1111 "$ROSALBITO_HOME/peers/roles.tsv")" = 1 ] && [ "$(bash "$PS" role --session aaaa1111-0000-0000-0000-000000000001)" = lead ]'
check "role: refuses more than one word"      '! bash "$PS" role "two words" 2>/dev/null'
Bf=$(cd "$PW" && bash "$PS" brief)
check "brief: counts, shared files, active limit" 'echo "$Bf" | head -1 | grep >/dev/null "last 14d: 2, 2 active" && echo "$Bf" | grep >/dev/null "^- notes.md ← " && echo "$Bf" | grep >/dev/null "prefer resuming"'
check "brief: nothing when there are no peers" '[ -z "$(bash "$PS" brief --root "$TMP/other" --self cccc3333-0000-0000-0000-000000000003)" ]'
Sh=$(bash "$PS" show aaaa1111 --n 1)
check "show: resume command and the last exchange only" 'echo "$Sh" | grep -F >/dev/null "resume: cd $PW && claude --resume aaaa1111-0000-0000-0000-000000000001" && echo "$Sh" | grep >/dev/null "^> now the tests" && echo "$Sh" | grep >/dev/null "tests look fine" && ! echo "$Sh" | grep >/dev/null "review the rubric"'
check "show: refuses a non-id and an unknown id" '! bash "$PS" show ../x 2>/dev/null && ! bash "$PS" show ffff 2>/dev/null'
check "who: other writers of a file, not self"  '[ "$(bash "$PS" who "$PW/notes.md" | cut -c1-8 | sort | tr "\n" " ")" = "aaaa1111 bbbb2222 " ]'
check "root: longest configured root, or none" '[ "$(cd "$PW" && bash "$PS" root "$PW/deep/er")" = "$PW" ] && ! (cd "$PW" && bash "$PS" root "$TMP/other")'
hk() { (cd "$PW" && printf '%s' "$1" | bash "$PH"); }
H1=$(hk "{\"hook_event_name\":\"SessionStart\",\"session_id\":\"new-1\",\"cwd\":\"$PW\"}")
check "hook: brief at session start under a root" 'echo "$H1" | jq -r .hookSpecificOutput.additionalContext | grep >/dev/null "aaaa1111" && echo "$H1" | jq -e ".hookSpecificOutput.hookEventName == \"SessionStart\"" >/dev/null'
check "hook: silent outside the roots"          '[ -z "$(hk "{\"hook_event_name\":\"SessionStart\",\"session_id\":\"new-1\",\"cwd\":\"$TMP/other\"}")" ]'
E="{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"new-1\",\"tool_name\":\"Edit\",\"tool_input\":{\"file_path\":\"$PW/notes.md\"}}"
H2=$(hk "$E")
check "hook: after an edit, names the other writers" 'echo "$H2" | jq -r .hookSpecificOutput.additionalContext | grep >/dev/null "bbbb2222 Notetaker"'
check "hook: once per file per session"         '[ -z "$(hk "$E")" ]'
check "hook: silent for a file nobody else writes" '[ -z "$(hk "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"new-1\",\"tool_input\":{\"file_path\":\"$PW/fresh.md\"}}")" ]'
check "hook: garbage in, nothing out, exit 0"   'out=$(echo "not json" | bash "$PH"); [ $? -eq 0 ] && [ -z "$out" ]'
PHOME="$TMP/peershome"; mkdir -p "$PHOME/.claude"
echo '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"\"/x/rosalbito-guard.sh\""}]}]},"permissions":{"allow":["Bash(ls)"]}}' > "$PHOME/.claude/settings.json"
pi() { HOME="$PHOME" bash "$PS" "$@" 2>&1; }
pi install-hooks >/dev/null
check "install-hooks: both events, guard and permissions kept" 'jq -e "(.hooks.SessionStart[0].hooks[0].command | contains(\"peers-hook.sh\")) and (.hooks.PostToolUse[0].matcher == \"Write|Edit|MultiEdit|NotebookEdit\") and (.hooks.PreToolUse[0].hooks[0].command == \"\\\"/x/rosalbito-guard.sh\\\"\") and (.permissions.allow[0] == \"Bash(ls)\")" "$PHOME/.claude/settings.json" >/dev/null'
check "install-hooks: idempotent"               'pi install-hooks | grep >/dev/null "nothing to change" && [ "$(jq "[.hooks[][] | .hooks[] | select(.command | contains(\"peers-hook\"))] | length" "$PHOME/.claude/settings.json")" = 2 ]'
pi uninstall-hooks >/dev/null
check "uninstall-hooks: removes only ours"      'jq -e "(.hooks | keys) == [\"PreToolUse\"]" "$PHOME/.claude/settings.json" >/dev/null && ls "$PHOME/.claude/" | grep >/dev/null "settings.json.bak"'
check "plugin registers the peers hook"         'jq -e "(.hooks.SessionStart[0].hooks[0].command | endswith(\"peers-hook.sh\")) and (.hooks.PostToolUse[0].hooks[0].command | endswith(\"peers-hook.sh\"))" "$HERE/hooks/hooks.json" >/dev/null && [ -x "$PH" ] && [ -x "$PS" ]'
unset CLAUDE_CODE_SESSION_ID

echo "packaging (for details run each script directly)"
check "plugin hook: guard via hooks/hooks.json"  'bash "$HERE/tests/plugin-hook.sh" >/dev/null 2>&1'
check "standalone install.sh in a throwaway HOME" 'bash "$HERE/tests/standalone-install.sh" >/dev/null 2>&1'
check "plugin manifests name the rosalbito plugin" 'jq -e ".name==\"rosalbito\"" "$HERE/.claude-plugin/plugin.json" >/dev/null && jq -e ".plugins[0].name==\"rosalbito\"" "$HERE/.claude-plugin/marketplace.json" >/dev/null'

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
