// Notch Pet: a small cat that lives beside the MacBook notch and reacts to
// what Claude Code is doing on this Mac.
//
// It reads these local files, and writes none of the first five:
//   ~/.claude/sessions/<pid>.json   each running session: busy, waiting, idle
//   ~/.claude/notch-pet/usage.json   the 5-hour and weekly usage, written
//                                    after each turn by the notch-pet-feed
//                                    add-on (~/.claude/skills/notch-pet-feed)
//   ~/.claude/scripts/usage-live.json   the same from a terminal status line,
//                                       where that file exists; the newer wins
//   ~/.codex/sessions/**/*.jsonl   where Codex (the ChatGPT app) has been
//                                   used: its chats of the last twelve hours,
//                                   for where their turns start and end, and
//                                   the weekly usage it noted last
//   ~/.codex/session_index.jsonl   the names of those chats
//   ~/.claude/notch-pet/jobs/*.json   other commands, as the `notch` command
//                                     reports them; a finished one is read
//                                     once and its file removed
// It keeps its own settings and the week's usage readings in its preferences.
// It never touches the network.
//
// It also listens on a local socket (~/.claude/notch-pet/approve.sock) for
// permission requests that Claude Code's PermissionRequest hook relays through
// ~/.claude/notch-pet/approve-hook.py, where the person has set that hook up.
// A request is answered only by the person's own click on Allow or Deny here;
// with no click, the request goes back to Claude's own prompt.

import AppKit
import Combine
import SwiftUI

// MARK: - Claude's sessions

struct ClaudeSession: Identifiable, Equatable {
    let id: Int32
    let name: String
    let status: String
    let waitingFor: String?
    let startedAt: Double
    /// When the status last changed, in seconds since 1970.
    let statusSince: Double
    /// The desktop app's own id for the session, when the app hosts it.
    let hostSessionId: String?
    /// Claude Code's id for the session, as its hooks name it.
    let sessionId: String?
}

func loadSessions() -> [ClaudeSession] {
    let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/sessions")
    guard
        let files = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil)
    else { return [] }

    var found: [ClaudeSession] = []

    // Only the status files: the folder's other files are not ours to open.
    for file in files where file.pathExtension == "json" {
        guard
            let data = try? Data(contentsOf: file),
            let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let pid = (record["pid"] as? NSNumber)?.int32Value
        else { continue }

        // A file whose process is gone is left over from a crash.
        if kill(pid, 0) != 0 && errno != EPERM { continue }

        let folderName = (record["cwd"] as? String).map {
            URL(fileURLWithPath: $0).lastPathComponent
        }
        let name = (record["name"] as? String) ?? folderName ?? "Claude session"
        let since =
            (record["statusUpdatedAt"] as? NSNumber)?.doubleValue
            ?? (record["startedAt"] as? NSNumber)?.doubleValue ?? 0

        found.append(
            ClaudeSession(
                id: pid,
                name: name,
                status: (record["status"] as? String) ?? "idle",
                waitingFor: record["waitingFor"] as? String,
                startedAt: (record["startedAt"] as? NSNumber)?.doubleValue ?? 0,
                statusSince: since / 1000,
                hostSessionId: record["hostSessionId"] as? String,
                sessionId: record["sessionId"] as? String))
    }

    return found.sorted { $0.startedAt > $1.startedAt }
}

// MARK: - Finding and opening a session's window

func parentPID(of pid: pid_t) -> pid_t? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
    return info.kp_eproc.e_ppid
}

/// The app a session runs in: the Claude desktop app, or the terminal a
/// command-line session was started from.
func ownerApp(of session: ClaudeSession) -> NSRunningApplication? {
    var pid = session.id

    for _ in 0..<16 {
        if let app = NSRunningApplication(processIdentifier: pid),
            app.activationPolicy == .regular
        {
            return app
        }
        guard let parent = parentPID(of: pid), parent > 1 else { break }
        pid = parent
    }

    return nil
}

/// The app a process runs in, found the same way: for a shell, its terminal.
func appOwning(_ process: pid_t) -> NSRunningApplication? {
    var pid = process

    for _ in 0..<16 {
        if let app = NSRunningApplication(processIdentifier: pid),
            app.activationPolicy == .regular
        {
            return app
        }
        guard let parent = parentPID(of: pid), parent > 1 else { break }
        pid = parent
    }

    return nil
}

func openSession(_ session: ClaudeSession) {
    // The desktop app takes a link that opens one session by its id.
    if let host = session.hostSessionId,
        host.range(of: "^local_[A-Za-z0-9-]+$", options: .regularExpression) != nil,
        let link = URL(string: "claude://code/continue?session=\(host)")
    {
        NSWorkspace.shared.open(link)
        return
    }

    ownerApp(of: session)?.activate()
}

// MARK: - Usage

struct Usage: Equatable {
    struct Window: Equatable {
        let percent: Double
        let resetsAt: Date?
    }

    /// A weekly limit that counts one model alone.
    struct ModelWindow: Equatable {
        let kind: String
        let title: String
        let window: Window
    }

    let fiveHour: Window?
    let week: Window?
    let models: [ModelWindow]
    let fetchedAt: Date

    /// Older than this, the numbers are history and say so.
    var isFresh: Bool { Date().timeIntervalSince(fetchedAt) < 30 * 60 }

    /// The fullest window that has not rolled over since it was read.
    var peak: Double {
        ([fiveHour, week] + models.map { Optional($0.window) })
            .compactMap { $0 }
            .filter { ($0.resetsAt ?? .distantFuture) > Date() }
            .map(\.percent).max() ?? 0
    }
}

/// The newer of the two readings: the feed add-on's and the status line's.
func loadUsage() -> Usage? {
    [".claude/notch-pet/usage.json", ".claude/scripts/usage-live.json"]
        .compactMap { loadUsage(at: $0) }
        .max { $0.fetchedAt < $1.fetchedAt }
}

func loadUsage(at path: String) -> Usage? {
    let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(path)
    guard
        let data = try? Data(contentsOf: file),
        let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let stamp = record["fetched_at"] as? String
    else { return nil }

    let withFraction = ISO8601DateFormatter()
    withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    guard let fetchedAt = withFraction.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp)
    else { return nil }

    func window(_ percent: String, _ resets: String) -> Usage.Window? {
        guard let value = (record[percent] as? NSNumber)?.doubleValue else { return nil }
        let at = (record[resets] as? NSNumber).map {
            Date(timeIntervalSince1970: $0.doubleValue)
        }
        return Usage.Window(percent: min(100, max(0, value)), resetsAt: at)
    }

    // Every window as Claude names it. A weekly one that is neither the
    // all-models window nor a pool shared between products counts one model.
    let shared = ["overage_included", "cowork", "oauth_apps"]
    let limits = (record["limits"] as? [[String: Any]]) ?? []
    let models: [Usage.ModelWindow] = limits.compactMap { one in
        guard
            let kind = one["kind"] as? String, kind.hasPrefix("seven_day_"),
            let value = (one["pct"] as? NSNumber)?.doubleValue
        else { return nil }

        let name = String(kind.dropFirst("seven_day_".count))
        if shared.contains(name) { return nil }

        let at = (one["resets_at"] as? NSNumber).map {
            Date(timeIntervalSince1970: $0.doubleValue)
        }
        return Usage.ModelWindow(
            kind: kind, title: modelTitles[name] ?? name.capitalized,
            window: Usage.Window(percent: min(100, max(0, value)), resetsAt: at))
    }

    return Usage(
        fiveHour: window("five_hour_pct", "five_hour_resets_at"),
        week: window("seven_day_pct", "seven_day_resets_at"),
        models: models,
        fetchedAt: fetchedAt)
}

/// What the card calls each per-model weekly limit.
let modelTitles = ["opus": "Opus", "sonnet": "Sonnet", "fable": "Fable"]

// MARK: - ChatGPT's usage

/// ChatGPT's weekly limit, as Codex last noted it in its own session records.
struct ChatGPTUsage: Equatable {
    let window: Usage.Window
    let readAt: Date
}

/// Codex writes its limits into a session's record after each reply. This
/// reads the newest such note from the records touched most recently.
final class ChatGPTUsageReader {
    private var seen = ""
    private var latest: ChatGPTUsage?

    func read() -> ChatGPTUsage? {
        let files = newestRecords()
        // Nothing written since the last look: the answer has not changed.
        let signature = files.map { "\($0.path):\($0.changed.timeIntervalSince1970)" }
            .joined(separator: "|")
        if signature == seen { return latest }
        seen = signature
        latest = files.compactMap { reading(in: $0.path) }.max { $0.readAt < $1.readAt }
        return latest
    }

    /// The three records changed last, among the last eight days' folders.
    private func newestRecords() -> [(path: String, changed: Date)] {
        let manager = FileManager.default
        let root = codexHome() + "/sessions"

        func newest(in folder: String, _ count: Int) -> [String] {
            ((try? manager.contentsOfDirectory(atPath: folder)) ?? [])
                .filter { !$0.hasPrefix(".") }
                .sorted(by: >).prefix(count).map { folder + "/" + $0 }
        }

        // sessions/<year>/<month>/<day>/rollout-*.jsonl, newest names first.
        var days: [String] = []
        for year in newest(in: root, 2) {
            for month in newest(in: year, 12) {
                days += newest(in: month, 31)
                if days.count >= 8 { break }
            }
            if days.count >= 8 { break }
        }

        var files: [(path: String, changed: Date)] = []
        for day in days.prefix(8) {
            for name in (try? manager.contentsOfDirectory(atPath: day)) ?? []
            where name.hasSuffix(".jsonl") {
                let path = day + "/" + name
                if let changed = (try? manager.attributesOfItem(atPath: path))?[.modificationDate]
                    as? Date
                {
                    files.append((path, changed))
                }
            }
        }
        return Array(files.sorted { $0.changed > $1.changed }.prefix(3))
    }

    /// The last usage note in the final half megabyte of one record.
    private func reading(in path: String) -> ChatGPTUsage? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        let span: UInt64 = 512 * 1024
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > span ? size - span : 0)
        guard let data = try? handle.readToEnd() else { return nil }

        let mark = Data("\"rate_limits\"".utf8)
        var end = data.endIndex
        // Lines from the last backwards; most say nothing about limits.
        while end > data.startIndex {
            let start = data[data.startIndex..<end].lastIndex(of: 0x0A).map { $0 + 1 }
                ?? data.startIndex
            let line = data[start..<end]
            if line.range(of: mark) != nil, let found = reading(from: line) { return found }
            end = start > data.startIndex ? start - 1 : data.startIndex
        }
        return nil
    }

    private func reading(from line: Data) -> ChatGPTUsage? {
        guard
            let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            let stamp = entry["timestamp"] as? String,
            let payload = entry["payload"] as? [String: Any],
            let limits = payload["rate_limits"] as? [String: Any]
        else { return nil }

        // Only ChatGPT's general limit, and only its weekly window.
        if let id = limits["limit_id"] as? String, id != "codex" { return nil }
        let week = ["primary", "secondary"].compactMap { limits[$0] as? [String: Any] }
            .first { (($0["window_minutes"] as? NSNumber)?.intValue ?? 0) >= 10000 }
        guard let week, let used = (week["used_percent"] as? NSNumber)?.doubleValue
        else { return nil }

        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let readAt = withFraction.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp)
        else { return nil }

        let resetsAt = (week["resets_at"] as? NSNumber).map {
            Date(timeIntervalSince1970: $0.doubleValue)
        }
        return ChatGPTUsage(
            window: Usage.Window(percent: min(100, max(0, used)), resetsAt: resetsAt),
            readAt: readAt)
    }
}

// MARK: - ChatGPT's chats

/// Where Codex, the engine of the ChatGPT app, keeps its files.
func codexHome() -> String {
    if let set = ProcessInfo.processInfo.environment["CODEX_HOME"], !set.isEmpty { return set }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
}

let chatGPTBundle = "com.openai.codex"
let chatGPTGreen = Color(red: 0.06, green: 0.64, blue: 0.5)

/// A question ChatGPT put to the person with choices to pick from, as the
/// chat's record notes it.
struct ChatQuestion: Equatable {
    /// ChatGPT's id for the asking, which the reply has to name.
    let callId: String
    /// The tool ChatGPT asked with: also named in the reply.
    let tool: String
    let questions: [Question]
    /// Every question is one choice from a few short ones, readable here whole.
    let fits: Bool
    let askedAt: Double

    /// ChatGPT's own shape for a question, or nil when it is not that shape.
    static func read(tool: String, callId: String, fields: [String: Any]?, at: Double)
        -> ChatQuestion?
    {
        guard let list = fields?["questions"] as? [[String: Any]], !list.isEmpty
        else { return nil }

        var questions: [Question] = []
        var fits = list.count <= 4
        for one in list {
            let text = (one["title"] ?? one["question"] ?? one["prompt"]) as? String ?? ""
            var choices: [Question.Option] = []
            for option in (one["options"] as? [Any]) ?? [] {
                if let label = option as? String {
                    choices.append(.init(label: label, detail: ""))
                } else if let fields = option as? [String: Any],
                    let label = (fields["label"] ?? fields["title"]) as? String
                {
                    choices.append(
                        .init(label: label, detail: (fields["description"] as? String) ?? ""))
                }
            }
            // One that takes several choices is answered in ChatGPT itself.
            let isMultiple = ["multiSelect", "multi_select", "multiple", "allow_multiple"]
                .contains { (one[$0] as? Bool) == true }
            let question = Question(text: text, options: choices, isMultiple: false)
            if isMultiple || text.isEmpty || !question.fits { fits = false }
            questions.append(question)
        }
        return ChatQuestion(callId: callId, tool: tool, questions: questions, fits: fits, askedAt: at)
    }
}

