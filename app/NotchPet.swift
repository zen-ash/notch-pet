// Notch Pet: a small cat that lives beside the MacBook notch and reacts to
// what Claude Code is doing on this Mac.
//
// It reads these local files, and writes none of the first three:
//   ~/.claude/sessions/<pid>.json   each running session: busy, waiting, idle
//   ~/.claude/notch-pet/usage.json   the 5-hour and weekly usage, written
//                                    after each turn by the notch-pet-feed
//                                    add-on (~/.claude/skills/notch-pet-feed)
//   ~/.claude/scripts/usage-live.json   the same from a terminal status line,
//                                       where that file exists; the newer wins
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

    var isQuestion: Bool { !questions.isEmpty }

    /// Allow is offered only for a request that can be read here in full.
    var isShownInFull: Bool { summary.count <= 150 && !summary.contains("\n") }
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
        return (sessions.compactMap { turnStart[$0.id] } + jobs.map(\.startedAt))
            .map { now - $0 }.max()
    }
    /// Past a minute the dots give way to a clock.
    var showsClock: Bool { mood == .working && (longestTurn ?? 0) >= 60 }
    var indicatorWidth: CGFloat { showsClock ? 24 : 14 }
    /// The pet's ear of the notch: the sprite, and the indicator while it shows.
    var earWidth: CGFloat { pixel * 11 + 10 + (showsIndicator ? indicatorWidth + 2 : 0) }
    var cardRows: Int { max(1, min(4, sessions.count)) + min(3, jobs.count) }
    /// Weekly, and one row for each per-model weekly limit that has a reading.
    var usageRows: Int { 1 + min(2, usage?.models.count ?? 0) }
    var cardHeight: CGFloat {
        67 + CGFloat(cardRows) * 24 + CGFloat(usageRows) * 18 + (forecast == nil ? 0 : 18)
    }
    var cardWidth: CGFloat { max(notch.width + 120, 340) }
    static let bannerHeight: CGFloat = 30
    static let approvalHeight: CGFloat = 96
    /// The request the notch is showing: the first one not kept out of sight.
    var approval: Approval? { approvals.first { !$0.isHeld } }
    var showsBanner: Bool { banner != nil && !isExpanded && approval == nil }
    /// How far the notch has opened downwards, for whatever it is showing.
    var question: Question? {
        guard let approval, approval.questions.indices.contains(questionStep) else { return nil }
        return approval.questions[questionStep]
    }
    var drop: CGFloat {
        if let question { return question.height }
        if approval != nil { return Self.approvalHeight }
        if isExpanded { return cardHeight }
        return showsBanner ? Self.bannerHeight : 0
    }
    /// Sends the person's answer back to the hook: set by the app's delegate.
    var answer: ((Int32, String) -> Void)?
    /// Sends the person's answers to Claude's questions back to the hook.
    var answerQuestions: ((Int32, [String: String]) -> Void)?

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

    /// A banner as a window passes 75% and 90%, and one when it starts over.
    private func alertOnUsage(_ usage: Usage, now: Date) {
        let saved = UserDefaults.standard

        let windows: [(String, String, Usage.Window?)] =
            [("fiveHour", "5-hour", usage.fiveHour), ("week", "Weekly", usage.week)]
            + usage.models.map { ($0.kind, "\($0.title) weekly", Optional($0.window)) }

        for (key, title, window) in windows {
            guard let window, let resetsAt = window.resetsAt else { continue }
            let stamp = resetsAt.timeIntervalSince1970

            // A new window: what was said about the last one is done with.
            if saved.double(forKey: "alertWindow.\(key)") != stamp {
                saved.set(stamp, forKey: "alertWindow.\(key)")
                saved.set(0, forKey: "alertLevel.\(key)")
            }

            let said = saved.integer(forKey: "alertLevel.\(key)")

            if resetsAt <= now {
                if said > 0 {
                    saved.set(0, forKey: "alertLevel.\(key)")
                    show(.reset, "\(title) limit has reset", detail: "", now: now)
                }
                continue
            }

            let level = window.percent >= 90 ? 90 : window.percent >= 75 ? 75 : 0

            if usage.isFresh && level > said {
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

        let isWaiting = sessions.contains { $0.status == "waiting" }
        let isBusy = sessions.contains { $0.status == "busy" } || !jobs.isEmpty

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
                ApprovalPanel(
                    model: model, approval: approval,
                    waiting: model.approvals.filter { !$0.isHeld }.count - 1)
                    .frame(width: model.cardWidth, height: PetModel.approvalHeight, alignment: .top)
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
                    .onTapGesture { model.jump(to: banner.session) }
                    .help(banner.session == nil ? "" : "Open this session")
                    .padding(.top, notch.height)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: model.isExpanded)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: model.showsBanner)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: model.approval)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: model.questionStep)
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
                    let session = approval.session
                    model.decide(approval, "pass")
                    model.jump(to: session)
                }
                pill("Deny", .red.opacity(0.75)) { model.decide(approval, "deny") }
                if approval.isShownInFull {
                    pill("Allow", .green.opacity(0.7)) { model.decide(approval, "allow") }
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .environment(\.colorScheme, .dark)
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
                if model.sessions.isEmpty {
                    Text("No Claude Code sessions are running.")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                }

                ForEach(model.sessions.prefix(4)) { session in
                    SessionRow(
                        name: session.name, status: label(of: session), dot: color(of: session)
                    ) { model.jump(to: session) }
                }

                ForEach(model.jobs.prefix(3)) { job in
                    JobRow(
                        title: job.title,
                        status: "running · "
                            + clock(Date().timeIntervalSince1970 - job.startedAt))
                }
            }

            Rectangle().fill(.white.opacity(0.12)).frame(height: 1)

            UsageRows(usage: model.usage, forecast: model.forecast)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .environment(\.colorScheme, .dark)
    }

    private var summary: String {
        switch model.mood {
        case .working:
            return model.sessions.contains { $0.status == "busy" }
                ? "is watching Claude work" : "is watching your command run"
        case .waiting: return "says Claude needs you"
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

/// The weekly limit, and each per-model weekly limit Claude reports.
struct UsageRows: View {
    let usage: Usage?
    let forecast: Forecast?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let usage {
                row("Week", usage.week, usage: usage)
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
                    row(one.title, one.window, usage: usage)
                }
            } else {
                Text("No usage reading yet. It arrives after Claude's next turn.")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .frame(height: 14)
            }
        }
    }

    @ViewBuilder
    private func row(_ title: String, _ window: Usage.Window?, usage: Usage) -> some View {
        let now = Date()
        let hasRolledOver = (window?.resetsAt ?? .distantFuture) <= now
        let percent = hasRolledOver ? nil : window?.percent

        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 40, alignment: .leading)
            GeometryReader { room in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.16))
                    Capsule()
                        .fill(tint(percent ?? 0))
                        .frame(width: room.size.width * (percent ?? 0) / 100)
                }
            }
            .frame(height: 5)
            .opacity(usage.isFresh ? 1 : 0.45)
            if let percent {
                Text("\(Int(percent.rounded()))%")
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
            }
            Text(note(hasReading: percent != nil, window: window, usage: usage, hasRolledOver: hasRolledOver))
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

    private func note(hasReading: Bool, window: Usage.Window?, usage: Usage, hasRolledOver: Bool)
        -> String
    {
        let day = usage.fetchedAt.formatted(.dateTime.month(.abbreviated).day())

        guard hasReading else {
            // Claude reports a window only while it is counting one.
            return hasRolledOver ? "no reading since \(day)" : "not counting now"
        }

        if !usage.isFresh { return "as of \(day)" }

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

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = PetModel()
    private let approvals = ApprovalServer()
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

        // For checking the layout by eye: `NotchPet --show-banner`, `--show-card`.
        if CommandLine.arguments.contains("--show-banner") { model.showSampleBanner() }
        if CommandLine.arguments.contains("--show-question") { model.showSampleQuestion() }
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
        let height = model.notch.height + 390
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
        if ticks % 5 == 0 { model.handBackWhatIsInFront() }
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
            model.approval == nil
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

if CommandLine.arguments.contains("--check-forecast") {
    checkForecast()
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
