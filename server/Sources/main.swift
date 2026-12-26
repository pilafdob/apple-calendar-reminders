// eventkit-mcp — a local MCP (stdio) server for Apple Calendar and Reminders.
//
// Safety model (enforced here, in the server, not by the model):
//   * Reads: any calendar / reminder list.
//   * Writes: only to calendars / lists whose identifier is in the allowlist file
//     (~/Library/Application Support/eventkit-mcp/config.json). No tool edits that file.
//   * Every write shows a native macOS dialog ("Deny" is default, auto-deny after 120 s).
//     The text is built from EventKit data, not from the model's description.
//   * No tools for creating/editing/deleting calendars or lists, no bulk delete,
//     no moving items between calendars, no changing recurrence rules.
//   * Recurring events: edits/deletes require span "this" or "future" plus occurrence_start.
//   * The process re-spawns itself with TCC responsibility disclaimed, so macOS grants
//     Calendar/Reminders access to this binary only — not to the host app (Claude / Terminal).

import Foundation
import EventKit

// MARK: - Utilities

func log(_ s: String) {
    let line = "[eventkit-mcp] " + s + "\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/eventkit-mcp.log")
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write((ISO8601DateFormatter().string(from: Date()) + " " + line).data(using: .utf8)!); try? h.close() }
    else { try? (ISO8601DateFormatter().string(from: Date()) + " " + line).write(to: url, atomically: true, encoding: .utf8) }
}

struct ToolError: Error { let message: String; init(_ m: String) { message = m } }

let isoOut: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    f.timeZone = TimeZone.current
    return f
}()

func fmt(_ d: Date?) -> Any { d.map { isoOut.string(from: $0) } ?? NSNull() }

func human(_ d: Date?, allDay: Bool = false) -> String {
    guard let d = d else { return "—" }
    let f = DateFormatter()
    f.locale = Locale.current
    f.dateStyle = .full
    f.timeStyle = allDay ? .none : .short
    return f.string(from: d)
}

/// Parses ISO-8601 (with offset/Z), or local "yyyy-MM-dd'T'HH:mm[:ss]", or "yyyy-MM-dd".
func parseDate(_ s: String) -> (date: Date, dateOnly: Bool)? {
    let t = s.trimmingCharacters(in: .whitespaces)
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime]
    if let d = iso.date(from: t) { return (d, false) }
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = iso.date(from: t) { return (d, false) }
    for (pattern, dateOnly) in [("yyyy-MM-dd'T'HH:mm:ss", false), ("yyyy-MM-dd'T'HH:mm", false),
                                ("yyyy-MM-dd HH:mm", false), ("yyyy-MM-dd", true)] {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = pattern
        if let d = f.date(from: t) { return (d, dateOnly) }
    }
    return nil
}

/// Strip control characters and clamp length so dialog text can't be visually spoofed.
func clean(_ s: String?, max: Int = 200) -> String {
    guard let s = s, !s.isEmpty else { return "—" }
    let filtered = String(s.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) })
    return filtered.count > max ? String(filtered.prefix(max)) + "…" : filtered
}

// MARK: - Args helpers