/// One chat in the ChatGPT app, as its own record on this Mac tells it.
struct ChatGPTChat: Identifiable, Equatable {
    /// The chat's id, which is also what the app's link to it takes.
    let id: String
    /// The id Codex's hooks name the chat by, where it differs.
    let sessionId: String?
    let name: String
    let isBusy: Bool
    /// When the turn in progress began, in seconds since 1970.
    let turnStartedAt: Double?
    /// When the last turn that ran to its end did so.
    let finishedAt: Double?
    let lastTurnSeconds: Double?
    let changedAt: Date
    /// A question with choices that the chat is still waiting on.
    var question: ChatQuestion? = nil
}

/// Follows the records of the chats used lately: each look reads only what a
/// record has gained since the last one, for where its turns start and end.
/// Who answers a ChatGPT chat's permission requests in its current turn, as
/// the chat's own record gives it: "user" when ChatGPT asks the person, or
/// "auto_review" when ChatGPT reviews them by itself. Nil when the record
/// cannot be found or does not say.
enum ChatGPTReviewer {
    /// Where each chat's record is, once found.
    private static var files: [String: String] = [:]

    static func of(chat id: String) -> String? {
        // An id is letters, digits and dashes: nothing that could be a path.
        guard
            id.count >= 8,
            id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        else { return nil }

        if let known = files[id], !FileManager.default.fileExists(atPath: known) { files[id] = nil }
        if files[id] == nil { files[id] = find(id) }
        guard let path = files[id], let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }

        // The turn's settings are one line near its start: the last such line
        // in the record. Look back from the end, further each time.
        let size = (try? file.seekToEnd()) ?? 0
        let mark = Data("\"type\":\"turn_context\"".utf8)
        var span: UInt64 = 1 << 20
        while true {
            let start = size > span ? size - span : 0
            try? file.seek(toOffset: start)
            let data = (try? file.readToEnd()) ?? Data()

            if let found = data.range(of: mark, options: .backwards) {
                let before = data[data.startIndex..<found.lowerBound].lastIndex(of: 0x0A)
                // Without the line's start in hand, look further back.
                if before != nil || start == 0 {
                    let from = before.map { data.index(after: $0) } ?? data.startIndex
                    let to = data[found.upperBound...].firstIndex(of: 0x0A) ?? data.endIndex
                    let line = try? JSONSerialization.jsonObject(with: data[from..<to]) as? [String: Any]
                    let settings = line?["payload"] as? [String: Any]
                    return settings?["approvals_reviewer"] as? String
                }
            }
            if start == 0 || span >= 64 << 20 { return nil }
            span *= 4
        }
    }

    private static func find(_ id: String) -> String? {
        let root = codexHome() + "/sessions"
        let ending = "-" + id + ".jsonl"
        guard let all = FileManager.default.enumerator(atPath: root) else { return nil }
        for case let name as String in all where name.hasSuffix(ending) {
            return root + "/" + name
        }
        return nil
    }
}

final class ChatGPTChatReader {
    private struct Track {
        var offset: UInt64 = 0
        var changed = Date.distantPast
        /// A chat of the person's own, not one a helper agent ran inside it.
        var isOwn: Bool?
        var sessionId: String?
        var startedAt: Double?
        var finishedAt: Double?
        var lastTurnSeconds: Double?
        var question: ChatQuestion?
        /// A question asked whose outcome the record has not yet given.
        var asking: ChatQuestion?
    }

    private var tracks: [String: Track] = [:]
    private var names: [String: String] = [:]
    private var namesChanged = Date.distantPast
    private static let marks = [
        "\"task_started\"", "\"task_complete\"", "\"turn_aborted\"", "\"request_user_input",
        "\"role\":\"user\"", "\"function_call_output\"",
    ].map { Data($0.utf8) }

    /// Chats with a turn running, and those used in the last twelve hours:
    /// the busy ones first, then the latest.
    func read(now: Date) -> [ChatGPTChat] {
        let manager = FileManager.default
        let root = codexHome() + "/sessions"

        func newest(in folder: String, _ count: Int) -> [String] {
            ((try? manager.contentsOfDirectory(atPath: folder)) ?? [])
                .filter { !$0.hasPrefix(".") }
                .sorted(by: >).prefix(count).map { folder + "/" + $0 }
        }

        // sessions/<year>/<month>/<day>/rollout-*.jsonl: the last three days.
        var days: [String] = []
        for year in newest(in: root, 2) {
            for month in newest(in: year, 12) {
                days += newest(in: month, 31)
                if days.count >= 3 { break }
            }
            if days.count >= 3 { break }
        }

        var seen: Set<String> = []
        for day in days.prefix(3) {
            for name in (try? manager.contentsOfDirectory(atPath: day)) ?? []
            where name.hasSuffix(".jsonl") {
                let path = day + "/" + name
                guard
                    let changed = (try? manager.attributesOfItem(atPath: path))?[.modificationDate]
                        as? Date
                else { continue }

                var track = tracks[path] ?? Track()
                let isWanted = track.startedAt != nil || now.timeIntervalSince(changed) < 12 * 3600
                guard isWanted else { continue }
                seen.insert(path)

                if track.isOwn == nil { readStart(of: path, into: &track) }
                if track.isOwn == true && changed != track.changed {
                    readNews(in: path, into: &track)
                    track.changed = changed
                }
                tracks[path] = track
            }
        }
        tracks = tracks.filter { seen.contains($0.key) }
        readNames()

        // A turn left open by an app that has gone is not running.
        let isAppRunning =
            !NSRunningApplication.runningApplications(withBundleIdentifier: chatGPTBundle).isEmpty

        let chats: [ChatGPTChat] = tracks.compactMap { path, track in
            guard track.isOwn == true else { return nil }
            // rollout-<date>T<time>-<the chat's id>.jsonl
            let file = (path as NSString).lastPathComponent.dropLast(".jsonl".count)
            guard file.count > 36 else { return nil }
            let id = String(file.suffix(36))

            let quiet = now.timeIntervalSince(track.changed)
            let isBusy = track.startedAt != nil && quiet < (isAppRunning ? 2 * 3600 : 300)
            // A question nobody answered in two hours is no longer waiting.
            let question = track.question.flatMap {
                now.timeIntervalSince1970 - $0.askedAt < 2 * 3600 ? $0 : nil
            }
            return ChatGPTChat(
                id: id, sessionId: track.sessionId, name: names[id] ?? "ChatGPT chat",
                isBusy: isBusy, turnStartedAt: isBusy ? track.startedAt : nil,
                finishedAt: track.finishedAt, lastTurnSeconds: track.lastTurnSeconds,
                changedAt: track.changed, question: question)
        }
        return chats.sorted {
            $0.isBusy != $1.isBusy ? $0.isBusy : $0.changedAt > $1.changedAt
        }
    }

    /// The record's first line says who started the chat.
    private func readStart(of path: String, into track: inout Track) {
        track.isOwn = false
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        guard
            let data = try? handle.read(upToCount: 1_000_000),
            let end = data.firstIndex(of: 0x0A),
            let entry = try? JSONSerialization.jsonObject(with: data[..<end]) as? [String: Any],
            entry["type"] as? String == "session_meta",
            let meta = entry["payload"] as? [String: Any]
        else { return }

        // A helper agent's record names its parent where a chat's names the app.
        track.isOwn = meta["source"] is String
        track.sessionId = meta["session_id"] as? String
    }

    /// Reads what the record has gained, for the turns that began or ended.
    private func readNews(in path: String, into track: inout Track) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }

        let size = (try? handle.seekToEnd()) ?? 0
        var from = track.offset
        var isMidLine = false
        // A first look, or a record rewritten shorter: its last two megabytes.
        if from == 0 || from > size {
            let span: UInt64 = 2 * 1024 * 1024
            from = size > span ? size - span : 0
            isMidLine = from > 0
        }
        try? handle.seek(toOffset: from)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return }

        var start = data.startIndex
        if isMidLine {
            guard let first = data.firstIndex(of: 0x0A) else { return }
            start = first + 1
        }

        while start < data.endIndex {
            // A line still being written waits for the next look.
            guard let end = data[start...].firstIndex(of: 0x0A) else { break }
            let line = data[start..<end]
            if Self.marks.contains(where: { line.range(of: $0) != nil }) {
                note(line, into: &track)
            }
            start = end + 1
        }
        track.offset = from + UInt64(start - data.startIndex)
    }

    private func note(_ line: Data, into track: inout Track) {
        guard
            let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            let event = entry["payload"] as? [String: Any]
        else { return }

        // What ChatGPT said and did: a question with choices starts a wait,
        // and the person's next message, whatever it says, ends it.
        if entry["type"] as? String == "response_item" {
            let kind = event["type"] as? String
            if kind == "function_call",
                let tool = event["name"] as? String, tool.hasPrefix("request_user_input"),
                let call = event["call_id"] as? String
            {
                let fields = (event["arguments"] as? String)?.data(using: .utf8).flatMap {
                    try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
                }
                track.asking = ChatQuestion.read(
                    tool: tool, callId: call, fields: fields, at: Date().timeIntervalSince1970)
                // One that holds the turn until answered is waiting from now.
                if !tool.hasSuffix("_async") { track.question = track.asking }
            } else if kind == "function_call_output", let asking = track.asking,
                event["call_id"] as? String == asking.callId
            {
                track.asking = nil
                if asking.tool.hasSuffix("_async") {
                    // Taken up by ChatGPT's window, it waits there for a click.
                    // Any other outcome (answered from the notch, refused) is no wait.
                    let output = (event["output"] as? String) ?? ""
                    track.question = output.contains("\"accepted\":true") ? asking : nil
                } else {
                    track.question = nil
                }
            } else if kind == "message", event["role"] as? String == "user" {
                track.question = nil
                track.asking = nil
            }
            return
        }
        guard entry["type"] as? String == "event_msg" else { return }

        func number(_ key: String) -> Double? { (event[key] as? NSNumber)?.doubleValue }

        switch event["type"] as? String {
        case "task_started":
            track.startedAt = number("started_at") ?? Date().timeIntervalSince1970
        case "task_complete":
            track.startedAt = nil
            track.finishedAt = number("completed_at") ?? Date().timeIntervalSince1970
            track.lastTurnSeconds = number("duration_ms").map { $0 / 1000 }
        case "turn_aborted":
            // Stopped by hand: over, and not news.
            track.startedAt = nil
            track.question = nil
            track.asking = nil
        default:
            break
        }
    }

    /// The names the app gave its chats: the last line for an id is current.
    private func readNames() {
        let path = codexHome() + "/session_index.jsonl"
        guard
            let changed = (try? FileManager.default.attributesOfItem(atPath: path))?[
                .modificationDate] as? Date,
            changed != namesChanged,
            let data = FileManager.default.contents(atPath: path)
        else { return }
        namesChanged = changed

        var latest: [String: String] = [:]
        for line in data.split(separator: 0x0A) {
            guard
                let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                let id = entry["id"] as? String,
                let name = entry["thread_name"] as? String, !name.isEmpty
            else { continue }
            latest[id] = name
        }
        names = latest
    }
}

/// Opens one chat in the ChatGPT app, or just the app where the chat is unknown.
func openChat(_ id: String?) {
    if let id, id.range(of: "^[0-9A-Fa-f-]{36}$", options: .regularExpression) != nil,
        let link = URL(string: "codex://threads/\(id)")
    {
        NSWorkspace.shared.open(link)
        return
    }
    NSRunningApplication.runningApplications(withBundleIdentifier: chatGPTBundle).first?.activate()
}

// MARK: - Where the week is heading

/// An estimate, from the pace so far: never a promise.
struct Forecast: Equatable {
    /// Share of the weekly limit used by the time it resets, at this pace.
    let endPercent: Double
    /// When the limit is reached, where that comes before the reset.
    let runsOutAt: Date?

    var line: String {
        if let runsOutAt {
            return "On pace to run out "
                + runsOutAt.formatted(.dateTime.weekday(.abbreviated).hour())
        }
        return "On pace for about \(Int(endPercent.rounded()))% by reset"
    }
}

struct UsageSample: Equatable {
    let at: Date
    let percent: Double
}

