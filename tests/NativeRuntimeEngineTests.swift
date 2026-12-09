import CoreGraphics
import Foundation

/// Mock key dispatcher with injectable fault rates for deterministic stateful
/// property testing of `NativeKeyMapper` & `JoyConDeviceProcessor`.
final class MockKeyDispatcher: NativeKeyDispatching {
    enum SimError: Error { case simulatedTimeout }

    var failRate: Double = 0.0
    var failComboKeys: [String]?
    var failAllTaps = false
    private var rngState: UInt64 = 0x20261209BEEF0001

    private(set) var heldCounts: [String: Int] = [:]
    private(set) var events: [(String, String)] = []
    private(set) var discreteActions: [(String, String)] = []

    func seed(_ s: UInt64) { rngState = s }

    private func nextUnit() -> Double {
        rngState = rngState &* 6364136223846793005 &+ 1442695040888963407
        return Double((rngState >> 11) & 0x1FFFFFFFFFFFFF) / Double(1 << 53)
    }

    private func maybeFail() throws {
        if failRate > 0 && nextUnit() < failRate {
            throw SimError.simulatedTimeout
        }
    }

    func press(_ key: String) throws {
        let k = KeyboardKeyCatalog.normalize(key)
        try maybeFail()
        heldCounts[k, default: 0] += 1
        events.append(("press", k))
    }

    func release(_ key: String) throws {
        let k = KeyboardKeyCatalog.normalize(key)
        try maybeFail()
        if let cur = heldCounts[k] {
            if cur > 1 { heldCounts[k] = cur - 1 }
            else { heldCounts.removeValue(forKey: k) }
        }
        events.append(("release", k))
    }

    func tap(_ key: String, durationMs: Int) throws {
        let k = KeyboardKeyCatalog.normalize(key)
        if failAllTaps { throw SimError.simulatedTimeout }
        try maybeFail()
        events.append(("tap", k))
        discreteActions.append(("tap", k))
    }

    func sendCombination(_ keys: [String], holdMs: Int) throws {
        let norm = keys.map { KeyboardKeyCatalog.normalize($0) }
        let joined = norm.joined(separator: "+")
        if let fail = failComboKeys, fail == norm {
            discreteActions.append(("combo", joined))
            throw SimError.simulatedTimeout
        }
        try maybeFail()
        events.append(("combo", joined))
        discreteActions.append(("combo", joined))
    }

    func typeText(_ text: String) throws {
        try maybeFail()
        events.append(("text", text))
    }

    func releaseAll() {
        heldCounts.removeAll()
        events.append(("release_all", ""))
    }

    func focusInput() {
        events.append(("focus_input", ""))
        discreteActions.append(("focus_input", ""))
    }

    func runScript(scriptID: String, kind: CustomScriptKind, content: String, timeoutMs: Int) {
        events.append(("script", scriptID))
        discreteActions.append(("script", scriptID))
    }

    func runLegacyExec(command: Any) {
        events.append(("exec", ""))
        discreteActions.append(("exec", ""))
    }

    func runScreenshot(paste: Bool) {
        events.append(("screenshot", paste ? "paste" : "copy"))
        discreteActions.append(("screenshot", paste ? "paste" : "copy"))
    }

    func cycleWindows(appNames: [String]) {
        events.append(("window_switch", appNames.joined(separator: ",")))
        discreteActions.append(("window_switch", ""))
    }

    func frontmostProcessName() -> String { "notes" }
}

final class NoopCGEventEmitter: KeyboardEventEmitting {
    private(set) var events: [(String, Bool, CGEventFlags)] = []
    var record = false

    func setKey(_ key: String, down: Bool) throws {
        if record { events.append((key, down, [])) }
    }

    func setKey(_ key: String, down: Bool, adding flags: CGEventFlags) throws {
        if record { events.append((key, down, flags)) }
    }

    func typeText(_ text: String) throws {}
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ msg: String) { description = msg }
}

func assertTrue(_ cond: @autoclosure () -> Bool, _ msg: String) throws {
    if !cond() { throw Failure(msg) }
}

