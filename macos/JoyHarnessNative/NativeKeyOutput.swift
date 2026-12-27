import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Abstraction over keyboard synthesis & built-in desktop actions used by
/// `NativeKeyMapper`. Runs strictly in-process in production (zero Unix socket,
/// zero JSON serialization, zero SIGPIPE) and swaps cleanly for deterministic
/// mocks in unit & property tests.
protocol NativeKeyDispatching: AnyObject {
    func press(_ key: String) throws
    func release(_ key: String) throws
    func tap(_ key: String, durationMs: Int) throws
    func sendCombination(_ keys: [String], holdMs: Int) throws
    func typeText(_ text: String) throws
    func releaseAll()
    func focusInput()
    func runScript(scriptID: String, kind: CustomScriptKind, content: String, timeoutMs: Int)
    func runLegacyExec(command: Any)
    func runScreenshot(paste: Bool)
    func cycleWindows(appNames: [String])
    func frontmostProcessName() -> String
}

/// Thread-safe, reference-counted, direct in-process key synthesis & action
/// dispatcher. Eliminates the entire Python subprocess + Unix socket IPC hop.
final class InProcessKeyOutput: NativeKeyDispatching {
    static let shared = InProcessKeyOutput()

    private let emitter: KeyboardEventEmitting
    private let synchronous: Bool
    /// Serial `.userInteractive` queue for ordered CoreGraphics key events.
    /// `async` enqueue means the HID callback returns in sub-microsecond time
    /// without stalling on chord `usleep` settle intervals.
    private let keyQueue = DispatchQueue(label: "com.yongboxia.joyharness.native-key-output", qos: .userInteractive)
    /// Concurrent queue for slow desktop actions (`focus_input`, `screenshot`,
    /// `window_switch`, custom scripts) so they never block keystrokes.
    private let actionQueue = DispatchQueue(
        label: "com.yongboxia.joyharness.native-actions",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let lock = NSLock()
    private var heldCounts: [String: Int] = [:]
    private var screenshotActive = false
    private var windowCyclerIndex = -1
    private var lastWindowCyclerApps: [String] = []
    private let log: ((String) -> Void)?

    private static let modifierSet: Set<String> = [
        "cmd", "cmd_l", "cmd_r", "command", "windows", "win", "super",
        "ctrl", "ctrl_l", "ctrl_r", "control",
        "alt", "alt_l", "alt_r", "option",
        "shift", "shift_l", "shift_r",
        "fn", "function", "caps_lock"
    ]

    init(
        emitter: KeyboardEventEmitting = CoreGraphicsKeyboardEmitter(),
        synchronous: Bool = false,
        log: ((String) -> Void)? = nil
    ) {
        self.emitter = emitter
        self.synchronous = synchronous
        self.log = log
    }

    static func isModifier(_ rawKey: String) -> Bool {
        modifierSet.contains(rawKey.lowercased().trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Read macOS system key repeat settings directly via CFPreferences
    /// (zero `defaults` subprocess spawns).
    static func systemKeyRepeat() -> (delay: TimeInterval, interval: TimeInterval) {
        let unit: TimeInterval = 0.015
        let initialUnits = readPreferenceUnits("InitialKeyRepeat", fallback: 25)
        let repeatUnits = readPreferenceUnits("KeyRepeat", fallback: 6)
        return (TimeInterval(initialUnits) * unit, TimeInterval(repeatUnits) * unit)
    }

    private static func readPreferenceUnits(_ key: String, fallback: Int) -> Int {
        guard let raw = CFPreferencesCopyAppValue(key as CFString, kCFPreferencesAnyApplication) else {
            return fallback
        }
        if let num = raw as? NSNumber {
            let value = num.doubleValue
            if value.isFinite, value > 0 { return Int(value) }
        }
        return fallback
    }

    func press(_ rawKey: String) throws {
        let key = KeyboardKeyCatalog.normalize(rawKey)
        guard !key.isEmpty else { return }
        if synchronous {
            try pressOnKeyQueue(key)
        } else {
            keyQueue.async { [weak self] in
                try? self?.pressOnKeyQueue(key)
            }
        }
    }

    func release(_ rawKey: String) throws {
        let key = KeyboardKeyCatalog.normalize(rawKey)
        guard !key.isEmpty else { return }
        if synchronous {
            try releaseOnKeyQueue(key)
        } else {
            keyQueue.async { [weak self] in
                try? self?.releaseOnKeyQueue(key)
            }
        }
    }

    func tap(_ rawKey: String, durationMs: Int = 20) throws {
        let key = KeyboardKeyCatalog.normalize(rawKey)
        let clampedMs = max(1, min(10_000, durationMs))
        if synchronous {
            try tapOnKeyQueue(key, durationUs: useconds_t(clampedMs * 1000))
        } else {
            keyQueue.async { [weak self] in
                try? self?.tapOnKeyQueue(key, durationUs: useconds_t(clampedMs * 1000))
            }
        }
    }

    func sendCombination(_ rawKeys: [String], holdMs: Int = 50) throws {
        let keys = rawKeys.map { KeyboardKeyCatalog.normalize($0) }.filter { !$0.isEmpty }
        guard !keys.isEmpty else { return }
        let clampedMs = max(1, min(10_000, holdMs))
        if synchronous {
            try comboOnKeyQueue(keys, holdUs: useconds_t(clampedMs * 1000))
        } else {
            keyQueue.async { [weak self] in
                try? self?.comboOnKeyQueue(keys, holdUs: useconds_t(clampedMs * 1000))
            }
        }
    }

    func typeText(_ text: String) throws {
        guard !text.isEmpty else { return }
        if synchronous {
            try emitter.typeText(text)
        } else {
            keyQueue.async { [weak self] in
                try? self?.emitter.typeText(text)
            }
        }
    }

    func releaseAll() {
        if synchronous {
            releaseAllOnKeyQueue()
        } else {
            keyQueue.async { [weak self] in
                self?.releaseAllOnKeyQueue()
            }
        }
    }

    func drainSync() {
        guard !synchronous else { return }
        keyQueue.sync {}
    }

    /// Snapshot of currently ref-counted held keys (used by tests & diagnostics).
    func heldKeySnapshot() -> [String: Int] {
        lock.lock()
        let copy = heldCounts
        lock.unlock()
        return copy
    }

    func focusInput() {
        actionQueue.async { [weak self] in
            do {
                let detail = try InputFocus.focusFrontmostInput()
                self?.log?("focus input → \(detail)")
            } catch {
                self?.log?("focus input did nothing: \(error.localizedDescription)")
            }
        }
    }

    func runScript(scriptID: String, kind: CustomScriptKind, content: String, timeoutMs: Int) {
        let clamped = max(500, min(60_000, timeoutMs))
        let status = ScriptRunner.shared.trigger(
            scriptID: scriptID,
            kind: kind,
            content: content,
            timeoutMs: clamped
        )
        log?("run script [\(scriptID)] → \(status)")
    }

    func runLegacyExec(command: Any) {
        if let str = command as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = ScriptRunner.shared.trigger(
                scriptID: "exec-\(UUID().uuidString.prefix(8))",
                kind: .shell,
                content: str,
                timeoutMs: 30_000
            )
        } else if let list = command as? [String], let exe = list.first, !exe.isEmpty {
            actionQueue.async {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: exe)
                task.arguments = Array(list.dropFirst())
                try? task.run()
                task.waitUntilExit()
            }
        }
    }

    func runScreenshot(paste: Bool) {
        lock.lock()
        if screenshotActive {
            lock.unlock()
            log?("screenshot already active; duplicate trigger ignored")
            return
        }
        screenshotActive = true
        lock.unlock()

        let frontApp = paste ? NSWorkspace.shared.frontmostApplication : nil
        let targetPID = frontApp?.processIdentifier

        actionQueue.async { [weak self] in
            defer {
                self?.lock.lock()
                self?.screenshotActive = false
                self?.lock.unlock()
            }
            let result = ScriptRunner.shared.runAndWait(
                scriptID: "__builtin_screencapture",
                kind: .shell,
                content: "/usr/sbin/screencapture -cx",
                timeoutMs: 10_000
            )
            guard result.ok else {
                self?.log?("fullscreen screenshot cancelled or failed (exit=\(result.exitCode))")
                return
            }
            self?.log?("fullscreen screenshot captured to clipboard (paste=\(paste))")
            guard paste, let frontApp, let targetPID else { return }
            frontApp.activate(options: [.activateIgnoringOtherApps])
            usleep(200_000)
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID else {
                self?.log?("screenshot kept on clipboard: frontmost app changed")
                return
            }
            try? self?.sendCombination(["cmd", "v"], holdMs: 50)
        }
    }

    /// Native CoreGraphics + AX window cycler (zero PyObjC, zero osascript).
    func cycleWindows(appNames: [String]) {
        let targets = appNames.isEmpty ? ["Code"] : appNames
        actionQueue.async { [weak self] in
            guard let self else { return }
            let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
            guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
                return
            }
            struct WinEntry { let pid: pid_t; let owner: String; let title: String }
            var found: [WinEntry] = []
            let targetSet = Set(targets)
            for item in list {
                let layer = (item[kCGWindowLayer as String] as? Int) ?? 1
                guard layer == 0,
                      let owner = item[kCGWindowOwnerName as String] as? String, !owner.isEmpty,
                      let pidNum = item[kCGWindowOwnerPID as String] as? Int32, pidNum > 0,
                      targetSet.contains(owner) else { continue }
                let rawTitle = (item[kCGWindowName as String] as? String) ?? ""
                found.append(WinEntry(pid: pidNum, owner: owner, title: rawTitle.isEmpty ? owner : rawTitle))
            }
            found.sort { ($0.owner, $0.title) < ($1.owner, $1.title) }
            guard !found.isEmpty else { return }

            self.lock.lock()
            if self.lastWindowCyclerApps != targets {
                self.lastWindowCyclerApps = targets
                self.windowCyclerIndex = -1
            }
            self.windowCyclerIndex = (self.windowCyclerIndex + 1) % found.count
            let target = found[self.windowCyclerIndex]
            self.lock.unlock()

            if let app = NSRunningApplication(processIdentifier: target.pid) {
                app.activate(options: [.activateIgnoringOtherApps])
            }
            let axApp = AXUIElementCreateApplication(target.pid)
            AXUIElementSetMessagingTimeout(axApp, 0.25)
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &ref) == .success,
               let windows = ref as? [AXUIElement] {
                for win in windows {
                    var titleRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success,
                       let title = titleRef as? String, title == target.title {
                        AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
                        AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                        break
                    }
                }
            }
            self.log?("window_switch → \(target.owner)")
        }
    }

    func frontmostProcessName() -> String {
        (NSWorkspace.shared.frontmostApplication?.localizedName ?? "").lowercased()
    }

    // MARK: - Key Queue Internals

    private func activeModifierFlagsLocked(including extraKey: String? = nil, excluding excludedKey: String? = nil) -> CGEventFlags {
        var flags = CGEventFlags()
        for (heldKey, count) in heldCounts where count > 0 {
            if let excludedKey, heldKey == excludedKey { continue }
            if let flag = KeyboardKeyCatalog.modifierFlag(for: heldKey) {
                flags.insert(flag)
            }
        }
        if let extraKey, let flag = KeyboardKeyCatalog.modifierFlag(for: extraKey) {
            flags.insert(flag)
        }
        return flags
    }

    private func pressOnKeyQueue(_ key: String) throws {
        lock.lock()
        let current = heldCounts[key] ?? 0
        if current > 0 {
            heldCounts[key] = current + 1
            lock.unlock()
            return
        }
        let flags = activeModifierFlagsLocked(including: key)
        lock.unlock()

        try emitter.setKey(key, down: true, adding: flags)
        lock.lock()
        heldCounts[key] = (heldCounts[key] ?? 0) + 1
        lock.unlock()
    }

    private func releaseOnKeyQueue(_ key: String) throws {
        lock.lock()
        let current = heldCounts[key] ?? 0
        if current <= 0 {
            lock.unlock()
            return
        }
        if current > 1 {
            heldCounts[key] = current - 1
            lock.unlock()
            return
        }
        let flags = activeModifierFlagsLocked(excluding: key)
        lock.unlock()

        try emitter.setKey(key, down: false, adding: flags)
        lock.lock()
        if let updated = heldCounts[key] {
            if updated <= 1 { heldCounts.removeValue(forKey: key) }
            else { heldCounts[key] = updated - 1 }
        }
        lock.unlock()
    }

    private func tapOnKeyQueue(_ key: String, durationUs: useconds_t) throws {
        lock.lock()
        let wasHeld = (heldCounts[key] ?? 0) > 0
        let heldFlags = activeModifierFlagsLocked()
        lock.unlock()
        do {
            if wasHeld { try emitter.setKey(key, down: false, adding: heldFlags) }
            try emitter.setKey(key, down: true, adding: heldFlags)
            if durationUs > 0 { usleep(durationUs) }
            try emitter.setKey(key, down: false, adding: heldFlags)
            if wasHeld { try emitter.setKey(key, down: true, adding: heldFlags) }
        } catch {
            try? emitter.setKey(key, down: false, adding: heldFlags)
            if wasHeld { try? emitter.setKey(key, down: true, adding: heldFlags) }
            throw error
        }
    }

    private func comboOnKeyQueue(_ keys: [String], holdUs: useconds_t) throws {
        lock.lock()
        var seen = Set<String>()
        let heldInCombo = keys.filter { (heldCounts[$0] ?? 0) > 0 && seen.insert($0).inserted }
        lock.unlock()

        let comboFlags = keys.reduce(into: CGEventFlags()) { acc, key in
            if let flag = KeyboardKeyCatalog.modifierFlag(for: key) { acc.insert(flag) }
        }
        var pressed: [String] = []
        do {
            for key in heldInCombo { try emitter.setKey(key, down: false) }
            for key in keys {
                try emitter.setKey(key, down: true, adding: comboFlags)
                pressed.append(key)
                usleep(10_000)
            }
            if holdUs > 0 { usleep(holdUs) }
            for key in pressed.reversed() {
                let flags: CGEventFlags = KeyboardKeyCatalog.modifierFlag(for: key) == nil ? comboFlags : []
                try emitter.setKey(key, down: false, adding: flags)
            }
            pressed.removeAll()
            for key in heldInCombo { try emitter.setKey(key, down: true) }
        } catch {
            for key in pressed.reversed() { try? emitter.setKey(key, down: false) }
            for key in heldInCombo { try? emitter.setKey(key, down: true) }
            throw error
        }
    }

    private func releaseAllOnKeyQueue() {
        lock.lock()
        let keys = heldCounts.keys.sorted()
        lock.unlock()
        for key in keys {
            do {
                try emitter.setKey(key, down: false)
                lock.lock()
                heldCounts.removeValue(forKey: key)
                lock.unlock()
            } catch {
                log?("failed releasing held key \(key): \(error.localizedDescription)")
            }
        }
    }
}
