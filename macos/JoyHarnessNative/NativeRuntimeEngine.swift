import Darwin
import Foundation

/// Live snapshot pushed directly in-process from `NativeRuntimeEngine` to
/// `AppState` — eliminating 0.5s `status.json` SSD rewrites and 1s/80ms disk polling.
struct NativeRuntimeSnapshot: Equatable, Sendable {
    let running: Bool
    let paused: Bool
    let outputHeld: Bool
    let connectionMode: String
    let left: ControllerStatus
    let right: ControllerStatus
    let inputEvents: [RuntimeInputEvent]
}

/// Millisecond-timestamped rolling file logger (auto-rotates at 8 MiB even
/// during multi-week uninterrupted uptime).
final class RuntimeLogWriter {
    private let logURL: URL
    private let lock = NSLock()
    private var handle: FileHandle?
    private var writtenBytes: UInt64 = 0
    private static let maxBytes: UInt64 = 8 * 1024 * 1024
    private static let formatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return df
    }()

    init(logURL: URL) {
        self.logURL = logURL
    }

    func log(_ message: String, level: String = "INFO") {
        let line = "\(Self.formatter.string(from: Date())) [pid \(getpid())] [\(level)] native-runtime: \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        openIfNeededLocked()
        if writtenBytes + UInt64(data.count) > Self.maxBytes {
            rotateLocked()
        }
        if let handle {
            try? handle.write(contentsOf: data)
            writtenBytes += UInt64(data.count)
        }
    }

    func close() {
        lock.lock()
        try? handle?.close()
        handle = nil
        lock.unlock()
    }

    private func openIfNeededLocked() {
        guard handle == nil else { return }
        let manager = FileManager.default
        try? manager.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !manager.fileExists(atPath: logURL.path) {
            manager.createFile(atPath: logURL.path, contents: nil)
        }
        if let fh = try? FileHandle(forWritingTo: logURL) {
            writtenBytes = (try? fh.seekToEnd()) ?? 0
            handle = fh
        }
    }

    private func rotateLocked() {
        try? handle?.close()
        handle = nil
        let previousURL = logURL.deletingLastPathComponent().appendingPathComponent("runtime.previous.log")
        try? FileManager.default.removeItem(at: previousURL)
        try? FileManager.default.moveItem(at: logURL, to: previousURL)
        writtenBytes = 0
        openIfNeededLocked()
    }
}

/// Strict native config validator matching `src/config_loader.py` rules.
enum NativeConfigValidator {
    static let requiredButtonsRight: Set<String> = [
        "A", "B", "X", "Y", "R", "ZR", "Plus", "RStick", "Home", "SL", "SR"
    ]
    static let requiredButtonsLeft: Set<String> = [
        "A", "B", "X", "Y", "L", "ZL", "Minus", "LStick", "Capture", "SL", "SR"
    ]
    static let requiredStickDirections: Set<String> = ["up", "down", "left", "right"]
    static let validStickDirections: Set<String> = [
        "up", "down", "left", "right", "up-left", "up-right", "down-left", "down-right"
    ]
    static let builtInActions: Set<String> = [
        "window_switch", "app_switch_mode", "focus_input", "screenshot", "window_picker"
    ]
    static let gestureSlots: [String: [String]] = [
        "short_long": ["short", "long"],
        "double_tap": ["single", "double"],
        "multi_trigger": ["tap", "double", "hold"]
    ]

