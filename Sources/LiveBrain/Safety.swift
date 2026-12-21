import AppKit
import ApplicationServices
import Carbon
import SkySteerCore

/// One accessibility element, compared within this process only and never logged. Identity is `CFEqual` on
/// the retained element itself; the hash only speeds up lookups and is never taken as identity.
public struct ElementRef: Hashable, @unchecked Sendable {
    public let pid: Int32
    public let role: String
    fileprivate let object: AnyObject

    public init(pid: Int32, role: String, object: AnyObject) { (self.pid, self.role, self.object) = (pid, role, object) }

    public static func == (a: ElementRef, b: ElementRef) -> Bool {
        a.pid == b.pid && a.role == b.role && CFEqual(a.object as CFTypeRef, b.object as CFTypeRef)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(pid)
        hasher.combine(role)
        hasher.combine(CFHash(object as CFTypeRef))
    }
}

/// What the Accessibility API says about the place a command would act on.
/// `element == nil` means the API could not tell. Commands run on such a target too, and the log counts them.
public struct LiveTarget: Equatable, Sendable {
    public var label = ""
    /// Nil when unknown.
    public var isPassword: Bool?
    public var pid: Int32?
    public var element: ElementRef?
    /// The element and a few ancestors, to match a click with the keyboard focus it produced.
    public var lineage: [ElementRef] = []

    public init(label: String = "", isPassword: Bool? = nil, pid: Int32? = nil, element: ElementRef? = nil,
                lineage: [ElementRef] = []) {
        self.label = label
        self.isPassword = isPassword
        self.pid = pid
        self.element = element
        self.lineage = lineage.isEmpty ? element.map { [$0] } ?? [] : lineage
    }

    public var isKnown: Bool { element != nil }

    /// The element, or something it sits in, takes typed text.
    public var isTextInput: Bool {
        lineage.contains { ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains($0.role) }
    }

    /// True when one element is the other or one of its near ancestors.
    public func isRelated(to other: LiveTarget) -> Bool {
        guard let mine = element, let theirs = other.element else { return false }
        return mine == theirs || other.lineage.contains(mine) || lineage.contains(theirs)
    }
}

/// The topmost normal (layer 0) window under a point.
public struct WindowStamp: Equatable, Sendable {
    public let id: Int
    public let pid: Int32
    public let bounds: CGRect
    public let isOwn: Bool
    /// 0 for normal windows; menus, panels, alerts and overlays sit higher.
    public let layer: Int

    public init(id: Int, pid: Int32, bounds: CGRect, isOwn: Bool, layer: Int = 0) {
        (self.id, self.pid, self.bounds, self.isOwn, self.layer) = (id, pid, bounds, isOwn, layer)
    }
}

public enum WindowList {
    /// Front to back, every layer, including Open Voice Cursor's own windows so a click on them can be refused.
    public static func snapshot() -> [WindowStamp] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        // The pointer is itself a window above everything else and never receives a click.
        let pointer = Int(CGWindowLevelForKey(.cursorWindow))
        return parse(list, ownPID: getpid(), allLayers: true).filter { $0.layer < pointer }
    }

    static func parse(_ list: [[String: Any]], ownPID: Int32, allLayers: Bool = false) -> [WindowStamp] {
        list.compactMap { info in
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            guard allLayers || layer == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let id = info[kCGWindowNumber as String] as? Int,
                  let pid = info[kCGWindowOwnerPID as String] as? Int32,
                  let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary) else { return nil }
            return WindowStamp(id: id, pid: pid, bounds: bounds, isOwn: pid == ownPID, layer: layer)
        }
    }

    /// Drops Open Voice Cursor's own click-through windows and keeps the order of everything else.
    static func clickable(_ windows: [WindowStamp], clickThrough: Set<Int>) -> [WindowStamp] {
        windows.filter { !($0.isOwn && clickThrough.contains($0.id)) }
    }

    /// The topmost normal (layer 0) window under the point, or Open Voice Cursor's own window if one is in front.
    public static func top(at point: CGPoint, in windows: [WindowStamp]) -> WindowStamp? {
        windows.first { $0.bounds.contains(point) && ($0.layer == 0 || $0.isOwn) }
    }

    /// Whatever is frontmost under the point at any layer: a menu, alert, popover or normal window.
    public static func front(at point: CGPoint, in windows: [WindowStamp]) -> WindowStamp? {
        windows.first { $0.bounds.contains(point) }
    }

    static func frontWindow(on display: CGRect, in windows: [WindowStamp]) -> WindowStamp? {
        windows.first { !$0.isOwn && $0.layer == 0 && $0.bounds.intersects(display) }
    }

    /// What is at a point: the frontmost window of any kind, and the normal window, which an overlay may cover.
    struct Hit: Equatable { let front: WindowStamp?, top: WindowStamp? }

    static func hit(at point: CGPoint, in windows: [WindowStamp]) -> Hit {
        Hit(front: front(at: point, in: windows), top: top(at: point, in: windows))
    }
}

