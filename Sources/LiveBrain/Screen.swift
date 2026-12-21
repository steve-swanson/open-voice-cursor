import AppKit
import AVFoundation
import CoreImage
import ScreenCaptureKit
import SkySteerCore

/// Milliseconds on the monotonic clock every timestamp in this brain uses.
public func nowMs() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

public struct LiveGeometry: Equatable, Sendable {
    /// Global points, top-left origin, as input events use.
    public let display: CGRect
    /// Size of the image the model sees.
    public let pixels: CGSize

    public init(display: CGRect, pixels: CGSize) { (self.display, self.pixels) = (display, pixels) }

    public init(display: CGRect, longEdge: CGFloat) {
        let scale = min(1, longEdge / max(display.width, display.height))
        self.init(display: display, pixels: CGSize(width: (display.width * scale).rounded(),
                                                   height: (display.height * scale).rounded()))
    }

    public func point(_ x: Double, _ y: Double) -> CGPoint? {
        guard x.isFinite, y.isFinite, x >= 0, y >= 0, x < pixels.width, y < pixels.height else { return nil }
        return CGPoint(x: display.minX + x * display.width / pixels.width,
                       y: display.minY + y * display.height / pixels.height)
    }
}

/// One captured screen. `pixels` is packed BGRA in image pixels, kept only in memory for the quick stale check.
public struct LiveFrame: Sendable {
    public let id: Int
    public let jpeg: Data
    public let geometry: LiveGeometry
    public let capturedAt: Double
    public let signature: [UInt8]
    public let pixels: [UInt8]
    public let width: Int
    public let height: Int
    /// The capture this image was scaled down from. Nil for frames that never had one, such as `SyntheticScreen`.
    let original: OriginalBuffer?

    public init(id: Int, jpeg: Data, geometry: LiveGeometry, capturedAt: Double, signature: [UInt8] = [],
                pixels: [UInt8] = [], width: Int = 0, height: Int = 0, original: OriginalBuffer? = nil) {
        self.id = id
        self.jpeg = jpeg
        self.geometry = geometry
        self.capturedAt = capturedAt
        self.signature = signature
        self.pixels = pixels
        self.width = width
        self.height = height
        self.original = original
    }

    public var dataURL: String { "data:image/jpeg;base64," + jpeg.base64EncodedString() }

    public func changedCells(since old: LiveFrame) -> Int {
        zip(signature, old.signature).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 12 ? 1 : 0) }
    }

    /// Six cells is about one small button. A blinking caret or the menu bar clock stays below it.
    public func differsMaterially(from old: LiveFrame) -> Bool { changedCells(since: old) >= 6 }
}

/// A 64 x 40 brightness thumbnail, about 20 image pixels per cell, used only to tell whether the screen changed.
public enum Signature {
    public static let columns = 64, rows = 40

    public static func of(bgra base: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int) -> [UInt8] {
        guard width > 0, height > 0 else { return [] }
        var sums = [Int](repeating: 0, count: columns * rows), counts = sums
        for y in Swift.stride(from: 0, to: height, by: 3) {
            for x in Swift.stride(from: 0, to: width, by: 3) {
                let pixel = base + y * stride + x * 4, cell = y * rows / height * columns + x * columns / width
                sums[cell] += (Int(pixel[0]) + 2 * Int(pixel[1]) + Int(pixel[2])) / 4
                counts[cell] += 1
            }
        }
        return zip(sums, counts).map { UInt8($0 / max(1, $1)) }
    }
}

public protocol LiveFrameSource: AnyObject, Sendable {
    var latest: LiveFrame? { get }
    /// Time up to which `latest` is known to show the current screen, changed or not.
    var checkedAt: Double { get }
}

extension LiveFrameSource {
    /// The newest frame once the screen is known up to `time`. With `requireFresh`, a timed-out stale frame is rejected.
    /// A click whose result is already on the screen does not wait for `time`: one check later, if the picture still holds.
    func settled(at time: Double, after click: ClickResult? = nil, timeout: Double = 600, requireFresh: Bool = false) async -> LiveFrame? {
        var result: LiveFrame?
        while checkedAt < time, nowMs() < time + timeout {
            // Read in this order, so the picture is never older than the check that is said to confirm it.
            let checked = checkedAt
            if let click, let now = latest {
                if let result, checked > result.capturedAt, !now.differsMaterially(from: result) { return now }
                if result.map(now.differsMaterially(from:)) ?? true { result = click.shows(in: now) ? now : nil }
            }
            do { try await Task.sleep(nanoseconds: 5_000_000) } catch { return nil }
        }
        let checked = checkedAt
        guard let frame = latest, !requireFresh || max(checked, frame.capturedAt) >= time else { return nil }
        return frame
    }