    static func validate(_ root: Any) -> [String] {
        guard let config = root as? [String: Any] else {
            return ["Config root must be a JSON object"]
        }
        var errors: [String] = []
        func finiteNum(_ val: Any?) -> Double? {
            guard let num = val as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
            let d = num.doubleValue
            return d.isFinite ? d : nil
        }

        if let raw = config["deadzone"] {
            guard let v = finiteNum(raw), v >= 0.0, v < 1.0 else {
                errors.append("deadzone must be between 0.0 and 0.99")
                return errors
            }
        }
        if let raw = config["stick_mode"] {
            guard let s = raw as? String, s == "4dir" || s == "8dir" else {
                errors.append("stick_mode must be '4dir' or '8dir'")
                return errors
            }
        }
        if let raw = config["idle_sleep_minutes"] {
            guard let v = finiteNum(raw), v >= 0.0, v <= 1440.0 else {
                errors.append("idle_sleep_minutes must be between 0 and 1440")
                return errors
            }
        }
        for flag in ["idle_sleep_imu_enabled", "idle_sleep_buzz_enabled", "stick_enabled", "keep_alive_enabled"] {
            if let raw = config[flag], !(raw is Bool) {
                errors.append("\(flag) must be a boolean")
            }
        }
        for (field, maxVal) in [
            ("poll_interval", 1.0),
            ("double_tap_timeout", 10.0),
            ("long_press_threshold", 10.0),
            ("app_switch_mode_timeout", 60.0)
        ] {
            if let raw = config[field] {
                guard let v = finiteNum(raw), v > 0.0, v <= maxVal else {
                    errors.append("\(field) must be in (0, \(maxVal)]")
                    return errors
                }
            }
        }

        var validScriptIDs = Set<String>()
        if let rawScripts = config["scripts"] {
            guard let dict = rawScripts as? [String: Any] else {
                errors.append("scripts must be a JSON object")
                return errors
            }
            for (id, value) in dict {
                let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedID.isEmpty, let entry = value as? [String: Any] else {
                    errors.append("invalid script entry '\(id)'")
                    continue
                }
                guard let name = entry["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let kind = entry["kind"] as? String, CustomScriptKind(rawValue: kind) != nil,
                      let content = entry["content"] as? String, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    errors.append("scripts.\(id) missing name/kind/content")
                    continue
                }
                if let rawTimeout = entry["timeout_seconds"] {
                    guard let t = finiteNum(rawTimeout), t > 0, t <= 60 else {
                        errors.append("scripts.\(id).timeout_seconds must be in (0, 60]")
                        continue
                    }
                }
                validScriptIDs.insert(id)
            }
        }

        guard let profiles = config["profiles"] as? [String: Any] else {
            errors.append("Config must define a 'profiles' object")
            return errors
        }

        for (mode, expectedBtns) in [("single_right", requiredButtonsRight), ("single_left", requiredButtonsLeft)] {
            guard let profile = profiles[mode] as? [String: Any],
                  let mappings = profile["mappings"] as? [String: Any],
                  let buttons = mappings["buttons"] as? [String: Any],
                  let sticks = mappings["stick_directions"] as? [String: Any] else {
                errors.append("[\(mode)] invalid or missing mappings")
                continue
            }
            for missing in expectedBtns.subtracting(buttons.keys).sorted() {
                errors.append("[\(mode)] missing button '\(missing)'")
            }
            for (btn, rawMapping) in buttons {
                guard expectedBtns.contains(btn) else {
                    errors.append("[\(mode)] unknown button '\(btn)'")
                    continue
                }
                errors.append(contentsOf: validateMapping("[\(mode)] \(btn)", rawMapping, scriptIDs: validScriptIDs))
            }
            for missing in requiredStickDirections.subtracting(sticks.keys).sorted() {
                errors.append("[\(mode)] missing stick direction '\(missing)'")
            }
            for (dir, rawMapping) in sticks {
                guard validStickDirections.contains(dir) else {
                    errors.append("[\(mode)] unknown stick direction '\(dir)'")
                    continue
                }
                errors.append(contentsOf: validateMapping("[\(mode)] \(dir)", rawMapping, scriptIDs: validScriptIDs))
            }
        }
        return errors
    }

