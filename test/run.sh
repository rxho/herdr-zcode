#!/usr/bin/env bash
# Isolated test for rxho.herdr-zcode: temp settings file, fake herdr, temp DB.
# Never touches ~/.zcode or a running herdr server.
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d /tmp/rxho-herdr-zcode-test.XXXXXX)"
CFG="$T/config"; BIN="$T/bin"; mkdir -p "$CFG" "$BIN"
SETTINGS="$T/setting.json"; DB="$T/db.sqlite"; LOG="$T/reports.log"
export ZCODE_CLI_SETTINGS_FILE="$SETTINGS" ZCODE_SESSION_DB_PATH="$DB"
export HERDR_PLUGIN_ROOT="$REPO" HERDR_PLUGIN_CONFIG_DIR="$CFG"
export HERDR_BIN_PATH="$BIN/herdr"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  ok   $1"; else fail=$((fail+1)); echo "  FAIL $1"; echo "         got:  $2"; echo "         want: $3"; fi; }
# fake herdr: one line per invocation
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\n' "$LOG" > "$BIN/herdr"; chmod +x "$BIN/herdr"
export PATH="$BIN:$PATH"
manage() { node "$REPO/scripts/manage_hooks.js" "$@"; }
# report <payload> [pane]
report() { printf '%s' "$1" | HERDR_ENV=1 HERDR_PANE_ID="${2:-w1:p1}" node "$CFG/herdr_agent_state.js"; }
line() { sed -n "${1}p" "$LOG" | sed -E 's/--seq [0-9]+/--seq N/'; }
state() { grep -o -- '--state [a-z]*' "$LOG"; }
seqs() { grep -o -- '--seq [0-9]*' "$LOG" | awk '{print $2}'; }
summary() { node -e '
const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));const e=s.hooks.events;
const own=g=>g.hooks.some(h=>String(h.args).includes("herdr_agent_state"));
console.log(Object.entries(e).map(([k,v])=>k+"="+v.length).join(" ")+" enabled="+s.hooks.enabled
 +" target="+(e.Stop.find(own)||{hooks:[{}]}).hooks[0].args
 +" others="+e.Stop.filter(g=>!own(g)).length+" plugins="+JSON.stringify(s.plugins));' "$SETTINGS"; }
sql() { node -e 'const {DatabaseSync}=require("node:sqlite");const db=new DatabaseSync(process.argv[1]);db.exec(process.argv[2]);db.close()' "$DB" "$1"; }

echo "== install"
manage install >/dev/null 2>&1
check "7 events with one hook, hooks enabled, reporter in config dir" "$(summary)" \
"SessionStart=1 UserPromptSubmit=1 PreToolUse=1 PermissionRequest=1 PostToolUse=1 PostToolUseFailure=1 Stop=1 enabled=true target=$CFG/herdr_agent_state.js others=0 plugins=undefined"
first="$(summary)"; manage install >/dev/null 2>&1
check "re-install is idempotent" "$(summary)" "$first"
check "status reports installed" "$(manage status 2>&1 | tail -1)" "state: installed — restart zcode sessions to pick the hooks up"
node -e 'const f=process.argv[1];const s=JSON.parse(require("fs").readFileSync(f,"utf8"));s.plugins={x:1};s.hooks.events.Stop.push({hooks:[{type:"process",command:"other",args:["y"]}]});require("fs").writeFileSync(f,JSON.stringify(s,null,2))' "$SETTINGS"
manage install >/dev/null 2>&1
check "unrelated settings and foreign hooks survive a re-install" "$(summary)" "SessionStart=1 UserPromptSubmit=1 PreToolUse=1 PermissionRequest=1 PostToolUse=1 PostToolUseFailure=1 Stop=2 enabled=true target=$CFG/herdr_agent_state.js others=1 plugins={\"x\":1}"

