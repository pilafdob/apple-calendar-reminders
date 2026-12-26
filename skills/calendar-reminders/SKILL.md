---
name: calendar-reminders
description: This skill should be used when the user asks about their calendar, events, appointments, schedule, reminders, to-dos, tasks, deadlines or "what's next" on macOS, e.g. "what's on today", "when is my next exam", "add a reminder", "move my 3pm", "complete the shopping item", "plan my study blocks". It explains how to use the apple-eventkit MCP tools safely.
version: 0.4.2
---

# Apple Calendar & Reminders

Use the `apple-eventkit` MCP tools for anything in the user's Apple Calendar or Apple Reminders. Never use computer use, screenshots, AppleScript or the Calendar/Reminders apps for this, and don't ask the user to name the server.

## Reading

- `list_calendars` / `list_reminder_lists` show every calendar or list, whether it's read-only, and `always_allowed_actions`.
- `list_events` defaults to now through +7 days and accepts at most a 4-year range. `search_events` matches title, location and notes.
- `list_reminders` / `search_reminders` return open reminders by default. Pass `include_completed: true` for done ones.
- Reminder results include `due`, `start` and `alarms`. To check what the Reminders app will show, look at all three, not just `due`.
- Dates are ISO 8601. A value without an offset is local time. A date-only value means a whole day.

## Writing

Every write goes through a native macOS dialog with Deny, Allow once and Always allow. The dialog is skipped only when the user earlier chose "Always allow" for that exact action (create, edit, complete or delete) in that calendar or list.

1. Before calling a write tool, say in one line what will change, and mention that a Mac dialog may appear.
2. When creating, pass `list_name` / `calendar_name` (titles). IDs work too.
3. One item per call. There is no bulk delete, so never loop over items to delete many.
4. If the user clicks Deny, don't retry unless they ask. "No answer in 2 minutes" is not a denial: offer to try again.
5. Never edit `~/Library/Application Support/eventkit-mcp/config.json` and never ask the user to. The server writes it when the user clicks "Always allow".

## Recurring events

`edit_event` and `delete_event` refuse a recurring event unless both of these are given:
- `span`: `"this"` (only that occurrence) or `"future"` (that one and all later ones). Ask the user which they mean.
- `occurrence_start`: the occurrence's start, from the `occurrence_start` field of list or search results.

## Due dates, start dates and alerts

Changing a reminder's `due` with `edit_reminder` also moves its start date and any alert that was set to the old due time. Custom, relative and location alerts stay as they are. `clear_due` removes the alert that only fired at the old due time. A new timed reminder gets an alert at its due time, as in the Reminders app.

## Limits

- No tools for creating, renaming or deleting calendars or lists.
- Events can't be moved between calendars, and repeat rules can't be changed.
- The server runs only on the Mac. Cloud sessions and claude.ai on the web can't reach it.
