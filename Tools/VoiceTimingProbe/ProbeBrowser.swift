import CoreGraphics
import CoreImage
import CoreText
import Foundation
import LiveBrain
import SkySteerCore

/// A JPEG drawn in memory. The static image provides browser context, with no real page or browser process behind it.
final class ProbeFrame: LiveFrameSource, Sendable {
    static let bounds = CGRect(x: 0, y: 0, width: 960, height: 600)
    static let newTabButton = CGRect(x: 222, y: 6, width: 32, height: 32)
    private let frame: LiveFrame

    init() throws {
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
        draw("Blank page", x: 32, y: 573)
        draw("+", x: 232, y: 573)
        draw("about:blank", x: 109, y: 535)
        guard let image = canvas.makeImage(),
              let jpeg = CIContext().jpegRepresentation(of: CIImage(cgImage: image), colorSpace: space) else {
            throw Rejection.unavailable
        }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        frame = LiveFrame(id: 1, jpeg: jpeg, geometry: LiveGeometry(display: bounds, pixels: bounds.size), capturedAt: nowMs(),
                          signature: Signature.of(bgra: bytes, width: width, height: height, stride: canvas.bytesPerRow),
                          pixels: Array(UnsafeBufferPointer(start: bytes, count: width * height * 4)), width: width, height: height)
    }

    var latest: LiveFrame? { frame }
    var checkedAt: Double { nowMs() }
}

@MainActor
final class ProbeDesktop: LiveDesktop {
    private let address = ElementRef(pid: 42, role: "AXTextField", object: NSObject())
    private let plus = ElementRef(pid: 42, role: "AXButton", object: NSObject())
    private let bundle = "com.google.Chrome"

    func target(at point: CGPoint) -> LiveTarget {
        if ProbeFrame.newTabButton.contains(point) {
            return LiveTarget(label: "New Tab", pid: 42, element: plus, lineage: [plus])
        }
        return LiveTarget(pid: 42)
    }
    func focus() -> LiveTarget { LiveTarget(label: "Address", pid: 42, element: address, lineage: [address]) }
    func focusedElement() -> ElementRef? { address }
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