echo "== reporter: reports and their shape"
: > "$LOG"
report '{"hook_event_name":"SessionStart","session_id":"s1"}'
check "SessionStart: idle report, then the session report" "$(wc -l < "$LOG" | tr -d ' ') / $(line 1)" \
"2 / pane report-agent w1:p1 --source zcode-herdr --agent zcode --seq N --state idle --agent-session-id s1"
check "  session report comes second and carries the resume command" "$(line 2)" \
"pane report-agent-session w1:p1 --source zcode-herdr --agent zcode --seq N --agent-session-id s1 -- zcode --resume s1"
report '{"hook_event_name":"UserPromptSubmit","session_id":"s1"}'
report '{"hook_event_name":"PreToolUse","session_id":"s1","tool_name":"Bash"}'
report '{"hook_event_name":"PermissionRequest","session_id":"s1","tool_name":"Bash"}'
report '{"hook_event_name":"PostToolUse","session_id":"s1","tool_name":"Read"}'
report '{"hook_event_name":"Stop","session_id":"s1"}'
check "UserPromptSubmit -> working" "$(line 3 | grep -o -- '--state .*')" "--state working --agent-session-id s1"
check "tool start -> working with tool name" "$(line 4 | grep -o -- '--state .*')" "--state working --agent-session-id s1 --message running Bash"
check "permission request -> blocked with reason" "$(line 5 | grep -o -- '--state .*')" "--state blocked --agent-session-id s1 --message zcode needs approval to run Bash"
check "tool end -> working with tool name" "$(line 6 | grep -o -- '--message .*')" "--message running Read"
check "Stop with no subagents -> idle, no message" "$(line 7)" "pane report-agent w1:p1 --source zcode-herdr --agent zcode --seq N --state idle --agent-session-id s1"
check "seq strictly increases across separate hook processes" "$(seqs | awk 'NR>1 && $1<=p{bad=1} {p=$1} END{print bad?"no":"yes"}')" "yes"

echo "== reporter: seq counter"
echo "9000000000000000" > "$CFG/herdr_agent_state.seq"; : > "$LOG"
report '{"hook_event_name":"UserPromptSubmit","session_id":"s1"}'
check "continues from a counter that is ahead of the clock" "$(seqs)" "9000000000000001"
echo "garbage" > "$CFG/herdr_agent_state.seq"; : > "$LOG"
report '{"hook_event_name":"UserPromptSubmit","session_id":"s1"}'
check "corrupt counter falls back to the clock" "$(seqs | awk '$1>1767225600000{print "yes"}')" "yes"
rm -f "$CFG/herdr_agent_state.seq"; : > "$LOG"
report '{"hook_event_name":"UserPromptSubmit","session_id":"s1"}'
check "missing counter file falls back to the clock" "$(seqs | awk '$1>1767225600000{print "yes"}')" "yes"

echo "== reporter: live subagent children keep the pane working"
report '{"hook_event_name":"UserPromptSubmit","session_id":"s1"}' >/dev/null
sql "CREATE TABLE session(id TEXT PRIMARY KEY,parent_id TEXT,task_type TEXT,last_outcome TEXT,time_updated INTEGER)"
sql "INSERT INTO session VALUES('c1','s1','subagent_child',NULL,$(node -e 'process.stdout.write(String(Date.now()))'))"
: > "$LOG"; report '{"hook_event_name":"Stop","session_id":"s1"}'
check "unfinished child of this session -> working" "$(state)" "--state working"
sql "UPDATE session SET last_outcome='done'"
: > "$LOG"; report '{"hook_event_name":"Stop","session_id":"s1"}'
check "child finished -> idle" "$(state)" "--state idle"
sql "UPDATE session SET last_outcome=NULL,time_updated=1"
: > "$LOG"; report '{"hook_event_name":"Stop","session_id":"s1"}'
check "unfinished child from an earlier turn -> idle" "$(state)" "--state idle"
sql "UPDATE session SET time_updated=$(node -e 'process.stdout.write(String(Date.now()))'),parent_id='other'"
: > "$LOG"; report '{"hook_event_name":"Stop","session_id":"s1"}'
check "child of another session -> idle" "$(state)" "--state idle"
rm -f "$DB"
: > "$LOG"; report '{"hook_event_name":"Stop","session_id":"s1"}'
check "missing database -> idle" "$(state)" "--state idle"
sql "CREATE TABLE session(id TEXT)"
: > "$LOG"; report '{"hook_event_name":"Stop","session_id":"s1"}'
check "unexpected schema -> idle" "$(state)" "--state idle"
rm -f "$DB"