/// The pace is the week's average so far; once there is a reading from a day
/// ago, it is the mean of that average and the last day's pace. Nothing is
/// said in a window's first twelve hours, where a little use reads as a lot.
func makeForecast(percent: Double, resetsAt: Date, samples: [UsageSample], now: Date) -> Forecast? {
    let week: TimeInterval = 7 * 86400
    let elapsed = now.timeIntervalSince(resetsAt.addingTimeInterval(-week))
    let left = resetsAt.timeIntervalSince(now)
    guard left > 0, elapsed >= 12 * 3600, percent >= 3, percent < 100 else { return nil }

    var pace = percent / elapsed
    let dayAgo = now.addingTimeInterval(-86400)

    if let before = samples.last(where: { $0.at <= dayAgo }),
        now.timeIntervalSince(before.at) <= 36 * 3600
    {
        let recent = max(0, percent - before.percent) / now.timeIntervalSince(before.at)
        pace = (pace + recent) / 2
    }

    guard pace > 0 else { return nil }
    let end = percent + pace * left
    return Forecast(
        endPercent: end,
        runsOutAt: end >= 100 ? now.addingTimeInterval((100 - percent) / pace) : nil)
}

/// `NotchPet --check-forecast` prints these, to check the sums by hand.
func checkForecast() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let day: TimeInterval = 86400
    func show(_ what: String, _ percent: Double, daysIn: Double, dayAgo: Double?) {
        let resetsAt = now.addingTimeInterval((7 - daysIn) * day)
        let samples = dayAgo.map { [UsageSample(at: now.addingTimeInterval(-day), percent: $0)] } ?? []
        let made = makeForecast(percent: percent, resetsAt: resetsAt, samples: samples, now: now)
        let out = made?.runsOutAt.map { String(format: "%.2f days from now", $0.timeIntervalSince(now) / day) }
        print(what, "->", made.map { String(format: "%.1f%%", $0.endPercent) } ?? "nothing", out ?? "")
    }
    show("40% after 2 days, no day-old reading", 40, daysIn: 2, dayAgo: nil)
    show("40% after 2 days, 10% a day ago", 40, daysIn: 2, dayAgo: 10)
    show("40% after 5 days, 38% a day ago", 40, daysIn: 5, dayAgo: 38)
    show("2% after 3 hours", 2, daysIn: 0.125, dayAgo: nil)
    show("20% after 6 hours", 20, daysIn: 0.25, dayAgo: nil)
    show("100% after 4 days", 100, daysIn: 4, dayAgo: 80)
}

// MARK: - Other commands

/// A command that is running now, as the `notch` command reported it.
struct Job: Identifiable, Equatable {
    let id: String
    let title: String
    let startedAt: Double
}

/// A command that has ended, or a plain note: shown once.
struct JobEnding {
    let title: String
    let seconds: Double?
    let code: Int
    let isNote: Bool
    /// The shell it came from, for telling whether its terminal is in front.
    let shell: pid_t?
}

/// Reads the jobs folder. A finished job's file is removed as it is read, and
/// so is a running one whose process has gone without saying so.
func loadJobs(now: Date) -> (running: [Job], ended: [JobEnding]) {
    let manager = FileManager.default
    let folder = manager.homeDirectoryForCurrentUser.appendingPathComponent(".claude/notch-pet/jobs")
    guard
        let files = try? manager.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])
    else { return ([], []) }

    var running: [Job] = []
    var ended: [JobEnding] = []

    for file in files where file.pathExtension == "json" {
        let facts = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard
            (facts?.fileSize ?? .max) <= 8192,
            let data = try? Data(contentsOf: file),
            let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let status = record["status"] as? String
        else { continue }

        let title = String(((record["title"] as? String) ?? "a command").prefix(120))

        if status == "running" {
            let pid = (record["pid"] as? NSNumber)?.int32Value ?? 0
            if pid > 1, kill(pid, 0) == 0 || errno == EPERM {
                running.append(
                    Job(
                        id: file.lastPathComponent, title: title,
                        startedAt: (record["started"] as? NSNumber)?.doubleValue
                            ?? now.timeIntervalSince1970))
            } else {
                try? manager.removeItem(at: file)
            }
            continue
        }

        // Old news, from while the pet was not running, is dropped unsaid.
        let age = now.timeIntervalSince(facts?.contentModificationDate ?? now)
        if (status == "done" || status == "note") && age < 600 {
            ended.append(
                JobEnding(
                    title: title,
                    seconds: (record["seconds"] as? NSNumber)?.doubleValue,
                    code: (record["code"] as? NSNumber)?.intValue ?? 0,
                    isNote: status == "note",
                    shell: (record["shell"] as? NSNumber)?.int32Value))
        }
        try? manager.removeItem(at: file)
    }

    return (running.sorted { $0.startedAt < $1.startedAt }, ended)
}

// MARK: - The pet

enum Mood {
    case idle, working, waiting, happy, love, sleepy, tired
}

struct Banner: Equatable {
    enum Kind { case finished, needsYou, usage, reset, failed, note }

    let kind: Kind
    let title: String
    let text: String
    let detail: String
    /// The session a click opens, for news about one.
    let session: ClaudeSession?
    let until: Date
    /// The ChatGPT chat a click opens, for news about one.
    var chat: ChatGPTChat? = nil
}

/// One of Claude's questions, with the choices it offers.
struct Question: Equatable {
    struct Option: Equatable {
        let label: String
        let detail: String
    }

    let text: String
    let options: [Option]
    let isMultiple: Bool

    /// A question is answered here only when all of it can be read here.
    var fits: Bool {
        text.count <= 160 && !options.isEmpty && options.count <= 4
            && options.allSatisfy { $0.label.count <= 44 && !$0.label.isEmpty }
    }

    /// The panel's width, as the notch opens it: set when the window is placed.
    static var panelWidth: CGFloat = 340

    /// How many lines a text takes at a width, measured in the font it is drawn in.
    static func lines(_ text: String, size: CGFloat, weight: NSFont.Weight, width: CGFloat, most: Int)
        -> Int
    {
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        let box = (text as NSString).boundingRect(
            with: CGSize(width: width - 2, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        let line = font.ascender - font.descender + font.leading
        return max(1, min(most, Int((box.height / line).rounded())))
    }

    var textLines: Int {
        Question.lines(text, size: 13, weight: .medium, width: Question.panelWidth - 32, most: 4)
    }

    func detailLines(_ option: Option) -> Int {
        if option.detail.isEmpty { return 0 }
        let width = Question.panelWidth - 32 - 18 - (isMultiple ? 21 : 0)
        return Question.lines(option.detail, size: 10.5, weight: .regular, width: width, most: 2)
    }

    func rowHeight(_ option: Option) -> CGFloat { 26 + CGFloat(detailLines(option)) * 13 }

    /// The panel's height for this question: header, text, choices, buttons.
    var height: CGFloat {
        let rows = options.map(rowHeight).reduce(0, +) + CGFloat(options.count - 1) * 4
        return 20 + 16 + 7 + CGFloat(textLines) * 17 + 7 + rows + 8 + 22
    }

    /// Claude's own shape for a question, or nil when it is not that shape.
    static func read(_ input: Any?) -> [Question]? {
        guard
            let fields = input as? [String: Any],
            let list = fields["questions"] as? [[String: Any]], !list.isEmpty, list.count <= 4
        else { return nil }

        var questions: [Question] = []
        for one in list {
            guard
                let text = one["question"] as? String,
                let options = one["options"] as? [[String: Any]]
            else { return nil }

            var choices: [Option] = []
            for option in options {
                guard let label = option["label"] as? String else { return nil }
                choices.append(
                    Option(label: label, detail: (option["description"] as? String) ?? ""))
            }
            questions.append(
                Question(
                    text: text, options: choices,
                    isMultiple: (one["multiSelect"] as? Bool) ?? false))
        }

        // Two questions with one wording could not be told apart in the answer.
        guard Set(questions.map(\.text)).count == questions.count else { return nil }
        return questions.allSatisfy(\.fits) ? questions : nil
    }
}

/// One request Claude Code's hook is holding open for an answer: a permission
/// to allow or deny, or questions to answer.
struct Approval: Identifiable, Equatable {
    /// The connection the answer goes back on.
    let id: Int32
    let tool: String
    /// What the tool is asked to do: a command, a file, or its arguments.
    let summary: String
    let sessionName: String
    let session: ClaudeSession?
    /// Claude's questions, when that is what the request is; else empty.
    var questions: [Question] = []
    /// Kept out of sight while the person is looking at the session's own app.
    var isHeld = false
    /// The session has been seen waiting on this request.
    var sawWaiting = false
    /// A request from ChatGPT, which has its own relay and its own answers.
    var isChatGPT = false
    /// The ChatGPT chat that asked, where it is one this app follows.
    var chatId: String? = nil
    /// The app ChatGPT's request came from: its own, or a terminal.
    var ownerPID: pid_t? = nil

    var isQuestion: Bool { !questions.isEmpty }

    /// Allow is offered only for a request that can be read here in full.
    var isShownInFull: Bool { summary.count <= 150 && !summary.contains("\n") }
}

/// One asking of ChatGPT's that the notch is showing with its choices.
struct ChatAsk: Identifiable, Equatable {
    /// The connection the answer goes back on.
    let id: Int32
    /// The chat's name, and its id where it is one this app follows.
    let chatName: String
    let chatId: String?
    let asked: ChatQuestion
    /// The app the question came from: ChatGPT's own, or a terminal.
    let ownerPID: pid_t?
}

func summarize(tool: String, input: Any?) -> String {
    let fields = input as? [String: Any] ?? [:]

    if let command = fields["command"] as? String { return command }
    if let file = fields["file_path"] as? String ?? fields["notebook_path"] as? String {
        return file
    }
    if let url = fields["url"] as? String { return url }
    guard
        let input, JSONSerialization.isValidJSONObject(input),
        let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]),
        let text = String(data: data, encoding: .utf8)
    else { return "(no details given)" }
    return text
}

func clock(_ seconds: TimeInterval, isShort: Bool = false) -> String {
    let total = max(0, Int(seconds))
    let (hours, minutes, rest) = (total / 3600, total % 3600 / 60, total % 60)

    if isShort && hours >= 48 { return "\(hours / 24)d" }
    if hours > 0 { return isShort ? "\(hours)h" : "\(hours)h \(minutes)m" }
    if minutes > 0 { return isShort ? "\(minutes)m" : "\(minutes)m \(rest)s" }
    return "\(rest)s"
}

final class PetModel: ObservableObject {
    @Published var sessions: [ClaudeSession] = []
    @Published var mood: Mood = .idle
    @Published var frame = 0
    @Published var isExpanded = false
    @Published var banner: Banner?
    @Published var approvals: [Approval] = [] {
        // A new request in front starts from its first question.
        didSet {
            if approvals.first(where: { !$0.isHeld })?.id
                != oldValue.first(where: { !$0.isHeld })?.id
            {
                questionStep = 0
                chosen = []
                answersSoFar = [:]
            }
        }
    }
    /// Which of the front request's questions is showing.
    @Published var questionStep = 0
    /// The choices ticked so far on a question that takes several.
    @Published var chosen: Set<Int> = []
    private var answersSoFar: [String: String] = [:]
    @Published var usage: Usage?
    /// ChatGPT's weekly limit, where Codex has been used on this Mac.
    @Published var chatGPT: ChatGPTUsage?
    private let chatGPTReader = ChatGPTUsageReader()
    /// ChatGPT's chats with a turn running or used lately, busy ones first.
    @Published var chats: [ChatGPTChat] = []
    private let chatReader = ChatGPTChatReader()
    /// When each chat's last finished turn ended: a later one is news.
    private var chatFinished: [String: Double] = [:]
    private var hasLoadedChats = false
    /// ChatGPT's permission requests, kept apart from Claude's.
    @Published var chatApprovals: [Approval] = []
    /// ChatGPT's questions waiting to be answered here, oldest first.
    @Published var chatAsks: [ChatAsk] = []
    /// Which of the front asking's questions is showing.
    @Published var chatAskStep = 0
    private var chatAskAnswers: [String] = []
    /// The questions already announced, by ChatGPT's id for each.
    private var chatAsked: Set<String> = []
    /// Where the week is heading, once there is enough of it to tell.
    @Published var forecast: Forecast?
    /// Commands other than Claude that are running now.
    @Published var jobs: [Job] = []
    @Published var notch = CGSize(width: 180, height: 32)
    @Published var name: String
    @Published var turns: Int
    @Published var pets: Int
    @Published var isMuted: Bool
    /// Which side of the notch the pet sits on: the menus of the app in front
    /// fill the left, the menu bar's icons the right, and either can be full.
    @Published var isOnRight: Bool

    private var lastStatus: [Int32: String] = [:]
    /// When each session's turn began: a pause for a question does not restart it.
    private var turnStart: [Int32: Double] = [:]
    private var cheerUntil = Date.distantPast
    private var loveUntil = Date.distantPast
    private var quietSince = Date()
    private var hasLoaded = false
    /// This week's usage readings, oldest first, for the forecast.
    private var samples: [UsageSample] = []
    private var samplesWindow: Double = 0