    private static func validateMapping(_ label: String, _ raw: Any, scriptIDs: Set<String>) -> [String] {
        guard let map = raw as? [String: Any] else { return ["\(label) must be an object"] }
        if map["repeat"] != nil { return ["\(label) cannot set 'repeat'"] }
        guard let action = map["action"] as? String else { return ["\(label) missing action"] }
        if action == "passthrough" { return validateKeys(label, map["keys"]) }
        if action == "script" { return validateScriptRef(label, map, scriptIDs: scriptIDs) }
        if builtInActions.contains(action) || action == "disabled" { return [] }
        if let slots = gestureSlots[action] {
            var errs: [String] = []
            if let rawT = map["threshold"] {
                guard let n = rawT as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite, n.doubleValue > 0, n.doubleValue <= 10 else {
                    errs.append("\(label) invalid threshold")
                    return errs
                }
            }
            if let rawTo = map["timeout"] {
                guard let n = rawTo as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite, n.doubleValue > 0, n.doubleValue <= 10 else {
                    errs.append("\(label) invalid timeout")
                    return errs
                }
            }
            let present = slots.compactMap { slot -> (String, Any)? in
                guard let v = map[slot] else { return nil }
                return (slot, v)
            }
            if present.isEmpty { errs.append("\(label) requires at least one gesture slot") }
            for (slot, val) in present {
                errs.append(contentsOf: validateSlot("\(label).\(slot)", val, scriptIDs: scriptIDs))
            }
            return errs
        }
        return ["\(label) invalid action '\(action)'"]
    }

    private static func validateSlot(_ label: String, _ raw: Any, scriptIDs: Set<String>) -> [String] {
        guard let map = raw as? [String: Any] else { return ["\(label) must be an object"] }
        if map["repeat"] != nil { return ["\(label) cannot set 'repeat'"] }
        if let keys = map["keys"] { return validateKeys(label, keys) }
        if let action = map["action"] as? String {
            if action == "script" { return validateScriptRef(label, map, scriptIDs: scriptIDs) }
            if builtInActions.contains(action) || action == "disabled" { return [] }
        }
        return ["\(label) must define keys, script, or built-in action"]
    }

    private static func validateKeys(_ label: String, _ raw: Any?) -> [String] {
        guard let keys = raw as? [String], !keys.isEmpty else { return ["\(label) needs non-empty keys"] }
        for key in keys {
            if KeyboardKeyCatalog.keyCode(for: key) == nil {
                return ["\(label) unsupported key '\(key)'"]
            }
        }
        return []
    }

    private static func validateScriptRef(_ label: String, _ map: [String: Any], scriptIDs: Set<String>) -> [String] {
        guard let id = map["script_id"] as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ["\(label) script requires script_id"]
        }
        if !scriptIDs.contains(id) {
            return ["\(label) unknown script_id '\(id)'"]
        }
        return []
    }
}

/// Single-process native Swift runtime engine (`v0.3.0` Plan B).
///
/// Replaces the 24 MiB PyInstaller Python subprocess, `input.sock` Unix socket
/// IPC, `command.json` polling, and `status.json` continuous disk rewrites with
/// direct in-process `IOKit` HID callbacks → `NativeKeyMapper` → `CoreGraphics`.
final class NativeRuntimeEngine {
    enum EngineError: LocalizedError {
        case invalidConfig(String)
        case missingDefaultConfig

        var errorDescription: String? {
            switch self {
            case .invalidConfig(let msg): return msg
            case .missingDefaultConfig:
                return String(localized: "找不到默认的按键配置，可能是没装全。重新安装一次。")
            }
        }
    }

    private let runtimeURL: URL
    private let ipcURL: URL
    private let configURL: URL
    private let defaultConfigURL: URL?
    private let pauseFileURL: URL
    private let logger: RuntimeLogWriter
    private let keyOutput: InProcessKeyOutput

