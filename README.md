# apple-calendar-reminders

A Claude Code plugin for **macOS** with a local **EventKit MCP server** that lets Claude read and edit your **Apple Calendar** and **Apple Reminders**. It uses no cloud service and no account passwords, and every change needs your OK.

## What it can do
- **Read:** list and search calendars, events, reminder lists and reminders, including due dates, start dates and alerts.
- **Write, one item per call:** create, edit and delete events; create, edit, complete, reopen and delete reminders.
- **Not available:** creating, renaming or deleting calendars or lists, bulk delete, moving events between calendars, changing repeat rules.

## Safety model
- **Every write shows a native macOS dialog** with the exact change: **Deny** (the default) / **Allow once** / **Always allow**. No answer within 120 s means nothing changes. Claude can't click the dialog, and it works in every permission mode.
- **"Always allow" covers one action** (create, edit, complete or delete) **in one calendar or list.** Choices are saved in `~/Library/Application Support/eventkit-mcp/config.json`. Delete an entry there to revoke it.
- **Recurring events** can only be edited or deleted with an explicit "this occurrence" or "this and future occurrences".
- **macOS privacy access stays with the server.** It re-launches itself as its own process, so macOS grants Calendar and Reminders access to `eventkit-mcp` only, not to Claude or your terminal.

## Requirements
- macOS 14 or later
- Apple's free command-line tools (`xcode-select --install`). On first start, the plugin compiles the server from the Swift source in this repo.

## Install
In Claude Code:
```
/plugin marketplace add pilafdob/apple-calendar-reminders
/plugin install apple-calendar-reminders@apple-calendar-reminders
```
Start a new session. On first use, the server builds itself, which takes about 10–20 s, and macOS asks once for **Calendars** and **Reminders** access for "eventkit-mcp". Click **Allow** on both.

## Keeping access across updates (optional)
Each plugin update rebuilds the server. With the default ad-hoc signature, macOS asks for access again after every update. To avoid that, create a self-signed code-signing certificate named **`eventkit-mcp local signing`** in your login keychain. Keychain Access → Certificate Assistant → Create a Certificate → type *Code Signing*. The launcher finds it automatically. Or set `ACR_SIGN_IDENTITY` to the SHA-1 hash of any code-signing identity.

When the keychain asks to use the key during a build, click **Allow**, not "Always Allow". Then no rebuilt version can keep access without you knowing.

## Claude desktop Chat tab
The plugin covers Claude Code, including Code-tab and project sessions. For the desktop **Chat** tab, add the built binary to `~/Library/Application Support/Claude/claude_desktop_config.json`:
```json
{ "mcpServers": { "apple-eventkit": { "command": "/Users/YOU/Library/Application Support/apple-calendar-reminders/eventkit-mcp" } } }
```
Then quit Claude with ⌘Q and reopen it.

## Working on the plugin
Started from a git checkout, the launcher builds into `~/Library/Application Support/apple-calendar-reminders/dev`, so it never replaces the installed plugin's build. For the Chat tab, point the config at that folder to try your changes there.

## Troubleshooting
- **"Swift compiler not found":** run `xcode-select --install`.
- **No access:** open System Settings → Privacy & Security → Calendars / Reminders and enable *eventkit-mcp*.
- **Check the grant state** without triggering a prompt: `"~/Library/Application Support/apple-calendar-reminders/eventkit-mcp" --status`
- **Logic self-test** (in-memory, writes nothing): `… /eventkit-mcp --self-test`
- **Server log:** `~/Library/Logs/eventkit-mcp.log`

## License
MIT

More projects by [pilafdob](https://pilafdob.github.io/).
