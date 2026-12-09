import Foundation

/// Pure-Swift, single-process port of the hardened `KeyMapper` state machine.
///
/// Guarantees every invariant verified in `tests/test_property_invariants.py`:
/// 1. Single `NSLock` protects admission (`paused`, `allowedButtons`), lookup,
///    and every gesture/passthrough table together.
/// 2. State transitions are committed BEFORE external side effects execute, so
///    an error never leaves a gesture slot stuck or double-fired.
/// 3. `cancelAllInputs()` clears every pending gesture table and releases held
///    keys WITHOUT firing discrete release actions (e.g. short-press Enter).
/// 4. Partial failures during `passthrough` or `app_switch_mode` roll back
///    every modifier acquired in that call.
/// 5. Monotonic deadlines are checked directly on `buttonDown`/`buttonUp` as
///    well as `poll()`, never relying on `poll()` happening to run first.
final class NativeKeyMapper {
    private static let defaultLongPressThreshold: TimeInterval = 0.35
    private static let defaultDoubleTapTimeout: TimeInterval = 0.35
    private static let defaultAppSwitchTimeout: TimeInterval = 3.0
    private static let modifierSettleMicros: useconds_t = 12_000

    private enum Token: Hashable {
        case button(String)
        case stick(String)

        var label: String {
            switch self {
            case .button(let name): return name
            case .stick(let dir): return dir
            }
        }
    }

    private struct PassthroughState {
        let mods: [String]
        let taps: [String]
        var repeatAt: TimeInterval?
        let label: String
    }

    private struct ShortLongState {
        let mapping: [String: Any]
        let pressTime: TimeInterval
        let label: String
        var longDone: Bool
    }

    private struct DoubleTapState {
        let mapping: [String: Any]
        let pressTime: TimeInterval
        let label: String
    }

    private struct MultiTriggerState {
        let mapping: [String: Any]
        let pressTime: TimeInterval
        var releaseTime: TimeInterval
        let label: String
        var released: Bool
        var longDone: Bool
    }

    private struct AppSwitchPending {
        let pressTime: TimeInterval
        let label: String
    }

    private let side: JoyConProtocol.Side
    private let output: NativeKeyDispatching
    private let clock: () -> TimeInterval
    private let sleepMicros: (useconds_t) -> Void
    private let lock = NSLock()
    private let log: ((String) -> Void)?

    private var buttonMappings: [String: [String: Any]] = [:]
    private var directionMappings: [String: [String: Any]] = [:]
    private var scripts: [String: [String: Any]] = [:]
    private var selectedApps: [String] = ["Code"]

    private var longThreshold: TimeInterval = defaultLongPressThreshold
    private var doubleTapTimeout: TimeInterval = defaultDoubleTapTimeout
    private var appSwitchTimeout: TimeInterval = defaultAppSwitchTimeout
    private var repeatDelay: TimeInterval = 0.375
    private var repeatInterval: TimeInterval = 0.090
    private var stickEnabled = true
    private var paused = false
    private var allowedButtons: Set<String>?
    private var hapticHandler: (() -> Void)?

    private var passthrough: [Token: PassthroughState] = [:]
    private var shortLongPending: [Token: ShortLongState] = [:]
    private var doubleTapPending: [Token: DoubleTapState] = [:]
    private var multiTriggerPending: [Token: MultiTriggerState] = [:]
    private var multiTriggerIgnoreUp: Set<Token> = []
    private var appSwitchPending: [Token: AppSwitchPending] = [:]
    private var screenshotPending: [Token: TimeInterval] = [:]
    private var wsButton: Token?

    private var appSwitchActive = false
    private var appSwitchCmdHeld = false
    private var appSwitchLastInput: TimeInterval = 0