    init() {
        let saved = UserDefaults.standard
        name = saved.string(forKey: "name") ?? "Pip"
        turns = saved.integer(forKey: "turns")
        pets = saved.integer(forKey: "pets")
        isMuted = saved.bool(forKey: "isMuted")
        isOnRight = saved.object(forKey: "isOnRight") as? Bool ?? true

        samplesWindow = saved.double(forKey: "usageSamplesWindow")
        let flat = (saved.array(forKey: "usageSamples") as? [Double]) ?? []
        samples = stride(from: 0, to: flat.count - 1, by: 2).map {
            UsageSample(at: Date(timeIntervalSince1970: flat[$0]), percent: flat[$0 + 1])
        }
    }

    var level: Int { 1 + Int(Double((turns + pets) / 3).squareRoot()) }

    /// One sprite pixel, in points: a half-point step stays sharp on a Retina screen.
    var pixel: CGFloat { max(1.5, ((notch.height - 6) / 9 * 2).rounded(.down) / 2) }
    var showsIndicator: Bool { mood != .idle }
    /// The longest-running turn, for the clock beside the cat.
    var longestTurn: TimeInterval? {
        let now = Date().timeIntervalSince1970
        return
            (sessions.compactMap { turnStart[$0.id] } + jobs.map(\.startedAt)
            + chats.compactMap(\.turnStartedAt))
            .map { now - $0 }.max()
    }
    /// Past a minute the dots give way to a clock.
    var showsClock: Bool { mood == .working && (longestTurn ?? 0) >= 60 }
    var indicatorWidth: CGFloat { showsClock ? 24 : 14 }
    /// The pet's ear of the notch: the sprite, and the indicator while it shows.
    var earWidth: CGFloat { pixel * 11 + 10 + (showsIndicator ? indicatorWidth + 2 : 0) }
    var cardRows: Int {
        max(1, min(4, sessions.count) + min(3, chats.count)) + min(3, jobs.count)
    }
    /// Claude's week, one row for each per-model weekly limit that has a
    /// reading, and ChatGPT's week where there is one.
    var usageRows: Int { 1 + min(2, usage?.models.count ?? 0) + (chatGPT == nil ? 0 : 1) }
    var cardHeight: CGFloat {
        67 + CGFloat(cardRows) * 24 + CGFloat(usageRows) * 18 + (forecast == nil ? 0 : 18)
    }
    var cardWidth: CGFloat { max(notch.width + 120, 340) }
    static let bannerHeight: CGFloat = 30
    static let approvalHeight: CGFloat = 96
    /// The request the notch is showing: the first one not kept out of sight.
    var approval: Approval? { approvals.first { !$0.isHeld } ?? chatApprovals.first }
    /// How many more requests wait behind the one showing.
    var waitingBehind: Int {
        max(0, approvals.filter { !$0.isHeld }.count + chatApprovals.count - 1)
    }
    var showsBanner: Bool { banner != nil && !isExpanded && approval == nil }
    /// How far the notch has opened downwards, for whatever it is showing.
    var question: Question? {
        guard let approval, approval.questions.indices.contains(questionStep) else { return nil }
        return approval.questions[questionStep]
    }
    /// ChatGPT's question on show: behind any permission request.
    var chatAsk: ChatAsk? { approval == nil ? chatAsks.first : nil }
    var chatAskQuestion: Question? {
        guard let chatAsk, chatAsk.asked.questions.indices.contains(chatAskStep) else { return nil }
        return chatAsk.asked.questions[chatAskStep]
    }
    var drop: CGFloat {
        if let question { return question.height }
        if approval != nil { return Self.approvalHeight }
        if let chatAskQuestion { return chatAskQuestion.height }
        if isExpanded { return cardHeight }
        return showsBanner ? Self.bannerHeight : 0
    }
    /// Sends the person's answer back to the hook: set by the app's delegate.
    var answer: ((Int32, String) -> Void)?
    /// Sends the person's answers to Claude's questions back to the hook.
    var answerQuestions: ((Int32, [String: String]) -> Void)?
    /// Sends the person's answer to ChatGPT's request back to its hook.
    var answerChatGPT: ((Int32, String) -> Void)?
    /// Sends the choices the person clicked back to ChatGPT's question hook.
    var answerChatGPTQuestion: ((Int32, [String]) -> Void)?

    func turnLength(of session: ClaudeSession) -> TimeInterval? {
        turnStart[session.id].map { Date().timeIntervalSince1970 - $0 }
    }

    func refreshSessions(now: Date = Date()) {
        let latest = loadSessions()

        for session in latest {
            let before = lastStatus[session.id]
            let isInTurn = session.status == "busy" || session.status == "waiting"

            if isInTurn && turnStart[session.id] == nil {
                turnStart[session.id] = session.statusSince
            }

            // What was already so when the app started is not news.
            guard hasLoaded, before != session.status else {
                if !isInTurn { turnStart[session.id] = nil }
                continue
            }

            if session.status == "waiting" {
                announce(.needsYou, session, detail: session.waitingFor ?? "waiting for you", now: now)
            } else if session.status == "idle", before == "busy" || before == "waiting" {
                let length = turnStart[session.id].map { now.timeIntervalSince1970 - $0 }
                turns += 1
                UserDefaults.standard.set(turns, forKey: "turns")
                cheerUntil = now.addingTimeInterval(6)
                announce(.finished, session, detail: length.map { clock($0) } ?? "", now: now)
            }

            if !isInTurn { turnStart[session.id] = nil }
        }

        let alive = Set(latest.map(\.id))
        turnStart = turnStart.filter { alive.contains($0.key) }
        lastStatus = Dictionary(uniqueKeysWithValues: latest.map { ($0.id, $0.status) })
        hasLoaded = true

        if latest != sessions { sessions = latest }
        settleMood(now: now)
    }

    /// Opens the notch with the news and plays a sound, unless the session's
    /// own app is in front, where the person is already looking at it.
    private func announce(_ kind: Banner.Kind, _ session: ClaudeSession, detail: String, now: Date) {
        // The request itself is on show with its buttons: no second notice.
        if kind == .needsYou && approvals.contains(where: { $0.session?.id == session.id }) {
            return
        }

        let isInFront = isAppInFront(of: session)

        banner = Banner(
            kind: kind,
            title: kind == .needsYou ? "Needs you" : "Finished",
            text: session.name, detail: detail, session: session,
            until: now.addingTimeInterval(isInFront ? 3 : 6))

        if !isInFront && !isMuted {
            NSSound(named: kind == .needsYou ? "Ping" : "Glass")?.play()
        }
    }

    // MARK: ChatGPT's chats