/// Cheap pre-click check against the newest frame already in memory. Never waits for a new frame.
public struct QuickGuard: Sendable {
    public static let patch = CGSize(width: 72, height: 32)
    public static let maxChangedFraction = 0.08
    public static let channelThreshold = 22

    public enum Verdict: Equatable, Sendable {
        case clear(changed: Double)
        case stale(changed: Double)
        case windowChanged
        case ownWindow
    }

    public init() {}

    /// Fraction of pixels in the 72 x 32 image-pixel patch around `pixel` where any channel moved by more than 22.
    /// Nil when the frames cannot be compared pixel for pixel.
    public static func changedFraction(_ old: LiveFrame, _ new: LiveFrame, at pixel: CGPoint) -> Double? {
        guard old.width == new.width, old.height == new.height, old.width > 0, old.height > 0,
              old.pixels.count == old.width * old.height * 4, new.pixels.count == old.pixels.count else { return nil }
        if old.id == new.id && old.capturedAt == new.capturedAt { return 0 }
        let x0 = max(0, Int((pixel.x - patch.width / 2).rounded(.down)))
        let y0 = max(0, Int((pixel.y - patch.height / 2).rounded(.down)))
        let x1 = min(old.width, Int((pixel.x + patch.width / 2).rounded(.up)))
        let y1 = min(old.height, Int((pixel.y + patch.height / 2).rounded(.up)))
        guard x1 > x0, y1 > y0 else { return nil }
        var changed = 0
        old.pixels.withUnsafeBufferPointer { a in
            new.pixels.withUnsafeBufferPointer { b in
                for y in y0..<y1 {
                    var index = (y * old.width + x0) * 4
                    for _ in x0..<x1 {
                        if abs(Int(a[index]) - Int(b[index])) > channelThreshold
                            || abs(Int(a[index + 1]) - Int(b[index + 1])) > channelThreshold
                            || abs(Int(a[index + 2]) - Int(b[index + 2])) > channelThreshold { changed += 1 }
                        index += 4
                    }
                }
            }
        }
        return Double(changed) / Double((x1 - x0) * (y1 - y0))
    }

    /// `seen` is the frame the model planned on, `latest` the newest one in memory.
    /// `windowThen` / `windowNow` are the topmost layer-0 windows at the point when the plan was made and now.
    public func check(seen: LiveFrame, latest: LiveFrame?, pixel: CGPoint,
                      windowThen: WindowStamp?, windowNow: WindowStamp?) -> Verdict {
        if windowNow?.isOwn == true { return .ownWindow }
        guard windowThen == windowNow else { return .windowChanged }
        guard let latest else { return .clear(changed: 0) }
        guard latest.geometry == seen.geometry else { return .windowChanged }
        guard let fraction = Self.changedFraction(seen, latest, at: pixel) else { return .clear(changed: 0) }
        return fraction > Self.maxChangedFraction ? .stale(changed: fraction) : .clear(changed: fraction)
    }
}

/// What a key or text does to the keyboard focus and to the field that has it.
enum LiveKeys {
    /// Keys that leave the keyboard in the same field.
    static func keepsFocus(_ chord: KeyChord) -> Bool {
        if chord.modifiers.contains(.cmd) { return ["a", "c", "v", "x", "z", "delete", "left", "right", "up", "down"].contains(chord.key) }
        // Function keys can open anything, such as a slideshow, so they count as moving the focus.
        return !["tab", "return", "escape", "numpadenter"].contains(chord.key) && !isFunctionKey(chord.key)
    }

    /// Changes or activates whatever has the keyboard, so it must be known to be the right place.
    static func edits(_ command: LiveCommand) -> Bool {
        switch command {
        case .type: return true
        case .key(let chord):
            if chord.modifiers.contains(.cmd) { return ["v", "x", "z", "delete", "forwarddelete", "return", "numpadenter"].contains(chord.key) }
            return !["left", "right", "up", "down", "home", "end", "pageup", "pagedown", "tab", "escape"].contains(chord.key)
        default: return false
        }
    }

    private static func isFunctionKey(_ key: String) -> Bool {
        key.count > 1 && key.first == "f" && key.dropFirst().allSatisfy(\.isNumber)
    }
}

/// Bundle identifiers of the apps nothing may act on, shared with the session brain.
public enum LiveHardLines {
    public static func isBlocked(bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        return SafetyPolicy.isBlocked(app: bundleID)
    }

    public static func isBlocked(_ chord: KeyChord) -> Bool { SafetyPolicy.isBlocked(chord) }
}

