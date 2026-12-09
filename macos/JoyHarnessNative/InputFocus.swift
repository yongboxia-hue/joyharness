import AppKit
import ApplicationServices

/// Moves keyboard focus to the text input of whatever app is in front.
///
/// This is deliberately app-agnostic. Keeping a table of "this app focuses its
/// composer with this shortcut" would never finish -- every tool would need its
/// own entry, and every update could break one. The accessibility tree already
/// describes where an app's text inputs are, so the work is not finding one but
/// choosing the right one: a real tree also contains phantom fields (a 1x1
/// hidden input, offscreen leftovers) and usually more than one genuine input,
/// and focusing the wrong one is worse than doing nothing. Dictating a
/// paragraph into a search box is a worse outcome than a button that did not
/// appear to work.
enum InputFocus {
    /// Anything smaller than this is not something a person types into.
    private static let minimumUsableSize = CGSize(width: 40, height: 12)
    /// Electron apps nest deeply -- a composer can sit dozens of levels down,
    /// well past where a native app would put it. The earlier caps stopped the
    /// walk before reaching Claude's input box and settled for a small field
    /// it had already passed.
    private static let maximumDepth = 80
    private static let maximumVisited = 30000
    /// Bound individual AX IPC calls and the whole search so an unresponsive
    /// target application cannot pin a worker thread for many seconds.
    private static let axMessagingTimeoutSeconds: Float = 0.25
    private static let maximumSearchSeconds: CFAbsoluteTime = 0.65
    private static let maximumCoordinateMagnitude: CGFloat = 1_000_000

    struct Candidate {
        let element: AXUIElement
        let role: String
        let frame: CGRect

        /// Multi-line inputs are where people compose; single-line ones are
        /// usually search. Prefer the composer, then the lowest on screen
        /// (chat inputs sit at the bottom), then the largest.
        var rank: (Int, CGFloat, CGFloat) {
            (role == kAXTextAreaRole as String ? 1 : 0, frame.maxY, frame.width * frame.height)
        }
    }