    var isChatGPTInFront: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == chatGPTBundle
    }

    /// What ChatGPT's records say since the last look: a banner for each turn
    /// that ran to its end. One stopped by hand is not news.
    func refreshChats(now: Date = Date()) {
        let latest = chatReader.read(now: now)

        for chat in latest {
            guard let finished = chat.finishedAt, finished > (chatFinished[chat.id] ?? 0)
            else { continue }
            // What was already so when the app started is not news, nor is an
            // ending this app only came across long afterwards.
            guard hasLoadedChats, now.timeIntervalSince1970 - finished < 120 else { continue }

            let isInFront = isChatGPTInFront
            turns += 1
            UserDefaults.standard.set(turns, forKey: "turns")
            cheerUntil = now.addingTimeInterval(6)
            banner = Banner(
                kind: .finished, title: "ChatGPT finished", text: chat.name,
                detail: chat.lastTurnSeconds.map { clock($0) } ?? "", session: nil,
                until: now.addingTimeInterval(isInFront ? 3 : 6), chat: chat)
            if !isInFront && !isMuted { NSSound(named: "Glass")?.play() }
        }

        chatFinished = Dictionary(
            uniqueKeysWithValues: latest.compactMap { chat in
                chat.finishedAt.map { (chat.id, $0) }
            })

        noteQuestions(in: latest, now: now)
        hasLoadedChats = true

        if latest != chats { chats = latest }
    }

    // MARK: ChatGPT's questions

    /// A question waiting in ChatGPT's own window, as the chat's record shows
    /// it: a banner says so, and a click on it opens the chat. Answering from
    /// the notch needs the question hook, which hands the question over
    /// before ChatGPT's window shows it.
    private func noteQuestions(in latest: [ChatGPTChat], now: Date) {
        let waiting = Set(latest.compactMap { $0.question?.callId })

        for chat in latest {
            guard let asked = chat.question, !chatAsked.contains(asked.callId) else { continue }
            chatAsked.insert(asked.callId)
            // One that was already waiting when the app started is not news.
            guard hasLoadedChats, !isChatGPTInFront else { continue }

            banner = Banner(
                kind: .needsYou, title: "ChatGPT needs you", text: chat.name,
                detail: "asked a question", session: nil,
                until: now.addingTimeInterval(8), chat: chat)
            if !isMuted { NSSound(named: "Ping")?.play() }
        }
        chatAsked = chatAsked.intersection(waiting)
    }

    private func resetChatAsk() {
        chatAskStep = 0
        chatAskAnswers = []
    }

    /// A question ChatGPT's hook relayed before ChatGPT's window showed it.
    /// It is answered here only when all of it can be read here and the
    /// person is somewhere else; otherwise ChatGPT's window asks as usual.
    private func receiveChatGPTQuestion(_ connection: Int32, _ request: [String: Any], owner: pid_t?) {
        let tool = (request["tool_name"] as? String) ?? ""
        guard
            let asked = ChatQuestion.read(
                tool: tool, callId: "hook-\(connection)",
                fields: request["tool_input"] as? [String: Any],
                at: Date().timeIntervalSince1970),
            asked.fits
        else {
            answerChatGPT?(connection, "pass")
            return
        }

        let sessionId = request["session_id"] as? String
        let chat = chats.first {
            $0.id == sessionId || ($0.sessionId != nil && $0.sessionId == sessionId)
        }
        let folder = (request["cwd"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent }
        if chatAsks.isEmpty { resetChatAsk() }
        chatAsks.append(
            ChatAsk(
                id: connection, chatName: chat?.name ?? folder ?? "chat", chatId: chat?.id,
                asked: asked, ownerPID: owner))
        if !isMuted { NSSound(named: "Ping")?.play() }
    }

    /// A click on a choice: the answer to this question. After the last one
    /// they all go back to ChatGPT's hook, which hands them to ChatGPT.
    func pickChat(_ index: Int, in ask: ChatAsk) {
        guard
            ask.id == chatAsk?.id, let question = chatAskQuestion,
            question.options.indices.contains(index)
        else { return }

        chatAskAnswers.append(question.options[index].label)
        if chatAskStep + 1 < ask.asked.questions.count {
            chatAskStep += 1
            return
        }

        let answers = chatAskAnswers
        chatAsks.removeAll { $0.id == ask.id }
        resetChatAsk()
        answerChatGPTQuestion?(ask.id, answers)
    }

    /// Open: the question goes back for ChatGPT's own window to ask.
    func dismissChat(_ ask: ChatAsk) {
        chatAsks.removeAll { $0.id == ask.id }
        resetChatAsk()
        answerChatGPT?(ask.id, "pass")
        openChat(ask.chatId)
    }

    func showSampleChatGPTQuestion() {
        let asked = ChatQuestion(
            callId: "call_sample", tool: "request_user_input_async",
            questions: [
                Question(
                    text: "Which color do you choose?",
                    options: [.init(label: "🔴 Red", detail: ""), .init(label: "🔵 Blue", detail: "")],
                    isMultiple: false)
            ], fits: true, askedAt: Date().timeIntervalSince1970)
        chatAsks = [
            ChatAsk(id: -3, chatName: "Pick a colour", chatId: nil, asked: asked, ownerPID: nil)
        ]
    }

    // MARK: ChatGPT's permission requests

    /// True while the person is looking at the app the request came from,
    /// where ChatGPT's own prompt is theirs to answer.
    private func isSourceInFront(_ owner: pid_t?) -> Bool {
        let front = NSWorkspace.shared.frontmostApplication
        if let owner, front?.processIdentifier == owner { return true }
        return front?.bundleIdentifier == chatGPTBundle
    }

    /// A request ChatGPT's hook relayed. ChatGPT's own prompt waits on the
    /// hook, so with its app in front the request goes straight back to it.
    func receiveChatGPT(_ connection: Int32, _ request: [String: Any]) {
        let tool = (request["tool_name"] as? String) ?? "a tool"
        let owner = (request["pid"] as? NSNumber).flatMap { appOwning($0.int32Value) }?
            .processIdentifier

        if isSourceInFront(owner) {
            answerChatGPT?(connection, "pass")
            return
        }

        if request["kind"] as? String == "question" {
            receiveChatGPTQuestion(connection, request, owner: owner)
            return
        }

        let sessionId = request["session_id"] as? String

        // ChatGPT's hook runs before ChatGPT has settled who decides. In a chat
        // that reviews its requests by itself the person is not being asked,
        // so there is nothing to show, and waiting here would only hold
        // ChatGPT up.
        if let sessionId, let reviewer = ChatGPTReviewer.of(chat: sessionId), reviewer != "user" {
            answerChatGPT?(connection, "pass")
            return
        }

        let chat = chats.first {
            $0.id == sessionId || ($0.sessionId != nil && $0.sessionId == sessionId)
        }
        let folder = (request["cwd"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent }
        chatApprovals.append(
            Approval(
                id: connection, tool: tool,
                summary: summarize(tool: tool, input: request["tool_input"]),
                sessionName: "ChatGPT · " + (chat?.name ?? folder ?? "chat"),
                session: nil, isChatGPT: true, chatId: chat?.id, ownerPID: owner))
        if !isMuted { NSSound(named: "Ping")?.play() }
    }

    /// The person's click, and nothing else, answers ChatGPT's request.
    func decideChatGPT(_ approval: Approval, _ decision: String) {
        chatApprovals.removeAll { $0.id == approval.id }
        answerChatGPT?(approval.id, decision)
    }

    /// The hook gave up waiting.
    func withdrawChatGPT(_ connection: Int32) {
        chatApprovals.removeAll { $0.id == connection }
        if chatAsks.contains(where: { $0.id == connection }) {
            if chatAsks.first?.id == connection { resetChatAsk() }
            chatAsks.removeAll { $0.id == connection }
        }
    }

    /// Back in the app that asked, its own prompt takes over.
    func handBackChatGPT() {

        for approval in chatApprovals where isSourceInFront(approval.ownerPID) {
            decideChatGPT(approval, "pass")
        }
        for ask in chatAsks where isSourceInFront(ask.ownerPID) {
            if chatAsks.first?.id == ask.id { resetChatAsk() }
            chatAsks.removeAll { $0.id == ask.id }
            answerChatGPT?(ask.id, "pass")
        }
    }

    func showSampleChatGPTApproval() {
        chatApprovals = [
            Approval(
                id: -2, tool: "Bash", summary: "npm install --save-dev vitest",
                sessionName: "ChatGPT · shop-api", session: nil, isChatGPT: true)
        ]
    }

    // MARK: Other commands

    /// What `notch` reported since the last look: a banner for each ending.
    func refreshJobs(now: Date = Date()) {
        let (running, ended) = loadJobs(now: now)
        if running != jobs { jobs = running }

        for ending in ended {
            let hasFailed = ending.code != 0
            let isInFront =
                ending.shell.flatMap { appOwning($0) }?.processIdentifier
                == NSWorkspace.shared.frontmostApplication?.processIdentifier

            var detail = ending.seconds.map { clock($0) } ?? ""
            if hasFailed { detail = (detail.isEmpty ? "" : detail + " · ") + "exit \(ending.code)" }

            banner = Banner(
                kind: ending.isNote ? .note : hasFailed ? .failed : .finished,
                title: ending.isNote ? "Note" : hasFailed ? "Failed" : "Finished",
                text: ending.title, detail: detail, session: nil,
                until: now.addingTimeInterval(isInFront ? 3 : 7))

            if !ending.isNote && !hasFailed { cheerUntil = now.addingTimeInterval(6) }
            if !isInFront && !isMuted {
                NSSound(named: ending.isNote ? "Tink" : hasFailed ? "Basso" : "Glass")?.play()
            }
        }
    }

    func isAppInFront(of session: ClaudeSession?) -> Bool {
        guard let session, let owner = ownerApp(of: session) else { return false }
        return owner.processIdentifier
            == NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    // MARK: Permission requests

    /// A request the hook relayed. With the session's own app in front, the
    /// person is looking at Claude's prompt already: it is handed straight back.
    func receive(_ connection: Int32, _ request: [String: Any]) {
        let tool = (request["tool_name"] as? String) ?? "a tool"
        let sessionId = request["session_id"] as? String
        let session = sessions.first { $0.sessionId != nil && $0.sessionId == sessionId }

        // With the session's app in front the person sees Claude's own prompt.
        // The desktop app shows its prompt alongside the hook, so the request
        // is kept, out of sight, for when they look away; a terminal's prompt
        // may wait on the hook, so there the request goes straight back.
        let isInFront = isAppInFront(of: session)
        if isInFront && session?.hostSessionId == nil {
            answer?(connection, "pass")
            return
        }

        // Questions come only from the relay made for them, and only when
        // every one fits here; anything else is left to Claude's own prompt.
        var questions: [Question] = []
        if tool == "AskUserQuestion" {
            guard
                request["kind"] as? String == "question",
                let read = Question.read(request["tool_input"])
            else {
                answer?(connection, "pass")
                return
            }
            questions = read
        } else if request["kind"] as? String == "question" {
            answer?(connection, "pass")
            return
        }

        let folder = (request["cwd"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent }
        approvals.append(
            Approval(
                id: connection, tool: tool,
                summary: summarize(tool: tool, input: request["tool_input"]),
                sessionName: session?.name ?? folder ?? "Claude session",
                session: session, questions: questions, isHeld: isInFront))
        if !isInFront && !isMuted { NSSound(named: "Ping")?.play() }
    }

    // MARK: Questions

    /// A click on a choice. On a one-answer question it is the answer; on one
    /// that takes several it ticks or unticks the choice.
    func pick(_ index: Int, in approval: Approval) {
        guard
            approval.id == self.approval?.id, let question,
            question.options.indices.contains(index)
        else { return }

        if question.isMultiple {
            if chosen.contains(index) { chosen.remove(index) } else { chosen.insert(index) }
            return
        }

        settle(question, [question.options[index].label], in: approval)
    }

    /// The ticked choices become the answer.
    func confirmChosen(in approval: Approval) {
        guard approval.id == self.approval?.id, let question, !chosen.isEmpty else { return }
        settle(question, chosen.sorted().map { question.options[$0].label }, in: approval)
    }

    /// Keeps one answer, then shows the next question or sends them all.
    private func settle(_ question: Question, _ labels: [String], in approval: Approval) {
        // Claude's own form: several choices are joined with commas.
        answersSoFar[question.text] = labels.joined(separator: ", ")
        chosen = []

        if questionStep + 1 < approval.questions.count {
            questionStep += 1
            return
        }

        let answers = answersSoFar
        approvals.removeAll { $0.id == approval.id }
        answerQuestions?(approval.id, answers)
    }

    func showSampleQuestion() {
        approvals = [
            Approval(
                id: -1, tool: "AskUserQuestion", summary: "", sessionName: "shop-api",
                session: nil,
                questions: [
                    Question(
                        text: "Which database should the orders service use?",
                        options: [
                            .init(
                                label: "PostgreSQL",
                                detail: "Relational, strong consistency, already used by billing."),
                            .init(label: "SQLite", detail: "One file, no server to run."),
                            .init(label: "DynamoDB", detail: ""),
                        ], isMultiple: false),
                    Question(
                        text: "Which checks should run before each deploy?",
                        options: [
                            .init(label: "Unit tests", detail: ""),
                            .init(label: "Type check", detail: ""),
                            .init(label: "Lint", detail: "Style only; never blocks today."),
                        ], isMultiple: true),
                ])
        ]
    }

    /// The person's click, and nothing else, answers a request.
    func decide(_ approval: Approval, _ decision: String) {
        approvals.removeAll { $0.id == approval.id }
        answer?(approval.id, decision)
    }

    /// The hook gave up waiting, or the prompt was answered in Claude itself.
    func withdraw(_ connection: Int32) {
        approvals.removeAll { $0.id == connection }
    }

    /// A request shows only while the person is away from the session's app:
    /// back in it, the app's own prompt takes over, and away again the request
    /// returns. One answered in the app itself is dropped.
    func handBackWhatIsInFront() {
        var kept = approvals
        var done: [Approval] = []

        for index in kept.indices {
            let session = kept[index].session
            let isInFront = isAppInFront(of: session)

            if let session, let latest = sessions.first(where: { $0.id == session.id }) {
                if latest.status == "waiting" {
                    kept[index].sawWaiting = true
                } else if kept[index].sawWaiting {
                    done.append(kept[index])
                    continue
                }
            }

            if isInFront && session?.hostSessionId == nil {
                done.append(kept[index])
            } else if kept[index].isHeld != isInFront {
                kept[index].isHeld = isInFront
                if !isInFront && !isMuted { NSSound(named: "Ping")?.play() }
            }
        }

        if kept != approvals { approvals = kept }
        for approval in done { decide(approval, "pass") }
    }

    // MARK: Usage alerts

    /// The steps a banner marks as a window fills, once each per window.
    static let alertSteps = [75, 80, 85, 90, 95, 98]

    /// The highest step a window has reached, or 0 below the first.
    static func alertStep(for percent: Double) -> Int {
        alertSteps.last { percent >= Double($0) } ?? 0
    }

    /// Whether a reset time belongs to another window than the one saved.
    /// The same window's reset time can be written a second or two apart
    /// from one reading to the next; a new window's is hours or days later.
    static func isNewWindow(saved: Double, now stamp: Double) -> Bool {
        abs(saved - stamp) > 3600
    }

    /// A banner as a window passes each of 75, 80, 85, 90, 95 and 98%, and
    /// one when it starts over.
    private func alertOnUsage(_ usage: Usage, now: Date) {
        let windows: [(String, String, Usage.Window?)] =
            [("fiveHour", "5-hour", usage.fiveHour), ("week", "Claude weekly", usage.week)]
            + usage.models.map { ($0.kind, "\($0.title) weekly", Optional($0.window)) }

        alert(on: windows, isFresh: usage.isFresh, now: now)
    }

    private func alert(on windows: [(String, String, Usage.Window?)], isFresh: Bool, now: Date) {
        let saved = UserDefaults.standard

        for (key, title, window) in windows {
            guard let window, let resetsAt = window.resetsAt else { continue }
            let stamp = resetsAt.timeIntervalSince1970

            // A new window: what was said about the last one is done with.
            if Self.isNewWindow(saved: saved.double(forKey: "alertWindow.\(key)"), now: stamp) {
                saved.set(0, forKey: "alertLevel.\(key)")
            }
            saved.set(stamp, forKey: "alertWindow.\(key)")

            let said = saved.integer(forKey: "alertLevel.\(key)")

            if resetsAt <= now {
                if said > 0 {
                    saved.set(0, forKey: "alertLevel.\(key)")
                    show(.reset, "\(title) limit has reset", detail: "", now: now)
                }
                continue
            }

            let level = Self.alertStep(for: window.percent)

            if isFresh && level > said {
                saved.set(level, forKey: "alertLevel.\(key)")
                show(
                    .usage, "\(title) usage at \(Int(window.percent.rounded()))%",
                    detail: "resets in " + clock(resetsAt.timeIntervalSince(now), isShort: true),
                    now: now)
            }
        }
    }

    private func show(_ kind: Banner.Kind, _ title: String, detail: String, now: Date) {
        banner = Banner(
            kind: kind, title: title, text: "", detail: detail, session: nil,
            until: now.addingTimeInterval(8))
        if !isMuted { NSSound(named: "Tink")?.play() }
    }

    func settleMood(now: Date = Date()) {
        if let showing = banner, now > showing.until { banner = nil }

        let isWaiting =
            sessions.contains { $0.status == "waiting" } || !chatApprovals.isEmpty
            || !chatAsks.isEmpty
        let isBusy =
            sessions.contains { $0.status == "busy" } || !jobs.isEmpty
            || chats.contains { $0.isBusy }

        if isWaiting || isBusy || now < cheerUntil || now < loveUntil {
            quietSince = now
        }

        let isNearLimit = usage.map { $0.isFresh && $0.peak >= 90 } ?? false
        let next: Mood
        if now < loveUntil {
            next = .love
        } else if isWaiting {
            next = .waiting
        } else if now < cheerUntil {
            next = .happy
        } else if isBusy {
            next = .working
        } else if isNearLimit {
            next = .tired
        } else if now.timeIntervalSince(quietSince) > 300 {
            next = .sleepy
        } else {
            next = .idle
        }

        if next != mood { mood = next }
    }

    func refreshUsage(now: Date = Date()) {
        let latest = loadUsage()
        if latest != usage { usage = latest }
        if let latest { alertOnUsage(latest, now: now) }
        refreshForecast(latest, now: now)
    }

    func refreshChatGPT(now: Date = Date()) {
        let latest = chatGPTReader.read()
        if latest != chatGPT { chatGPT = latest }
        if let latest {
            alert(on: [("chatgpt", "ChatGPT weekly", latest.window)], isFresh: true, now: now)
        }
    }

    /// Keeps this week's readings and works out where the week is heading.
    private func refreshForecast(_ usage: Usage?, now: Date) {
        // For checking the layout by eye: `NotchPet --show-card --show-forecast`.
        if CommandLine.arguments.contains("--show-forecast") {
            let sample = Forecast(endPercent: 131, runsOutAt: now.addingTimeInterval(2.4 * 86400))
            if forecast != sample { forecast = sample }
            return
        }

        guard
            let usage, usage.isFresh, let week = usage.week,
            let resetsAt = week.resetsAt, resetsAt > now
        else {
            if forecast != nil { forecast = nil }
            return
        }

        let saved = UserDefaults.standard
        let stamp = resetsAt.timeIntervalSince1970

        if samplesWindow != stamp {
            samplesWindow = stamp
            samples = []
            saved.set(stamp, forKey: "usageSamplesWindow")
            saved.set(false, forKey: "forecastWarned")
        }

        // A reading every quarter of an hour, or sooner when the figure moves.
        let last = samples.last
        if last == nil
            || (usage.fetchedAt > last!.at
                && (usage.fetchedAt.timeIntervalSince(last!.at) >= 900
                    || abs(week.percent - last!.percent) >= 1))
        {
            samples.append(UsageSample(at: usage.fetchedAt, percent: week.percent))
            if samples.count > 800 { samples.removeFirst(samples.count - 800) }
            saved.set(
                samples.flatMap { [$0.at.timeIntervalSince1970, $0.percent] },
                forKey: "usageSamples")
        }

        let next = makeForecast(
            percent: week.percent, resetsAt: resetsAt, samples: samples, now: now)
        if next != forecast { forecast = next }

        // Said once a week, and only while the level alerts have nothing to say.
        if let next, next.runsOutAt != nil, next.endPercent >= 110, week.percent < 75,
            !saved.bool(forKey: "forecastWarned")
        {
            saved.set(true, forKey: "forecastWarned")
            show(.usage, next.line, detail: "weekly limit", now: now)
        }
    }

    func pet() {
        pets += 1
        UserDefaults.standard.set(pets, forKey: "pets")
        loveUntil = Date().addingTimeInterval(3)
        settleMood()
    }

    func showSampleBanner() {
        guard let session = sessions.first else { return }
        banner = Banner(
            kind: .finished, title: "Finished", text: session.name, detail: clock(192),
            session: session, until: Date().addingTimeInterval(60))
    }

    func jump(to session: ClaudeSession?) {
        banner = nil
        if let session { openSession(session) }
    }

    func jump(to chat: ChatGPTChat) {
        banner = nil
        openChat(chat.id)
    }

    /// A click on a banner opens what it is about.
    func open(_ banner: Banner) {
        if let chat = banner.chat { jump(to: chat) } else { jump(to: banner.session) }
    }

    func switchSide() {
        isOnRight.toggle()
        UserDefaults.standard.set(isOnRight, forKey: "isOnRight")
    }

    func toggleSound() {
        isMuted.toggle()
        UserDefaults.standard.set(isMuted, forKey: "isMuted")
    }

    func rename(to wanted: String) {
        let cleaned = String(wanted.trimmingCharacters(in: .whitespacesAndNewlines).prefix(20))
        guard !cleaned.isEmpty else { return }
        name = cleaned
        UserDefaults.standard.set(cleaned, forKey: "name")
    }
}

// MARK: - The sprite

/// 11 by 9 pixels. `o` body, `d` shade, `p` nose, `.` nothing: the eyes are
/// holes, so the black of the notch shows through them.
enum Sprite {
    static let tailUp = [
        "o.......o..",
        "oo.....oo..",
        "ooooooooo..",
        "EEEEEEEEE..",
        "ooooooooo.o",
        "oooopoooo.o",
        ".ooooooo..o",
        ".oooooooooo",
        ".oo...oo...",
    ]

    static let tailDown = [
        "o.......o..",
        "oo.....oo..",
        "ooooooooo..",
        "EEEEEEEEE..",
        "ooooooooo..",
        "oooopoooo..",
        ".ooooooo.oo",
        ".oooooooooo",
        ".oo...oo...",
    ]

    static let eyesOpen = "oo.ooo.oo.."
    static let eyesLeft = "o.ooo.ooo.."
    static let eyesRight = "ooo.ooo.o.."
    static let eyesShut = "oodooodoo.."

    static func rows(mood: Mood, frame: Int) -> [String] {
        let eyes: String
        var body = tailUp

        switch mood {
        case .working:
            eyes = [eyesOpen, eyesLeft, eyesOpen, eyesRight][frame % 4]
            body = frame % 2 == 0 ? tailUp : tailDown
        case .waiting:
            eyes = eyesOpen
            body = frame % 2 == 0 ? tailUp : tailDown
        case .happy, .love:
            eyes = eyesShut
            body = frame % 2 == 0 ? tailUp : tailDown
        case .sleepy, .tired:
            eyes = eyesShut
            body = tailDown
        case .idle:
            // A blink now and then, and a slow tail.
            eyes = frame % 12 == 11 ? eyesShut : eyesOpen
            body = frame % 16 < 13 ? tailUp : tailDown
        }

        return body.map { $0.hasPrefix("E") ? eyes : $0 }
    }
}

let claudeOrange = Color(red: 0.85, green: 0.47, blue: 0.34)

struct PetSprite: View {
    let mood: Mood
    let frame: Int
    let pixel: CGFloat

    private static let shade = Color(red: 0.50, green: 0.25, blue: 0.17)
    private static let nose = Color(red: 0.97, green: 0.70, blue: 0.76)

    var body: some View {
        let rows = Sprite.rows(mood: mood, frame: frame)

        Canvas { context, _ in
            for (y, row) in rows.enumerated() {
                for (x, mark) in row.enumerated() {
                    let color: Color
                    switch mark {
                    case "o": color = claudeOrange
                    case "d": color = Self.shade
                    case "p": color = Self.nose
                    default: continue
                    }
                    let cell = CGRect(
                        x: CGFloat(x) * pixel, y: CGFloat(y) * pixel,
                        width: pixel, height: pixel)
                    context.fill(Path(cell), with: .color(color))
                }
            }
        }
        .frame(width: pixel * 11, height: pixel * 9)
        .opacity(mood == .sleepy || mood == .tired ? 0.6 : 1)
        .offset(y: hop)
    }

    /// A small hop when there is something to be glad or insistent about.
    private var hop: CGFloat {
        switch mood {
        case .happy, .love: return frame % 2 == 0 ? -2 : 0
        case .waiting: return frame % 4 == 0 ? -1.5 : 0
        default: return 0
        }
    }
}

/// What stands beside the cat, on the side away from the notch.
struct Indicator: View {
    let mood: Mood
    let frame: Int
    /// Set once a turn has run past a minute: the dots give way to it.
    let clock: String?

    var body: some View {
        switch mood {
        case .working:
            if let clock {
                Text(clock)
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(claudeOrange)
                    .opacity(frame % 2 == 0 ? 1 : 0.7)
            } else {
                HStack(spacing: 2) {
                    ForEach(0..<3, id: \.self) { dot in
                        Circle()
                            .fill(claudeOrange)
                            .frame(width: 3, height: 3)
                            .opacity(frame % 3 == dot ? 1 : 0.35)
                    }
                }
            }
        case .waiting:
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.yellow)
                .opacity(frame % 2 == 0 ? 1 : 0.55)
        case .happy:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .love:
            Image(systemName: "heart.fill")
                .foregroundStyle(.pink)
                .scaleEffect(frame % 2 == 0 ? 1 : 0.8)
        case .sleepy:
            Text(["z", "zz", "zzz", ""][frame % 4])
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(.gray)
        case .tired:
            Image(systemName: "battery.25percent").foregroundStyle(.orange)
        case .idle:
            EmptyView()
        }
    }
}

// MARK: - The notch

struct NotchView: View {
    @ObservedObject var model: PetModel
    let onRename: () -> Void

    var body: some View {
        let ear = model.earWidth
        let notch = model.notch
        let side: CGFloat = model.isOnRight ? 1 : -1
        let drop = model.drop
        let isOpen = drop > 0
        let width = isOpen ? model.cardWidth : notch.width + ear
        let radius: CGFloat = drop > PetModel.bannerHeight ? 18 : isOpen ? 12 : 9
        // One ear only: slide the shape so the notch itself stays put.
        let slide = isOpen ? 0 : side * ear / 2

        ZStack(alignment: .top) {
            UnevenRoundedRectangle(
                bottomLeadingRadius: radius, bottomTrailingRadius: radius, style: .continuous
            )
            .fill(.black)
            .frame(width: width, height: notch.height + drop)
            .offset(x: slide)

            // The pet stands next to the notch, the indicator on its far side.
            HStack(spacing: 2) {
                if model.isOnRight {
                    sprite
                    indicator
                } else {
                    indicator
                    sprite
                }
            }
            .frame(width: ear, height: notch.height)
            .contentShape(Rectangle())
            .onTapGesture { model.pet() }
            .offset(x: side * (notch.width + ear) / 2)

            if let approval = model.approval, let question = model.question {
                QuestionPanel(model: model, approval: approval, question: question)
                    .frame(width: model.cardWidth, height: question.height, alignment: .top)
                    .padding(.top, notch.height)
                    .transition(.opacity)
            } else if let approval = model.approval {
                ApprovalPanel(model: model, approval: approval, waiting: model.waitingBehind)
                    .frame(width: model.cardWidth, height: PetModel.approvalHeight, alignment: .top)
                    .padding(.top, notch.height)
                    .transition(.opacity)
            } else if let ask = model.chatAsk, let question = model.chatAskQuestion {
                ChatQuestionPanel(model: model, ask: ask, question: question)
                    .frame(width: model.cardWidth, height: question.height, alignment: .top)
                    .padding(.top, notch.height)
                    .transition(.opacity)
            } else if model.isExpanded {
                Card(model: model, onRename: onRename)
                    .frame(width: model.cardWidth, height: model.cardHeight, alignment: .top)
                    .padding(.top, notch.height)
                    .transition(.opacity)
            } else if let banner = model.banner, model.showsBanner {
                BannerRow(banner: banner)
                    .frame(width: model.cardWidth, height: PetModel.bannerHeight)
                    .contentShape(Rectangle())
                    .onTapGesture { model.open(banner) }
                    .help(
                        banner.chat != nil
                            ? "Open this chat" : banner.session == nil ? "" : "Open this session")
                    .padding(.top, notch.height)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: model.isExpanded)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: model.showsBanner)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: model.approval)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: model.questionStep)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: model.chatAsk)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: model.chatAskStep)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: model.showsIndicator)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: model.showsClock)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: model.isOnRight)
    }

    private var sprite: some View {
        PetSprite(mood: model.mood, frame: model.frame, pixel: model.pixel)
    }

    @ViewBuilder private var indicator: some View {
        if model.showsIndicator {
            Indicator(
                mood: model.mood, frame: model.frame,
                clock: model.showsClock ? model.longestTurn.map { clock($0, isShort: true) } : nil
            )
            .font(.system(size: 11))
            .frame(width: model.indicatorWidth)
        }
    }
}