    private let stateLock = NSLock()
    private var running = false
    private var leftStatus = ControllerStatus()
    private var rightStatus = ControllerStatus()
    private var inputSequence = 0
    private var inputEvents: [RuntimeInputEvent] = []
    private var onSnapshot: ((NativeRuntimeSnapshot) -> Void)?

    private var leftMapper: NativeKeyMapper?
    private var rightMapper: NativeKeyMapper?
    private var hidManager: NativeJoyConHIDManager?

    init(
        runtimeURL: URL,
        ipcURL: URL,
        defaultConfigURL: URL? = nil,
        onSnapshot: ((NativeRuntimeSnapshot) -> Void)? = nil
    ) {
        self.runtimeURL = runtimeURL
        self.ipcURL = ipcURL
        self.configURL = runtimeURL.appendingPathComponent("config/user.json")
        self.defaultConfigURL = defaultConfigURL
        self.pauseFileURL = ipcURL.appendingPathComponent("paused")
        self.onSnapshot = onSnapshot
        let writer = RuntimeLogWriter(logURL: runtimeURL.appendingPathComponent("Logs/runtime.log"))
        self.logger = writer
        self.keyOutput = InProcessKeyOutput(log: { writer.log($0) })
    }

    func setSnapshotHandler(_ handler: @escaping (NativeRuntimeSnapshot) -> Void) {
        stateLock.lock()
        onSnapshot = handler
        stateLock.unlock()
        emitSnapshot()
    }

    func start() throws {
        stateLock.lock()
        if running { stateLock.unlock(); return }
        stateLock.unlock()

        try prepareDataDirectory()
        // When upgrading from v0.2.x, terminate any leftover Python JoyHarnessRuntime
        // sharing this config path so it doesn't compete for the Joy-Con.
        Self.terminateLegacyPythonRuntimes(configPath: configURL.path)

        let config = try loadAndValidateConfig()
        let left = NativeKeyMapper(side: .left, config: config, output: keyOutput, log: { [logger] in logger.log($0) })
        let right = NativeKeyMapper(side: .right, config: config, output: keyOutput, log: { [logger] in logger.log($0) })

        // Restore persisted pause state BEFORE opening IOKit HID callbacks.
        if FileManager.default.fileExists(atPath: pauseFileURL.path) {
            left.setPaused(true)
            right.setPaused(true)
        }

        let hid = NativeJoyConHIDManager(
            leftMapper: left,
            rightMapper: right,
            settings: NativeHIDSettings.from(config: config),
            onInput: { [weak self] button, phase in
                self?.recordInputEvent(button: button, phase: phase)
            },
            onStatusChange: { [weak self] side, status in
                self?.handleStatusChange(side: side, status: status)
            },
            log: { [logger] in logger.log($0) }
        )

        stateLock.lock()
        leftMapper = left
        rightMapper = right
        hidManager = hid
        leftStatus = ControllerStatus()
        rightStatus = ControllerStatus()
        running = true
        stateLock.unlock()

        logger.log("Native Swift runtime starting: pid=\(getpid()) mode=in-process-IOKit")
        hid.start()
        emitSnapshot()
    }

    func stop() {
        stateLock.lock()
        guard running else { stateLock.unlock(); return }
        running = false
        let hid = hidManager
        let left = leftMapper
        let right = rightMapper
        hidManager = nil
        leftMapper = nil
        rightMapper = nil
        leftStatus = ControllerStatus()
        rightStatus = ControllerStatus()
        stateLock.unlock()

        hid?.stop()
        left?.cancelAllInputs()
        right?.cancelAllInputs()
        keyOutput.releaseAll()
        keyOutput.drainSync()
        logger.log("Native Swift runtime stopped cleanly. All keys released.")
        emitSnapshot()
        logger.close()
    }

    func restart() throws {
        stop()
        try start()
    }

