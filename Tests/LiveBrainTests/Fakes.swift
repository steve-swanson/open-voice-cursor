import CoreGraphics
import Foundation
import SkySteerCore
@testable import LiveBrain

final class FakeFrames: LiveFrameSource, @unchecked Sendable {
    private let lock = NSLock()
    private var frame: LiveFrame?
    init(_ frame: LiveFrame?) { self.frame = frame }
    var latest: LiveFrame? {
        get { lock.withLock { frame } }
        set { lock.withLock { frame = newValue } }
    }
    var checkedAt: Double { nowMs() }
}

/// A real-input sink whose takeover monitor can be lost.
final class MonitoredSink: PreparedInputSink, @unchecked Sendable {
    var listening = true
    func checkListening() throws { if !listening { throw Rejection.listeningLost } }
    func prepare(_ action: InputAction) throws -> @Sendable () throws -> Void { try checkListening(); return {} }
    func perform(_ action: InputAction) throws { try prepare(action)() }
}

final class RecordingSink: InputSink, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [InputAction] = []
    var failWith: Rejection?
    var actions: [InputAction] { lock.withLock { recorded } }
    func perform(_ action: InputAction) throws {
        if let failWith { throw failWith }
        lock.withLock { recorded.append(action) }
    }
}

@MainActor final class FakeDesktop: LiveDesktop {
    var targets: [LiveTarget] = []
    private let plain = known("Open")
    lazy var focused = known("", role: "AXTextField")
    var displayRect = CGRect(x: 0, y: 0, width: 200, height: 120)
    var front: (pid: Int32, bundleID: String?)? = (42, "com.example.editor")
    var bundles: [Int32: String] = [42: "com.example.editor"]
    var windowList: [WindowStamp] = [WindowStamp(id: 1, pid: 42, bounds: CGRect(x: 0, y: 0, width: 200, height: 120), isOwn: false)]
    var secureInput = false
    var opened: [String] = []
    var capsule: LiveCapsule?

    func target(at point: CGPoint) -> LiveTarget { targets.isEmpty ? plain : targets.removeFirst() }
    /// Called on every focus query, so a test can move the keyboard at a chosen moment.
    var onFocus: (() -> Void)?
    func focus() -> LiveTarget { onFocus?(); return focused }
    func focusedElement() -> ElementRef? { onFocus?(); return focused.element }
    /// Apps asked to show their accessibility tree, in order.
    var woken: [Int32] = []
    func wakeAccessibility(pid: Int32) -> Bool {
        defer { woken.append(pid) }
        return !woken.contains(pid)
    }
    func display() -> CGRect { displayRect }
    func frontApp() -> (pid: Int32, bundleID: String?)? { front }
    func bundleID(pid: Int32) -> String? { bundles[pid] }
    func windows() -> [WindowStamp] { windowList }
    var ownsKeyboard = false
    /// What each field holds, for checking typed text.
    var texts: [ElementRef: String] = [:]
    var onText: (() -> Void)?
    func text(of field: ElementRef) -> String? { onText?(); return texts[field] }
    var running = ["Editor", "Notes"]
    func apps() -> [String] { running }
    var beforeOpening: (() -> Void)?
    func openApp(_ name: String, commit: (() -> Void) throws -> Void) async throws {
        beforeOpening?()
        try commit { opened.append(name) }
    }
}

/// A readable accessibility element owned by the fake editor (pid 42). Each call makes a distinct element
/// unless `object` is shared.
func known(_ label: String, role: String = "AXButton", isPassword: Bool = false, object: AnyObject = NSObject(),
           pid: Int32 = 42, parents: [ElementRef] = []) -> LiveTarget {
    let element = ElementRef(pid: pid, role: role, object: object)
    return LiveTarget(label: label, isPassword: isPassword, pid: pid, element: element, lineage: [element] + parents)
}

/// A 200 x 120 frame filled with one gray level, optionally with a bright square drawn at `mark`.
func makeFrame(id: Int, fill: UInt8 = 100, mark: CGRect? = nil, signature: [UInt8] = [], capturedAt: Double? = nil) -> LiveFrame {
    let width = 200, height = 120
    var pixels = [UInt8](repeating: fill, count: width * height * 4)
    if let mark {
        for y in Int(mark.minY)..<Int(mark.maxY) {
            for x in Int(mark.minX)..<Int(mark.maxX) {
                let i = (y * width + x) * 4
                pixels[i] = 250; pixels[i + 1] = 250; pixels[i + 2] = 250
            }
        }
    }
    let geometry = LiveGeometry(display: CGRect(x: 0, y: 0, width: width, height: height),
                                pixels: CGSize(width: width, height: height))
    return LiveFrame(id: id, jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]), geometry: geometry, capturedAt: capturedAt ?? Double(id),
                     signature: signature, pixels: pixels, width: width, height: height)
}

final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [LabEvent] = []
    func add(_ event: LabEvent) { lock.withLock { items.append(event) } }
    var events: [LabEvent] { lock.withLock { items } }
    func kinds() -> [LabEvent.Kind] { events.map(\.kind) }
    /// The model called a task done, with or without having done something.
    func saidDone() -> Bool { kinds().contains { [.finished, .finishedWithoutAction].contains($0) } }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
    var count: Int { lock.withLock { value } }
}

@MainActor func waitUntil(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
    let deadline = nowMs() + timeout * 1000
    while !condition() {
        if nowMs() > deadline { return false }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return true
}