    @discardableResult
    static func focusFrontmostInput() throws -> String {
        guard AXIsProcessTrusted() else {
            throw InputGatewayError.invalidRequest("需要辅助功能权限")
        }
        guard let app = NSWorkspace.shared.frontmostApplication else {
            throw InputGatewayError.invalidRequest("没有前台应用")
        }
        // When the app in front is this one, the accessibility calls below are
        // not messages to another process: AppKit answers them in place, on
        // the calling thread -- and setting focus runs makeFirstResponder,
        // which traps anywhere but the main thread. The gateway calls this
        // from its concurrent socket I/O queue, so pressing X over JoyHarness's
        // own window (the walkthrough's practice field, the 按键 page) killed the app.
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier, !Thread.isMainThread {
            return try DispatchQueue.main.sync { try focusFrontmostInput() }
        }

        let targetPID = app.processIdentifier
        let axApp = AXUIElementCreateApplication(targetPID)
        AXUIElementSetMessagingTimeout(axApp, axMessagingTimeoutSeconds)

        let deadline = CFAbsoluteTimeGetCurrent() + maximumSearchSeconds
        var visited = 0
        var candidates: [Candidate] = []

        // Search the focused / main window first to skip menu bars, drawers,
        // and hidden background windows in large Electron apps.
        var primaryWindow: AXUIElement?
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
           let ref = winRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
            primaryWindow = (ref as! AXUIElement)
        } else if AXUIElementCopyAttributeValue(axApp, kAXMainWindowAttribute as CFString, &winRef) == .success,
                  let ref = winRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
            primaryWindow = (ref as! AXUIElement)
        }

        if let window = primaryWindow {
            collect(from: window, depth: 0, visited: &visited, deadline: deadline, into: &candidates)
        }
        if candidates.isEmpty, CFAbsoluteTimeGetCurrent() < deadline {
            collect(from: axApp, depth: 0, visited: &visited, deadline: deadline, into: &candidates)
        }

        guard let best = candidates.max(by: { lhs, rhs in lhs.rank < rhs.rank }) else {
            // Nothing convincing. Do nothing rather than guess.
            throw InputGatewayError.invalidRequest("\(app.localizedName ?? "当前应用")里没有找到输入框")
        }

        // Verify the user hasn't switched away while we were scanning a slow tree.
        if let currentFront = NSWorkspace.shared.frontmostApplication,
           currentFront.processIdentifier != targetPID {
            throw InputGatewayError.invalidRequest("前台应用已切换，取消聚焦")
        }

        let result = AXUIElementSetAttributeValue(
            best.element, kAXFocusedAttribute as CFString, kCFBooleanTrue
        )
        guard result == .success else {
            throw InputGatewayError.invalidRequest("输入框拒绝接受焦点（\(result.rawValue)）")
        }
        let considered = candidates
            .sorted { $0.rank > $1.rank }
            .prefix(6)
            .map { "\($0.role == kAXTextAreaRole as String ? "area" : "field")" +
                   "\(safeInt($0.frame.width))x\(safeInt($0.frame.height))@\(safeInt($0.frame.minY))" }
            .joined(separator: " ")
        return "\(app.localizedName ?? "?") → \(best.role) " +
               "\(safeInt(best.frame.width))x\(safeInt(best.frame.height)) " +
               "[候选 \(candidates.count): \(considered)]"
    }

    private static func safeInt(_ value: CGFloat) -> Int {
        guard value.isFinite else { return 0 }
        let clamped = max(-maximumCoordinateMagnitude, min(maximumCoordinateMagnitude, value))
        return Int(clamped)
    }

    private static func collect(
        from element: AXUIElement,
        depth: Int,
        visited: inout Int,
        deadline: CFAbsoluteTime,
        into candidates: inout [Candidate]
    ) {
        guard depth < maximumDepth, visited < maximumVisited else { return }
        if visited & 0x1F == 0, CFAbsoluteTimeGetCurrent() >= deadline { return }
        visited += 1

        if let role = string(element, kAXRoleAttribute),
           role == kAXTextFieldRole as String || role == kAXTextAreaRole as String,
           isUsable(element), acceptsFocus(element), let frame = frame(of: element),
           frame.width >= minimumUsableSize.width, frame.height >= minimumUsableSize.height {
            candidates.append(Candidate(element: element, role: role, frame: frame))
        }

        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXChildrenAttribute as CFString, &childrenRef
        ) == .success, let children = childrenRef as? [AXUIElement] else { return }

        for child in children {
            if visited >= maximumVisited { break }
            collect(from: child, depth: depth + 1, visited: &visited, deadline: deadline, into: &candidates)
        }
    }

    /// Only elements that will actually take focus. A read-only or decorative
    /// field can look like a candidate and then silently refuse, which reads
    /// to the user as the button doing nothing.
    private static func acceptsFocus(_ element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(
            element, kAXFocusedAttribute as CFString, &settable
        ) == .success else { return false }
        return settable.boolValue
    }

    private static func isUsable(_ element: AXUIElement) -> Bool {
        var enabledRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &enabledRef) == .success,
           let enabled = enabledRef as? Bool, !enabled { return false }
        return true
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posCF = positionRef, let sizeCF = sizeRef,
              CFGetTypeID(posCF) == AXValueGetTypeID(),
              CFGetTypeID(sizeCF) == AXValueGetTypeID()
        else { return nil }

        let posValue = posCF as! AXValue
        let sizeValue = sizeCF as! AXValue
        guard AXValueGetType(posValue) == .cgPoint,
              AXValueGetType(sizeValue) == .cgSize else { return nil }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posValue, .cgPoint, &origin),
              AXValueGetValue(sizeValue, .cgSize, &size) else { return nil }
        guard origin.x.isFinite, origin.y.isFinite,
              size.width.isFinite, size.height.isFinite,
              abs(origin.x) <= maximumCoordinateMagnitude,
              abs(origin.y) <= maximumCoordinateMagnitude,
              size.width >= 0, size.width <= maximumCoordinateMagnitude,
              size.height >= 0, size.height <= maximumCoordinateMagnitude else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success
        else { return nil }
        return ref as? String
    }
}