    /// Instant in-process config reload (< 0.5ms; no file command polling).
    func reloadConfig() throws {
        let config = try loadAndValidateConfig()
        stateLock.lock()
        let left = leftMapper
        let right = rightMapper
        let hid = hidManager
        stateLock.unlock()
        left?.reload(config: config)
        right?.reload(config: config)
        hid?.updateSettings(NativeHIDSettings.from(config: config))
        logger.log("Reloaded config in-process from \(configURL.path)")
        emitSnapshot()
    }

    @discardableResult
    func setPaused(_ paused: Bool) throws -> Bool {
        try FileManager.default.createDirectory(at: ipcURL, withIntermediateDirectories: true)
        let existed = FileManager.default.fileExists(atPath: pauseFileURL.path)
        do {
            if paused {
                if !existed {
                    try Data().write(to: pauseFileURL, options: .atomic)
                }
            } else if existed {
                try FileManager.default.removeItem(at: pauseFileURL)
            }
            stateLock.lock()
            let left = leftMapper
            let right = rightMapper
            stateLock.unlock()
            left?.setPaused(paused)
            right?.setPaused(paused)
        } catch {
            // Roll back pause file on failure.
            if existed {
                try? Data().write(to: pauseFileURL, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: pauseFileURL)
            }
            throw error
        }
        logger.log("Key mapping \(paused ? "paused" : "resumed")")
        emitSnapshot()
        return paused
    }

    @discardableResult
    func holdOutput(_ held: Bool, allowing buttons: [String]?) -> Bool {
        stateLock.lock()
        let left = leftMapper
        let right = rightMapper
        stateLock.unlock()
        if held, let buttons, !buttons.isEmpty {
            left?.setAllowedButtons(buttons)
            right?.setAllowedButtons(buttons)
            left?.setPaused(false)
            right?.setPaused(false)
        } else if held {
            left?.setAllowedButtons(nil)
            right?.setAllowedButtons(nil)
            left?.setPaused(true)
            right?.setPaused(true)
        } else {
            let userPaused = FileManager.default.fileExists(atPath: pauseFileURL.path)
            left?.setAllowedButtons(nil)
            right?.setAllowedButtons(nil)
            left?.setPaused(userPaused)
            right?.setPaused(userPaused)
        }
        emitSnapshot()
        return held
    }

    func buzz(long: Bool) {
        stateLock.lock()
        let hid = hidManager
        stateLock.unlock()
        _ = hid?.requestBuzzConnected(long: long)
    }

    func silenceVibration() {
        stateLock.lock()
        let hid = hidManager
        stateLock.unlock()
        hid?.requestSilenceVibration()
        logger.log("Requested silence vibration on connected controllers")
    }

    func releaseAllKeys() {
        stateLock.lock()
        let left = leftMapper
        let right = rightMapper
        stateLock.unlock()
        left?.cancelAllInputs()
        right?.cancelAllInputs()
        keyOutput.releaseAll()
        logger.log("Released all held keys on request")
    }

    func currentSnapshot() -> NativeRuntimeSnapshot {
        stateLock.lock()
        let isRunning = running
        let left = leftStatus
        let right = rightStatus
        let events = inputEvents
        let outputHeld = (rightMapper?.isOutputHeld ?? false) || (leftMapper?.isOutputHeld ?? false)
        stateLock.unlock()

        let mode: String
        if left.connected && right.connected { mode = "dual" }
        else if left.connected { mode = "single_left" }
        else if right.connected { mode = "single_right" }
        else { mode = "none" }

        let userPaused = FileManager.default.fileExists(atPath: pauseFileURL.path)
        return NativeRuntimeSnapshot(
            running: isRunning,
            paused: userPaused,
            outputHeld: outputHeld,
            connectionMode: mode,
            left: left,
            right: right,
            inputEvents: events
        )
    }

    // MARK: - Internal