    /// The newest frame once nothing has moved for `quiet` ms, at most `timeout`. For a switch to another app: its window may fly
    /// in, and a picture of that shows places nothing can be clicked at. Returns nil only when cancelled or no frame ever came.
    func still(for quiet: Double = 120, timeout: Double = 800) async -> LiveFrame? {
        let start = nowMs()
        var seen = latest, since = start
        while checkedAt < since + quiet, nowMs() < start + timeout {
            do { try await Task.sleep(nanoseconds: 5_000_000) } catch { return nil }
            if let now = latest, now.id != seen?.id, seen.map(now.differsMaterially(from:)) ?? true { (seen, since) = (now, nowMs()) }
        }
        return latest
    }
}

/// What tells a click that has done something from one that has not yet. Only a picture taken after the click counts, and
/// only when both the clicked spot and something away from it changed: a button that just looks pressed is no result.
struct ClickResult {
    let before: LiveFrame, pixel: CGPoint, at: Double

    func shows(in now: LiveFrame) -> Bool {
        guard now.id != before.id, now.capturedAt > at, now.geometry == before.geometry,
              let spot = QuickGuard.changedFraction(before, now, at: pixel), spot > QuickGuard.maxChangedFraction,
              now.signature.count == Signature.columns * Signature.rows, before.signature.count == now.signature.count else { return false }
        let column = Int(pixel.x) * Signature.columns / max(1, now.width), row = Int(pixel.y) * Signature.rows / max(1, now.height)
        let away = now.signature.indices.filter {
            abs($0 % Signature.columns - column) > 3 || abs($0 / Signature.columns - row) > 1
        }
        return away.reduce(0) { $0 + (abs(Int(now.signature[$1]) - Int(before.signature[$1])) > 12 ? 1 : 0) } >= 6
    }
}

/// How new the next look has to be after the commands of one turn.
struct Pacing {
    /// When the last real input ended, and the last wait.
    var input: Double?, wait: Double?
    /// Set only when a single left click was all the turn did.
    var click: ClickResult?

    /// Input needs `settle` ms to show its effect. A wait has no effect of its own, and it already watched the
    /// screen, so any check within the last frame interval will do. Input before a short wait still gets its full time.
    func lookAt(settle: Double, interval: Double) -> Double? {
        [input.map { $0 + settle }, wait.map { $0 - interval }].compactMap { $0 }.max()
    }
}

/// When a typed task may take its first look. Pressing Send gives the keyboard back to the app the user means, and
/// the first picture has to come after that: at once when both are confirmed, otherwise when `limit` is over.
struct FocusReturn {
    /// An app needs a moment to draw its focus again, so a picture from before that does not count.
    static let settle = 40.0, limit = 200.0

    enum Verdict { case wait, confirmed, timedOut }
    let deadline: Double
    private var returnedAt: Double?

    init(sentAt: Double) { deadline = sentAt + Self.limit }

    /// `held`: Open Voice Cursor still has the keyboard. `checkedAt`: time up to which the newest picture is known to be current.
    mutating func check(now: Double, held: Bool, checkedAt: Double) -> Verdict {
        returnedAt = held ? nil : returnedAt ?? now
        if let returnedAt, checkedAt >= returnedAt + Self.settle { return .confirmed }
        return now < deadline ? .wait : .timedOut
    }
}

