import Foundation

/// Whether new tasks are recorded for review. Off until the menu turns it on; the app remembers the choice.
public final class RecordingSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false, turnedOn = 0

    public init() {}

    public var isOn: Bool {
        get { lock.withLock { on } }
        set {
            lock.withLock {
                if newValue, !on { turnedOn += 1 }
                on = newValue
            }
        }
    }

    /// Changes each time the switch goes on, so a task begun before an off and on again stays unrecorded.
    var generation: Int? { lock.withLock { on ? turnedOn : nil } }
    var preparationGeneration: Int? { lock.withLock { on ? nil : turnedOn } }
}

/// What a session did, for someone reviewing it later: the words, every picture sent, the model's raw replies, every
/// command with its arguments and result. Unlike the trace this holds task content, so it is written only while the user
/// has turned recording on, and only to this Mac. Keys, request headers, the environment and audio are never passed in.
///
/// Every write happens on a background queue. Callers pass fields as autoclosures, which are not even evaluated while
/// recording is off. A failed write is dropped; it never reaches the task.
public final class SessionRecorder: @unchecked Sendable {
    public static var defaultFolder: String { LiveRunLog.defaultFolder + "/recordings" }
    static let format = 1

    private let toggle: RecordingSwitch
    var preparationGeneration: Int? { toggle.preparationGeneration }
    private let folder: String
    private let meta: [String: Any]
    private let name: String
    private let queue = DispatchQueue(label: "io.github.withalignai.skysteer.recording", qos: .utility)
    private let lock = NSLock()
    /// The task being recorded and the switch generation it began under.
    private var recording: (task: Int, generation: Int)?

    // Only touched on `queue`.
    private var directory: String?
    private var events: FileHandle?
    private var unusable = false

    /// `trace` is the path of the session's trace; only its file name is kept.
    public init(toggle: RecordingSwitch, folder: String = SessionRecorder.defaultFolder, trace: String?,
                build: String = BuildInfo.revision, model: String? = nil) {
        self.toggle = toggle
        self.folder = folder
        let traceName = trace.map { ($0 as NSString).lastPathComponent }
        if let traceName, traceName.hasSuffix(".jsonl") {
            name = String(traceName.dropLast(6))
        } else {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.dateFormat = "yyyyMMdd-HHmmss"
            name = "\(format.string(from: Date()))-live-\(getpid())"
        }
        var meta: [String: Any] = ["format": Self.format, "build": build]
        meta["trace"] = traceName
        meta["model"] = model
        self.meta = meta
    }

    /// Whether lines of `task` are written now.
    func isRecording(_ task: Int) -> Bool {
        guard let active = lock.withLock({ recording }), active.task == task else { return false }
        return toggle.generation == active.generation
    }

    /// A task opens. It is recorded when the switch is on now, and only while it stays on.
    func beginTask(_ task: Int, at time: Double = nowMs(), _ fields: @autoclosure () -> [String: Any]) {
        let generation = toggle.generation
        lock.withLock { recording = generation.map { (task, $0) } }
        guard generation != nil else { return }
        write("task_started", task: task, at: time, fields())
    }

    func record(_ event: String, task: Int, at time: Double = nowMs(), _ fields: @autoclosure () -> [String: Any]) {
        guard isRecording(task) else { return }
        write(event, task: task, at: time, fields())
    }

    /// The pictures go in as the exact JPEG bytes that were uploaded.
    func recordRequest(task: Int, request: Int, at time: Double = nowMs(), image: Data, detail: Data?, _ fields: @autoclosure () -> [String: Any]) {
        guard isRecording(task) else { return }
        let base = "t\(task)-r\(request)"
        var fields = fields()
        fields["request"] = request
        fields["image"] = base + ".jpg"
        if detail != nil { fields["detail_image"] = base + "-detail.jpg" }
        let line = Self.line("request_sent", task: task, at: time, fields)
        queue.async { [self] in
            guard let directory = prepare() else { return }
            Self.create(directory + "/" + base + ".jpg", image)
            if let detail { Self.create(directory + "/" + base + "-detail.jpg", detail) }
            append(line)
        }
    }