    private func recordInputEvent(button: String, phase: String) {
        stateLock.lock()
        inputSequence += 1
        inputEvents.append(RuntimeInputEvent(
            sequence: inputSequence,
            button: button,
            phase: phase,
            timestamp: Date().timeIntervalSince1970
        ))
        if inputEvents.count > 64 {
            inputEvents.removeFirst(inputEvents.count - 64)
        }
        stateLock.unlock()
        emitSnapshot()
    }

    private func handleStatusChange(side: JoyConProtocol.Side, status: ControllerStatus) {
        stateLock.lock()
        if side == .left { leftStatus = status } else { rightStatus = status }
        stateLock.unlock()
        emitSnapshot()
    }

    private var lastPersistedStateKey: String?

    private func emitSnapshot() {
        let snap = currentSnapshot()
        persistStatusOnStateChange(snap)
        stateLock.lock()
        let handler = onSnapshot
        stateLock.unlock()
        if let handler {
            DispatchQueue.main.async { handler(snap) }
        }
    }

    /// Write `status.json` ONLY when connection/battery/pause/running state
    /// actually changes (0 SSD writes while idle) so DiagnosticsExporter keeps
    /// including an accurate `runtime-status.json` snapshot.
    private func persistStatusOnStateChange(_ snap: NativeRuntimeSnapshot) {
        func batteryArray(_ s: ControllerStatus) -> [Any] {
            if !s.connected { return [s.asleep ? "asleep" : "disconnected", -1] }
            if let lvl = s.batteryLevel { return [s.charging ? "charging" : "discharging", lvl] }
            return ["connected", -1]
        }
        let stateKey = "\(snap.running)|\(snap.paused)|\(snap.outputHeld)|\(snap.connectionMode)|\(snap.left)|\(snap.right)"
        stateLock.lock()
        let changed = (stateKey != lastPersistedStateKey)
        if changed { lastPersistedStateKey = stateKey }
        stateLock.unlock()
        guard changed else { return }

        let payload: [String: Any] = [
            "running": snap.running,
            "runtime_mode": "native-swift-iokit",
            "connection_mode": snap.connectionMode,
            "paused": snap.paused,
            "output_held": snap.outputHeld,
            "battery": [
                "L": batteryArray(snap.left),
                "R": batteryArray(snap.right)
            ]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
            try? FileManager.default.createDirectory(at: ipcURL, withIntermediateDirectories: true)
            let tmp = ipcURL.appendingPathComponent("status.\(getpid()).tmp")
            let dst = ipcURL.appendingPathComponent("status.json")
            try? data.write(to: tmp, options: [])
            _ = try? FileManager.default.replaceItemAt(dst, withItemAt: tmp)
        }
    }

    private func loadAndValidateConfig() throws -> [String: Any] {
        let data = try Data(contentsOf: configURL)
        let root = try JSONSerialization.jsonObject(with: data)
        let errors = NativeConfigValidator.validate(root)
        guard errors.isEmpty, let dict = root as? [String: Any] else {
            throw EngineError.invalidConfig(errors.joined(separator: "; "))
        }
        return dict
    }