/// Main display at up to 30 frames a second, so the result of a click is seen soon after it is drawn. Captured at native
/// size and scaled to a long edge of 1280, without the pointer or Open Voice Cursor's own windows.
public final class LiveScreen: NSObject, LiveFrameSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var newest: LiveFrame?
    private var checked = 0.0
    private var nextID = 0
    /// The running capture. Whatever another one still delivers is not the screen of this session.
    private var source: AnyObject?
    /// Set for good when the capture fails or is stopped.
    private var ended = false
    private var geometry = LiveGeometry(display: .zero, pixels: .zero)
    private let scaler = FrameScaler()
    private let originals = OriginalStore()
    private let onFailure: @Sendable () -> Void

    public init(onFailure: @escaping @Sendable () -> Void) { self.onFailure = onFailure }

    public var latest: LiveFrame? { lock.withLock { newest } }
    public var checkedAt: Double { lock.withLock { checked } }

    public func start(longEdge: CGFloat = 1280, fps: Int32 = 30) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
            throw Rejection.displayChanged
        }
        geometry = LiveGeometry(display: CGDisplayBounds(display.displayID), longEdge: longEdge)
        let own = content.applications.filter { $0.processID == getpid() }
        let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        let configuration = SCStreamConfiguration()
        let native = Self.nativeSize(points: geometry.display.size, scale: CGFloat(filter.pointPixelScale))
        configuration.width = Int(native.width)
        configuration.height = Int(native.height)
        configuration.captureResolution = .best
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: fps)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false // otherwise every pointer move counts as a changed screen
        // The stream draws into this many buffers: those we hold, the one being scaled, and two for it to go on with.
        configuration.queueDepth = OriginalStore.limit + 3
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen,
                                   sampleHandlerQueue: DispatchQueue(label: "skysteer.live.screen", qos: .userInteractive))
        // Known before it runs, so also a failure during the start is noticed.
        guard begin(stream) else { throw Rejection.streamStalled }
        try await stream.startCapture()
        let deadline = nowMs() + 3000
        while latest == nil, nowMs() < deadline, !hasEnded { try await Task.sleep(nanoseconds: 10_000_000) }
        guard !hasEnded, latest != nil else {
            try? await stream.stopCapture()
            throw Rejection.streamStalled
        }
    }

    private var hasEnded: Bool { lock.withLock { ended } }

    func begin(_ source: AnyObject) -> Bool {
        lock.withLock {
            guard !ended else { return false }
            self.source = source
            return true
        }
    }

    public func stop() async {
        let old = lock.withLock { end() }
        try? await (old as? SCStream)?.stopCapture()
    }

    /// Under the lock: from here on there is no picture, and none can come in.
    private func end() -> AnyObject? {
        defer { (source, newest, checked, ended) = (nil, nil, 0, true) }
        originals.releaseAll()
        return source
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                          as? [[SCStreamFrameInfo: Any]])?.first,
              let status = (info[.status] as? Int).flatMap(SCFrameStatus.init) else { return }
        // Idle means nothing changed: the frame we hold is still the screen, so do not encode another.
        if status == .idle { return confirm(from: stream) }
        guard status == .complete, let buffer = sample.imageBuffer else { return }
        let shown = (info[.displayTime] as? UInt64).map { AVAudioTime.seconds(forHostTime: $0) * 1000 } ?? nowMs()
        let captured = min(shown, nowMs())
        accept(buffer, geometry: geometry, capturedAt: captured, from: stream)
    }

    func confirm(from source: AnyObject?) {
        lock.withLock { if !ended, self.source === source, newest != nil { checked = nowMs() } }
    }

    /// Pixels of the display's own picture. Points times scale also holds for scaled modes, where macOS draws at 2x
    /// and then fits the result to the panel: that larger drawing is what gets captured.
    static func nativeSize(points: CGSize, scale: CGFloat) -> CGSize {
        let scale = max(1, scale)
        return CGSize(width: (points.width * scale).rounded(), height: (points.height * scale).rounded())
    }

    /// Makes `buffer` the newest frame, unless `source` is no longer the running stream. Tests have no stream: nil.
    func accept(_ buffer: CVPixelBuffer, geometry: LiveGeometry, capturedAt: Double, from source: AnyObject?) {
        let next = lock.withLock { !ended && self.source === source ? nextID + 1 : nil }
        guard let next, let frame = scaler.frame(id: next, from: buffer, geometry: geometry, capturedAt: capturedAt) else { return }
        // `newest` is replaced first, so a frame nobody else refers to gives its original back before any are counted.
        lock.withLock {
            guard !ended, self.source === source else { return }
            (nextID, newest, checked) = (next, frame, capturedAt)
            if let original = frame.original { originals.add(original) }
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        fail(from: stream)
    }

    /// The last picture goes first, then the owner is told, still on the thread of the failure.
    func fail(from source: AnyObject) {
        let isOurs = lock.withLock { () -> Bool in
            guard !ended, self.source === source else { return false }
            _ = end()
            return true
        }
        if isOurs { onFailure() }
    }
}

/// The only image used before the user gives a task: shapes and words, never the real screen.
public enum SyntheticScreen {
    public static let size = CGSize(width: 1280, height: 800)

    public static func frame() -> LiveFrame {
        let jpeg = render()
        return LiveFrame(id: 0, jpeg: jpeg, geometry: LiveGeometry(display: CGRect(origin: .zero, size: size), pixels: size),
                         capturedAt: nowMs())
    }

    static func render() -> Data {
        let width = Int(size.width), height = Int(size.height)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return Data() }
        context.setFillColor(CGColor(gray: 0.93, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 520, y: 360, width: 240, height: 80))
        context.setFillColor(CGColor(gray: 0.75, alpha: 1))
        context.fill(CGRect(x: 0, y: height - 28, width: width, height: 28))
        guard let image = context.makeImage() else { return Data() }
        return CIContext().jpegRepresentation(of: CIImage(cgImage: image), colorSpace: space, options: [:]) ?? Data()
    }
}
