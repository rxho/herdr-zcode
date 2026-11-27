#!/usr/bin/env node
/**
 * Report zcode lifecycle events to herdr.
 *
 * Part of the rxho.herdr-zcode plugin. zcode is not a built-in herdr agent, so
 * herdr cannot classify its panes by process/screen. Instead this hook
 * reports pane agent state directly over the herdr CLI (the self-reporting
 * path documented at herdr.dev/docs/add-herdr-support/), so the pane shows up
 * in the sidebar with live idle/working/blocked state and can be reattached
 * to the right zcode session after a herdr restart.
 *
 * Installed under hooks.events.* in ~/.zcode/cli/setting.json (zcode's user
 * settings file; the older config.json is migrated away by zcode) by
 * scripts/manage_hooks.js. Stdin payload is Claude-compatible:
 * {"hook_event_name", "session_id", ...}. Runs only inside herdr panes
 * (guarded by the HERDR_* env vars herdr injects); outside herdr it exits
 * immediately.
 *
 * Node is used instead of Python because zcode itself requires Node 22+, so
 * every machine that can run zcode can run this hook (macOS/Linux/Windows).
 */

"use strict";

const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");

// Shared state files live next to this script (the plugin's config dir).
const SEQ_FILE = path.join(__dirname, "herdr_agent_state.seq");
const TURN_FILE = path.join(__dirname, "herdr_agent_state.turn");

// Per herdr.dev/docs/add-herdr-support/: stable, unique, and NOT prefixed
// with "herdr:" (reserved for herdr's own built-in integrations).
const SOURCE = "zcode-herdr";
const AGENT = "zcode";

const EVENT_STATES = {
  SessionStart: "idle",
  UserPromptSubmit: "working",
  PreToolUse: "working",
  PostToolUse: "working",
  PostToolUseFailure: "working",
  PermissionRequest: "blocked",
  Stop: "idle",
};

function readHookInput() {
  if (process.stdin.isTTY) return {};
  try {
    const raw = require("node:fs").readFileSync(0, "utf8");
    return raw.trim() ? JSON.parse(raw) : {};
  } catch {
    return {};
  }
}

function run(args) {
  try {
    spawnSync(process.env.HERDR_BIN_PATH || "herdr", args, {
      stdio: "ignore",
      timeout: 10000,
    });
  } catch {
    // Never let reporting break the agent.
  }
}

// Herdr ignores a report whose --seq is not higher than the last one it
// accepted from this source, across agent restarts. Each hook run is a fresh
// process, so keep a persistent counter and never send less than the current
// wall-clock time (ms): a lost counter file still cannot regress.
function nextSeq() {
  const now = Date.now();
  let seq = now;
  try {
    const prev = parseInt(fs.readFileSync(SEQ_FILE, "utf8"), 10);
    if (Number.isSafeInteger(prev) && prev + 1 > seq) seq = prev + 1;
  } catch {
    // First run or unreadable counter.
  }
  try {
    fs.writeFileSync(SEQ_FILE, String(seq));
  } catch {
    // Unwritable dir: wall clock is still increasing per ms.
  }
  return String(seq);
}

// zcode's session store, where live subagent children of a turn are recorded.
function sessionDbPath() {
  const override = (process.env.ZCODE_SESSION_DB_PATH || "").trim();
  return override
    ? path.resolve(override)
    : path.join(process.env.HOME || "", ".zcode", "cli", "db", "db.sqlite");
}

function turnStart() {
  try {
    return parseInt(fs.readFileSync(TURN_FILE, "utf8"), 10) || 0;
  } catch {
    return 0;
  }
}

// The top-level turn has ended but a subagent child of this session, started
// during this turn, has not produced an outcome yet: the pane is still working.
function hasLiveChildren(sessionId, since) {
  if (!sessionId) return false;
  let db;
  try {
    const { DatabaseSync } = require("node:sqlite");
    db = new DatabaseSync(sessionDbPath(), { readOnly: true });
    db.exec("PRAGMA busy_timeout=200");
    const row = db
      .prepare(
        "SELECT 1 FROM session WHERE parent_id = ? AND task_type = 'subagent_child'" +
          " AND last_outcome IS NULL AND time_updated >= ? LIMIT 1"
      )
      .get(sessionId, since);
    return Boolean(row);
  } catch {
    return false;
  } finally {
    try {
      if (db) db.close();
    } catch {
      // ignore
    }
  }
}

// Shown by herdr next to the state, so the user sees what the agent is doing.
function messageFor(hook, state) {
  const tool = typeof hook.tool_name === "string" ? hook.tool_name.trim() : "";
  if (!tool) return "";
  if (state === "blocked") return `zcode needs approval to run ${tool}`;
  if (state === "working") return `running ${tool}`;
  return "";
}

function main() {
  if (process.env.HERDR_ENV !== "1" || !process.env.HERDR_PANE_ID) return;
  const hook = readHookInput();
  // Subagent activity does not drive the top-level pane state.
  if (hook.agent_id) return;

  const state = EVENT_STATES[hook.hook_event_name];
  if (!state) return;

  const paneId = process.env.HERDR_PANE_ID;
  const sessionId = typeof hook.session_id === "string" ? hook.session_id : "";
  const target = [paneId, "--source", SOURCE, "--agent", AGENT];

  if (hook.hook_event_name === "UserPromptSubmit") {
    try {
      fs.writeFileSync(TURN_FILE, String(Date.now()));
    } catch {
      // ignore
    }
  }

  let reportState = state;
  if (hook.hook_event_name === "Stop" && hasLiveChildren(sessionId, turnStart())) {
    reportState = "working";
  }

  const args = ["pane", "report-agent", ...target, "--seq", nextSeq(), "--state", reportState];
  if (sessionId) args.push("--agent-session-id", sessionId);
  const message = messageFor(hook, reportState);
  if (message) args.push("--message", message);
  run(args);

  // Herdr only accepts a resume command from the source that holds the pane,
  // so this must follow the state report above. Sending it first, as on the
  // very first SessionStart of a pane, is rejected with resume_not_accepted.
  if (hook.hook_event_name === "SessionStart" && sessionId) {
    run([
      "pane", "report-agent-session", ...target, "--seq", nextSeq(),
      "--agent-session-id", sessionId,
      "--", "zcode", "--resume", sessionId,
    ]);
  }
}

main();