/// The news the notch opens for: a turn that finished, or one that needs an answer.
struct BannerRow: View {
    let banner: Banner

    private var symbol: (name: String, color: Color) {
        switch banner.kind {
        case .needsYou: return ("exclamationmark.circle.fill", .yellow)
        case .finished: return ("checkmark.circle.fill", .green)
        case .usage: return ("gauge.with.dots.needle.67percent", .orange)
        case .reset: return ("arrow.clockwise.circle.fill", .green)
        case .failed: return ("xmark.circle.fill", .red)
        case .note: return ("bell.fill", claudeOrange)
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol.name).foregroundStyle(symbol.color)
            Text(banner.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            Text(banner.text)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Text(banner.detail)
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .environment(\.colorScheme, .dark)
    }
}

/// A permission request, with the buttons that answer it. Allow shows only
/// when the whole request fits here to be read: a long one is opened instead.
struct ApprovalPanel: View {
    @ObservedObject var model: PetModel
    let approval: Approval
    /// How many more requests wait behind this one.
    let waiting: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.yellow)
                Text("Allow \(approval.tool)?").font(.system(size: 12, weight: .semibold))
                Text(approval.sessionName)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if waiting > 0 {
                    Text("+\(waiting) more").font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            .frame(height: 16)

            Text(
                approval.isShownInFull
                    ? approval.summary
                    : "This request is too long to show here in full. Open the session to read it."
            )
            .font(.system(size: 11, design: approval.isShownInFull ? .monospaced : .default))
            .foregroundStyle(approval.isShownInFull ? .primary : .secondary)
            .lineLimit(3)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .topLeading)