    private func prepareDataDirectory() throws {
        let manager = FileManager.default
        let configDir = runtimeURL.appendingPathComponent("config", isDirectory: true)
        let logsDir = runtimeURL.appendingPathComponent("Logs", isDirectory: true)
        try manager.createDirectory(at: configDir, withIntermediateDirectories: true)
        try manager.createDirectory(at: logsDir, withIntermediateDirectories: true)
        try manager.createDirectory(at: ipcURL, withIntermediateDirectories: true)

        guard let source = defaultConfigURL ?? Bundle.main.url(forResource: "DefaultConfig", withExtension: "json") else {
            throw EngineError.missingDefaultConfig
        }
        let shipped = configDir.appendingPathComponent("shipped-default.json")
        if !manager.fileExists(atPath: configURL.path) {
            try manager.copyItem(at: source, to: configURL)
            try? manager.removeItem(at: shipped)
            try? manager.copyItem(at: source, to: shipped)
            return
        }

        let sourceVersion = configVersion(at: source)
        let destVersion = configVersion(at: configURL)
        if sourceVersion > destVersion {
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let existingRaw = try Data(contentsOf: configURL)
            let parsedInstalled = (try? JSONSerialization.jsonObject(with: existingRaw)) as? [String: Any]
            let backupName = parsedInstalled == nil ? "user-corrupt-\(stamp).json.backup" : "user-\(stamp).json.backup"
            try existingRaw.write(to: configDir.appendingPathComponent(backupName), options: .atomic)
            Self.pruneUpgradeBackups(in: configDir)
            let installed = parsedInstalled ?? [:]
            guard let incomingData = try? Data(contentsOf: source),
                  let incoming = (try? JSONSerialization.jsonObject(with: incomingData)) as? [String: Any] else {
                throw EngineError.missingDefaultConfig
            }
            let baseline = (try? Data(contentsOf: shipped))
                .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? incoming
            let merged = ConfigMerge.merge(installed: installed, incoming: incoming, baseline: baseline)
            let data = try JSONSerialization.data(withJSONObject: merged, options: [.prettyPrinted, .sortedKeys])
            var out = data
            out.append(0x0A)
            try out.write(to: configURL, options: .atomic)
            try? manager.removeItem(at: shipped)
            try? manager.copyItem(at: source, to: shipped)
        } else if !manager.fileExists(atPath: shipped.path) {
            try? manager.copyItem(at: source, to: shipped)
        }
    }

    private static func pruneUpgradeBackups(in configDir: URL, limit: Int = 20) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: configDir, includingPropertiesForKeys: nil
        ) else { return }
        let matching = entries
            .filter { $0.lastPathComponent.hasPrefix("user-") && $0.lastPathComponent.hasSuffix(".json.backup") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard matching.count > limit else { return }
        for stale in matching.dropLast(limit) {
            try? FileManager.default.removeItem(at: stale)
        }
    }

    private func configVersion(at url: URL) -> Int {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = root["config_version"] as? Int else { return 0 }
        return version
    }

    static func terminateLegacyPythonRuntimes(configPath: String) {
        let stale = matchingLegacyPIDs(configPath: configPath)
        guard !stale.isEmpty else { return }
        for pid in stale {
            NSLog("JoyHarness: terminating leftover Python runtime (pid %d)", pid)
            kill(pid, SIGTERM)
        }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline && stale.contains(where: { kill($0, 0) == 0 }) {
            Thread.sleep(forTimeInterval: 0.08)
        }
        let stillMatching = Set(matchingLegacyPIDs(configPath: configPath))
        for pid in stale where stillMatching.contains(pid) && kill(pid, 0) == 0 {
            kill(pid, SIGKILL)
        }
    }

    private static func matchingLegacyPIDs(configPath: String) -> [pid_t] {
        let listing = Process()
        listing.executableURL = URL(fileURLWithPath: "/bin/ps")
        listing.arguments = ["-u", "\(getuid())", "-o", "pid=,command="]
        let pipe = Pipe()
        listing.standardOutput = pipe
        guard (try? listing.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        listing.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [] }

        let needle = "--config \(configPath)"
        let selfPID = getpid()
        var matches: [pid_t] = []
        for rawLine in text.split(separator: "\n") {
            let trimmed = rawLine.drop(while: { $0 == " " })
            let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2, let pid = pid_t(parts[0]), pid != selfPID else { continue }
            let command = String(parts[1])
            guard let range = command.range(of: needle) else { continue }
            if range.upperBound != command.endIndex && !command[range.upperBound].isWhitespace { continue }
            let exe = command.components(separatedBy: " --").first ?? command
            guard exe == "JoyHarnessRuntime" || exe.hasSuffix("/JoyHarnessRuntime") else { continue }
            matches.append(pid)
        }
        return matches
    }
}
