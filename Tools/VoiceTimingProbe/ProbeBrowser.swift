import CoreGraphics
import CoreImage
import CoreText
import Foundation
import LiveBrain
import SkySteerCore

/// JPEGs drawn in memory. The optional page changes follow only recognized inert fixture actions.
final class ProbeFrame: LiveFrameSource, @unchecked Sendable {
    static let bounds = CGRect(x: 0, y: 0, width: 960, height: 600)
    static let newTabButton = CGRect(x: 222, y: 6, width: 32, height: 32)
    static let addressBar = CGRect(x: 95, y: 44, width: 840, height: 30)
    static let googleSearchField = CGRect(x: 290, y: 226, width: 380, height: 34)
    let simulatesNavigation: Bool
    private let pages: [BrowserStep: LiveFrame]
    private let lock = NSLock()
    private var current: LiveFrame

    init(simulateNavigation: Bool = false) throws {
        simulatesNavigation = simulateNavigation
        current = try Self.render(nil)
        var pages: [BrowserStep: LiveFrame] = [:]
        if simulateNavigation {
            for step in StreamScenario.short.steps { pages[step] = try Self.render(step) }
        }
        self.pages = pages
    }

    private static func render(_ step: BrowserStep?) throws -> LiveFrame {
        let bounds = Self.bounds
        let width = Int(bounds.width), height = Int(bounds.height)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let canvas = CGContext(data: nil, width: width, height: height,
                                     bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let data = canvas.data else { throw Rejection.unavailable }
        canvas.setFillColor(CGColor(gray: 1, alpha: 1))
        canvas.fill(bounds)
        canvas.setFillColor(CGColor(gray: 0.91, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 518, width: 960, height: 82))
        canvas.setFillColor(CGColor(gray: 0.98, alpha: 1))
        canvas.fill(CGRect(x: 20, y: 562, width: 200, height: 32))
        canvas.fill(CGRect(x: 95, y: 526, width: 840, height: 30))

        func draw(_ text: String, x: CGFloat, y: CGFloat) {
            let label = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 16, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.2, alpha: 1)
            ])
            canvas.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(label), canvas)
        }
        if step != nil {
            canvas.setFillColor(CGColor(gray: 0.87, alpha: 1))
            canvas.fill(CGRect(x: 20, y: 562, width: 98, height: 32))
        }
        draw("Blank page", x: 32, y: 573)
        draw("+", x: 232, y: 573)
        switch step {
        case .newTab:
            draw("New Tab", x: 128, y: 573)
        case .google, .search:
            let search = step == .search
            draw(search ? "News - Google" : "Google", x: 124, y: 573)
            draw(search ? "google.com/search?q=news" : "google.com", x: 109, y: 535)
            draw("Google", x: 450, y: 408)
            canvas.setStrokeColor(CGColor(gray: 0.75, alpha: 1))
            let field = Self.googleSearchField
            canvas.stroke(CGRect(x: field.minX, y: bounds.height - field.maxY, width: field.width, height: field.height))
            if search {
                draw("news", x: 304, y: 351)
                draw("News results", x: 304, y: 295)
            }
        default:
            draw("about:blank", x: 109, y: 535)
        }
        guard let image = canvas.makeImage(),
              let jpeg = CIContext().jpegRepresentation(of: CIImage(cgImage: image), colorSpace: space) else {
            throw Rejection.unavailable
        }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        return LiveFrame(id: 1, jpeg: jpeg, geometry: LiveGeometry(display: bounds, pixels: bounds.size), capturedAt: nowMs(),
                         signature: Signature.of(bgra: bytes, width: width, height: height, stride: canvas.bytesPerRow),
                         pixels: Array(UnsafeBufferPointer(start: bytes, count: width * height * 4)), width: width, height: height)
    }

    func show(_ step: BrowserStep) {
        guard let page = pages[step] else { return }
        lock.withLock {
            current = LiveFrame(id: current.id + 1, jpeg: page.jpeg, geometry: page.geometry, capturedAt: nowMs(),
                                signature: page.signature, pixels: page.pixels, width: page.width, height: page.height)
        }
    }

    var latest: LiveFrame? { lock.withLock { current } }
    var checkedAt: Double { nowMs() }
}

@MainActor
final class ProbeDesktop: LiveDesktop {
    private let address = ElementRef(pid: 42, role: "AXTextField", object: NSObject())
    private let search = ElementRef(pid: 42, role: "AXTextField", object: NSObject())
    private let plus = ElementRef(pid: 42, role: "AXButton", object: NSObject())
    private let bundle = "com.google.Chrome"
    private let simulateNavigation: Bool
    private let browser: StreamObserver?

    init(simulateNavigation: Bool = false, browser: StreamObserver? = nil) {
        self.simulateNavigation = simulateNavigation
        self.browser = browser
    }

    func target(at point: CGPoint) -> LiveTarget {
        if ProbeFrame.newTabButton.contains(point) {
            return LiveTarget(label: "New Tab", pid: 42, element: plus, lineage: [plus])
        }
        if simulateNavigation, ProbeFrame.addressBar.contains(point) { return field(address, "Address") }
        if browser?.onGoogleHomepage == true, ProbeFrame.googleSearchField.contains(point) {
            return field(search, "Google Search")
        }
        return LiveTarget(pid: 42)
    }
    private func field(_ element: ElementRef, _ label: String) -> LiveTarget {
        LiveTarget(label: label, pid: 42, element: element, lineage: [element])
    }
    func focus() -> LiveTarget {
        browser?.googleSearchFocused == true ? field(search, "Google Search") : field(address, "Address")
    }
    func focusedElement() -> ElementRef? { browser?.googleSearchFocused == true ? search : address }
    func display() -> CGRect { ProbeFrame.bounds }
    func frontApp() -> (pid: Int32, bundleID: String?)? { (42, bundle) }
    func bundleID(pid: Int32) -> String? { pid == 42 ? bundle : nil }
    func windows() -> [WindowStamp] { [WindowStamp(id: 1, pid: 42, bounds: display(), isOwn: false)] }
    var secureInput: Bool { false }
    var ownsKeyboard: Bool { false }
    func text(of field: ElementRef) -> String? { nil }
    func apps() -> [String] { ["Google Chrome"] }
    func openApp(_ name: String, commit: (() -> Void) throws -> Void) async throws { throw Rejection.unavailable }
}