    init(
        side: JoyConProtocol.Side,
        config: [String: Any],
        output: NativeKeyDispatching = InProcessKeyOutput.shared,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleepMicros: @escaping (useconds_t) -> Void = { usleep($0) },
        keyRepeatProvider: () -> (TimeInterval, TimeInterval) = InProcessKeyOutput.systemKeyRepeat,
        log: ((String) -> Void)? = nil
    ) {
        self.side = side
        self.output = output
        self.clock = clock
        self.sleepMicros = sleepMicros
        self.log = log
        let repeatTiming = keyRepeatProvider()
        self.repeatDelay = repeatTiming.0
        self.repeatInterval = repeatTiming.1
        applyConfigLocked(config, refreshRepeat: nil)
    }

    var isPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return paused
    }

    var isOutputHeld: Bool {
        lock.lock(); defer { lock.unlock() }
        return paused || allowedButtons != nil
    }

    var hasNoPendingState: Bool {
        lock.lock(); defer { lock.unlock() }
        return passthrough.isEmpty
            && shortLongPending.isEmpty
            && doubleTapPending.isEmpty
            && multiTriggerPending.isEmpty
            && multiTriggerIgnoreUp.isEmpty
            && appSwitchPending.isEmpty
            && screenshotPending.isEmpty
            && wsButton == nil
            && !appSwitchActive
            && !appSwitchCmdHeld
    }

    func setHaptic(_ handler: (() -> Void)?) {
        lock.lock()
        hapticHandler = handler
        lock.unlock()
    }

    func setPaused(_ value: Bool) {
        lock.lock()
        guard paused != value else { lock.unlock(); return }
        paused = value
        if value {
            releaseAllLocked()
        }
        lock.unlock()
        if value {
            output.releaseAll()
        }
    }

    func setAllowedButtons(_ buttons: [String]?) {
        let next = buttons.map { Set($0) }
        lock.lock()
        guard allowedButtons != next else { lock.unlock(); return }
        allowedButtons = next
        releaseAllLocked()
        lock.unlock()
        output.releaseAll()
    }

    func reload(
        config: [String: Any],
        keyRepeatProvider: (() -> (TimeInterval, TimeInterval))? = InProcessKeyOutput.systemKeyRepeat
    ) {
        lock.lock()
        releaseAllLocked()
        applyConfigLocked(config, refreshRepeat: keyRepeatProvider)
        lock.unlock()
    }

    /// Safe disconnect / error cleanup: clears every pending gesture and releases
    /// held keys without ever firing discrete release actions (e.g. Enter).
    func cancelAllInputs() {
        lock.lock()
        releaseAllLocked()
        lock.unlock()
        output.releaseAll()
    }

    func releaseAll() {
        lock.lock()
        releaseAllLocked()
        lock.unlock()
    }

    func buttonDown(_ name: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !paused, isAllowedLocked(name) else { return }
        guard let mapping = buttonMappings[name] else { return }
        try buttonDownLocked(token: .button(name), name: name, mapping: mapping)
    }

    func buttonUp(_ name: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !paused, isAllowedLocked(name) else { return }
        try buttonUpLocked(token: .button(name), name: name)
    }

    func stickDirection(_ direction: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !paused, allowedButtons == nil else { return }

        if appSwitchActive {
            if direction == "right" || direction == "down-right" || direction == "up-right" {
                try appSwitchStepLocked(reverse: false)
            } else if direction == "left" || direction == "down-left" || direction == "up-left" {
                try appSwitchStepLocked(reverse: true)
            }
            return
        }

        guard stickEnabled else { return }
        releaseStickLocked()
        guard let mapping = directionMappings[direction],
              (mapping["action"] as? String) == "passthrough",
              let keys = mapping["keys"] as? [String] else { return }
        try beginPassthroughLocked(token: .stick(direction), label: direction, keys: keys)
    }

    func stickCentered() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !paused, allowedButtons == nil, stickEnabled else { return }
        releaseStickLocked()
    }

    /// Evaluate timed holds, double-tap expiries, key repeats, and app-switcher timeout.
    func poll() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !paused else { return }
        let now = clock()

        for (token, var state) in passthrough {
            guard let repeatAt = state.repeatAt, now >= repeatAt else { continue }
            state.repeatAt = now + repeatInterval
            passthrough[token] = state
            for key in state.taps {
                try output.tap(key, durationMs: 20)
            }
        }

        for (token, info) in Array(appSwitchPending) {
            if now - info.pressTime >= longThreshold {
                appSwitchPending.removeValue(forKey: token)
                fireHapticLocked()
                try enterAppSwitchLocked(label: info.label)
            }
        }

        if appSwitchActive, now - appSwitchLastInput >= appSwitchTimeout {
            try exitAppSwitchLocked(confirm: true)
        }

        for (token, info) in Array(doubleTapPending) {
            let timeout = number(info.mapping["timeout"]) ?? doubleTapTimeout
            if now - info.pressTime >= timeout {
                doubleTapPending.removeValue(forKey: token)
                if let single = info.mapping["single"] as? [String: Any] {
                    try executeInlineLocked(single, label: info.label)
                }
            }
        }

        for (token, var info) in Array(shortLongPending) {
            let threshold = number(info.mapping["threshold"]) ?? longThreshold
            if !info.longDone, now - info.pressTime >= threshold {
                info.longDone = true
                shortLongPending[token] = info
                if let longSlot = info.mapping["long"] as? [String: Any] {
                    try executeInlineLocked(longSlot, label: info.label)
                }
                fireHapticLocked()
            }
        }

        for (token, var info) in Array(multiTriggerPending) {
            let threshold = number(info.mapping["threshold"]) ?? longThreshold
            if let holdSlot = info.mapping["hold"] as? [String: Any],
               !info.released, !info.longDone,
               now - info.pressTime >= threshold {
                info.longDone = true
                multiTriggerPending[token] = info
                try executeInlineLocked(holdSlot, label: info.label)
                fireHapticLocked()
                continue
            }
            let timeout = number(info.mapping["timeout"]) ?? doubleTapTimeout
            if info.released, now - info.releaseTime >= timeout {
                multiTriggerPending.removeValue(forKey: token)
                if let tapSlot = info.mapping["tap"] as? [String: Any] {
                    try executeInlineLocked(tapSlot, label: info.label)
                }
            }
        }
    }

    /// True if any timer/repeat is currently armed (lets the HID thread choose
    /// tight 8ms polling only when a gesture or repeat is active).
    var hasActiveTimers: Bool {
        lock.lock(); defer { lock.unlock() }
        if !shortLongPending.isEmpty || !doubleTapPending.isEmpty
            || !multiTriggerPending.isEmpty || !appSwitchPending.isEmpty
            || appSwitchActive {
            return true
        }
        return passthrough.values.contains { $0.repeatAt != nil }
    }

    // MARK: - Locked Internals

    private func isAllowedLocked(_ button: String) -> Bool {
        allowedButtons?.contains(button) ?? true
    }

    private func applyConfigLocked(
        _ config: [String: Any],
        refreshRepeat: (() -> (TimeInterval, TimeInterval))?
    ) {
        if let provider = refreshRepeat {
            let timing = provider()
            repeatDelay = timing.0
            repeatInterval = timing.1
        }
        longThreshold = positiveNumber(config["long_press_threshold"]) ?? Self.defaultLongPressThreshold
        doubleTapTimeout = positiveNumber(config["double_tap_timeout"]) ?? Self.defaultDoubleTapTimeout
        appSwitchTimeout = positiveNumber(config["app_switch_mode_timeout"]) ?? Self.defaultAppSwitchTimeout
        stickEnabled = (config["stick_enabled"] as? Bool) ?? true
        scripts = (config["scripts"] as? [String: [String: Any]]) ?? [:]
        if let apps = config["selected_apps"] as? [String], !apps.isEmpty {
            selectedApps = apps
        } else {
            selectedApps = ["Code"]
        }

        buttonMappings.removeAll()
        directionMappings.removeAll()
        if let profiles = config["profiles"] as? [String: Any],
           let profile = profiles[side.profileName] as? [String: Any],
           let mappings = profile["mappings"] as? [String: Any] {
            if let buttons = mappings["buttons"] as? [String: [String: Any]] {
                buttonMappings = buttons
            }
            if let dirs = mappings["stick_directions"] as? [String: [String: Any]] {
                directionMappings = dirs
            }
        }
    }

    private func buttonDownLocked(token: Token, name: String, mapping: [String: Any]) throws {
        let action = (mapping["action"] as? String) ?? "disabled"
        if appSwitchActive, action != "app_switch_mode" {
            if name == "A" {
                try exitAppSwitchLocked(confirm: true)
            } else if name == "SR" || name == "B" || name == "X" {
                try exitAppSwitchLocked(confirm: false)
            }
            return
        }

        let now = clock()
        switch action {
        case "disabled", "window_picker":
            return
        case "passthrough":
            if let keys = mapping["keys"] as? [String] {
                try beginPassthroughLocked(token: token, label: name, keys: keys)
            }
        case "focus_input":
            output.focusInput()
        case "window_switch":
            wsButton = token
        case "app_switch_mode":
            appSwitchPending[token] = AppSwitchPending(pressTime: now, label: name)
        case "double_tap":
            try handleDoubleTapDownLocked(token: token, name: name, mapping: mapping, now: now)
        case "short_long":
            shortLongPending[token] = ShortLongState(mapping: mapping, pressTime: now, label: name, longDone: false)
        case "multi_trigger":
            try handleMultiTriggerDownLocked(token: token, name: name, mapping: mapping, now: now)
        case "screenshot":
            screenshotPending[token] = now
        case "script":
            executeScriptLocked(mapping)
        case "macro":
            executeMacroLocked(mapping)
        case "exec":
            if let cmd = mapping["command"] { output.runLegacyExec(command: cmd) }
        default:
            log?("unsupported action '\(action)' on [\(name)]")
        }
    }

    private func buttonUpLocked(token: Token, name: String) throws {
        if multiTriggerIgnoreUp.remove(token) != nil {
            return
        }
        let now = clock()

        if let info = appSwitchPending.removeValue(forKey: token) {
            if now - info.pressTime < longThreshold {
                try output.sendCombination(["cmd", "tab"], holdMs: 50)
            }
            return
        }

        if let pressTime = screenshotPending.removeValue(forKey: token) {
            output.runScreenshot(paste: (now - pressTime) < longThreshold)
            return
        }

        if let info = shortLongPending.removeValue(forKey: token) {
            if !info.longDone {
                let threshold = number(info.mapping["threshold"]) ?? longThreshold
                if now - info.pressTime >= threshold {
                    if let longSlot = info.mapping["long"] as? [String: Any] {
                        try executeInlineLocked(longSlot, label: name)
                        fireHapticLocked()
                    }
                } else if let shortSlot = info.mapping["short"] as? [String: Any] {
                    try executeInlineLocked(shortSlot, label: name)
                }
            }
            return
        }

        if var info = multiTriggerPending[token] {
            if info.longDone {
                multiTriggerPending.removeValue(forKey: token)
                return
            }
            let threshold = number(info.mapping["threshold"]) ?? longThreshold
            if let holdSlot = info.mapping["hold"] as? [String: Any],
               now - info.pressTime >= threshold {
                multiTriggerPending.removeValue(forKey: token)
                try executeInlineLocked(holdSlot, label: name)
                fireHapticLocked()
                return
            }
            if info.mapping["double"] == nil {
                multiTriggerPending.removeValue(forKey: token)
                if let tapSlot = info.mapping["tap"] as? [String: Any] {
                    try executeInlineLocked(tapSlot, label: name)
                }
                return
            }
            info.released = true
            info.releaseTime = now
            multiTriggerPending[token] = info
            return
        }

        if passthrough[token] != nil {
            try endPassthroughLocked(token: token)
        }

        if wsButton == token {
            wsButton = nil
            output.cycleWindows(appNames: selectedApps)
        }
    }

    private func handleDoubleTapDownLocked(
        token: Token,
        name: String,
        mapping: [String: Any],
        now: TimeInterval
    ) throws {
        if let pending = doubleTapPending.removeValue(forKey: token) {
            let timeout = number(pending.mapping["timeout"]) ?? doubleTapTimeout
            if now - pending.pressTime < timeout {
                if let dbl = mapping["double"] as? [String: Any] {
                    try executeInlineLocked(dbl, label: name)
                }
                return
            }
            if let single = pending.mapping["single"] as? [String: Any] {
                try executeInlineLocked(single, label: pending.label)
            }
        }
        doubleTapPending[token] = DoubleTapState(mapping: mapping, pressTime: now, label: name)
    }

    private func handleMultiTriggerDownLocked(
        token: Token,
        name: String,
        mapping: [String: Any],
        now: TimeInterval
    ) throws {
        if let pending = multiTriggerPending.removeValue(forKey: token),
           pending.released,
           let dbl = mapping["double"] as? [String: Any] {
            let timeout = number(pending.mapping["timeout"]) ?? doubleTapTimeout
            if now - pending.releaseTime < timeout {
                multiTriggerIgnoreUp.insert(token)
                try executeInlineLocked(dbl, label: name)
                return
            }
            if let tap = pending.mapping["tap"] as? [String: Any] {
                try executeInlineLocked(tap, label: pending.label)
            }
        }
        multiTriggerPending[token] = MultiTriggerState(
            mapping: mapping,
            pressTime: now,
            releaseTime: 0,
            label: name,
            released: false,
            longDone: false
        )
    }

    private func beginPassthroughLocked(token: Token, label: String, keys: [String]) throws {
        guard !keys.isEmpty else { return }
        if passthrough[token] != nil {
            try? endPassthroughLocked(token: token)
        }
        let mods = keys.filter { InProcessKeyOutput.isModifier($0) }
        let taps = keys.filter { !InProcessKeyOutput.isModifier($0) }
        var pressedMods: [String] = []
        do {
            for mod in mods {
                try output.press(mod)
                pressedMods.append(mod)
            }
            if !mods.isEmpty && !taps.isEmpty {
                sleepMicros(Self.modifierSettleMicros)
            }
            for tapKey in taps {
                try output.tap(tapKey, durationMs: 20)
            }
        } catch {
            for mod in pressedMods.reversed() {
                try? output.release(mod)
            }
            throw error
        }
        passthrough[token] = PassthroughState(
            mods: pressedMods,
            taps: taps,
            repeatAt: taps.isEmpty ? nil : clock() + repeatDelay,
            label: label
        )
    }

    private func endPassthroughLocked(token: Token) throws {
        guard let state = passthrough.removeValue(forKey: token) else { return }
        var firstError: Error?
        for mod in state.mods.reversed() {
            do {
                try output.release(mod)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    private func releaseStickLocked() {
        for token in Array(passthrough.keys) {
            if case .stick = token {
                try? endPassthroughLocked(token: token)
            }
        }
    }

    private func releaseAllLocked() {
        wsButton = nil
        appSwitchPending.removeAll()
        screenshotPending.removeAll()
        shortLongPending.removeAll()
        doubleTapPending.removeAll()
        multiTriggerPending.removeAll()
        multiTriggerIgnoreUp.removeAll()
        try? exitAppSwitchLocked(confirm: false)
        appSwitchActive = false
        appSwitchCmdHeld = false
        appSwitchLastInput = 0
        for token in Array(passthrough.keys) {
            try? endPassthroughLocked(token: token)
        }
    }

    private func executeInlineLocked(_ slot: [String: Any], label: String) throws {
        if let keys = slot["keys"] as? [String], !keys.isEmpty {
            try output.sendCombination(keys, holdMs: 50)
            return
        }
        let action = (slot["action"] as? String) ?? "disabled"
        switch action {
        case "focus_input":
            output.focusInput()
        case "window_switch":
            output.cycleWindows(appNames: selectedApps)
        case "app_switch_mode":
            try output.sendCombination(["cmd", "tab"], holdMs: 50)
        case "screenshot":
            let paste = (slot["paste"] as? Bool) ?? true
            output.runScreenshot(paste: paste)
        case "script":
            executeScriptLocked(slot)
        case "exec":
            if let cmd = slot["command"] { output.runLegacyExec(command: cmd) }
        case "macro":
            executeMacroLocked(slot)
        default:
            return
        }
    }

    private func executeScriptLocked(_ mapping: [String: Any]) {
        guard let scriptID = mapping["script_id"] as? String, !scriptID.isEmpty,
              let def = scripts[scriptID],
              let rawKind = def["kind"] as? String,
              let kind = CustomScriptKind(rawValue: rawKind),
              let content = def["content"] as? String,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let timeoutSec = positiveNumber(def["timeout_seconds"]) ?? 5.0
        output.runScript(
            scriptID: scriptID,
            kind: kind,
            content: content,
            timeoutMs: max(500, min(60_000, Int((timeoutSec * 1000.0).rounded())))
        )
    }

    private func executeMacroLocked(_ mapping: [String: Any]) {
        if let requiredWindow = mapping["if_window"] as? String, !requiredWindow.isEmpty {
            guard output.frontmostProcessName() == requiredWindow.lowercased() else { return }
        }
        guard let steps = mapping["steps"] as? [[String: Any]] else { return }
        let out = self.output
        DispatchQueue.global(qos: .userInitiated).async {
            for step in steps {
                switch step["type"] as? String {
                case "combination":
                    if let keys = step["keys"] as? [String] { try? out.sendCombination(keys, holdMs: 50) }
                case "tap":
                    if let key = step["key"] as? String { try? out.tap(key, durationMs: 20) }
                case "hold":
                    if let key = step["key"] as? String { try? out.press(key) }
                case "release":
                    if let key = step["key"] as? String { try? out.release(key) }
                case "type":
                    if let text = step["text"] as? String { try? out.typeText(text) }
                case "delay":
                    let ms = max(0, min(10_000, (step["ms"] as? Int) ?? 100))
                    usleep(useconds_t(ms * 1000))
                default:
                    continue
                }
            }
        }
    }

    private func enterAppSwitchLocked(label: String) throws {
        guard !appSwitchActive else { return }
        try output.press("cmd")
        appSwitchCmdHeld = true
        do {
            sleepMicros(20_000)
            try output.tap("tab", durationMs: 20)
        } catch {
            appSwitchCmdHeld = false
            try? output.release("cmd")
            throw error
        }
        appSwitchActive = true
        appSwitchLastInput = clock()
        log?("app_switch_mode entered [\(label)] → cmd held")
    }

    private func exitAppSwitchLocked(confirm: Bool) throws {
        guard appSwitchActive || appSwitchCmdHeld else { return }
        let wasHeld = appSwitchCmdHeld
        appSwitchActive = false
        appSwitchCmdHeld = false
        appSwitchLastInput = 0
        var firstError: Error?
        if !confirm && wasHeld {
            do {
                try output.tap("escape", durationMs: 20)
                sleepMicros(20_000)
            } catch {
                firstError = error
            }
        }
        if wasHeld {
            do {
                try output.release("cmd")
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        log?("app_switch_mode exited (confirm=\(confirm))")
        if let firstError { throw firstError }
    }

    private func appSwitchStepLocked(reverse: Bool) throws {
        if !appSwitchCmdHeld {
            try output.press("cmd")
            appSwitchCmdHeld = true
        }
        appSwitchLastInput = clock()
        if reverse {
            try output.press("shift")
            do {
                try output.tap("tab", durationMs: 20)
            } catch {
                try? output.release("shift")
                throw error
            }
            try? output.release("shift")
        } else {
            try output.tap("tab", durationMs: 20)
        }
    }

    private func fireHapticLocked() {
        hapticHandler?()
    }

    private func number(_ raw: Any?) -> TimeInterval? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let val = num.doubleValue
        return val.isFinite ? val : nil
    }

    private func positiveNumber(_ raw: Any?) -> TimeInterval? {
        guard let val = number(raw), val > 0 else { return nil }
        return val
    }
}
