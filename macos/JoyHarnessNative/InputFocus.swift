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
    private static let maximumSearchSeconds: CFAbsoluteTime = 0.90
    private static let maximumCoordinateMagnitude: CGFloat = 1_000_000
    private static let searchKeywords = [
        "search", "filter", "find", "quick open",
        "搜索", "查找", "筛选", "过滤"
    ]

    struct CandidateDescriptor: Equatable, Sendable {
        let role: String
        let subrole: String?
        let hintText: String
        let frame: CGRect
    }

    struct Candidate {
        let element: AXUIElement
        let descriptor: CandidateDescriptor

        var role: String { descriptor.role }
        var frame: CGRect { descriptor.frame }
    }

    /// Pure, unit-testable candidate selector. Rejects search/filter bars and
    /// top-bar narrow inputs in tall web/Electron windows (e.g. Antigravity's
    /// 246x31@154 header field), preferring multi-line composers in the lower half.
    static func selectBestCandidateIndex(
        from descriptors: [CandidateDescriptor],
        windowFrame: CGRect?,
        isWebLikeApp: Bool
    ) -> Int? {
        var bestIndex: Int?
        var bestRank: (Int, CGFloat, CGFloat)?

        for (index, item) in descriptors.enumerated() {
            if isExplicitSearchField(item) { continue }
            let isTopNarrow = isTopBarNarrowField(item, windowFrame: windowFrame)
            if isWebLikeApp && isTopNarrow { continue }

            let rank = candidateRank(item, windowFrame: windowFrame, isTopBarNarrow: isTopNarrow)
            if let currentBest = bestRank {
                if rank > currentBest {
                    bestRank = rank
                    bestIndex = index
                }
            } else {
                bestRank = rank
                bestIndex = index
            }
        }
        return bestIndex
    }

    private static func isExplicitSearchField(_ item: CandidateDescriptor) -> Bool {
        if item.subrole == kAXSearchFieldSubrole as String { return true }
        guard item.role == kAXTextFieldRole as String else { return false }
        let lowered = item.hintText.lowercased()
        if lowered.isEmpty { return false }
        return searchKeywords.contains { lowered.contains($0) }
    }

    private static func isTopBarNarrowField(_ item: CandidateDescriptor, windowFrame: CGRect?) -> Bool {
        guard item.role == kAXTextFieldRole as String,
              let win = windowFrame,
              win.height >= 450 else {
            return false
        }
        return item.frame.height < 38
            && item.frame.width < 320
            && (item.frame.minY - win.minY) < 200
    }

    private static func candidateRank(
        _ item: CandidateDescriptor,
        windowFrame: CGRect?,
        isTopBarNarrow: Bool
    ) -> (Int, CGFloat, CGFloat) {
        let tier: Int
        if item.role == kAXTextAreaRole as String {
            if let win = windowFrame, item.frame.midY >= win.midY {
                tier = 3
            } else {
                tier = 2
            }
        } else if isTopBarNarrow {
            tier = 0
        } else {
            tier = 1
        }
        return (tier, item.frame.maxY, item.frame.width * item.frame.height)
    }

    private static func isLikelyWebOrElectronBundle(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        let markers = [
            "antigravity", "vscode", "cursor", "electron", "chrome",
            "chromium", "edgemac", "safari", "firefox", "arc", "brave",
            "slack", "lark", "feishu", "discord", "notion", "obsidian", "todesktop"
        ]
        return markers.contains { id.contains($0) }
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
        // Electron / Chromium apps lazily omit WebView accessibility trees until
        // AXManualAccessibility is enabled on the application element (JH-02).
        _ = AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        let deadline = CFAbsoluteTimeGetCurrent() + maximumSearchSeconds
        var visited = 0
        var sawWebArea = false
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
        let windowFrame = primaryWindow.flatMap(frame(of:))

        // Fast pass using AXVisibleChildren skips thousands of collapsed sidebar
        // rows and hidden tabs in Electron/IDE windows so the walk reaches the
        // bottom chat composer well within budget.
        if let window = primaryWindow {
            collect(
                from: window,
                depth: 0,
                visited: &visited,
                deadline: deadline,
                preferVisibleChildren: true,
                sawWebArea: &sawWebArea,
                into: &candidates
            )
        }
        let isWebLike = sawWebArea || isLikelyWebOrElectronBundle(app.bundleIdentifier)
        var selectedIndex = selectBestCandidateIndex(
            from: candidates.map(\.descriptor),
            windowFrame: windowFrame,
            isWebLikeApp: isWebLike
        )
        // Fallback pass: if visible-only walk found no usable composer and time
        // remains, scan full AXChildren on the focused window (then axApp).
        if selectedIndex == nil, CFAbsoluteTimeGetCurrent() < deadline {
            if let window = primaryWindow {
                visited = 0
                candidates.removeAll(keepingCapacity: true)
                collect(
                    from: window,
                    depth: 0,
                    visited: &visited,
                    deadline: deadline,
                    preferVisibleChildren: false,
                    sawWebArea: &sawWebArea,
                    into: &candidates
                )
            }
            if candidates.isEmpty, CFAbsoluteTimeGetCurrent() < deadline {
                collect(
                    from: axApp,
                    depth: 0,
                    visited: &visited,
                    deadline: deadline,
                    preferVisibleChildren: true,
                    sawWebArea: &sawWebArea,
                    into: &candidates
                )
            }
            selectedIndex = selectBestCandidateIndex(
                from: candidates.map(\.descriptor),
                windowFrame: windowFrame,
                isWebLikeApp: sawWebArea || isLikelyWebOrElectronBundle(app.bundleIdentifier)
            )
        }
        // Cold-start Electron/Chromium retry: the first time AXManualAccessibility
        // is flipped on, Chromium populates its WebArea AX tree asynchronously over
        // ~50-100ms. If no WebArea was visible yet and ample budget remains, pause
        // briefly and rescan the focused window once.
        if selectedIndex == nil,
           !sawWebArea,
           isLikelyWebOrElectronBundle(app.bundleIdentifier),
           let window = primaryWindow,
           (deadline - CFAbsoluteTimeGetCurrent()) > 0.35 {
            Thread.sleep(forTimeInterval: 0.08)
            visited = 0
            candidates.removeAll(keepingCapacity: true)
            collect(
                from: window,
                depth: 0,
                visited: &visited,
                deadline: deadline,
                preferVisibleChildren: true,
                sawWebArea: &sawWebArea,
                into: &candidates
            )
            selectedIndex = selectBestCandidateIndex(
                from: candidates.map(\.descriptor),
                windowFrame: windowFrame,
                isWebLikeApp: true
            )
        }

        guard let bestIndex = selectedIndex else {
            // Nothing convincing. Do nothing rather than guess into a search bar.
            throw InputGatewayError.invalidRequest("\(app.localizedName ?? "当前应用")里没有找到输入框")
        }
        let best = candidates[bestIndex]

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
            .sorted { lhs, rhs in
                let lNarrow = isTopBarNarrowField(lhs.descriptor, windowFrame: windowFrame)
                let rNarrow = isTopBarNarrowField(rhs.descriptor, windowFrame: windowFrame)
                return candidateRank(lhs.descriptor, windowFrame: windowFrame, isTopBarNarrow: lNarrow)
                    > candidateRank(rhs.descriptor, windowFrame: windowFrame, isTopBarNarrow: rNarrow)
            }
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
        preferVisibleChildren: Bool,
        sawWebArea: inout Bool,
        into candidates: inout [Candidate]
    ) {
        guard depth < maximumDepth, visited < maximumVisited else { return }
        if visited & 0x1F == 0, CFAbsoluteTimeGetCurrent() >= deadline { return }
        visited += 1

        if let role = string(element, kAXRoleAttribute) {
            if role == "AXWebArea" {
                sawWebArea = true
            } else if (role == kAXTextFieldRole as String || role == kAXTextAreaRole as String),
                      isUsable(element), acceptsFocus(element), let frame = frame(of: element),
                      frame.width >= minimumUsableSize.width, frame.height >= minimumUsableSize.height {
                let subrole = string(element, kAXSubroleAttribute)
                let hintParts = [
                    string(element, kAXDescriptionAttribute),
                    string(element, "AXPlaceholderValue"),
                    string(element, kAXTitleAttribute),
                    string(element, kAXIdentifierAttribute)
                ].compactMap { $0 }.filter { !$0.isEmpty }
                let descriptor = CandidateDescriptor(
                    role: role,
                    subrole: subrole,
                    hintText: hintParts.joined(separator: " "),
                    frame: frame
                )
                candidates.append(Candidate(element: element, descriptor: descriptor))
            }
        }

        let children = childElements(of: element, preferVisible: preferVisibleChildren)
        for child in children {
            if visited >= maximumVisited { break }
            collect(
                from: child,
                depth: depth + 1,
                visited: &visited,
                deadline: deadline,
                preferVisibleChildren: preferVisibleChildren,
                sawWebArea: &sawWebArea,
                into: &candidates
            )
        }
    }

    private static func childElements(of element: AXUIElement, preferVisible: Bool) -> [AXUIElement] {
        var ref: CFTypeRef?
        if preferVisible,
           AXUIElementCopyAttributeValue(element, kAXVisibleChildrenAttribute as CFString, &ref) == .success,
           let visible = ref as? [AXUIElement], !visible.isEmpty {
            return visible
        }
        ref = nil
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref) == .success,
           let children = ref as? [AXUIElement] {
            return children
        }
        return []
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