echo "== reporter: ignored input"
: > "$LOG"; printf '' | HERDR_ENV=1 HERDR_PANE_ID=w1:p1 node "$CFG/herdr_agent_state.js"
check "empty stdin -> no report" "$(wc -l < "$LOG" | tr -d ' ')" "0"
printf 'not json' | HERDR_ENV=1 HERDR_PANE_ID=w1:p1 node "$CFG/herdr_agent_state.js"; rc=$?
check "invalid JSON -> no report, exit 0" "$(wc -l < "$LOG" | tr -d ' ')/$rc" "0/0"
: > "$LOG"; report '{"hook_event_name":"Stop","session_id":"s1","agent_id":"a1"}'
check "subagent hook -> ignored" "$(wc -l < "$LOG" | tr -d ' ')" "0"
report '{"hook_event_name":"Stop","session_id":"s1"}' w7:p3
check "targets the pane from HERDR_PANE_ID" "$(line 1 | cut -d' ' -f1-3)" "pane report-agent w7:p3"
: > "$LOG"; report '{"hook_event_name":"Stop"}'
check "no session id -> state report only" "$(line 1)" "pane report-agent w1:p1 --source zcode-herdr --agent zcode --seq N --state idle"
: > "$LOG"; report '{"hook_event_name":"Notification"}'
check "unknown event -> no report" "$(wc -l < "$LOG" | tr -d ' ')" "0"
: > "$LOG"; HERDR_ENV=1 HERDR_PANE_ID=w1:p1 HERDR_BIN_PATH=/nonexistent/herdr node "$CFG/herdr_agent_state.js" <<< '{"hook_event_name":"Stop"}'; rc=$?
check "herdr binary missing -> still exit 0" "$rc" "0"

echo "== remove"
check "remove output" "$(manage remove 2>&1)" "removed 9 item(s); zcode hooks block left in place"
check "only the foreign hook and other settings remain" "$(summary)" "SessionStart=0 UserPromptSubmit=0 PreToolUse=0 PermissionRequest=0 PostToolUse=0 PostToolUseFailure=0 Stop=1 enabled=true target=undefined others=1 plugins={\"x\":1}"
check "reporter copy deleted" "$([ -e "$CFG/herdr_agent_state.js" ] && echo present || echo gone)" "gone"
check "status after remove" "$(manage status 2>&1 | tail -1)" "state: not fully installed — run herdr plugin action invoke rxho.herdr-zcode.install-hooks"

echo "== outside herdr"
manage install >/dev/null 2>&1; : > "$LOG"
printf '{"hook_event_name":"UserPromptSubmit","session_id":"s1"}' | HERDR_PANE_ID=w1:p1 node "$CFG/herdr_agent_state.js"
check "no HERDR_ENV -> no report" "$(wc -l < "$LOG" | tr -d ' ')" "0"
printf '{"hook_event_name":"UserPromptSubmit","session_id":"s1"}' | HERDR_ENV=1 node "$CFG/herdr_agent_state.js"
check "no HERDR_PANE_ID -> no report" "$(wc -l < "$LOG" | tr -d ' ')" "0"

echo "== syntax"
for f in hooks/herdr_agent_state.js scripts/manage_hooks.js; do
  if node --check "$REPO/$f" 2>/dev/null; then check "$f parses" ok ok; else check "$f parses" error ok; fi
done
rm -rf "$T"
echo; echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