            HStack(spacing: 8) {
                Spacer()
                pill("Open", .white.opacity(0.14)) {
                    if approval.isChatGPT {
                        model.decideChatGPT(approval, "pass")
                        openChat(approval.chatId)
                        return
                    }
                    let session = approval.session
                    model.decide(approval, "pass")
                    model.jump(to: session)
                }
                pill("Deny", .red.opacity(0.75)) { answer("deny") }
                if approval.isShownInFull {
                    pill("Allow", .green.opacity(0.7)) { answer("allow") }
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .environment(\.colorScheme, .dark)
    }

    /// The click goes back to whichever asked: Claude's hook or ChatGPT's.
    private func answer(_ decision: String) {
        if approval.isChatGPT {
            model.decideChatGPT(approval, decision)
        } else {
            model.decide(approval, decision)
        }
    }

    private func pill(_ title: String, _ color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 12)
                .frame(height: 20)
                .background(Capsule().fill(color))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// One of Claude's questions, answered by clicking a choice. Typing an answer
/// of one's own is done in the session, which Open goes to.
struct QuestionPanel: View {
    @ObservedObject var model: PetModel
    let approval: Approval
    let question: Question

    var body: some View {
        let count = approval.questions.count
        let isLast = model.questionStep + 1 >= count

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.bubble.fill").foregroundStyle(claudeOrange)
                Text("Claude asks").font(.system(size: 12, weight: .semibold))
                Text(approval.sessionName)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if count > 1 {
                    Text("\(model.questionStep + 1) of \(count)")
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .frame(height: 16)

            Text(question.text)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(question.textLines)
                .frame(
                    maxWidth: .infinity, minHeight: CGFloat(question.textLines) * 17,
                    maxHeight: CGFloat(question.textLines) * 17, alignment: .topLeading
                )
                .padding(.top, 7)

            VStack(spacing: 4) {
                ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
                    ChoiceRow(
                        option: option, lines: question.detailLines(option),
                        isMultiple: question.isMultiple, isChosen: model.chosen.contains(index)
                    ) { model.pick(index, in: approval) }
                }
            }
            .padding(.top, 7)

            HStack(spacing: 8) {
                Text(question.isMultiple ? "Pick one or more" : "Open to type your own answer")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1)
                Spacer(minLength: 4)
                pill("Open", .white.opacity(0.14), isOn: true) {
                    let session = approval.session
                    model.decide(approval, "pass")
                    model.jump(to: session)
                }
                if question.isMultiple {
                    pill(isLast ? "Send" : "Next", claudeOrange, isOn: !model.chosen.isEmpty) {
                        model.confirmChosen(in: approval)
                    }
                }
            }
            .frame(height: 22)
            .padding(.top, 8)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .environment(\.colorScheme, .dark)
    }

    private func pill(_ title: String, _ color: Color, isOn: Bool, action: @escaping () -> Void)
        -> some View
    {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 12)
                .frame(height: 20)
                .background(Capsule().fill(color))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!isOn)
        .opacity(isOn ? 1 : 0.4)
    }
}

/// One of ChatGPT's questions, answered by clicking a choice. The answer goes
/// to the chat as the reply ChatGPT's own window would send.
struct ChatQuestionPanel: View {
    @ObservedObject var model: PetModel
    let ask: ChatAsk
    let question: Question

    var body: some View {
        let count = ask.asked.questions.count

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.bubble.fill").foregroundStyle(chatGPTGreen)
                Text("ChatGPT asks").font(.system(size: 12, weight: .semibold))
                Text(ask.chatName)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if count > 1 {
                    Text("\(model.chatAskStep + 1) of \(count)")
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .frame(height: 16)

            Text(question.text)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(question.textLines)
                .frame(
                    maxWidth: .infinity, minHeight: CGFloat(question.textLines) * 17,
                    maxHeight: CGFloat(question.textLines) * 17, alignment: .topLeading
                )
                .padding(.top, 7)

            VStack(spacing: 4) {
                ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
                    ChoiceRow(
                        option: option, lines: question.detailLines(option),
                        isMultiple: false, isChosen: false
                    ) { model.pickChat(index, in: ask) }
                }
            }
            .padding(.top, 7)

            HStack(spacing: 8) {
                Text("Open to type your own answer")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    model.dismissChat(ask)
                } label: {
                    Text("Open")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 12)
                        .frame(height: 20)
                        .background(Capsule().fill(.white.opacity(0.14)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .frame(height: 22)
            .padding(.top, 8)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .environment(\.colorScheme, .dark)
    }
}

/// One choice: its label in full, and what Claude said about it beneath.
struct ChoiceRow: View {
    let option: Question.Option
    /// How many lines its description takes.
    let lines: Int
    let isMultiple: Bool
    let isChosen: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                if isMultiple {
                    Image(systemName: isChosen ? "checkmark.square.fill" : "square")
                        .font(.system(size: 13))
                        .foregroundStyle(isChosen ? claudeOrange : Color.white.opacity(0.6))
                        .frame(height: 16)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(option.label)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .frame(height: 16)
                    if lines > 0 {
                        Text(option.detail)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(lines)
                            .frame(height: CGFloat(lines) * 13, alignment: .topLeading)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .frame(height: 26 + CGFloat(lines) * 13)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(.white.opacity(isHovered ? 0.2 : isChosen ? 0.16 : 0.1))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(claudeOrange.opacity(isChosen || isHovered ? 0.9 : 0), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(option.detail)
    }
}

struct Card: View {
    @ObservedObject var model: PetModel
    let onRename: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(model.name).font(.system(size: 14, weight: .semibold))
                Text(summary)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                Spacer(minLength: 6)
                IconButton(
                    symbol: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    hint: model.isMuted ? "Turn sounds on" : "Turn sounds off"
                ) { model.toggleSound() }
                IconButton(
                    symbol: "arrow.left.arrow.right",
                    hint: model.isOnRight
                        ? "Move to the left of the notch" : "Move to the right of the notch"
                ) { model.switchSide() }
                IconButton(symbol: "pencil", hint: "Rename", action: onRename)
                IconButton(symbol: "power", hint: "Quit Notch Pet") { NSApp.terminate(nil) }
            }
            .frame(height: 24)
            .help("Level \(model.level) · \(model.turns) turns together · petted \(model.pets) times")

            VStack(spacing: 2) {
                if model.sessions.isEmpty && model.chats.isEmpty {
                    Text("Nothing is running in Claude or ChatGPT.")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                }

                ForEach(model.sessions.prefix(4)) { session in
                    SessionRow(
                        name: session.name, status: label(of: session), dot: color(of: session)
                    ) { model.jump(to: session) }
                }

                ForEach(model.chats.prefix(3)) { chat in
                    ChatRow(
                        name: chat.name, status: label(of: chat), isBusy: chat.isBusy,
                        isWaiting: chat.question != nil
                    ) { model.jump(to: chat) }
                }

                ForEach(model.jobs.prefix(3)) { job in
                    JobRow(
                        title: job.title,
                        status: "running · "
                            + clock(Date().timeIntervalSince1970 - job.startedAt))
                }
            }

            Rectangle().fill(.white.opacity(0.12)).frame(height: 1)

            UsageRows(usage: model.usage, forecast: model.forecast, chatGPT: model.chatGPT)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .environment(\.colorScheme, .dark)
    }

    private var summary: String {
        switch model.mood {
        case .working:
            let isClaude = model.sessions.contains { $0.status == "busy" }
            let isChatGPT = model.chats.contains { $0.isBusy }
            if isClaude && isChatGPT { return "is watching Claude and ChatGPT" }
            if isClaude { return "is watching Claude work" }
            return isChatGPT ? "is watching ChatGPT work" : "is watching your command run"
        case .waiting:
            return model.sessions.contains { $0.status == "waiting" }
                ? "says Claude needs you" : "says ChatGPT needs you"
        case .happy: return "is glad that's done"
        case .love: return "is purring"
        case .sleepy: return "is asleep"
        case .tired: return "is worn out: usage is high"
        case .idle: return "is lounging"
        }
    }

    private func color(of session: ClaudeSession) -> Color {
        switch session.status {
        case "busy": return claudeOrange
        case "waiting": return .yellow
        default: return .white.opacity(0.35)
        }
    }

    /// A chat at work says for how long; one at rest, how long ago it was used.
    private func label(of chat: ChatGPTChat) -> String {
        let now = Date()
        if chat.question != nil { return "waiting for you" }
        if chat.isBusy {
            let length = chat.turnStartedAt.map { " · " + clock(now.timeIntervalSince1970 - $0) }
            return "working" + (length ?? "")
        }
        return clock(max(0, now.timeIntervalSince(chat.changedAt)), isShort: true) + " ago"
    }

    /// An idle session says so with its grey dot alone.
    private func label(of session: ClaudeSession) -> String {
        let length = model.turnLength(of: session).map { " · " + clock($0) } ?? ""

        switch session.status {
        case "busy": return "working" + length
        case "waiting": return (session.waitingFor ?? "waiting for you") + length
        default: return ""
        }
    }
}

/// A round header button, large enough to hit without aiming.
struct IconButton: View {
    let symbol: String
    let hint: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(isHovered ? 1 : 0.85))
                .frame(width: 24, height: 24)
                .background(Circle().fill(.white.opacity(isHovered ? 0.26 : 0.13)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(hint)
    }
}

/// One session: the whole row opens it, and the arrow says so.
struct SessionRow: View {
    let name: String
    let status: String
    let dot: Color
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Circle().fill(dot).frame(width: 7, height: 7)
                Text(name).font(.system(size: 13)).lineLimit(1)
                Spacer(minLength: 6)
                if !status.isEmpty {
                    Text(status)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundStyle(isHovered ? Color.black : Color.white)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(isHovered ? claudeOrange : .white.opacity(0.18)))
            }
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6).fill(.white.opacity(isHovered ? 0.1 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -6)
        .onHover { isHovered = $0 }
        .help("Open this session")
    }
}

/// One ChatGPT chat: a speech bubble where a Claude session has its dot.
struct ChatRow: View {
    let name: String
    let status: String
    let isBusy: Bool
    var isWaiting = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(
                        isWaiting ? .yellow : isBusy ? chatGPTGreen : .white.opacity(0.35))
                    .frame(width: 7)
                Text(name).font(.system(size: 13)).lineLimit(1)
                Spacer(minLength: 6)
                Text(status)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
                    .fixedSize()
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundStyle(isHovered ? Color.black : Color.white)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(isHovered ? chatGPTGreen : .white.opacity(0.18)))
            }
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6).fill(.white.opacity(isHovered ? 0.1 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -6)
        .onHover { isHovered = $0 }
        .help("Open this chat in ChatGPT")
    }
}

/// A command other than Claude: nothing to open, so no arrow.
struct JobRow: View {
    let title: String
    let status: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "terminal.fill")
                .font(.system(size: 8))
                .foregroundStyle(claudeOrange)
                .frame(width: 7)
            Text(title)
                .font(.system(size: 13, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            Text(status)
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
                .fixedSize()
        }
        .frame(height: 22)
        .help(title)
    }
}

/// Claude's weekly limit, each per-model weekly limit Claude reports, and
/// ChatGPT's weekly limit.
struct UsageRows: View {
    let usage: Usage?
    let forecast: Forecast?
    let chatGPT: ChatGPTUsage?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let usage {
                row("Claude", usage.week, isFresh: usage.isFresh, readAt: usage.fetchedAt)
                if let forecast {
                    HStack(spacing: 6) {
                        Image(systemName: "chart.line.uptrend.xyaxis").font(.system(size: 9))
                        Text(forecast.line).font(.system(size: 11)).lineLimit(1)
                    }
                    .foregroundStyle(forecast.runsOutAt == nil ? Color.white.opacity(0.6) : .orange)
                    .frame(height: 14)
                    .help("An estimate, from this week's average pace and the last 24 hours.")
                }
                ForEach(usage.models.prefix(2), id: \.kind) { one in
                    row(one.title, one.window, isFresh: usage.isFresh, readAt: usage.fetchedAt)
                }
            } else {
                Text("No usage reading yet. It arrives after Claude's next turn.")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .frame(height: 14)
            }
            if let chatGPT {
                // What Codex noted last stands until ChatGPT is used again.
                row("ChatGPT", chatGPT.window, isFresh: true, readAt: chatGPT.readAt)
                    .help("ChatGPT's weekly limit, as Codex last noted it on this Mac.")
            }
        }
    }

    @ViewBuilder
    private func row(_ title: String, _ window: Usage.Window?, isFresh: Bool, readAt: Date)
        -> some View
    {
        let now = Date()
        let hasRolledOver = (window?.resetsAt ?? .distantFuture) <= now
        let percent = hasRolledOver ? nil : window?.percent

        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .frame(width: 50, alignment: .leading)
            GeometryReader { room in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.16))
                    Capsule()
                        .fill(tint(percent ?? 0))
                        .frame(width: room.size.width * (percent ?? 0) / 100)
                }
            }
            .frame(height: 5)
            .opacity(isFresh ? 1 : 0.45)
            if let percent {
                Text("\(Int(percent.rounded()))%")
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
            }
            Text(note(hasReading: percent != nil, window: window, isFresh: isFresh, readAt: readAt, hasRolledOver: hasRolledOver))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
                .frame(width: percent == nil ? 124 : 80, alignment: .trailing)
        }
        .frame(height: 14)
    }

    private func tint(_ percent: Double) -> Color {
        percent >= 90 ? .red : percent >= 70 ? .orange : claudeOrange
    }

    private func note(
        hasReading: Bool, window: Usage.Window?, isFresh: Bool, readAt: Date, hasRolledOver: Bool
    ) -> String {
        let day = readAt.formatted(.dateTime.month(.abbreviated).day())

        guard hasReading else {
            // Claude reports a window only while it is counting one.
            return hasRolledOver ? "no reading since \(day)" : "not counting now"
        }

        if !isFresh { return "as of \(day)" }

        guard let resetsAt = window?.resetsAt else { return "" }
        return "resets in " + clock(resetsAt.timeIntervalSinceNow, isShort: true)
    }
}

// MARK: - The window

final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    // AppKit would push a window out of the menu bar's strip: stay where put.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// The local socket the hook's relay script connects to: one request to a
/// connection, one line of JSON each way.
final class ApprovalServer {
    var onRequest: ((Int32, [String: Any]) -> Void)?
    var onClosed: ((Int32) -> Void)?