    /// Returns once everything recorded so far is on disk. For tests and for the end of a session.
    public func flush() { queue.sync {} }

    /// The folder of this session, once something was recorded.
    var path: String? { queue.sync { directory } }

    // MARK: Writing

    private func write(_ event: String, task: Int, at time: Double, _ fields: [String: Any]) {
        let line = Self.line(event, task: task, at: time, fields)
        queue.async { [self] in
            guard prepare() != nil else { return }
            append(line)
        }
    }

    /// Fields are values the brain already holds; they are encoded on the queue.
    private final class Line: @unchecked Sendable {
        let fields: [String: Any], date = Date()
        init(_ fields: [String: Any]) { self.fields = fields }
    }

    private static func line(_ event: String, task: Int, at time: Double, _ fields: [String: Any]) -> Line {
        Line(fields.merging(["event": event, "task": task, "t_ms": (time * 10).rounded() / 10]) { $1 })
    }

    private let clock: ISO8601DateFormatter = {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format
    }()

    private func append(_ line: Line) {
        let fields = line.fields.merging(["wall": clock.string(from: line.date)]) { $1 }
        guard let events, JSONSerialization.isValidJSONObject(fields),
              var data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return }
        data.append(0x0A)
        try? events.write(contentsOf: data)
    }

    /// Makes the session's folder and its files the first time something is written.
    private func prepare() -> String? {
        if let directory { return directory }
        if unusable { return nil }
        let manager = FileManager.default
        do {
            let existed = manager.fileExists(atPath: folder)
            try manager.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if !existed { chmod(folder, 0o700) }
            for suffix in [""] + (2..<10).map({ "-\($0)" }) {
                let candidate = folder + "/" + name + suffix
                guard mkdir(candidate, 0o700) == 0 else { continue }
                // The umask can take bits away from mkdir.
                chmod(candidate, 0o700)
                let meta = self.meta.merging(["recording_started": clock.string(from: Date())]) { $1 }
                if var metaData = try? JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]) {
                    metaData.append(0x0A)
                    Self.create(candidate + "/meta.json", metaData)
                }
                let descriptor = open(candidate + "/events.jsonl", O_CREAT | O_EXCL | O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
                guard descriptor >= 0 else { break }
                events = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                directory = candidate
                return candidate
            }
        } catch {}
        unusable = true
        return nil
    }

    @discardableResult
    private static func create(_ path: String, _ data: Data) -> Bool {
        let descriptor = open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        return (try? handle.write(contentsOf: data)) != nil
    }
}

extension LiveCommand {
    /// Every argument of the command, for a recording only. Never for the trace.
    var recorded: [String: Any] {
        switch self {
        case .click(let x, let y, let kind): return ["x": x, "y": y, "kind": kind.rawValue]
        case .drag(let x, let y, let toX, let toY): return ["x": x, "y": y, "to_x": toX, "to_y": toY]
        case .scroll(let x, let y, let direction, let amount): return ["x": x, "y": y, "direction": direction.rawValue, "amount": amount]
        case .type(let text): return ["text": text]
        case .key(let chord): return ["keys": chord.description]
        case .openApp(let name): return ["name": name]
        case .wait(let ms): return ["ms": ms]
        case .move(let x, let y), .hold(let x, let y), .release(let x, let y): return ["x": x, "y": y]
        case .inspect(let region):
            return region.map { ["x": $0.minX, "y": $0.minY, "w": $0.width, "h": $0.height] } ?? [:]
        case .askUser(let question): return ["question": question]
        case .note(let text), .rewriteNotes(let text): return ["text": text]
        case .answer(let text, let at): return at.map { ["text": text, "x": $0.x, "y": $0.y] } ?? ["text": text]
        case .finish(let status, let remark): return ["status": status.rawValue, "remark": remark]
        case .listApps, .done, .cancelCurrentTask: return [:]
        }
    }
}