@main
enum NativeRuntimeEngineTests {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            throw Failure("Usage: NativeRuntimeEngineTests <repo-root>")
        }
        let repo = URL(fileURLWithPath: CommandLine.arguments[1])
        let configURL = repo.appendingPathComponent("config/user.json")
        let configData = try Data(contentsOf: configURL)
        let shippedConfig = try JSONSerialization.jsonObject(with: configData) as! [String: Any]

        try testShippedConfigValidates(shippedConfig)
        try testConfigValidatorFuzz(shippedConfig)
        try testProtocolParityAndDecoding()
        try testDeadzoneAndDirectionProperties()
        try testPreSleepIMUProperties()
        try testShortLongMutualExclusionUnderTimeout(shippedConfig)
        try testStatefulMapperProperties500Traces(shippedConfig)
        try testPartialFailureRollback(shippedConfig)
        try testInProcessRefcountingAndComboFlags()
        try testDeviceProcessorDisconnectNeverMisfiresAndSleepsCleanly(shippedConfig)
        try testLogWriterRotation()
        try runPerformanceBenchmark(shippedConfig)

        print("ALL Plan B (v0.3.0 Swift Native Runtime) unit & property tests passed!")
    }

    static func testShippedConfigValidates(_ config: [String: Any]) throws {
        let errs = NativeConfigValidator.validate(config)
        try assertTrue(errs.isEmpty, "shipped config failed validation: \(errs)")
        print("  ok   shipped config validates")
    }

    static func testConfigValidatorFuzz(_ base: [String: Any]) throws {
        let badRoots: [Any] = [[], "str", 123, true, NSNull()]
        for root in badRoots {
            try assertTrue(!NativeConfigValidator.validate(root).isEmpty, "accepted bad root \(root)")
        }
        let numFields = ["deadzone", "poll_interval", "double_tap_timeout", "long_press_threshold", "idle_sleep_minutes", "app_switch_mode_timeout"]
        for field in numFields {
            for bad in [true as Any, false, -1.0, Double.nan, Double.infinity, "bad", NSNull()] {
                var c = base
                c[field] = bad
                try assertTrue(!NativeConfigValidator.validate(c).isEmpty, "accepted \(field)=\(bad)")
            }
        }
        var hugeSleep = base
        hugeSleep["idle_sleep_minutes"] = 99999.0
        try assertTrue(!NativeConfigValidator.validate(hugeSleep).isEmpty, "accepted huge idle_sleep_minutes")
        print("  ok   config validator fuzz")
    }

    static func testProtocolParityAndDecoding() throws {
        // Right Joy-Con button bits (byte 3 & byte 4)
        var r = [UInt8](repeating: 0, count: 49)
        r[0] = 0x30
        r[2] = 0x81 // level 4, charging
        r[3] = (1 << 3) | (1 << 7) // A + ZR
        r[4] = (1 << 1) | (1 << 4) // Plus + Home
        let rMask = JoyConProtocol.extractButtonMask(from: r, side: .right)
        let rNames = JoyConProtocol.rightButtons.filter { (rMask & UInt16(1 << $0.bitIndex)) != 0 }.map { $0.name }
        try assertTrue(rNames == ["A", "Home", "Plus", "ZR"], "right buttons mismatch: \(rNames)")

        // Left Joy-Con button bits (byte 5 & byte 4)
        var l = [UInt8](repeating: 0, count: 49)
        l[0] = 0x30
        l[4] = (1 << 0) | (1 << 5) // Minus + Capture
        l[5] = (1 << 1) | (1 << 2) | (1 << 7) // Up(X) + Right(A) + ZL
        let lMask = JoyConProtocol.extractButtonMask(from: l, side: .left)
        let lNames = JoyConProtocol.leftButtons.filter { (lMask & UInt16(1 << $0.bitIndex)) != 0 }.map { $0.name }
        try assertTrue(lNames == ["A", "Capture", "Minus", "X", "ZL"], "left buttons mismatch: \(lNames)")

        // Battery nibble decoding
        let b1 = JoyConProtocol.decodeBattery(nibble: 0x09)
        try assertTrue(b1.status == "charging" && b1.level == 4, "battery 0x09 mismatch: \(b1)")
        let b2 = JoyConProtocol.decodeBattery(nibble: 0x04)
        try assertTrue(b2.status == "discharging" && b2.level == 2, "battery 0x04 mismatch: \(b2)")
        let b3 = JoyConProtocol.decodeBattery(nibble: 0x0F)
        try assertTrue(b3.status == "unknown" && b3.level == -1, "battery 0x0F mismatch: \(b3)")

        // 12-bit stick unpacking
        r[9] = 0x00; r[10] = 0x08; r[11] = 0x7F // x=0x800=2048, y=0x7F0=2032
        let stick = JoyConProtocol.extractStick(from: r, side: .right)!
        try assertTrue(stick.x == 2048 && stick.y == 2032, "stick unpack mismatch: \(stick)")

        // Subcommand 49-byte packet shape
        let sub = JoyConProtocol.buildSubcommandReport(counter: 0x15, subcommand: 0x03, payload: [0x30])
        try assertTrue(sub.count == 49 && sub[0] == 0x01 && sub[1] == 0x05 && sub[10] == 0x03 && sub[11] == 0x30,
                       "subcommand shape invalid")
        print("  ok   protocol bit-table, stick, battery & packet parity")
    }

    static func testDeadzoneAndDirectionProperties() throws {
        let specials: [Double] = [0.0, -0.0, 1.0, -1.0, 0.2, 0.999, .nan, .infinity, -.infinity, 1e300]
        for x in specials {
            for y in specials {
                for dz in [0.0, -0.5, 0.2, 0.99, 1.0, 2.0, .nan, .infinity] {
                    let (fx, fy) = JoyConProtocol.applyDeadzone(x: x, y: y, deadzone: dz)
                    try assertTrue(fx.isFinite && fy.isFinite, "non-finite output for (\(x),\(y),\(dz))")
                    try assertTrue(hypot(fx, fy) <= 1.0 + 1e-12, "mag > 1 for (\(x),\(y),\(dz))")
                    _ = JoyConProtocol.stickDirection(x: fx, y: fy, mode: "4dir")
                    _ = JoyConProtocol.stickDirection(x: fx, y: fy, mode: "8dir")
                }
            }
        }
        try assertTrue(JoyConProtocol.stickDirection(x: 0, y: -1, mode: "4dir") == "up", "up failed")
        try assertTrue(JoyConProtocol.stickDirection(x: 1, y: 0, mode: "4dir") == "right", "right failed")
        try assertTrue(JoyConProtocol.stickDirection(x: 0, y: 1, mode: "4dir") == "down", "down failed")
        try assertTrue(JoyConProtocol.stickDirection(x: -1, y: 0, mode: "4dir") == "left", "left failed")
        print("  ok   deadzone=0 & NaN/Inf direction properties")
    }

    static func testPreSleepIMUProperties() throws {
        var checker = JoyConProtocol.PreSleepIMUChecker(startedAt: 0, rounds: 3, roundSeconds: 0.02, sampleInterval: 0.005)
        var t = 0.0
        for len in 0..<25 {
            let short = [UInt8](repeating: 0x30, count: len)
            t += 0.01
            try assertTrue(checker.observe(bytes: short, now: t) == .pending, "short packet declared idle/active")
        }
        var steady = [UInt8](repeating: 0, count: 49)
        steady[0] = 0x30
        var sawIdle = false
        for _ in 0..<40 {
            t += 0.01
            if checker.observe(bytes: steady, now: t) == .idle { sawIdle = true; break }
        }
        try assertTrue(sawIdle, "steady IMU packets never reached idle")

        // Motion interrupts pre-sleep check.
        var moving = JoyConProtocol.PreSleepIMUChecker(startedAt: 0, rounds: 3, roundSeconds: 1.0, sampleInterval: 0.01)
        var sawActive = false
        for i in 0..<10 {
            var pkt = [UInt8](repeating: 0, count: 49)
            pkt[0] = 0x30
            let gx = Int16(i * 120)
            pkt[19] = UInt8(truncatingIfNeeded: gx)
            pkt[20] = UInt8(truncatingIfNeeded: gx >> 8)
            if moving.observe(bytes: pkt, now: Double(i) * 0.02) == .active { sawActive = true; break }
        }
        try assertTrue(sawActive, "moving IMU packets were not detected as active")
        print("  ok   pre-sleep IMU guard properties")
    }

    static func testShortLongMutualExclusionUnderTimeout(_ config: [String: Any]) throws {
        for trial in 0..<100 {
            var now = 100.0
            let out = MockKeyDispatcher()
            out.failComboKeys = ["shift", "enter"]
            let mapper = NativeKeyMapper(
                side: .right, config: config, output: out,
                clock: { now }, sleepMicros: { _ in }, keyRepeatProvider: { (0.375, 0.09) }
            )
            try mapper.buttonDown("A")
            now += 0.4 + Double(trial % 5) * 0.1
            do { try mapper.poll() } catch {}
            if trial % 2 == 0 { mapper.cancelAllInputs() }
            try mapper.buttonUp("A")
            try assertTrue(out.discreteActions.count == 1 && out.discreteActions[0].1 == "shift+enter",
                           "trial \(trial) misfired: \(out.discreteActions)")
        }
        print("  ok   short_long mutual exclusion under failure (100 trials)")
    }

    static func testStatefulMapperProperties500Traces(_ config: [String: Any]) throws {
        let buttons = ["A", "B", "X", "Y", "R", "ZR", "Plus", "Home", "RStick", "SL", "SR"]
        let dirs = ["up", "down", "left", "right"]
        var rng: UInt64 = 0xCAFEBABE20261209
        func nextInt(_ mod: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 33) % UInt64(mod))
        }

        var richConfig = config
        var profiles = richConfig["profiles"] as! [String: Any]
        var right = profiles["single_right"] as! [String: Any]
        var mappings = right["mappings"] as! [String: Any]
        var btns = mappings["buttons"] as! [String: Any]
        btns["SL"] = ["action": "double_tap", "single": ["keys": ["cmd", "l"]], "double": ["keys": ["cmd", "k"]]]
        btns["SR"] = ["action": "multi_trigger", "tap": ["keys": ["escape"]], "double": ["keys": ["cmd", "w"]], "hold": ["keys": ["shift", "enter"]]]
        mappings["buttons"] = btns; right["mappings"] = mappings; profiles["single_right"] = right; richConfig["profiles"] = profiles

        for trial in 0..<500 {
            var now = 1000.0
            let out = MockKeyDispatcher()
            out.seed(UInt64(trial + 1) &* 0x9E3779B97F4A7C15)
            out.failRate = Double(nextInt(45)) / 100.0
            let mapper = NativeKeyMapper(
                side: .right, config: richConfig, output: out,
                clock: { now }, sleepMicros: { _ in }, keyRepeatProvider: { (0.375, 0.09) }
            )
            let steps: [Double] = [0.0, 0.01, 0.05, 0.2, 0.4, 1.0, 3.5]
            for _ in 0..<40 {
                now += steps[nextInt(steps.count)]
                let op = nextInt(9)
                do {
                    switch op {
                    case 0: try mapper.buttonDown(buttons[nextInt(buttons.count)])
                    case 1: try mapper.buttonUp(buttons[nextInt(buttons.count)])
                    case 2: try mapper.poll()
                    case 3: try mapper.stickDirection(dirs[nextInt(dirs.count)])
                    case 4: try mapper.stickCentered()
                    case 5:
                        let before = out.discreteActions.count
                        mapper.setPaused(true)
                        try assertTrue(mapper.hasNoPendingState, "trial \(trial) pending after pause")
                        try assertTrue(out.heldCounts.isEmpty, "trial \(trial) held after pause")
                        for item in out.discreteActions.dropFirst(before) {
                            try assertTrue(item == ("tap", "escape"), "pause misfired \(item)")
                        }
                    case 6: mapper.setPaused(false)
                    case 7:
                        let before = out.discreteActions.count
                        mapper.cancelAllInputs()
                        try assertTrue(mapper.hasNoPendingState, "trial \(trial) pending after cancel")
                        try assertTrue(out.heldCounts.isEmpty, "trial \(trial) held after cancel")
                        for item in out.discreteActions.dropFirst(before) {
                            try assertTrue(item == ("tap", "escape"), "cancel misfired \(item)")
                        }
                    default:
                        mapper.reload(config: richConfig, keyRepeatProvider: { (0.375, 0.09) })
                        try assertTrue(mapper.hasNoPendingState, "trial \(trial) pending after reload")
                    }
                } catch MockKeyDispatcher.SimError.simulatedTimeout {}
            }
            mapper.cancelAllInputs()
            try assertTrue(mapper.hasNoPendingState && out.heldCounts.isEmpty, "trial \(trial) leaked state")
        }
        print("  ok   500 randomized stateful traces (20,000 events) with fault injection")
    }

    static func testPartialFailureRollback(_ config: [String: Any]) throws {
        let out = MockKeyDispatcher()
        out.failAllTaps = true
        let mapper = NativeKeyMapper(
            side: .right, config: config, output: out,
            clock: { 0 }, sleepMicros: { _ in }, keyRepeatProvider: { (0.375, 0.09) }
        )
        // Home = cmd+space passthrough: tap(space) fails -> cmd MUST be rolled back!
        do { try mapper.buttonDown("Home") } catch {}
        try assertTrue(out.heldCounts.isEmpty, "cmd stuck after passthrough tap failure: \(out.heldCounts)")
        print("  ok   partial-failure modifier rollback")
    }

    static func testInProcessRefcountingAndComboFlags() throws {
        let cg = NoopCGEventEmitter()
        cg.record = true
        let out = InProcessKeyOutput(emitter: cg, synchronous: true)
        try out.press("command")
        try out.press("cmd") // second holder: must NOT emit a second key-down
        try assertTrue(cg.events.count == 1 && cg.events[0].0 == "cmd" && cg.events[0].1 == true, "duplicate press emitted")
        try out.release("cmd_l") // first holder releases: cmd must STAY down
        try assertTrue(cg.events.count == 1, "released prematurely while second holder active")
        try out.sendCombination(["shift", "enter"], holdMs: 1)
        let downEnter = cg.events.first { $0.0 == "enter" && $0.1 == true }
        try assertTrue(downEnter?.2.contains(.maskShift) == true, "combo enter missing shift flag")
        try out.release("cmd") // last holder releases
        try assertTrue(out.heldKeySnapshot().isEmpty, "held keys not empty after final release")
        print("  ok   in-process refcounting, alias normalization & combo modifier flags")
    }

    static func testDeviceProcessorDisconnectNeverMisfiresAndSleepsCleanly(_ config: [String: Any]) throws {
        var now = 10.0
        let out = MockKeyDispatcher()
        out.failComboKeys = ["shift", "enter"]
        let mapper = NativeKeyMapper(
            side: .right, config: config, output: out,
            clock: { now }, sleepMicros: { _ in }, keyRepeatProvider: { (0.375, 0.09) }
        )
        var sentReports: [[UInt8]] = []
        var uiInputs: [(String, String)] = []
        var statuses: [ControllerStatus] = []
        let proc = JoyConDeviceProcessor(
            side: .right,
            mapper: mapper,
            sendReport: { sentReports.append($0); return true },
            onInput: { uiInputs.append(($0, $1)) },
            onStateChange: { statuses.append($0) },
            log: { _ in }
        )
        proc.handleAttached(now: now)
        try assertTrue(sentReports.count == 2, "expected 0x03 & 0x48 init subcommands")

        // Press A (byte 3 bit 3)
        var pkt = [UInt8](repeating: 0, count: 49)
        pkt[0] = 0x30; pkt[2] = 0x60; pkt[3] = 1 << 3
        pkt[9] = 0x00; pkt[10] = 0x08; pkt[11] = 0x80
        pkt.withUnsafeBufferPointer { _ = proc.processReport($0, settings: NativeHIDSettings(), now: now) }
        try assertTrue(statuses.last?.connected == true && statuses.last?.batteryLevel == 3, "status not updated")

        // Hold past long-press (shift+enter throws), then controller disconnects mid-hold.
        now += 0.5
        pkt.withUnsafeBufferPointer { _ = proc.processReport($0, settings: NativeHIDSettings(), now: now) }
        proc.handleDetached(isSleep: false, now: now)
        try assertTrue(out.discreteActions.count == 1 && out.discreteActions[0].1 == "shift+enter",
                       "disconnect cleanup misfired: \(out.discreteActions)")
        try assertTrue(uiInputs.contains(where: { $0.0 == "A" && $0.1 == "up" }), "UI up observer missing")
        try assertTrue(statuses.last?.connected == false, "status did not disconnect")

        // Trigger non-blocking buzz and verify neutral rumble sent after deadline
        proc.handleAttached(now: now)
        let beforeBuzz = sentReports.count
        proc.triggerBuzz(long: false, now: now)
        try assertTrue(sentReports.count == beforeBuzz + 1 && sentReports.last?[0] == 0x10, "buzz start not sent")
        now += 0.06
        proc.tick(now: now)
        try assertTrue(sentReports.count == beforeBuzz + 2 && Array(sentReports.last![2..<10]) == JoyConProtocol.neutralRumble,
                       "neutral rumble stop not sent after deadline")
        print("  ok   JoyConDeviceProcessor disconnect cleanup & non-blocking rumble")
    }

    static func testLogWriterRotation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jh-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let logURL = dir.appendingPathComponent("runtime.log")
        let writer = RuntimeLogWriter(logURL: logURL)
        writer.log("hello millisecond world")
        writer.close()
        let content = try String(contentsOf: logURL, encoding: .utf8)
        try assertTrue(content.contains("hello millisecond world") && content.contains("[pid "), "log format wrong: \(content)")
        // Verify YYYY-MM-DD HH:MM:SS.SSS millisecond timestamp present.
        let regex = try NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3} "#)
        try assertTrue(regex.firstMatch(in: content, range: NSRange(location: 0, length: content.utf16.count)) != nil,
                       "missing millisecond timestamp: \(content)")
        print("  ok   RuntimeLogWriter millisecond timestamp")
    }

    static func runPerformanceBenchmark(_ config: [String: Any]) throws {
        let cg = NoopCGEventEmitter()
        let out = InProcessKeyOutput(emitter: cg, synchronous: true)
        let n = 100_000
        let t0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<n {
            try out.press("cmd")
            try out.release("cmd")
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        let perPairNs = (elapsed / Double(n)) * 1_000_000_000.0
        let pairsPerSec = Double(n) / elapsed
        print(String(format: "  BENCH v0.3.0 in-process press+release x%d: total=%.2fms pairs/s=%.0f avg=%.3fus (%.0fns)",
                     n, elapsed * 1000, pairsPerSec, perPairNs / 1000.0, perPairNs))

        // Full 0x30 HID frame -> JoyConDeviceProcessor -> NativeKeyMapper -> InProcessKeyOutput
        let mapper = NativeKeyMapper(side: .right, config: config, output: out, keyRepeatProvider: { (0.375, 0.09) })
        let proc = JoyConDeviceProcessor(
            side: .right, mapper: mapper,
            sendReport: { _ in true }, onInput: { _, _ in }, onStateChange: { _ in }, log: { _ in }
        )
        let settings = NativeHIDSettings()
        proc.handleAttached(now: 1.0)
        var idlePkt = [UInt8](repeating: 0, count: 49)
        idlePkt[0] = 0x30; idlePkt[2] = 0x80; idlePkt[9] = 0x00; idlePkt[10] = 0x08; idlePkt[11] = 0x80
        var pressedPkt = idlePkt
        pressedPkt[3] = 1 << 7 // ZR (fn passthrough)
        idlePkt.withUnsafeBufferPointer { _ = proc.processReport($0, settings: settings, now: 1.0) }

        let frames = 50_000
        let f0 = CFAbsoluteTimeGetCurrent()
        var ts = 1.0
        for i in 0..<frames {
            ts += 0.001
            if i & 1 == 0 {
                pressedPkt.withUnsafeBufferPointer { _ = proc.processReport($0, settings: settings, now: ts) }
            } else {
                idlePkt.withUnsafeBufferPointer { _ = proc.processReport($0, settings: settings, now: ts) }
            }
        }
        let fElapsed = CFAbsoluteTimeGetCurrent() - f0
        print(String(format: "  BENCH v0.3.0 end-to-end 0x30 HID->CGEvent (alternating ZR down/up) x%d: total=%.2fms fps=%.0f avg=%.3fus",
                     frames, fElapsed * 1000, Double(frames) / fElapsed, (fElapsed / Double(frames)) * 1_000_000))
    }
}