    private var listener: DispatchSourceRead?
    private var readers: [Int32: DispatchSourceRead] = [:]
    private var buffers: [Int32: Data] = [:]
    private var delivered: Set<Int32> = []

    func start() {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/notch-pet")
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let path = folder.appendingPathComponent("approve.sock").path
        let name = Array(path.utf8)

        var address = sockaddr_un()
        guard name.count < MemoryLayout.size(ofValue: address.sun_path) else { return }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: name) }

        unlink(path)
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { return }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, length) }
        }
        // Only this user's processes may connect.
        guard bound == 0, chmod(path, 0o600) == 0, listen(socket, 8) == 0 else {
            close(socket)
            return
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: .main)
        source.setEventHandler { [weak self] in self?.accept(from: socket) }
        source.resume()
        listener = source
    }

    private func accept(from socket: Int32) {
        let connection = Darwin.accept(socket, nil, nil)
        guard connection >= 0 else { return }
        var on: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

        let source = DispatchSource.makeReadSource(fileDescriptor: connection, queue: .main)
        source.setEventHandler { [weak self] in self?.read(connection) }
        source.setCancelHandler { close(connection) }
        readers[connection] = source
        buffers[connection] = Data()
        source.resume()
    }

    private func read(_ connection: Int32) {
        var chunk = [UInt8](repeating: 0, count: 16384)
        let count = Darwin.read(connection, &chunk, chunk.count)

        // The other end hung up: the hook timed out or was no longer needed.
        guard count > 0 else {
            let wasDelivered = delivered.contains(connection)
            drop(connection)
            if wasDelivered { onClosed?(connection) }
            return
        }

        guard !delivered.contains(connection) else { return }
        buffers[connection]?.append(contentsOf: chunk[0..<count])

        guard let held = buffers[connection], held.count < 1_000_000 else {
            drop(connection)
            return
        }
        guard let end = held.firstIndex(of: 0x0A) else { return }

        guard
            let request = try? JSONSerialization.jsonObject(with: held[..<end]) as? [String: Any]
        else {
            drop(connection)
            return
        }

        delivered.insert(connection)
        onRequest?(connection, request)
    }

    func reply(_ connection: Int32, _ decision: String) {
        guard readers[connection] != nil else { return }
        let line = Array("{\"decision\":\"\(decision)\"}\n".utf8)
        _ = write(connection, line, line.count)
        drop(connection)
    }

    /// The answers to Claude's questions, keyed by each question's wording.
    func reply(_ connection: Int32, answers: [String: String]) {
        guard readers[connection] != nil else { return }
        let message: [String: Any] = ["decision": "answer", "answers": answers]
        if let data = try? JSONSerialization.data(withJSONObject: message) {
            let line = Array(data) + [0x0A]
            _ = write(connection, line, line.count)
        }
        drop(connection)
    }

    private func drop(_ connection: Int32) {
        readers.removeValue(forKey: connection)?.cancel()
        buffers[connection] = nil
        delivered.remove(connection)
    }
}

/// The socket ChatGPT's hook relays its permission requests on: one line of
/// JSON in, one line out, and nothing sent back but the person's own click.
/// Claude's requests have their own socket and their own server, above.
final class ChatGPTRelayServer {
    var onRequest: ((Int32, [String: Any]) -> Void)?
    var onClosed: ((Int32) -> Void)?

    private var listener: DispatchSourceRead?
    private var readers: [Int32: DispatchSourceRead] = [:]
    private var buffers: [Int32: Data] = [:]
    private var delivered: Set<Int32> = []

    func start() {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/notch-pet")
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let path = folder.appendingPathComponent("chatgpt.sock").path
        let name = Array(path.utf8)

        var address = sockaddr_un()
        guard name.count < MemoryLayout.size(ofValue: address.sun_path) else { return }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: name) }

        unlink(path)
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { return }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, length) }
        }
        // Only this user's processes may connect.
        guard bound == 0, chmod(path, 0o600) == 0, listen(socket, 8) == 0 else {
            close(socket)
            return
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: .main)
        source.setEventHandler { [weak self] in self?.accept(from: socket) }
        source.resume()
        listener = source
    }

    private func accept(from socket: Int32) {
        let connection = Darwin.accept(socket, nil, nil)
        guard connection >= 0 else { return }
        var on: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

        let source = DispatchSource.makeReadSource(fileDescriptor: connection, queue: .main)
        source.setEventHandler { [weak self] in self?.read(connection) }
        source.setCancelHandler { close(connection) }
        readers[connection] = source
        buffers[connection] = Data()
        source.resume()
    }

    private func read(_ connection: Int32) {
        var chunk = [UInt8](repeating: 0, count: 16384)
        let count = Darwin.read(connection, &chunk, chunk.count)

        // The other end hung up: the hook timed out or was no longer needed.
        guard count > 0 else {
            let wasDelivered = delivered.contains(connection)
            drop(connection)
            if wasDelivered { onClosed?(connection) }
            return
        }

        guard !delivered.contains(connection) else { return }
        buffers[connection]?.append(contentsOf: chunk[0..<count])

        guard let held = buffers[connection], held.count < 1_000_000 else {
            drop(connection)
            return
        }
        guard let end = held.firstIndex(of: 0x0A) else { return }

        guard
            let request = try? JSONSerialization.jsonObject(with: held[..<end]) as? [String: Any]
        else {
            drop(connection)
            return
        }

        delivered.insert(connection)
        onRequest?(connection, request)
    }

    /// Only the three words a click can mean are ever sent.
    func reply(_ connection: Int32, _ decision: String) {
        guard readers[connection] != nil, ["allow", "deny", "pass"].contains(decision)
        else { return }
        let line = Array("{\"decision\":\"\(decision)\"}\n".utf8)
        _ = write(connection, line, line.count)
        drop(connection)
    }

    /// The choices the person clicked, one for each question, in order.
    func reply(_ connection: Int32, answers: [String]) {
        guard readers[connection] != nil else { return }
        let message: [String: Any] = ["decision": "answer", "answers": answers]
        if let data = try? JSONSerialization.data(withJSONObject: message) {
            let line = Array(data) + [0x0A]
            _ = write(connection, line, line.count)
        }
        drop(connection)
    }

    private func drop(_ connection: Int32) {
        readers.removeValue(forKey: connection)?.cancel()
        buffers[connection] = nil
        delivered.remove(connection)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = PetModel()
    private let approvals = ApprovalServer()
    private let chatGPTRelay = ChatGPTRelayServer()
    private var panel: NotchPanel!
    private var timer: Timer?
    private var ticks = 0
    private var hoverTicks = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        panel = NotchPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3)
        panel.collectionBehavior = [
            .canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle,
        ]
        panel.contentView = NSHostingView(
            rootView: NotchView(model: model, onRename: { [weak self] in self?.askForName() }))

        place()
        panel.orderFrontRegardless()
        model.refreshUsage()
        model.refreshChatGPT()
        model.refreshChats()
        model.refreshSessions()

        signal(SIGPIPE, SIG_IGN)
        model.answer = { [weak self] connection, decision in
            self?.approvals.reply(connection, decision)
        }
        model.answerQuestions = { [weak self] connection, answers in
            self?.approvals.reply(connection, answers: answers)
        }
        approvals.onRequest = { [weak self] connection, request in
            self?.model.receive(connection, request)
        }
        approvals.onClosed = { [weak self] connection in self?.model.withdraw(connection) }
        approvals.start()

        model.answerChatGPT = { [weak self] connection, decision in
            self?.chatGPTRelay.reply(connection, decision)
        }
        model.answerChatGPTQuestion = { [weak self] connection, answers in
            self?.chatGPTRelay.reply(connection, answers: answers)
        }
        chatGPTRelay.onRequest = { [weak self] connection, request in
            self?.model.receiveChatGPT(connection, request)
        }
        chatGPTRelay.onClosed = { [weak self] connection in
            self?.model.withdrawChatGPT(connection)
        }
        chatGPTRelay.start()

        // For checking the layout by eye: `NotchPet --show-banner`, `--show-card`.
        if CommandLine.arguments.contains("--show-banner") { model.showSampleBanner() }
        if CommandLine.arguments.contains("--show-question") { model.showSampleQuestion() }
        if CommandLine.arguments.contains("--show-chatgpt-approval") {
            model.showSampleChatGPTApproval()
        }
        if CommandLine.arguments.contains("--show-chatgpt-question") {
            model.showSampleChatGPTQuestion()
        }
        if CommandLine.arguments.contains("--show-question-2") {
            model.showSampleQuestion()
            model.questionStep = 1
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in self?.place() }

        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// The screen with the notch, else the main one, where the pet sits in a
    /// small tab at the top centre.
    private func place() {
        let notched = NSScreen.screens.first { $0.safeAreaInsets.top > 0 }
        guard let screen = notched ?? NSScreen.main ?? NSScreen.screens.first else { return }

        if notched != nil,
            let left = screen.auxiliaryTopLeftArea,
            let right = screen.auxiliaryTopRightArea
        {
            model.notch = CGSize(
                width: screen.frame.width - left.width - right.width,
                height: screen.safeAreaInsets.top)
        } else {
            model.notch = CGSize(width: 0, height: max(24, NSStatusBar.system.thickness))
        }

        // Room for the card at its tallest: the window never changes size.
        let width = model.cardWidth + 40
        Question.panelWidth = model.cardWidth
        let height = model.notch.height + 440
        panel.setFrame(
            NSRect(
                x: screen.frame.midX - width / 2,
                y: screen.frame.maxY - height,
                width: width,
                height: height),
            display: true)
    }

    private func tick() {
        ticks += 1

        if ticks % 3 == 0 { model.frame += 1 }
        if ticks % 50 == 0 { model.refreshUsage() }
        if ticks % 100 == 0 { model.refreshChatGPT() }
        if ticks % 5 == 0 {
            model.handBackWhatIsInFront()
            model.handBackChatGPT()
        }
        if ticks % 20 == 0 { model.refreshChats() }
        if ticks % 10 == 0 {
            model.refreshJobs()
            model.refreshSessions()
        } else if ticks % 3 == 0 {
            model.settleMood()
        }

        // The window takes clicks only while the pointer is on the pet or on
        // what the notch has opened, so the menu bar under the rest keeps working.
        let mouse = NSEvent.mouseLocation
        let frame = panel.frame
        let ear = model.earWidth
        let notch = model.notch
        let drop = model.drop
        let reach: NSRect
        if drop > 0 {
            reach = NSRect(
                x: frame.midX - model.cardWidth / 2,
                y: frame.maxY - notch.height - drop,
                width: model.cardWidth,
                height: notch.height + drop)
        } else {
            reach = NSRect(
                x: frame.midX - notch.width / 2 - (model.isOnRight ? 0 : ear),
                y: frame.maxY - notch.height,
                width: notch.width + ear,
                height: notch.height)
        }

        let isInside = reach.contains(mouse)
        panel.ignoresMouseEvents = !isInside
        hoverTicks = isInside ? hoverTicks + 1 : 0

        // Open after a short pause, so a pointer passing by opens nothing; on a
        // banner a longer one, so a click on it lands before the card comes.
        let wantsOpen =
            model.approval == nil && model.chatAsk == nil
            && (CommandLine.arguments.contains("--show-card")
                || hoverTicks >= (model.showsBanner ? 12 : 4))
        if wantsOpen != model.isExpanded { model.isExpanded = wantsOpen }
    }

    private func askForName() {
        let alert = NSAlert()
        alert.messageText = "Name your pet"
        alert.informativeText = "Up to 20 characters."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = model.name
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)

        if alert.runModal() == .alertFirstButtonReturn {
            model.rename(to: field.stringValue)
        }
    }
}

// `NotchPet --check-usage-steps` prints which banners a run of readings brings,
// then exits.
if CommandLine.arguments.contains("--check-usage-steps") {
    var said = 0
    var window = 1_797_895_280.0
    let readings: [(Double, Double)] = [
        (70, 0), (74.9, 1), (75, 0), (76, 1), (78, 2), (79, -1), (80, 0), (80, 1), (84, 0),
        (86, 2), (91, 0), (97, 1), (98, 0), (100, 1), (3, 604_800), (76, 0),
    ]
    var told: [String] = []
    for (percent, shift) in readings {
        let stamp = window + shift
        if PetModel.isNewWindow(saved: window, now: stamp) { said = 0; told.append("new week") }
        window = stamp
        let level = PetModel.alertStep(for: percent)
        if level > said { said = level; told.append("\(Int(percent))%") }
    }
    print(told.joined(separator: " · "))
    exit(0)
}

// `NotchPet --check-chatgpt-reviewer <chat id>` prints who answers that chat's
// permission requests, then exits.
if let at = CommandLine.arguments.firstIndex(of: "--check-chatgpt-reviewer"),
    CommandLine.arguments.indices.contains(at + 1)
{
    print(ChatGPTReviewer.of(chat: CommandLine.arguments[at + 1]) ?? "unknown")
    exit(0)
}

if CommandLine.arguments.contains("--check-forecast") {
    checkForecast()
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
