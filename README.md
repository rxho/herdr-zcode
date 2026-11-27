# herdr-zcode (rxho edition)

A [Herdr](https://herdr.dev) plugin that adds
[ZCode](https://github.com/kingsword09/zcode-cli) (`zcode` CLI, a.k.a.
`zcode-app-cli`) agent support: panes running `zcode` show up in the sidebar as
agents with live `working` / `blocked` / `idle` state, and sessions can be
reattached after a Herdr restart.

Herdr cannot recognize zcode by itself — it is not in Herdr's built-in agent
list. Instead, this plugin uses Herdr's official self-reporting API
([add-herdr-support](https://herdr.dev/docs/add-herdr-support/)): it registers
lifecycle hooks in zcode's settings file (`~/.zcode/cli/setting.json`) that
report pane state to Herdr as zcode runs. Outside Herdr panes the hooks are
no-ops.

## What is different from `ichadhr/herdr-zcode`

This is a fork of [ichadhr/herdr-zcode](https://github.com/ichadhr/herdr-zcode)
with these changes:

- **Session restore works from the first start.** Herdr only accepts a resume
  command from the source that already holds the pane. Upstream sends the
  session report before the state report, so on the first `SessionStart` of a
  pane Herdr rejects it with `resume_not_accepted` and the session is never
  restored. This edition sends the state report first.
- **Reports are no longer dropped.** Herdr ignores a report whose `--seq` is
  not higher than the last one it accepted from the same source. The upstream
  reporter sends the *same* seq for the session report and the state report,
  so the `idle` state of a `SessionStart` is dropped when the session report
  was accepted. This edition keeps a persistent counter
  (`herdr_agent_state.seq`, next to the reporter) and sends a strictly
  increasing seq for every report.
- **The state carries context.** While a tool runs, Herdr shows
  `running <tool>`; when zcode asks for permission, it shows
  `zcode needs approval to run <tool>`.
- **Subagents keep the pane `working`.** When the top-level turn ends but a
  subagent child of the same session is still unfinished, the pane stays
  `working` instead of flipping to `idle`. This reads zcode's own session
  database (`~/.zcode/cli/db/db.sqlite`, read-only) and silently falls back to
  the plain `idle` report if the database is missing or has a different schema.
- **Separate plugin id** (`rxho.herdr-zcode`), so it can be installed next to
  other zcode plugins without an id clash.

The hook settings path is unchanged: `~/.zcode/cli/setting.json`, the user
settings file of `zcode-app-cli` (verified on `zcode-app-cli` 4.0.0-50 /
`zcode-runtime` 0.18.0). Older zcode builds read `config.json` instead; set
`ZCODE_CLI_SETTINGS_FILE` if your build uses another path.

Behaviour was checked against Herdr 0.9.5 with real panes: state transitions,
the accepted resume command (Herdr ran `zcode --resume <id>` after a session
restart), and 20 rapid state changes with no lost report.

## Requirements

| Requirement                                              | Version    | Why                                                                                        |
| -------------------------------------------------------- | ---------- | ------------------------------------------------------------------------------------------ |
| [Herdr](https://herdr.dev)                               | **0.9.2+** | session reattach (`--resume` argv) needs 0.9.2+; older versions ignore it                   |
| [zcode-app-cli](https://github.com/kingsword09/zcode-cli) | latest     | the `zcode` CLI this plugin integrates with; `zcode` must be on PATH                        |
| [Node.js](https://nodejs.org)                            | **22.19+** | same runtime zcode-app-cli already requires — the plugin scripts are dependency-free Node   |

Works on macOS, Linux and Windows.

## Install

```bash
herdr plugin install rxho/herdr-zcode
```

If `ichadhr/herdr-zcode` (or another `herdr-zcode` build) is already installed,
uninstall it first: both register a hook named `herdr_agent_state` on the same
zcode events, and whichever plugin starts last replaces the other's entries.

```bash
herdr plugin uninstall herdr-zcode
herdr plugin install rxho/herdr-zcode
```

Local development:

```bash
herdr plugin link /path/to/herdr-zcode
```

## What it does

- **On startup** (and via the *Install ZCode integration hooks* action): keeps
  a copy of the reporter script in the plugin's config dir and registers it on
  all zcode hook events (`SessionStart`, `UserPromptSubmit`, `PreToolUse`,
  `PermissionRequest`, `PostToolUse`, `PostToolUseFailure`, `Stop`) in
  `~/.zcode/cli/setting.json`. Idempotent — safe to run repeatedly, replaces
  older copies of the same integration.
- **State mapping**: prompt submit / tool start / tool end → `working`;
  permission request → `blocked`; turn stop / session start → `idle`.
- **Session restore**: `SessionStart` reports `zcode --resume <session-id>` so
  Herdr can reattach to the right session (requires Herdr 0.9.2+).
- **Remove ZCode integration hooks** action unregisters everything.

## Verify

```bash
herdr plugin action invoke rxho.herdr-zcode.status
```

Then start `zcode` in a Herdr pane and submit a prompt — the pane appears as a
`zcode` agent in the sidebar. State only updates after zcode sessions restart
(hooks load at process startup).

Run the test suite (isolated: temporary settings file, a fake `herdr`, and a
temporary database; it never touches `~/.zcode` or a running Herdr server):

```bash
bash test/run.sh
```

## Notes

- The self-report source id is `zcode-herdr` (Herdr reserves the `herdr:`
  prefix for its built-in integrations).
- Detection manifests are intentionally not shipped: Herdr only loads
  manifests for agent ids it already knows, so self-reporting is the
  supported path.
- "ZCode" here means the community terminal client
  [kingsword09/zcode-cli](https://github.com/kingsword09/zcode-cli)
  (`npm install -g zcode-app-cli`). Compatibility with other zcode
  distributions depends on them sharing the same hook events
  (`hooks.events.*` in `~/.zcode/cli/setting.json`) and settings path.
- Plugins run unsandboxed with full CLI access. Review
  `scripts/manage_hooks.js` and `hooks/herdr_agent_state.js` — they only touch
  the zcode settings file, read zcode's session database, and call
  `herdr pane report-agent*`.

## Credits

Fork of [ichadhr/herdr-zcode](https://github.com/ichadhr/herdr-zcode) by
[ichadhr](https://github.com/ichadhr), which designed and built the whole
zcode → herdr self-reporting integration. The persistent seq, the blocked
reason and the subagent handling follow fixes by
[Le Minh Tri (ansidev)](https://github.com/ansidev/herdr-zcode-plugin); the
report order fix is this fork's own.
Maintained by [rxho](https://github.com/rxho). MIT licensed; see LICENSE.

## License

MIT — see [LICENSE](LICENSE).