/// Electron and Chromium Embedded apps keep their accessibility tree switched off until a client asks for it, so their
/// focused field reads as unknown and a password field in them is not recognized. Each app is asked once; the tree
/// builds a moment later, while the executor still waits for focus after a click.
final class AccessibilityTreeSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: Set<Int32> = []
    private let own: Int32
    private let set: (Int32) -> AXError

    init(own: Int32 = getpid(), set: @escaping (Int32) -> AXError) { (self.own, self.set) = (own, set) }

    /// True when the app was asked by this very call and need not be asked again.
    @discardableResult
    func expose(_ pid: Int32) -> Bool {
        guard pid > 0, pid != own, lock.withLock({ asked.insert(pid).inserted }) else { return false }
        // An app still starting up, or Accessibility not granted yet, may succeed later. Any other answer,
        // including the attribute being unsupported by an ordinary Cocoa app, is final.
        guard [.cannotComplete, .apiDisabled].contains(set(pid)) else { return true }
        _ = lock.withLock { asked.remove(pid) }
        return false
    }
}

public enum LiveAccessibility {
    static let tree = AccessibilityTreeSwitch { pid in
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25) // a hung app must not stall the loop
        let manual = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        // Chromium Embedded apps such as Spotify ignore that and wake their tree for the attribute VoiceOver sets
        // instead. It changes how ordinary apps behave, such as their window animations, so only these get it.
        guard let bundle = NSRunningApplication(processIdentifier: pid)?.bundleURL, isChromiumEmbedded(bundle) else { return manual }
        let enhanced = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        return [.cannotComplete, .apiDisabled].contains(enhanced) ? enhanced : manual
    }

    /// For any app whose focused field could not be read even so: the attribute VoiceOver sets, which wakes the hidden tree
    /// of most web-based apps, whatever they are built with. Asked only of apps that needed it, once each.
    static let voiceOver = AccessibilityTreeSwitch { pid in
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        return AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    /// The app ships the Chromium Embedded Framework, as Spotify does.
    static func isChromiumEmbedded(_ bundle: URL) -> Bool {
        FileManager.default.fileExists(atPath: bundle.appendingPathComponent("Contents/Frameworks/Chromium Embedded Framework.framework").path)
    }

    private static let system: AXUIElement = {
        let element = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(element, 0.25) // a hung app must not stall the loop
        return element
    }()

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }

    private static func element(_ parent: AXUIElement, _ name: String) -> AXUIElement? {
        guard let found = value(parent, name), CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
        return (found as! AXUIElement)
    }

    private static func ref(_ element: AXUIElement) -> ElementRef {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return ElementRef(pid: pid, role: value(element, kAXRoleAttribute) as? String ?? "", object: element)
    }

    private static func describe(_ start: AXUIElement) -> LiveTarget {
        let first = ref(start)
        var current: AXUIElement? = start, label = "", isPassword = false, lineage: [ElementRef] = []
        // A hit inside a button often returns its text or icon, so look a little way up for the control.
        for depth in 0..<4 {
            guard let element = current else { break }
            let role = value(element, kAXRoleAttribute) as? String ?? ""
            lineage.append(depth == 0 ? first : ref(element))
            if value(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole { isPassword = true }
            if label.isEmpty, ["AXButton", "AXMenuItem", "AXLink", "AXMenuButton", "AXDockItem", "AXImage", "AXStaticText",
                               "AXMenuBarItem", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXTab"].contains(role) {
                let names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute,
                             role == "AXStaticText" ? kAXValueAttribute : kAXTitleAttribute]
                label = names.compactMap { value(element, $0) as? String }.first { !$0.isEmpty } ?? ""
            }
            current = Self.element(element, kAXParentAttribute)
        }
        return LiveTarget(label: label, isPassword: isPassword, pid: first.pid, element: first, lineage: lineage)
    }

    public static func target(at point: CGPoint) -> LiveTarget {
        var found: AXUIElement?
        guard AXIsProcessTrusted(), AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &found) == .success,
              let found else { return LiveTarget() }
        let target = describe(found)
        // A click usually comes before typing, so the tree starts building before the field is read.
        if let pid = target.pid { tree.expose(pid) }
        return target
    }

    public static func focusedElement() -> ElementRef? {
        AXIsProcessTrusted() ? element(system, kAXFocusedUIElementAttribute).map(ref) : nil
    }

    /// Text of one field, whichever field has the keyboard by now. Never of a password field.
    static func text(of field: ElementRef) -> String? {
        guard AXIsProcessTrusted(), CFGetTypeID(field.object as CFTypeRef) == AXUIElementGetTypeID() else { return nil }
        let element = field.object as! AXUIElement
        guard value(element, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              let length = value(element, kAXNumberOfCharactersAttribute) as? Int, length <= 20_000 else { return nil }
        return value(element, kAXValueAttribute) as? String
    }

    /// The focused field, plus the button Return would press in the focused window.
    public static func focus() -> LiveTarget {
        if AXIsProcessTrusted(), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier { tree.expose(pid) }
        var target = (AXIsProcessTrusted() ? element(system, kAXFocusedUIElementAttribute).map(describe) : nil) ?? LiveTarget()
        if IsSecureEventInputEnabled() { target.isPassword = true }
        if target.label.isEmpty, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let window = element(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute),
           let button = element(window, kAXDefaultButtonAttribute) {
            // Return presses this button, so another one in its place is another target.
            target.label = describe(button).label
        }
        return target
    }
}