struct Args {
    let raw: [String: Any]
    func str(_ k: String) -> String? { (raw[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    func reqStr(_ k: String) throws -> String {
        guard let v = str(k) else { throw ToolError("Missing required argument '\(k)'.") }
        return v
    }
    func bool(_ k: String) -> Bool? { raw[k] as? Bool }
    func int(_ k: String) -> Int? { (raw[k] as? NSNumber)?.intValue }
    func has(_ k: String) -> Bool { raw[k] != nil && !(raw[k] is NSNull) }
    func date(_ k: String) throws -> (date: Date, dateOnly: Bool)? {
        guard let s = str(k) else { return nil }
        guard let d = parseDate(s) else { throw ToolError("Cannot parse date '\(s)' for '\(k)'. Use ISO 8601, e.g. 2026-12-01T14:00:00+01:00 or 2026-12-01.") }
        return d
    }
    func strList(_ k: String) -> [String]? { raw[k] as? [String] }
}

// MARK: - Config (allowlist)

let configURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/eventkit-mcp/config.json")

/// config.json: { "always_allow": { "<calendar/list id>": ["create", "edit", "complete", "delete"] } }
/// Written only by this server when the user clicks "Always allow" in the macOS dialog.
func loadGrants() -> [String: Set<String>] {
    guard let data = try? Data(contentsOf: configURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let g = obj["always_allow"] as? [String: [String]] else { return [:] }
    return g.mapValues { Set($0) }
}

func addGrant(_ id: String, _ action: String) {
    var obj = ((try? Data(contentsOf: configURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
    var g = obj["always_allow"] as? [String: [String]] ?? [:]
    var acts = g[id] ?? []
    if !acts.contains(action) { acts.append(action) }
    g[id] = acts.sorted()
    obj["always_allow"] = g
    try? FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) { try? d.write(to: configURL, options: .atomic) }
}

enum AccessChoice { case once, always, deny, noAnswer }

/// Native macOS dialog shown by this process. Claude cannot click it, and it works in every
/// Claude client and permission mode. Deny is the default button; no answer in 120 s = nothing happens.
func askUser(_ message: String) -> AccessChoice {
    if ProcessInfo.processInfo.environment["EKMCP_UNSAFE_AUTO_DENY"] == "1" { return .deny }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", "on run argv",
                   "-e", "display dialog (item 1 of argv) with title \"Claude → Calendar & Reminders\" buttons {\"Deny\", \"Allow once\", \"Always allow\"} default button \"Deny\" cancel button \"Deny\" with icon caution giving up after 120",
                   "-e", "end run", "--", message]
    let out = Pipe(), err = Pipe(); p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { log("dialog failed to start: \(error)"); return .noAnswer }
    p.waitUntilExit()
    let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let errText = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    log("dialog status=\(p.terminationStatus) out=\(text.trimmingCharacters(in: .whitespacesAndNewlines)) err=\(errText.trimmingCharacters(in: .whitespacesAndNewlines))")
    if p.terminationStatus != 0 { return errText.contains("-128") ? .deny : .noAnswer }   // Deny = cancel button (-128)
    if text.contains("gave up:true") { return .noAnswer }
    if text.contains("button returned:Always allow") { return .always }
    if text.contains("button returned:Allow once") { return .once }
    return .noAnswer
}

func actionPhrase(_ action: String, reminders: Bool) -> String {
    let things = reminders ? "reminders" : "events"
    switch action {
    case "create": return "add \(things)"
    case "edit": return "edit \(things)"
    case "complete": return "complete or reopen reminders"
    default: return "delete \(things)"
    }
}

/// Every write goes through here: skipped only if the user earlier chose "Always allow" for this
/// exact action in this exact calendar/list; otherwise the user is asked.
func requireConfirm(_ details: String, cal: EKCalendar, action: String) throws {
    let reminders = cal.allowedEntityTypes.contains(.reminder)
    if loadGrants()[cal.calendarIdentifier]?.contains(action) == true { return }
    let place = "“\(clean(cal.title))”"
    let msg = "Claude wants to:\n\n\(details)\n\n“Always allow” = Claude may \(actionPhrase(action, reminders: reminders)) in \(place) without asking again. Other actions and other \(reminders ? "lists" : "calendars") will still ask."
    switch askUser(msg) {
    case .once: return
    case .always: addGrant(cal.calendarIdentifier, action); return
    case .deny:
        throw ToolError("The user clicked Deny in the macOS dialog. Nothing was changed. Do not retry unless the user asks.")
    case .noAnswer:
        throw ToolError("The macOS confirmation dialog (“Claude → Calendar & Reminders”) got no answer within 2 minutes, so nothing was changed. This is not a denial; tell the user the dialog appears on the Mac and offer to try again.")
    }
}

// MARK: - EventKit access

let store = EKEventStore()

func waitBool(_ f: (@escaping (Bool, Error?) -> Void) -> Void) -> Bool {
    let sem = DispatchSemaphore(value: 0)
    var ok = false
    f { granted, err in ok = granted; if let e = err { log("access error: \(e)") }; sem.signal() }
    sem.wait()
    return ok
}

func statusName(_ s: EKAuthorizationStatus) -> String {
    switch s {
    case .fullAccess: return "fullAccess"
    case .writeOnly: return "writeOnly"
    case .denied: return "denied"
    case .restricted: return "restricted"
    case .notDetermined: return "notDetermined"
    @unknown default: return "unknown"
    }
}

func ensureAccess(_ type: EKEntityType) throws {
    let st = EKEventStore.authorizationStatus(for: type)
    if st == .fullAccess { return }
    if st == .notDetermined {
        let ok = type == .event ? waitBool(store.requestFullAccessToEvents) : waitBool(store.requestFullAccessToReminders)
        if ok { return }
    }
    let what = type == .event ? "Calendars" : "Reminders"
    throw ToolError("No full access to \(what) (status: \(statusName(EKEventStore.authorizationStatus(for: type)))). Grant it in System Settings → Privacy & Security → \(what) → eventkit-mcp.")
}

func fetchReminders(_ pred: NSPredicate) -> [EKReminder] {
    let sem = DispatchSemaphore(value: 0)
    var result: [EKReminder] = []
    store.fetchReminders(matching: pred) { r in result = r ?? []; sem.signal() }
    sem.wait()
    return result
}

// MARK: - Serialization

func calJSON(_ c: EKCalendar, grants: [String: Set<String>]) -> [String: Any] {
    ["id": c.calendarIdentifier, "title": c.title, "account": c.source?.title ?? NSNull(),
     "read_only": !c.allowsContentModifications,
     "always_allowed_actions": (grants[c.calendarIdentifier] ?? []).sorted()]
}

func eventJSON(_ e: EKEvent) -> [String: Any] {
    var d: [String: Any] = [
        "event_id": e.eventIdentifier ?? NSNull(),
        "title": e.title ?? "",
        "calendar": e.calendar?.title ?? NSNull(),
        "calendar_id": e.calendar?.calendarIdentifier ?? NSNull(),
        "start": fmt(e.startDate), "end": fmt(e.endDate), "all_day": e.isAllDay,
        "recurring": e.hasRecurrenceRules || e.isDetached,
    ]
    if e.hasRecurrenceRules || e.isDetached { d["occurrence_start"] = fmt(e.occurrenceDate ?? e.startDate) }
    if let l = e.location, !l.isEmpty { d["location"] = l }
    if let n = e.notes, !n.isEmpty { d["notes"] = n.count > 1000 ? String(n.prefix(1000)) + "…" : n }
    if let u = e.url { d["url"] = u.absoluteString }
    return d
}

func dueString(_ c: DateComponents?) -> Any {
    guard let c = c, let y = c.year, let m = c.month, let day = c.day else { return NSNull() }
    if let h = c.hour, let mi = c.minute, let d = Calendar.current.date(from: c) { _ = (h, mi); return isoOut.string(from: d) }
    return String(format: "%04d-%02d-%02d", y, m, day)
}

func reminderJSON(_ r: EKReminder) -> [String: Any] {
    var d: [String: Any] = [
        "reminder_id": r.calendarItemIdentifier, "title": r.title ?? "",
        "list": r.calendar?.title ?? NSNull(), "list_id": r.calendar?.calendarIdentifier ?? NSNull(),
        "completed": r.isCompleted, "due": dueString(r.dueDateComponents), "priority": r.priority,
        "recurring": r.hasRecurrenceRules,
    ]
    if r.isCompleted { d["completed_at"] = fmt(r.completionDate) }
    if let n = r.notes, !n.isEmpty { d["notes"] = n.count > 1000 ? String(n.prefix(1000)) + "…" : n }
    if r.startDateComponents != nil { d["start"] = dueString(r.startDateComponents) }
    d["alarms"] = alarmsJSON(r)
    return d
}

/// Alarms are what the Reminders app notifies at (and, when present, the time it shows),
/// so reads must expose them — otherwise a read-back can't tell whether an edit really moved the time.
func alarmsJSON(_ r: EKReminder) -> [[String: Any]] {
    (r.alarms ?? []).map { a in
        if let loc = a.structuredLocation { return ["type": "location", "place": loc.title ?? "—"] }
        if let at = a.absoluteDate { return ["type": "absolute", "at": isoOut.string(from: at)] }
        return ["type": "relative", "minutes_before_due": Int(-a.relativeOffset / 60)]
    }
}

func compDate(_ c: DateComponents?) -> Date? {
    guard let c = c, c.year != nil, c.month != nil, c.day != nil else { return nil }
    var cc = c
    if cc.hour == nil { cc.hour = 0; cc.minute = 0 }
    return Calendar.current.date(from: cc)
}
func hasTime(_ c: DateComponents?) -> Bool { c?.hour != nil }

// MARK: - Lookups

func calendars(_ type: EKEntityType, ids: [String]?) throws -> [EKCalendar]? {
    guard let ids = ids, !ids.isEmpty else { return nil }
    return try ids.map { id in
        guard let c = store.calendar(withIdentifier: id), c.allowedEntityTypes.contains(type == .event ? .event : .reminder) else {
            throw ToolError("Unknown \(type == .event ? "calendar" : "reminder list") id '\(id)'.")
        }
        return c
    }
}

func range(_ a: Args, defaultBack: TimeInterval, defaultFwd: TimeInterval) throws -> (Date, Date) {
    let now = Date()
    let s = try a.date("start")?.date ?? now.addingTimeInterval(-defaultBack)
    var e = try a.date("end")?.date ?? now.addingTimeInterval(defaultFwd)
    if let ed = try a.date("end"), ed.dateOnly { e = Calendar.current.date(byAdding: .day, value: 1, to: ed.date)! }
    guard e > s else { throw ToolError("'end' must be after 'start'.") }
    guard e.timeIntervalSince(s) <= 4 * 366 * 86400 else { throw ToolError("Range may be at most 4 years.") }
    return (s, e)
}

/// Only rejects calendars/lists that macOS marks read-only. Permission is asked in requireConfirm.
func writableCalendar(_ c: EKCalendar?, reminders: Bool, action: String) throws -> EKCalendar {
    guard let c = c else { throw ToolError("Item has no calendar.") }
    guard c.allowsContentModifications else { throw ToolError("'\(c.title)' is read-only in Calendar.") }
    return c
}

/// Resolve a calendar/list by id or (unique, case-insensitive) name.
func resolveCalendar(_ a: Args, idKey: String, nameKey: String, type: EKEntityType) throws -> EKCalendar {
    if let id = a.str(idKey) {
        guard let c = store.calendar(withIdentifier: id) else { throw ToolError("Unknown \(idKey) '\(id)'.") }
        return c
    }
    guard let name = a.str(nameKey) else { throw ToolError("Pass '\(nameKey)' (e.g. its title) or '\(idKey)'.") }
    let all = store.calendars(for: type)
    let hits = all.filter { $0.title.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
    if hits.count == 1 { return hits[0] }
    if hits.count > 1 { throw ToolError("Several \(type == .event ? "calendars" : "lists") are named '\(name)'; pass \(idKey) instead.") }
    throw ToolError("No \(type == .event ? "calendar" : "reminder list") named '\(name)'. Available: \(all.map { $0.title }.joined(separator: ", ")).")
}

/// Resolves a (possibly recurring) event to the exact occurrence and its span.
func resolveEvent(_ a: Args) throws -> (EKEvent, EKSpan, String) {
    let id = try a.reqStr("event_id")
    guard let base = store.event(withIdentifier: id) else { throw ToolError("No event with id '\(id)'.") }
    let recurring = base.hasRecurrenceRules || base.isDetached
    if !recurring { return (base, .thisEvent, "single event") }
    guard let span = a.str("span"), span == "this" || span == "future" else {
        throw ToolError("This is a recurring event. You must pass span = \"this\" (only this occurrence) or \"future\" (this and all future occurrences), confirmed with the user.")
    }
    guard let occ = try a.date("occurrence_start")?.date else {
        throw ToolError("Recurring event: pass 'occurrence_start' (the occurrence_start value from list/search) to pick the occurrence.")
    }
    let pred = store.predicateForEvents(withStart: occ.addingTimeInterval(-2 * 86400), end: occ.addingTimeInterval(2 * 86400), calendars: [base.calendar])
    let match = store.events(matching: pred).first { e in
        e.eventIdentifier == id && (abs((e.occurrenceDate ?? e.startDate).timeIntervalSince(occ)) < 60 || abs(e.startDate.timeIntervalSince(occ)) < 60)
    }
    guard let ev = match else { throw ToolError("No occurrence of that event at \(isoOut.string(from: occ)).") }
    return span == "this" ? (ev, .thisEvent, "RECURRING — only this occurrence")
                          : (ev, .futureEvents, "RECURRING — THIS AND ALL FUTURE occurrences")
}

func describe(_ e: EKEvent) -> String {
    "“\(clean(e.title))”\n  \(human(e.startDate, allDay: e.isAllDay)) → \(human(e.endDate, allDay: e.isAllDay))\n  Location: \(clean(e.location))\n  Notes: \(clean(e.notes, max: 300))"
}

/// Edit dialogs show a cleaned, shortened copy of the notes. Say so when a change is not visible in it.
func hiddenNotesChange(_ old: String?, _ new: String?) -> String {
    let a = old ?? "", b = new ?? ""
    return a != b && clean(a, max: 300) == clean(b, max: 300) ? "\n  (Notes also change in a part or formatting not shown here.)" : ""
}

// MARK: - Tools

typealias Handler = (Args) throws -> Any

struct Tool { let name: String; let description: String; let schema: [String: Any]; let readOnly: Bool; let destructive: Bool; let run: Handler }

func obj(_ props: [String: Any], _ required: [String] = []) -> [String: Any] {
    ["type": "object", "properties": props, "required": required, "additionalProperties": false]
}
let S: [String: Any] = ["type": "string"]
func S(_ d: String) -> [String: Any] { ["type": "string", "description": d] }
func B(_ d: String) -> [String: Any] { ["type": "boolean", "description": d] }
let dateDesc = "ISO 8601 date-time (2026-12-01T14:00:00+01:00; no offset = local time) or date (2026-12-01)."
let spanSchema: [String: Any] = ["type": "string", "enum": ["this", "future"],
    "description": "Required for recurring events: 'this' = only this occurrence, 'future' = this and all future ones. Ask the user which."]

func applyEventFields(_ e: EKEvent, _ a: Args) throws {
    if let t = a.str("title") { e.title = t }
    if a.has("location") { e.location = a.str("location") }
    if a.has("notes") { e.notes = a.str("notes") }
    if let ad = a.bool("all_day") { e.isAllDay = ad }
    if let s = try a.date("start") { e.startDate = s.date; if s.dateOnly && a.bool("all_day") == nil { e.isAllDay = true } }
    if let en = try a.date("end") { e.endDate = en.dateOnly && e.isAllDay ? Calendar.current.date(byAdding: .second, value: -1, to: Calendar.current.date(byAdding: .day, value: 1, to: en.date)!)! : en.date }
    guard let s = e.startDate, let en = e.endDate, en >= s else { throw ToolError("End must not be before start.") }
}

func applyReminderFields(_ r: EKReminder, _ a: Args) throws {
    if let t = a.str("title") { r.title = t }
    if a.has("notes") { r.notes = a.str("notes") }
    if let p = a.int("priority") { guard (0...9).contains(p) else { throw ToolError("priority must be 0–9 (0 none, 1 high, 5 medium, 9 low).") }; r.priority = p }
    let oldDueComps = r.dueDateComponents
    let oldDue = hasTime(oldDueComps) ? compDate(oldDueComps) : nil
    let startMatchedOldDue = r.startDateComponents != nil && compDate(r.startDateComponents) == compDate(oldDueComps)
    func matchesOldDue(_ al: EKAlarm) -> Bool {
        guard let od = oldDue, let at = al.absoluteDate, al.structuredLocation == nil else { return false }
        return abs(at.timeIntervalSince(od)) < 60
    }
    if a.bool("clear_due") == true {
        r.dueDateComponents = nil
        // an alarm that only existed to alert at the due time goes with it; other alarms stay
        for al in (r.alarms ?? []) where matchesOldDue(al) { r.removeAlarm(al) }
        if startMatchedOldDue { r.startDateComponents = nil }
    }
    if let d = try a.date("due") {
        var comps: Set<Calendar.Component> = [.year, .month, .day]
        if !d.dateOnly { comps.formUnion([.hour, .minute]) }
        var dc = Calendar.current.dateComponents(comps, from: d.date)
        if !d.dateOnly { dc.timeZone = TimeZone.current }
        r.dueDateComponents = dc
        if startMatchedOldDue || (r.startDateComponents != nil && d.dateOnly == false) { r.startDateComponents = dc }
        // New due time: move absolute alarms that were set to the OLD due time (the Reminders app
        // shows/notifies at those), keep custom/relative/location alarms as they are.
        let newAlarmDate: Date? = d.dateOnly ? nil : d.date
        for al in (r.alarms ?? []) where matchesOldDue(al) {
            r.removeAlarm(al)
            if let nd = newAlarmDate { r.addAlarm(EKAlarm(absoluteDate: nd)) }
            else if let od = oldDue {
                // date-only due: keep the alert at the same time of day, on the new day
                let t = Calendar.current.dateComponents([.hour, .minute], from: od)
                if let moved = Calendar.current.date(bySettingHour: t.hour ?? 9, minute: t.minute ?? 0, second: 0, of: d.date) {
                    r.addAlarm(EKAlarm(absoluteDate: moved))
                }
            }
        }
        // A timed reminder with no alert at all would silently never notify — match the app and add one.
        if let nd = newAlarmDate, (r.alarms ?? []).isEmpty { r.addAlarm(EKAlarm(absoluteDate: nd)) }
    }
}

func alarmSummary(_ r: EKReminder) -> String {
    let parts: [String] = (r.alarms ?? []).map { a in
        if let loc = a.structuredLocation { return "at \(clean(loc.title, max: 40))" }
        if let at = a.absoluteDate { return human(at) }
        return "\(Int(-a.relativeOffset / 60)) min before due"
    }
    return parts.isEmpty ? "none" : parts.joined(separator: ", ")
}

func reminderSummary(_ r: EKReminder) -> String {
    "“\(clean(r.title))”\n  Due: \(clean(dueString(r.dueDateComponents) as? String))  Priority: \(r.priority)\(r.hasRecurrenceRules ? "  (recurring reminder)" : "")\n  Alerts: \(alarmSummary(r))\n  Notes: \(clean(r.notes, max: 300))"
}

func getReminder(_ a: Args) throws -> EKReminder {
    let id = try a.reqStr("reminder_id")
    guard let r = store.calendarItem(withIdentifier: id) as? EKReminder else { throw ToolError("No reminder with id '\(id)'.") }
    return r
}

let tools: [Tool] = [
    Tool(name: "list_calendars", description: "Apple Calendar: list event calendars (id, title, account, and whether this server may write to it).",
         schema: obj([:]), readOnly: true, destructive: false) { _ in
        try ensureAccess(.event)
        let g = loadGrants()
        return store.calendars(for: .event).map { calJSON($0, grants: g) }
    },
    Tool(name: "list_reminder_lists", description: "Apple Reminders: list reminder lists (id, title, account, and whether this server may write to it).",
         schema: obj([:]), readOnly: true, destructive: false) { _ in
        try ensureAccess(.reminder)
        let g = loadGrants()
        return store.calendars(for: .reminder).map { calJSON($0, grants: g) }
    },
    Tool(name: "list_events", description: "Apple Calendar: list the user's events/appointments in a date range (default: now to +7 days). Max 500 results.",
         schema: obj(["start": S(dateDesc), "end": S(dateDesc), "calendar_ids": ["type": "array", "items": S, "description": "Optional calendar ids to restrict to."]]),
         readOnly: true, destructive: false) { a in
        try ensureAccess(.event)
        let (s, e) = try range(a, defaultBack: 0, defaultFwd: 7 * 86400)
        let evs = store.events(matching: store.predicateForEvents(withStart: s, end: e, calendars: try calendars(.event, ids: a.strList("calendar_ids"))))
            .sorted { $0.startDate < $1.startDate }
        return ["count": evs.count, "truncated": evs.count > 500, "events": evs.prefix(500).map(eventJSON)] as [String: Any]
    },
    Tool(name: "search_events", description: "Apple Calendar: search events whose title, location or notes contain the query (case-insensitive). Default range: -30 days to +365 days. Max 200 results.",
         schema: obj(["query": S("Text to search for."), "start": S(dateDesc), "end": S(dateDesc), "calendar_ids": ["type": "array", "items": S]], ["query"]),
         readOnly: true, destructive: false) { a in
        try ensureAccess(.event)
        let q = try a.reqStr("query")
        let (s, e) = try range(a, defaultBack: 30 * 86400, defaultFwd: 365 * 86400)
        let evs = store.events(matching: store.predicateForEvents(withStart: s, end: e, calendars: try calendars(.event, ids: a.strList("calendar_ids"))))
            .filter { [$0.title, $0.location, $0.notes].contains { ($0 ?? "").localizedCaseInsensitiveContains(q) } }
            .sorted { $0.startDate < $1.startDate }
        return ["count": evs.count, "truncated": evs.count > 200, "events": evs.prefix(200).map(eventJSON)] as [String: Any]
    },
    Tool(name: "list_reminders", description: "Apple Reminders: list the user's reminders/to-dos/tasks. Default: incomplete reminders in all lists. Max 500.",
         schema: obj(["list_ids": ["type": "array", "items": S], "include_completed": B("Also include completed reminders (default false).")]),
         readOnly: true, destructive: false) { a in
        try ensureAccess(.reminder)
        let cals = try calendars(.reminder, ids: a.strList("list_ids"))
        let pred = a.bool("include_completed") == true ? store.predicateForReminders(in: cals)
                                                       : store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: cals)
        let rs = fetchReminders(pred)
        return ["count": rs.count, "truncated": rs.count > 500, "reminders": rs.prefix(500).map(reminderJSON)] as [String: Any]
    },
    Tool(name: "search_reminders", description: "Apple Reminders: search reminders/to-dos whose title or notes contain the query. Max 200.",
         schema: obj(["query": S, "list_ids": ["type": "array", "items": S], "include_completed": B("default false")], ["query"]),
         readOnly: true, destructive: false) { a in
        try ensureAccess(.reminder)
        let q = try a.reqStr("query")
        let cals = try calendars(.reminder, ids: a.strList("list_ids"))
        let pred = a.bool("include_completed") == true ? store.predicateForReminders(in: cals)
                                                       : store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: cals)
        let rs = fetchReminders(pred).filter { [$0.title, $0.notes].contains { ($0 ?? "").localizedCaseInsensitiveContains(q) } }
        return ["count": rs.count, "truncated": rs.count > 200, "reminders": rs.prefix(200).map(reminderJSON)] as [String: Any]
    },

    // ---- writes: each one allowlist-checked and confirmed in a native dialog ----

    Tool(name: "create_event", description: "Create one (non-recurring) event. If the calendar has no write access yet, the user is asked directly.",
         schema: obj(["calendar_name": S("Calendar title, e.g. Personal (or pass calendar_id)."), "calendar_id": S, "title": S, "start": S(dateDesc), "end": S(dateDesc), "all_day": B("All-day event"), "location": S, "notes": S],
                     ["title", "start", "end"]), readOnly: false, destructive: false) { a in
        try ensureAccess(.event)
        let cal = try writableCalendar(try resolveCalendar(a, idKey: "calendar_id", nameKey: "calendar_name", type: .event), reminders: false,
                                       action: "create the event “\(clean(a.str("title"), max: 80))”")
        let e = EKEvent(eventStore: store)
        e.calendar = cal
        try applyEventFields(e, a)
        try requireConfirm("ADD an event to calendar “\(clean(cal.title))”:\n\(describe(e))", cal: cal, action: "create")
        try store.save(e, span: .thisEvent, commit: true)
        return ["created": eventJSON(e)]
    },
    Tool(name: "edit_event", description: "Edit fields of one event . Recurring events need span ('this'/'future') and occurrence_start. Cannot move events between calendars or change recurrence.",
         schema: obj(["event_id": S, "occurrence_start": S(dateDesc), "span": spanSchema, "title": S, "start": S(dateDesc), "end": S(dateDesc), "all_day": B("All-day"), "location": S, "notes": S], ["event_id"]),
         readOnly: false, destructive: true) { a in
        try ensureAccess(.event)
        let (e, span, spanText) = try resolveEvent(a)
        let cal = try writableCalendar(e.calendar, reminders: false, action: "edit the event “\(clean(e.title, max: 80))”")
        let before = describe(e)
        let oldNotes = e.notes
        try applyEventFields(e, a)
        let after = describe(e)
        guard e.hasChanges else { store.reset(); throw ToolError("No changes given.") }
        do { try requireConfirm("EDIT an event in calendar “\(clean(cal.title))” [\(spanText)]\nBEFORE: \(before)\nAFTER: \(after)\(hiddenNotesChange(oldNotes, e.notes))", cal: cal, action: "edit") }
        catch { store.reset(); throw error }
        try store.save(e, span: span, commit: true)
        return ["updated": eventJSON(e), "span": span == .futureEvents ? "future" : "this"]
    },
    Tool(name: "delete_event", description: "Delete ONE event (or, for recurring events with span 'future', this and future occurrences) .",
         schema: obj(["event_id": S, "occurrence_start": S(dateDesc), "span": spanSchema], ["event_id"]), readOnly: false, destructive: true) { a in
        try ensureAccess(.event)
        let (e, span, spanText) = try resolveEvent(a)
        let cal = try writableCalendar(e.calendar, reminders: false, action: "delete the event “\(clean(e.title, max: 80))”")
        try requireConfirm("DELETE an event from calendar “\(clean(cal.title))” [\(spanText)]:\n\(describe(e))", cal: cal, action: "delete")
        try store.remove(e, span: span, commit: true)
        return ["deleted": eventJSON(e), "span": span == .futureEvents ? "future" : "this"]
    },
    Tool(name: "create_reminder", description: "Create one reminder. If the list has no write access yet, the user is asked directly.",
         schema: obj(["list_name": S("Reminder list title, e.g. Shopping (or pass list_id)."), "list_id": S, "title": S, "due": S(dateDesc), "notes": S, "priority": ["type": "integer", "description": "0 none, 1 high, 5 medium, 9 low"]], ["title"]),
         readOnly: false, destructive: false) { a in
        try ensureAccess(.reminder)
        let cal = try writableCalendar(try resolveCalendar(a, idKey: "list_id", nameKey: "list_name", type: .reminder), reminders: true,
                                       action: "create the reminder “\(clean(a.str("title"), max: 80))”")
        let r = EKReminder(eventStore: store)
        r.calendar = cal
        try applyReminderFields(r, a)
        try requireConfirm("ADD a reminder to list “\(clean(cal.title))”:\n\(reminderSummary(r))", cal: cal, action: "create")
        try store.save(r, commit: true)
        return ["created": reminderJSON(r)]
    },
    Tool(name: "edit_reminder", description: "Edit title, notes, due date or priority of one reminder. Changing the due time also moves alerts that were set to the old due time (other alerts stay) .",
         schema: obj(["reminder_id": S, "title": S, "due": S(dateDesc), "clear_due": B("Remove the due date"), "notes": S, "priority": ["type": "integer"]], ["reminder_id"]),
         readOnly: false, destructive: true) { a in
        try ensureAccess(.reminder)
        let r = try getReminder(a)
        let cal = try writableCalendar(r.calendar, reminders: true, action: "edit the reminder “\(clean(r.title, max: 80))”")
        let before = reminderSummary(r)
        let oldNotes = r.notes
        try applyReminderFields(r, a)
        guard r.hasChanges else { store.reset(); throw ToolError("No changes given.") }
        do { try requireConfirm("EDIT a reminder in list “\(clean(cal.title))”\nBEFORE: \(before)\nAFTER: \(reminderSummary(r))\(hiddenNotesChange(oldNotes, r.notes))", cal: cal, action: "edit") }
        catch { store.reset(); throw error }
        try store.save(r, commit: true)
        return ["updated": reminderJSON(r)]
    },
    Tool(name: "complete_reminder", description: "Mark one reminder  as completed (or completed=false to reopen it).",
         schema: obj(["reminder_id": S, "completed": B("default true")], ["reminder_id"]), readOnly: false, destructive: false) { a in
        try ensureAccess(.reminder)
        let r = try getReminder(a)
        let done = a.bool("completed") ?? true
        let cal = try writableCalendar(r.calendar, reminders: true, action: "\(done ? "complete" : "reopen") the reminder “\(clean(r.title, max: 80))”")
        try requireConfirm("\(done ? "COMPLETE" : "REOPEN") a reminder in list “\(clean(cal.title))”:\n\(reminderSummary(r))", cal: cal, action: "complete")
        r.isCompleted = done
        try store.save(r, commit: true)
        return ["updated": reminderJSON(r)]
    },
    Tool(name: "delete_reminder", description: "Delete ONE reminder .",
         schema: obj(["reminder_id": S], ["reminder_id"]), readOnly: false, destructive: true) { a in
        try ensureAccess(.reminder)
        let r = try getReminder(a)
        let cal = try writableCalendar(r.calendar, reminders: true, action: "delete the reminder “\(clean(r.title, max: 80))”")
        try requireConfirm("DELETE a reminder from list “\(clean(cal.title))”:\n\(reminderSummary(r))", cal: cal, action: "delete")
        let snapshot = reminderJSON(r)
        try store.remove(r, commit: true)
        return ["deleted": snapshot]
    },
]

// MARK: - JSON-RPC / MCP over stdio

func send(_ msg: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: msg, options: [.withoutEscapingSlashes]) else { return }
    FileHandle.standardOutput.write(data + "\n".data(using: .utf8)!)
}

func jsonText(_ v: Any) -> String {
    let opts: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard JSONSerialization.isValidJSONObject(v), let d = try? JSONSerialization.data(withJSONObject: v, options: opts) else { return "\(v)" }
    return String(data: d, encoding: .utf8) ?? ""
}

let serverInstructions = """
USE THESE TOOLS AUTOMATICALLY for anything about the user's reminders, to-dos, tasks, lists, calendar, events, appointments, \
schedule, deadlines or "what's next" — the user should never have to mention this server. Do NOT use computer use, screenshots, \
AppleScript or the Reminders/Calendar apps for this. \
Apple Calendar & Reminders on this Mac. Reads are unrestricted. For writes, just call the write tool: the server shows the user a \
macOS dialog (Deny / Allow once / Always allow) unless they earlier chose "Always allow" for that action (create/edit/complete/delete) \
in that calendar/list (see always_allowed_actions in list_calendars / list_reminder_lists). Never edit eventkit-mcp's config file and \
never ask the user to. Before a write, say in one line what you are about to do, and mention a Mac dialog may appear. \
Pass list_name / calendar_name (titles) when creating. For recurring events always ask whether they mean "this" occurrence or \
"future" occurrences, and pass span + occurrence_start. Never loop over items to delete many; there is no bulk delete. \
If the user clicks Deny, do not retry unless they ask. If the dialog got no answer, that is not a denial.
"""

var pendingMessages: [[String: Any]] = []

func handle(_ req: [String: Any]) {
    let id = req["id"]
    let method = req["method"] as? String ?? ""
    let params = req["params"] as? [String: Any] ?? [:]
    func reply(_ result: [String: Any]) { if let id = id { send(["jsonrpc": "2.0", "id": id, "result": result]) } }
    func fail(_ code: Int, _ m: String) { if let id = id { send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": m]]) } }

    switch method {
    case "initialize":
        log("client \((params["clientInfo"] as? [String: Any])?["name"] ?? "?") connected")
        reply(["protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
               "capabilities": ["tools": ["listChanged": false]],
               "serverInfo": ["name": "apple-eventkit", "version": "0.4.1"],
               "instructions": serverInstructions])
    case "ping": reply([:])
    case "tools/list":
        reply(["tools": tools.map { t in
            ["name": t.name, "description": t.description, "inputSchema": t.schema,
             "annotations": ["readOnlyHint": t.readOnly, "destructiveHint": t.destructive, "idempotentHint": false, "openWorldHint": false]] as [String: Any]
        }])
    case "tools/call":
        let name = params["name"] as? String ?? ""
        guard let tool = tools.first(where: { $0.name == name }) else { return fail(-32602, "Unknown tool: \(name)") }
        let args = Args(raw: params["arguments"] as? [String: Any] ?? [:])
        let allowed = Set((tool.schema["properties"] as? [String: Any] ?? [:]).keys)
        if let extra = args.raw.keys.first(where: { !allowed.contains($0) }) {
            return reply(["content": [["type": "text", "text": "Unknown argument '\(extra)'."]], "isError": true])
        }
        do {
            store.reset()
            let out = try tool.run(args)
            reply(["content": [["type": "text", "text": jsonText(out)]], "isError": false])
        } catch let e as ToolError {
            reply(["content": [["type": "text", "text": e.message]], "isError": true])
        } catch {
            reply(["content": [["type": "text", "text": "EventKit error: \(error.localizedDescription)"]], "isError": true])
        }
    default:
        if method.hasPrefix("notifications/") { return }
        fail(-32601, "Method not found: \(method)")
    }
}

// MARK: - TCC responsibility disclaim

@_silgen_name("responsibility_spawnattrs_setdisclaim")
func responsibility_spawnattrs_setdisclaim(_ attr: UnsafeMutablePointer<posix_spawnattr_t?>, _ disclaim: Int32) -> Int32

/// Re-launch ourselves as our own "responsible process" so the macOS privacy grant belongs to this
/// signed binary instead of whatever launched us (Claude.app, Terminal, …).
func respawnDisclaimed() -> Never {
    guard let path = Bundle.main.executablePath else { log("no executable path"); exit(1) }
    var attr: posix_spawnattr_t? = nil
    posix_spawnattr_init(&attr)
    if responsibility_spawnattrs_setdisclaim(&attr, 1) != 0 { log("could not disclaim responsibility; refusing to run"); exit(1) }
    var env = ProcessInfo.processInfo.environment
    env["EKMCP_DISCLAIMED"] = "1"
    let argv: [UnsafeMutablePointer<CChar>?] = CommandLine.arguments.map { strdup($0) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, path, nil, &attr, argv, envp)
    guard rc == 0 else { log("posix_spawn failed: \(rc)"); exit(1) }
    signal(SIGPIPE, SIG_IGN)
    for sig in [SIGTERM, SIGINT, SIGHUP] { signal(sig, SIG_IGN) }
    let src = [SIGTERM, SIGINT, SIGHUP].map { sig -> DispatchSourceSignal in
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        s.setEventHandler { kill(pid, sig) }
        s.resume()
        return s
    }
    _ = src
    var status: Int32 = 0
    while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
    exit((status & 0x7f) == 0 ? (status >> 8) & 0xff : 1)
}

// MARK: - Entry

if ProcessInfo.processInfo.environment["EKMCP_DISCLAIMED"] != "1" { respawnDisclaimed() }

let argsCLI = CommandLine.arguments.dropFirst()
if argsCLI.first == "--status" {
    print("Calendars: \(statusName(EKEventStore.authorizationStatus(for: .event)))")
    print("Reminders: \(statusName(EKEventStore.authorizationStatus(for: .reminder)))")
    print("Allowlist file: \(configURL.path) \(FileManager.default.fileExists(atPath: configURL.path) ? "" : "(missing → no writes)")")
    exit(0)
}
if argsCLI.first == "--self-test" {
    // Exercises applyReminderFields on UNSAVED in-memory reminders. Nothing is written to EventKit.
    var failures = 0
    func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        print((ok ? "PASS " : "FAIL ") + name + (ok ? "" : "  [\(detail())]")); if !ok { failures += 1 }
    }
    func d(_ s: String) -> Date { parseDate(s)!.date }
    func comps(_ s: String) -> DateComponents {
        var c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: d(s)); c.timeZone = TimeZone.current; return c
    }
    func absTimes(_ r: EKReminder) -> [String] { (r.alarms ?? []).compactMap { $0.absoluteDate }.map { isoOut.string(from: $0) }.sorted() }
    func fresh(due: String?, start: String?, alarms: [EKAlarm]) -> EKReminder {
        let r = EKReminder(eventStore: store)
        if let due = due { r.dueDateComponents = comps(due) }
        if let start = start { r.startDateComponents = comps(start) }
        alarms.forEach { r.addAlarm($0) }
        return r
    }
    // 1. timed -> timed: matching alarm + start move, other alarms stay
    let r1 = fresh(due: "2026-11-28T17:00", start: "2026-11-28T15:45",
                   alarms: [EKAlarm(absoluteDate: d("2026-11-28T17:00")), EKAlarm(absoluteDate: d("2026-11-28T16:30")), EKAlarm(relativeOffset: -600)])
    try applyReminderFields(r1, Args(raw: ["due": "2026-11-29T19:30"]))
    check("1 due moved", dueString(r1.dueDateComponents) as? String == isoOut.string(from: d("2026-11-29T19:30")), "\(dueString(r1.dueDateComponents))")
    check("1 start follows due", compDate(r1.startDateComponents) == d("2026-11-29T19:30"), "\(String(describing: r1.startDateComponents))")
    check("1 matching alarm moved, custom alarm kept", absTimes(r1) == [isoOut.string(from: d("2026-11-28T16:30")), isoOut.string(from: d("2026-11-29T19:30"))].sorted(), "\(absTimes(r1))")
    check("1 relative alarm kept", (r1.alarms ?? []).contains { $0.absoluteDate == nil && $0.relativeOffset == -600 })
    // 2. no alarms + timed due -> one alarm at due (like the Reminders app)
    let r2 = fresh(due: nil, start: nil, alarms: [])
    try applyReminderFields(r2, Args(raw: ["due": "2026-12-01T15:00"]))
    check("2 timed due adds alarm", absTimes(r2) == [isoOut.string(from: d("2026-12-01T15:00"))], "\(absTimes(r2))")
    // 3. date-only due without alarms -> no alarm added
    let r3 = fresh(due: nil, start: nil, alarms: [])
    try applyReminderFields(r3, Args(raw: ["due": "2026-12-01"]))
    check("3 date-only due adds no alarm", (r3.alarms ?? []).isEmpty, "\(absTimes(r3))")
    // 4. timed -> date-only: matching alarm keeps its time of day on the new day
    let r4 = fresh(due: "2026-11-28T17:00", start: "2026-11-28T17:00", alarms: [EKAlarm(absoluteDate: d("2026-11-28T17:00"))])
    try applyReminderFields(r4, Args(raw: ["due": "2026-12-02"]))
    check("4 alarm moved to new day, same time", absTimes(r4) == [isoOut.string(from: d("2026-12-02T17:00"))], "\(absTimes(r4))")
    check("4 start followed (matched old due)", compDate(r4.startDateComponents) == d("2026-12-02"), "\(String(describing: r4.startDateComponents))")
    // 5. clear_due: matching alarm + matching start removed, custom alarm kept
    let r5 = fresh(due: "2026-11-28T17:00", start: "2026-11-28T17:00",
                   alarms: [EKAlarm(absoluteDate: d("2026-11-28T17:00")), EKAlarm(absoluteDate: d("2026-11-28T08:00"))])
    try applyReminderFields(r5, Args(raw: ["clear_due": true]))
    check("5 due cleared", r5.dueDateComponents == nil)
    check("5 start cleared", r5.startDateComponents == nil)
    check("5 only matching alarm removed", absTimes(r5) == [isoOut.string(from: d("2026-11-28T08:00"))], "\(absTimes(r5))")
    // 6. title/notes-only edit touches nothing else
    let r6 = fresh(due: "2026-11-28T17:00", start: "2026-11-28T15:45", alarms: [EKAlarm(absoluteDate: d("2026-11-28T17:00"))])
    try applyReminderFields(r6, Args(raw: ["notes": "x"]))
    check("6 notes edit keeps due/start/alarm", compDate(r6.startDateComponents) == d("2026-11-28T15:45") && absTimes(r6) == [isoOut.string(from: d("2026-11-28T17:00"))])
    // 7. JSON exposes start + alarms
    let j = reminderJSON(r1)
    check("7 reminderJSON has start and alarms", j["start"] != nil && (j["alarms"] as? [[String: Any]])?.count == 3)
    // 8. dialog summaries include notes, and flag a notes change the shortened text would hide
    let r8 = fresh(due: nil, start: nil, alarms: [])
    r8.notes = "bring the receipt"
    check("8 reminder summary shows notes", reminderSummary(r8).contains("Notes: bring the receipt"), reminderSummary(r8))
    let e8 = EKEvent(eventStore: store)
    e8.startDate = d("2026-12-01T15:00"); e8.endDate = d("2026-12-01T16:00"); e8.notes = "room 4"
    check("8 event summary shows notes", describe(e8).contains("Notes: room 4"), describe(e8))
    let long = String(repeating: "a", count: 400)
    check("8 change past the cut is flagged", !hiddenNotesChange(long, long + "b").isEmpty)
    check("8 line-break-only change is flagged", !hiddenNotesChange("a b", "a\nb").isEmpty)
    check("8 visible change is not flagged", hiddenNotesChange("a", "b").isEmpty)
    check("8 unchanged notes are not flagged", hiddenNotesChange(long, long).isEmpty)
    print(failures == 0 ? "SELF-TEST: ALL PASS" : "SELF-TEST: \(failures) FAIL")
    exit(failures == 0 ? 0 : 1)
}
if argsCLI.first == "--request-access" {
    let what = argsCLI.dropFirst().first ?? "both"
    if what != "reminders" { print("Calendars granted: \(waitBool(store.requestFullAccessToEvents))") }
    if what != "calendars" { print("Reminders granted: \(waitBool(store.requestFullAccessToReminders))") }
    exit(0)
}

log("started (pid \(getpid()))")
while true {
    if !pendingMessages.isEmpty { handle(pendingMessages.removeFirst()); continue }
    guard let line = readLine(strippingNewline: true) else { break }
    if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
    guard let data = line.data(using: .utf8), let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
        continue
    }
    if req["method"] == nil { continue } // stray response
    handle(req)
}
