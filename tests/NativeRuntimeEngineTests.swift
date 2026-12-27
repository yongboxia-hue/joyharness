import ApplicationServices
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
        try testWarningBuzzRescueAndSleepCombos(shippedConfig)
        try testRandomizedIMUSleepProperties100Traces(shippedConfig)
        try testShortLongMutualExclusionUnderTimeout(shippedConfig)
        try testStatefulMapperProperties500Traces(shippedConfig)
        try testPartialFailureRollback(shippedConfig)
        try testInProcessRefcountingAndComboFlags()
        try testDeviceProcessorDisconnectNeverMisfiresAndSleepsCleanly(shippedConfig)
        try testCallbackBridgeSafetyAndLateReports(shippedConfig)
        try testInputFocusCandidateSelection()
        try testAppSwitchExplicitModifierFlags(shippedConfig)
        try testSilenceVibration(shippedConfig)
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
        let boolFields = ["idle_sleep_imu_enabled", "idle_sleep_buzz_enabled", "stick_enabled", "keep_alive_enabled"]
        for field in boolFields {
            for bad in ["yes" as Any, 1, 0, NSNull()] {
                var c = base
                c[field] = bad
                try assertTrue(!NativeConfigValidator.validate(c).isEmpty, "accepted non-bool \(field)=\(bad)")
            }
            var good = base
            good[field] = false
            try assertTrue(NativeConfigValidator.validate(good).isEmpty, "rejected valid \(field)=false")
        }
        var kaOff = base
        kaOff["keep_alive_enabled"] = false
        try assertTrue(!NativeHIDSettings.from(config: kaOff).keepAliveEnabled, "NativeHIDSettings ignored keep_alive_enabled=false")
        var kaDefault = base
        kaDefault.removeValue(forKey: "keep_alive_enabled")
        try assertTrue(NativeHIDSettings.from(config: kaDefault).keepAliveEnabled, "NativeHIDSettings keep_alive_enabled default should be true")
        print("  ok   config validator fuzz & keep_alive_enabled settings parsing")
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

        // 3-frame 180Hz IMU unpacking (offsets 13, 25, 37) including signed extremes
        let f0 = JoyConProtocol.IMUSample(ax: 100, ay: -200, az: 4096, gx: -15, gy: 25, gz: 0)
        let f1 = JoyConProtocol.IMUSample(ax: -32768, ay: 32767, az: 4100, gx: 180, gy: -95, gz: 40)
        let f2 = JoyConProtocol.IMUSample(ax: 12, ay: 34, az: 4088, gx: -32768, gy: 32767, gz: -1)
        let imuPkt = makeIMUPacket(frames: [f0, f1, f2])
        let decodedFrames = JoyConProtocol.extractIMUSamples(from: imuPkt)
        try assertTrue(decodedFrames == [f0, f1, f2], "3-frame IMU decode mismatch: \(decodedFrames)")
        try assertTrue(JoyConProtocol.extractIMUSamples(from: Array(imuPkt.prefix(37))) == [f0, f1], "2-frame decode mismatch")
        try assertTrue(JoyConProtocol.extractIMUSamples(from: Array(imuPkt.prefix(25))) == [f0], "1-frame decode mismatch")
        try assertTrue(JoyConProtocol.extractIMUSamples(from: Array(imuPkt.prefix(24))).isEmpty, "short packet should yield 0 frames")
        print("  ok   protocol bit-table, stick, battery, 3-frame IMU & packet parity")
    }

    static func makeIMUPacket(
        frames: [JoyConProtocol.IMUSample],
        buttonByte3: UInt8 = 0,
        buttonByte4: UInt8 = 0
    ) -> [UInt8] {
        var pkt = [UInt8](repeating: 0, count: 49)
        pkt[0] = 0x30
        pkt[2] = 0x80 // battery level 4, discharging
        pkt[3] = buttonByte3
        pkt[4] = buttonByte4
        pkt[9] = 0x00; pkt[10] = 0x08; pkt[11] = 0x80 // centered right stick
        func putI16(_ offset: Int, _ value: Int16) {
            let u = UInt16(bitPattern: value)
            pkt[offset] = UInt8(u & 0xFF)
            pkt[offset + 1] = UInt8((u >> 8) & 0xFF)
        }
        for (idx, f) in frames.prefix(3).enumerated() {
            let base = 13 + idx * 12
            putI16(base, f.ax)
            putI16(base + 2, f.ay)
            putI16(base + 4, f.az)
            putI16(base + 6, f.gx)
            putI16(base + 8, f.gy)
            putI16(base + 10, f.gz)
        }
        return pkt
    }

    private static func clampI16(_ v: Double) -> Int16 {
        Int16(max(Double(Int16.min), min(Double(Int16.max), v.rounded())))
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
        // Deterministic LCG helper for realistic thermal noise in [-bound, +bound].
        var rng: UInt64 = 0x2026120918000001
        func noise(_ bound: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let span = UInt64(bound * 2 + 1)
            return Int((rng >> 33) % span) - bound
        }

        // 1. Short/corrupted packets (< 25 bytes) must NEVER mark a round quiet or active.
        var shortChecker = JoyConProtocol.PreSleepIMUChecker(startedAt: 0, rounds: 3, roundSeconds: 0.04)
        var t = 0.0
        for len in 0..<25 {
            let short = [UInt8](repeating: 0x30, count: len)
            t += 0.02
            try assertTrue(shortChecker.observe(bytes: short, now: t) == .pending, "short packet len=\(len) decided")
        }

        // 2. Flat desk stationary thermal noise (including realistic LSM6DS3H 0x40 0x01
        //    power-on transient: first 4 packets zero / startup jump during 0.20s warmup!)
        //    at full 60Hz (3 frames/pkt = 180Hz) -> MUST reach .idle with clean stats.
        var deskChecker = JoyConProtocol.PreSleepIMUChecker(startedAt: 0, rounds: 3, roundSeconds: 5.33)
        var deskVerdict: JoyConProtocol.IMUVerdict = .pending
        let dt = 1.0 / 60.0
        for step in 1...1060 {
            let now = Double(step) * dt
            let frames: [JoyConProtocol.IMUSample]
            if step <= 3 {
                // Uninitialized all-zero frames right after 0x40 0x01
                frames = [JoyConProtocol.IMUSample](repeating: .init(ax: 0, ay: 0, az: 0, gx: 0, gy: 0, gz: 0), count: 3)
            } else if step <= 7 {
                // MEMS PLL turn-on transient spike
                frames = [JoyConProtocol.IMUSample](repeating: .init(ax: 900, ay: -700, az: 2100, gx: 600, gy: -400, gz: 300), count: 3)
            } else {
                frames = (0..<3).map { _ in
                    JoyConProtocol.IMUSample(
                        ax: clampI16(Double(noise(6))),
                        ay: clampI16(Double(noise(6))),
                        az: clampI16(4096.0 + Double(noise(6))),
                        gx: clampI16(185.0 + Double(noise(3))),
                        gy: clampI16(-92.0 + Double(noise(3))),
                        gz: clampI16(41.0 + Double(noise(3)))
                    )
                }
            }
            deskVerdict = deskChecker.observe(bytes: makeIMUPacket(frames: frames), now: now)
            if deskVerdict != .pending { break }
        }
        try assertTrue(deskVerdict == .idle, "flat desk stationary failed to sleep: \(deskChecker.summary.logDescription)")
        try assertTrue(deskChecker.summary.tiltDegrees < 5.0 && !deskChecker.summary.tiltBoostUsed,
                       "flat desk falsely detected tilt: \(deskChecker.summary.logDescription)")
        try assertTrue(deskChecker.summary.accelRange <= 20 && deskChecker.summary.maxAccelStd < 6.0,
                       "LSM6DS3H startup transient polluted stats: \(deskChecker.summary.logDescription)")
        try assertTrue(deskChecker.summary.totalSamples >= 2500, "expected 180Hz sample count, got \(deskChecker.summary.totalSamples)")

        // 3. Flat desk + single violent desk bump (150ms, gyro ±120 / accel ±320),
        //    tested BOTH mid-sub-window AND straddling an exact 0.40s sub-window boundary!
        for bumpStart in [2.10, 2.34] {
            var bumpChecker = JoyConProtocol.PreSleepIMUChecker(startedAt: 0, rounds: 3, roundSeconds: 5.33)
            var verdict: JoyConProtocol.IMUVerdict = .pending
            for step in 1...1050 {
                let now = Double(step) * dt
                let inBump = now >= bumpStart && now < (bumpStart + 0.15)
                let frames = (0..<3).map { k -> JoyConProtocol.IMUSample in
                    let phase = Double(step * 3 + k)
                    let bumpG = inBump ? 120.0 * sin(phase * 1.4) : 0.0
                    let bumpA = inBump ? 320.0 * sin(phase * 1.4) : 0.0
                    return JoyConProtocol.IMUSample(
                        ax: clampI16(bumpA + Double(noise(6))),
                        ay: clampI16(Double(noise(6))),
                        az: clampI16(4096.0 + Double(noise(6))),
                        gx: clampI16(185.0 + bumpG + Double(noise(3))),
                        gy: clampI16(-92.0 + Double(noise(3))),
                        gz: clampI16(41.0 + Double(noise(3)))
                    )
                }
                verdict = bumpChecker.observe(bytes: makeIMUPacket(frames: frames), now: now)
                if verdict != .pending { break }
            }
            try assertTrue(verdict == .idle,
                           "single desk bump at t=\(bumpStart) falsely kept awake: \(bumpChecker.summary.logDescription)")
        }

        // 4. Quiet handheld micro-tremor EVEN FLAT (gyro p2p ~18-24 LSB, 2-10Hz tremor,
        //    far below legacy 45 LSB delta threshold) -> MUST return .active quickly!
        var flatHand = JoyConProtocol.PreSleepIMUChecker(startedAt: 0, rounds: 3, roundSeconds: 5.33)
        var flatHandVerdict: JoyConProtocol.IMUVerdict = .pending
        var detectedAt = 0.0
        for step in 1...600 {
            let now = Double(step) * dt
            let frames = (0..<3).map { k -> JoyConProtocol.IMUSample in
                let ft = now + Double(k) * (dt / 3.0)
                let tremorG = 7.5 * sin(2.0 * .pi * 5.5 * ft) + 2.5 * sin(2.0 * .pi * 9.0 * ft)
                return JoyConProtocol.IMUSample(
                    ax: clampI16(Double(noise(6))),
                    ay: clampI16(Double(noise(6))),
                    az: clampI16(4096.0 + Double(noise(6))),
                    gx: clampI16(185.0 + tremorG + Double(noise(2))),
                    gy: clampI16(-92.0 + Double(noise(2))),
                    gz: clampI16(41.0 + Double(noise(2)))
                )
            }
            flatHandVerdict = flatHand.observe(bytes: makeIMUPacket(frames: frames), now: now)
            if flatHandVerdict != .pending { detectedAt = now; break }
        }
        try assertTrue(flatHandVerdict == .active && flatHand.summary.reason == "tremor",
                       "quiet handheld tremor missed: \(flatHand.summary.logDescription)")
        try assertTrue(detectedAt <= 2.5, "quiet handheld tremor took too long (\(detectedAt)s)")

        // 5. Tilted handheld grip (~35 deg) with ultra-subtle micro-tremor (gyro_std ~3.8 LSB,
        //    below flat 4.2 threshold, above tilted 3.4 threshold):
        //    - allowTiltBoost=true -> MUST stay awake (.active, tilt_boost=on)
        //    - allowTiltBoost=false (past 2.5x idle cap) -> MUST sleep (.idle, tilt_boost=off)
        func runTiltedTest(allowTiltBoost: Bool, tremorAmp: Double) -> JoyConProtocol.IMUSummary {
            var checker = JoyConProtocol.PreSleepIMUChecker(
                startedAt: 0, rounds: 3, roundSeconds: 5.33, allowTiltBoost: allowTiltBoost
            )
            for step in 1...1050 {
                let now = Double(step) * dt
                let frames = (0..<3).map { k -> JoyConProtocol.IMUSample in
                    let ft = now + Double(k) * (dt / 3.0)
                    let tremorG = tremorAmp * sin(2.0 * .pi * 6.0 * ft)
                    // Gravity tilted ~35 deg from Z axis: az≈3355, ax≈2349 (|g|≈4096)
                    return JoyConProtocol.IMUSample(
                        ax: clampI16(2349.0 + Double(noise(5))),
                        ay: clampI16(Double(noise(5))),
                        az: clampI16(3355.0 + Double(noise(5))),
                        gx: clampI16(185.0 + tremorG + Double(noise(1))),
                        gy: clampI16(-92.0 + Double(noise(1))),
                        gz: clampI16(41.0 + Double(noise(1)))
                    )
                }
                if checker.observe(bytes: makeIMUPacket(frames: frames), now: now) != .pending { break }
            }
            return checker.summary
        }
        let tiltedHand = runTiltedTest(allowTiltBoost: true, tremorAmp: 5.4) // std ~ 3.85
        try assertTrue(tiltedHand.verdict == .active && tiltedHand.tiltBoostUsed && tiltedHand.tiltDegrees >= 30.0,
                       "tilted handheld boost failed: \(tiltedHand.logDescription)")
        let tiltedCapped = runTiltedTest(allowTiltBoost: false, tremorAmp: 5.4)
        try assertTrue(tiltedCapped.verdict == .idle && !tiltedCapped.tiltBoostUsed,
                       "tilted boost cap failed to sleep: \(tiltedCapped.logDescription)")
        let tiltedProppedStationary = runTiltedTest(allowTiltBoost: true, tremorAmp: 0.0)
        try assertTrue(tiltedProppedStationary.verdict == .idle,
                       "stationary controller propped at 35 deg failed to sleep: \(tiltedProppedStationary.logDescription)")

        // 6. Ultra-still handheld slow breathing / wrist-tilt drift (~0.5 deg over 6s = 36 LSB accel drift,
        //    with tiny high-frequency jitter well below std threshold) -> MUST detect via drift!
        var driftChecker = JoyConProtocol.PreSleepIMUChecker(startedAt: 0, rounds: 3, roundSeconds: 5.33)
        var driftVerdict: JoyConProtocol.IMUVerdict = .pending
        for step in 1...600 {
            let now = Double(step) * dt
            let frames = (0..<3).map { k -> JoyConProtocol.IMUSample in
                let ft = now + Double(k) * (dt / 3.0)
                let slowTilt = 22.0 * sin(2.0 * .pi * 0.16 * ft) // 44 LSB p2p breathing wave
                return JoyConProtocol.IMUSample(
                    ax: clampI16(slowTilt + Double(noise(4))),
                    ay: clampI16(Double(noise(4))),
                    az: clampI16(4096.0 + Double(noise(4))),
                    gx: clampI16(185.0 + Double(noise(2))),
                    gy: clampI16(-92.0 + Double(noise(2))),
                    gz: clampI16(41.0 + Double(noise(2)))
                )
            }
            driftVerdict = driftChecker.observe(bytes: makeIMUPacket(frames: frames), now: now)
            if driftVerdict != .pending { break }
        }
        try assertTrue(driftVerdict == .active && driftChecker.summary.reason == "drift",
                       "slow breathing/wrist drift missed: \(driftChecker.summary.logDescription)")

        // 7. Deliberate gross shake / pickup -> MUST detect rapidly.
        var shakeChecker = JoyConProtocol.PreSleepIMUChecker(startedAt: 0, rounds: 3, roundSeconds: 5.33)
        var shakeVerdict: JoyConProtocol.IMUVerdict = .pending
        for step in 1...120 {
            let now = Double(step) * dt
            let frames = (0..<3).map { k -> JoyConProtocol.IMUSample in
                let ft = now + Double(k) * (dt / 3.0)
                return JoyConProtocol.IMUSample(
                    ax: clampI16(400.0 * sin(2.0 * .pi * 3.0 * ft)),
                    ay: 0, az: 4096,
                    gx: clampI16(350.0 * sin(2.0 * .pi * 3.0 * ft)),
                    gy: 0, gz: 0
                )
            }
            shakeVerdict = shakeChecker.observe(bytes: makeIMUPacket(frames: frames), now: now)
            if shakeVerdict != .pending { break }
        }
        try assertTrue(shakeVerdict == .active, "gross shake missed: \(shakeChecker.summary.logDescription)")
        print("  ok   180Hz pre-sleep IMU (desk, desk-bump, handheld tremor, tilt boost/cap, breathing drift)")
    }

    static func testWarningBuzzRescueAndSleepCombos(_ config: [String: Any]) throws {
        var rng: UInt64 = 0x2026120955551234
        func noise(_ bound: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 33) % UInt64(bound * 2 + 1)) - bound
        }
        func deskPacket() -> [UInt8] {
            let frames = (0..<3).map { _ in
                JoyConProtocol.IMUSample(
                    ax: clampI16(Double(noise(5))),
                    ay: clampI16(Double(noise(5))),
                    az: clampI16(4096.0 + Double(noise(5))),
                    gx: clampI16(120.0 + Double(noise(2))),
                    gy: clampI16(-60.0 + Double(noise(2))),
                    gz: clampI16(25.0 + Double(noise(2)))
                )
            }
            return makeIMUPacket(frames: frames)
        }
        func violentMotorBuzzPacket(_ idx: Int) -> [UInt8] {
            let sign: Double = (idx % 2 == 0) ? 1.0 : -1.0
            let frames = (0..<3).map { k -> JoyConProtocol.IMUSample in
                let s = (k % 2 == 0) ? sign : -sign
                return JoyConProtocol.IMUSample(
                    ax: clampI16(s * 3400.0), ay: clampI16(-s * 2800.0), az: clampI16(4096.0 + s * 2200.0),
                    gx: clampI16(s * 1900.0), gy: clampI16(-s * 1500.0), gz: clampI16(s * 1200.0)
                )
            }
            return makeIMUPacket(frames: frames)
        }

        func makeProcessor() -> (JoyConDeviceProcessor, () -> [[UInt8]], () -> [String]) {
            let out = MockKeyDispatcher()
            let mapper = NativeKeyMapper(
                side: .right, config: config, output: out,
                clock: { 0 }, sleepMicros: { _ in }, keyRepeatProvider: { (0.375, 0.09) }
            )
            var sent: [[UInt8]] = []
            var logs: [String] = []
            let proc = JoyConDeviceProcessor(
                side: .right,
                mapper: mapper,
                sendReport: { sent.append($0); return true },
                onInput: { _, _ in },
                onStateChange: { _ in },
                log: { logs.append($0) },
                sleepMicros: { _ in }
            )
            return (proc, { sent }, { logs })
        }

        let dt = 1.0 / 60.0

        // --- Combo 1A: IMU=true, Buzz=true | Desk stationary + massive motor spikes during buzz & settle -> MUST sleep ---
        do {
            let (proc, sent, logs) = makeProcessor()
            var now = 100.0
            let settings = NativeHIDSettings(deadzone: 0.2, stickMode: "4dir", idleSleepMinutes: 1.0,
                                             idleSleepIMUEnabled: true, idleSleepBuzzEnabled: true)
            proc.handleAttached(now: now)
            deskPacket().withUnsafeBufferPointer { _ = proc.processReport($0, settings: settings, now: now) }
            now = 140.0
            for _ in 0..<1150 {
                now += dt
                let slept = deskPacket().withUnsafeBufferPointer { proc.processReport($0, settings: settings, now: now) }
                try assertTrue(!slept, "slept prematurely before warning buzz")
                if proc.sleepPhaseLabel == "warningBuzzing" { break }
            }
            try assertTrue(proc.sleepPhaseLabel == "warningBuzzing" && proc.isIMUEnabled,
                           "never reached warningBuzzing: \(proc.sleepPhaseLabel)")
            try assertTrue(logs().contains { $0.contains("pre-sleep IMU check:") && $0.contains("gyro_range=") && $0.contains("gyro_std=") },
                           "missing 1-line pre-sleep IMU summary log")

            let buzzStart = now
            var sawSettling = false
            var sawRescue = false
            var slept = false
            for idx in 0..<400 {
                now += dt
                // Violent motor spikes during entire 0.12s buzz + first 0.32s of 0.35s settle!
                let pkt = (now - buzzStart) < 0.44 ? violentMotorBuzzPacket(idx) : deskPacket()
                slept = pkt.withUnsafeBufferPointer { proc.processReport($0, settings: settings, now: now) }
                if proc.sleepPhaseLabel == "warningSettling" { sawSettling = true }
                if proc.sleepPhaseLabel == "warningRescue" { sawRescue = true }
                if slept { break }
            }
            try assertTrue(sawSettling && sawRescue, "missed buzz->settle->rescue phase transition")
            try assertTrue(slept && proc.asleep && !proc.isIMUEnabled,
                           "desk controller failed to sleep after buzz+settle+rescue; phase=\(proc.sleepPhaseLabel)")
            let rumbles = sent().filter { $0.first == 0x10 }
            try assertTrue(rumbles.count == 2
                           && Array(rumbles[0][2..<10]) == JoyConProtocol.buzzRumble
                           && Array(rumbles[1][2..<10]) == JoyConProtocol.neutralRumble,
                           "expected exactly 1 warning buzz pair (no duplicate sleep buzz), got \(rumbles.count)")
            let imuOff = sent().filter { $0.first == 0x01 && $0[10] == 0x40 && $0[11] == 0x00 }
            let hciSleep = sent().filter { $0.first == 0x01 && $0[10] == 0x06 && $0[11] == 0x00 }
            try assertTrue(imuOff.count == 1 && hciSleep.count == 1, "expected 1 IMU off & 1 HCI sleep")
            try assertTrue(logs().contains { $0.contains("warning rescue remained idle") && $0.contains("gyro_std=") },
                           "missing rescue idle diagnostic log")
        }

        // --- Combo 1B: IMU=true, Buzz=true | Quiet handheld micro-tremor during 4.5s rescue window -> cancels sleep! ---
        do {
            let (proc, sent, logs) = makeProcessor()
            var now = 100.0
            let settings = NativeHIDSettings(deadzone: 0.2, stickMode: "4dir", idleSleepMinutes: 1.0,
                                             idleSleepIMUEnabled: true, idleSleepBuzzEnabled: true)
            proc.handleAttached(now: now)
            deskPacket().withUnsafeBufferPointer { _ = proc.processReport($0, settings: settings, now: now) }
            now = 140.0
            for _ in 0..<1200 {
                now += dt
                _ = deskPacket().withUnsafeBufferPointer { proc.processReport($0, settings: settings, now: now) }
                if proc.sleepPhaseLabel == "warningRescue" { break }
            }
            try assertTrue(proc.sleepPhaseLabel == "warningRescue", "failed to enter warningRescue for tremor test")
            var rescued = false
            for step in 0..<180 {
                now += dt
                let frames = (0..<3).map { k -> JoyConProtocol.IMUSample in
                    let ft = Double(step) * dt + Double(k) * (dt / 3.0)
                    let tremorG = 7.5 * sin(2.0 * .pi * 5.5 * ft)
                    return JoyConProtocol.IMUSample(
                        ax: 0, ay: 0, az: 4096,
                        gx: clampI16(120.0 + tremorG + Double(noise(2))),
                        gy: -60, gz: 25
                    )
                }
                let slept = makeIMUPacket(frames: frames).withUnsafeBufferPointer {
                    proc.processReport($0, settings: settings, now: now)
                }
                try assertTrue(!slept, "slept despite handheld tremor in rescue window")
                if proc.sleepPhaseLabel == "monitoring" { rescued = true; break }
            }
            try assertTrue(rescued && !proc.isIMUEnabled, "quiet tremor failed to rescue")
            try assertTrue(!sent().contains { $0.first == 0x01 && $0[10] == 0x06 }, "sent 0x06 after tremor rescue")
            try assertTrue(logs().contains { $0.contains("warning rescue motion detected") && $0.contains("reason=tremor") },
                           "missing tremor rescue log")
        }

        // --- Safety Cap Integration: tilted 35 deg + subtle hum stays awake twice (tilt_boost=on),
        //     then drops tilt_boost after 2.5x idleSleepSeconds without real input and sleeps! ---
        do {
            let (proc, _, logs) = makeProcessor()
            var now = 100.0
            let settings = NativeHIDSettings(deadzone: 0.2, stickMode: "4dir", idleSleepMinutes: 1.0,
                                             idleSleepIMUEnabled: true, idleSleepBuzzEnabled: false)
            proc.handleAttached(now: now)
            func tiltedHumPacket(_ t: Double) -> [UInt8] {
                let frames = (0..<3).map { k -> JoyConProtocol.IMUSample in
                    let ft = t + Double(k) * (dt / 3.0)
                    // std ~ 3.85: above tilted 3.4, below flat 4.2
                    let hum = 5.4 * sin(2.0 * .pi * 6.0 * ft)
                    return JoyConProtocol.IMUSample(
                        ax: clampI16(2349.0 + Double(noise(4))),
                        ay: clampI16(Double(noise(4))),
                        az: clampI16(3355.0 + Double(noise(4))),
                        gx: clampI16(120.0 + hum + Double(noise(1))),
                        gy: -60, gz: 25
                    )
                }
                return makeIMUPacket(frames: frames)
            }
            tiltedHumPacket(now).withUnsafeBufferPointer { _ = proc.processReport($0, settings: settings, now: now) }

            // Cycle 1 (~40s since real input < 150s): tilt_boost=on -> stays awake
            now = 140.0
            for _ in 0..<250 {
                now += dt
                let slept = tiltedHumPacket(now).withUnsafeBufferPointer { proc.processReport($0, settings: settings, now: now) }
                try assertTrue(!slept, "cycle 1 slept while tilt_boost should be active")
                if logs().contains(where: { $0.contains("staying awake") }) { break }
            }
            try assertTrue(logs().contains { $0.contains("tilt_boost=on") && $0.contains("staying awake") },
                           "cycle 1 did not stay awake with tilt_boost=on")

            // Cycle 3 (>150s = 2.5 * 60s since lastRealInputAt=100): tilt_boost=off -> MUST sleep!
            now = 260.0
            var slept = false
            for _ in 0..<1150 {
                now += dt
                slept = tiltedHumPacket(now).withUnsafeBufferPointer { proc.processReport($0, settings: settings, now: now) }
                if slept { break }
            }
            try assertTrue(slept && !proc.isIMUEnabled, "tilted safety cap did not sleep past 2.5x idle")
            try assertTrue(logs().contains { $0.contains("tilt_boost=off") && $0.contains("verdict=idle") },
                           "missing tilt_boost=off idle log")
        }

        // --- Combo 1B: IMU=true, Buzz=true | User flicks wrist during 4.5s rescue window -> cancels sleep! ---
        do {
            let (proc, sent, logs) = makeProcessor()
            var now = 100.0
            let settings = NativeHIDSettings(deadzone: 0.2, stickMode: "4dir", idleSleepMinutes: 1.0,
                                             idleSleepIMUEnabled: true, idleSleepBuzzEnabled: true)
            proc.handleAttached(now: now)
            deskPacket().withUnsafeBufferPointer { _ = proc.processReport($0, settings: settings, now: now) }
            now = 140.0
            for _ in 0..<1100 {
                now += dt
                _ = deskPacket().withUnsafeBufferPointer { proc.processReport($0, settings: settings, now: now) }
                if proc.sleepPhaseLabel == "warningBuzzing" { break }
            }
            // Advance past buzz (0.12s) + settle (0.35s) with desk noise
            for _ in 0..<40 {
                now += dt
                _ = deskPacket().withUnsafeBufferPointer { proc.processReport($0, settings: settings, now: now) }
                if proc.sleepPhaseLabel == "warningRescue" { break }
            }
            try assertTrue(proc.sleepPhaseLabel == "warningRescue", "failed to enter warningRescue")
            try assertTrue(!proc.isVibrationEnabled, "vibration 0x48 stayed enabled after warning buzz settled (JH-05)")
            let rescueVib = sent().filter { $0.first == 0x01 && $0[10] == 0x48 }.map { $0[11] }
            try assertTrue(rescueVib == [0x00, 0x01, 0x00], "warning buzz must pair 0x48[01]/0x48[00], got \(rescueVib)")

            // 0.5s into rescue window, user feels buzz and flicks wrist gently (~110 LSB swing over 4 frames)
            for _ in 0..<30 {
                now += dt
                _ = deskPacket().withUnsafeBufferPointer { proc.processReport($0, settings: settings, now: now) }
            }
            var rescued = false
            for k in 0..<6 {
                now += dt
                let g = Int16(120 + k * 24)
                let f = JoyConProtocol.IMUSample(ax: 0, ay: 0, az: 4096, gx: g, gy: -60, gz: 25)
                let slept = makeIMUPacket(frames: [f, f, f]).withUnsafeBufferPointer {
                    proc.processReport($0, settings: settings, now: now)
                }
                try assertTrue(!slept, "slept instead of rescuing")
                if proc.sleepPhaseLabel == "monitoring" { rescued = true; break }
            }
            try assertTrue(rescued && !proc.isIMUEnabled && !proc.asleep, "rescue twitch did not cancel sleep")
            try assertTrue(!sent().contains { $0.first == 0x01 && $0[10] == 0x06 }, "must not send 0x06 after rescue")
            try assertTrue(logs().contains { $0.contains("warning rescue motion detected") && $0.contains("rescue_twitch") },
                           "missing rescue cancel log")
        }

        // --- Combo 1C: Button press mid-buzz, mid-settle, and mid-rescue immediately cancels sleep & turns IMU off ---
        for targetPhase in ["warningBuzzing", "warningSettling", "warningRescue"] {
            let (proc, sent, logs) = makeProcessor()
            var now = 100.0
            let settings = NativeHIDSettings(deadzone: 0.2, stickMode: "4dir", idleSleepMinutes: 1.0,
                                             idleSleepIMUEnabled: true, idleSleepBuzzEnabled: true)
            proc.handleAttached(now: now)
            deskPacket().withUnsafeBufferPointer { _ = proc.processReport($0, settings: settings, now: now) }
            now = 140.0
            for _ in 0..<1200 {
                now += dt
                _ = deskPacket().withUnsafeBufferPointer { proc.processReport($0, settings: settings, now: now) }
                if proc.sleepPhaseLabel == targetPhase { break }
            }
            try assertTrue(proc.sleepPhaseLabel == targetPhase, "never reached \(targetPhase)")
            now += dt
            let pressA = makeIMUPacket(
                frames: [JoyConProtocol.IMUSample(ax: 0, ay: 0, az: 4096, gx: 0, gy: 0, gz: 0)],
                buttonByte3: 1 << 3
            )
            let slept = pressA.withUnsafeBufferPointer { proc.processReport($0, settings: settings, now: now) }
            try assertTrue(!slept && proc.sleepPhaseLabel == "monitoring" && !proc.isIMUEnabled && !proc.isVibrationEnabled,
                           "button press during \(targetPhase) failed to cancel cleanly (IMU or 0x48 leaked)")
            try assertTrue(!sent().contains { $0.first == 0x01 && $0[10] == 0x06 }, "sent 0x06 after button cancel")
            try assertTrue(logs().contains { $0.contains("sleep warning cancelled by user input") },
                           "missing user-input cancel log for \(targetPhase)")
        }

        // --- Combo 2: IMU=true, Buzz=false -> IMU check then direct sleep, 0 rumble packets ---
        do {
            let (proc, sent, _) = makeProcessor()
            var now = 100.0
            let settings = NativeHIDSettings(deadzone: 0.2, stickMode: "4dir", idleSleepMinutes: 1.0,
                                             idleSleepIMUEnabled: true, idleSleepBuzzEnabled: false)
            proc.handleAttached(now: now)
            deskPacket().withUnsafeBufferPointer { _ = proc.processReport($0, settings: settings, now: now) }
            now = 140.0
            var slept = false
            for _ in 0..<1100 {
                now += dt
                slept = deskPacket().withUnsafeBufferPointer { proc.processReport($0, settings: settings, now: now) }
                if slept { break }
            }
            try assertTrue(slept && !proc.isIMUEnabled, "IMU=true/Buzz=false failed to sleep")
            try assertTrue(sent().filter { $0.first == 0x10 }.isEmpty, "IMU=true/Buzz=false emitted rumble")
            try assertTrue(sent().contains { $0.first == 0x01 && $0[10] == 0x40 && $0[11] == 0x01 }, "missing IMU on")
            try assertTrue(sent().contains { $0.first == 0x01 && $0[10] == 0x40 && $0[11] == 0x00 }, "missing IMU off")
        }

        // --- Combo 3: IMU=false, Buzz=true -> no IMU, long buzz then sleep ---
        do {
            let (proc, sent, _) = makeProcessor()
            var now = 100.0
            let settings = NativeHIDSettings(deadzone: 0.2, stickMode: "4dir", idleSleepMinutes: 1.0,
                                             idleSleepIMUEnabled: false, idleSleepBuzzEnabled: true)
            proc.handleAttached(now: now)
            deskPacket().withUnsafeBufferPointer { _ = proc.processReport($0, settings: settings, now: now) }
            now = 161.0
            let slept = deskPacket().withUnsafeBufferPointer { proc.processReport($0, settings: settings, now: now) }
            try assertTrue(slept && !proc.isIMUEnabled && !proc.isVibrationEnabled, "IMU=false/Buzz=true failed to sleep cleanly")
            try assertTrue(sent().filter { $0.first == 0x01 && $0[10] == 0x40 }.isEmpty, "IMU=false sent 0x40")
            try assertTrue(sent().filter { $0.first == 0x10 }.count == 2, "IMU=false/Buzz=true missing long buzz")
            let vibSubcmds = sent().filter { $0.first == 0x01 && $0[10] == 0x48 }.map { $0[11] }
            try assertTrue(vibSubcmds == [0x00, 0x01, 0x00], "expected init 0x48[00] + paired final buzz 0x48[01]/0x48[00], got \(vibSubcmds)")
            try assertTrue(sent().contains { $0.first == 0x01 && $0[10] == 0x06 }, "missing 0x06")
        }

        // --- Combo 4: IMU=false, Buzz=false -> direct sleep, 0 IMU & 0 rumble ---
        do {
            let (proc, sent, _) = makeProcessor()
            var now = 100.0
            let settings = NativeHIDSettings(deadzone: 0.2, stickMode: "4dir", idleSleepMinutes: 1.0,
                                             idleSleepIMUEnabled: false, idleSleepBuzzEnabled: false)
            proc.handleAttached(now: now)
            deskPacket().withUnsafeBufferPointer { _ = proc.processReport($0, settings: settings, now: now) }
            now = 161.0
            let slept = deskPacket().withUnsafeBufferPointer { proc.processReport($0, settings: settings, now: now) }
            try assertTrue(slept, "IMU=false/Buzz=false failed to sleep")
            try assertTrue(sent().filter { $0.first == 0x01 && $0[10] == 0x40 }.isEmpty, "IMU=false sent 0x40")
            try assertTrue(sent().filter { $0.first == 0x10 }.isEmpty, "Buzz=false sent rumble")
            try assertTrue(sent().contains { $0.first == 0x01 && $0[10] == 0x06 }, "missing 0x06")
        }

        print("  ok   warning buzz + 0.35s settle + 4.5s rescue window & all 4 (IMU, Buzz) combos")
    }

    static func testRandomizedIMUSleepProperties100Traces(_ config: [String: Any]) throws {
        var rng: UInt64 = 0xDEADBEEF20261209
        func nextInt(_ mod: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 33) % UInt64(mod))
        }

        for trial in 0..<100 {
            let out = MockKeyDispatcher()
            let mapper = NativeKeyMapper(
                side: .right, config: config, output: out,
                clock: { 0 }, sleepMicros: { _ in }, keyRepeatProvider: { (0.375, 0.09) }
            )
            var sent: [[UInt8]] = []
            var failSend = false
            let proc = JoyConDeviceProcessor(
                side: .right,
                mapper: mapper,
                sendReport: { pkt in
                    if failSend { return false }
                    sent.append(pkt)
                    return true
                },
                onInput: { _, _ in },
                onStateChange: { _ in },
                log: { _ in },
                sleepMicros: { _ in }
            )

            var now = 10.0
            proc.handleAttached(now: now)
            var settings = NativeHIDSettings(
                deadzone: 0.2,
                stickMode: "4dir",
                idleSleepMinutes: 0.2, // 12s for fast randomized coverage
                idleSleepIMUEnabled: nextInt(4) != 0,
                idleSleepBuzzEnabled: nextInt(2) == 0
            )
            let isTilted = nextInt(2) == 0
            let tremorAmp = Double(nextInt(14))
            var slept = false

            for step in 0..<260 {
                now += 0.05
                if step == 40 && nextInt(5) == 0 {
                    settings.idleSleepIMUEnabled.toggle()
                }
                if step == 80 && nextInt(5) == 0 {
                    settings.idleSleepMinutes = (nextInt(2) == 0) ? 0.0 : 0.2
                }
                failSend = (nextInt(40) == 0)

                let pressBtn: UInt8 = (step == 150 && nextInt(4) == 0) ? (1 << 3) : 0
                let frames = (0..<3).map { k -> JoyConProtocol.IMUSample in
                    let ft = now + Double(k) * 0.005
                    let az: Double = isTilted ? 3355.0 : 4096.0
                    let ax: Double = isTilted ? 2349.0 : 0.0
                    return JoyConProtocol.IMUSample(
                        ax: clampI16(ax + Double(nextInt(9) - 4)),
                        ay: clampI16(Double(nextInt(9) - 4)),
                        az: clampI16(az + Double(nextInt(9) - 4)),
                        gx: clampI16(tremorAmp * sin(2.0 * .pi * 5.0 * ft) + Double(nextInt(5) - 2)),
                        gy: clampI16(Double(nextInt(5) - 2)),
                        gz: clampI16(Double(nextInt(5) - 2))
                    )
                }
                let pkt = makeIMUPacket(frames: frames, buttonByte3: pressBtn)
                slept = pkt.withUnsafeBufferPointer { proc.processReport($0, settings: settings, now: now) }
                if step % 3 == 0 && !slept {
                    _ = proc.tick(now: now, settings: settings)
                }

                // Core invariants: monitoring state NEVER leaves IMU or vibration enabled.
                if proc.sleepPhaseLabel == "monitoring" {
                    try assertTrue(!proc.isIMUEnabled, "trial \(trial) step \(step): IMU leaked in monitoring")
                    if !proc.hasActiveBuzz {
                        try assertTrue(!proc.isVibrationEnabled, "trial \(trial) step \(step): vibration 0x48 leaked in monitoring")
                    }
                }
                if slept {
                    try assertTrue(!proc.isIMUEnabled && !proc.isVibrationEnabled && proc.asleep, "trial \(trial): slept with IMU or vibration still on")
                    let lastSub = sent.last { $0.first == 0x01 }
                    try assertTrue(lastSub != nil && lastSub![10] == 0x06, "trial \(trial): last subcmd before sleep wasn't 0x06")
                    break
                }
            }
            if !slept {
                proc.handleDetached(isSleep: false, now: now)
                try assertTrue(!proc.isIMUEnabled && !proc.isVibrationEnabled && proc.sleepPhaseLabel == "monitoring",
                               "trial \(trial): detach left IMU, vibration, or sleepPhase dirty")
            }
        }
        print("  ok   100 randomized IMU + warning-rescue traces (zero IMU leaks, clean transitions)")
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
        var logs: [String] = []
        let proc = JoyConDeviceProcessor(
            side: .right,
            mapper: mapper,
            sendReport: { sentReports.append($0); return true },
            onInput: { uiInputs.append(($0, $1)) },
            onStateChange: { statuses.append($0) },
            log: { logs.append($0) }
        )
        proc.handleAttached(now: now)
        try assertTrue(sentReports.count == 5, "expected 0x03, 0x48[00], 0x08, 0x02 & 0x30 init subcommands, got \(sentReports.count)")
        try assertTrue(sentReports[0][10] == 0x03 && sentReports[0][11] == 0x30, "expected 0x03 0x30")
        try assertTrue(sentReports[1][10] == 0x48 && sentReports[1][11] == 0x00, "expected 0x48 0x00 vibration off by default (JH-05)")
        try assertTrue(sentReports[2][10] == 0x08 && sentReports[2][11] == 0x00, "expected 0x08 0x00 clear low-power")
        try assertTrue(sentReports[3][10] == 0x02, "expected 0x02 request device info")
        try assertTrue(sentReports[4][10] == 0x30 && sentReports[4][11] == 0x01, "expected 0x30 0x01 player LED solid")
        try assertTrue(!proc.isVibrationEnabled, "vibration must stay disabled after init")

        // Verify init retry before first 0x30 does NOT resend 0x48, 0x08, or 0x02 (zero SPI wear, vibration stays off)
        let beforeRetry = sentReports.count
        _ = proc.tick(now: now + 0.9)
        let retryPackets = Array(sentReports.dropFirst(beforeRetry))
        try assertTrue(retryPackets.count == 2
                       && retryPackets[0][10] == 0x03
                       && retryPackets[1][10] == 0x30
                       && !retryPackets.contains(where: { $0[10] == 0x48 || $0[10] == 0x08 || $0[10] == 0x02 }),
                       "init retry should resend 0x03/0x30 only, without 0x48/0x08/0x02")

        // Feed an 0x21 Device Info reply (subcmd 0x02) carrying button A down & battery level 3:
        // must parse firmware fingerprint ONCE AND still dispatch button press cleanly!
        var reply02 = [UInt8](repeating: 0, count: 49)
        reply02[0] = 0x21; reply02[2] = 0x60; reply02[3] = 1 << 3 // A pressed, battery 3
        reply02[9] = 0x00; reply02[10] = 0x08; reply02[11] = 0x80
        reply02[13] = 0x82; reply02[14] = 0x02 // ACK for subcmd 0x02
        reply02[15] = 4; reply02[16] = 33; reply02[17] = 0x02 // fw 4.33, Joy-Con(R)
        reply02[19] = 0x98; reply02[20] = 0xB6; reply02[21] = 0xE9
        reply02[22] = 0xAA; reply02[23] = 0xBB; reply02[24] = 0xCC
        reply02[26] = 0x01
        let parsedInfo = JoyConProtocol.parseDeviceInfoReply(from: reply02)
        try assertTrue(parsedInfo?.firmwareVersion == "4.33"
                       && parsedInfo?.controllerTypeLabel == "Joy-Con(R)"
                       && parsedInfo?.macSuffix == "AA:BB:CC",
                       "device info reply parse mismatch: \(String(describing: parsedInfo))")
        reply02.withUnsafeBufferPointer { _ = proc.processReport($0, settings: NativeHIDSettings(), now: now) }
        try assertTrue(logs.contains(where: { $0.contains("device info: fw=4.33 type=Joy-Con(R) mac=..:AA:BB:CC") }),
                       "missing device info diagnostic log")
        try assertTrue(uiInputs.contains(where: { $0.0 == "A" && $0.1 == "down" }),
                       "0x21 reply failed to dispatch button A down")

        // Standard 0x30 packet continues holding A
        var pkt = [UInt8](repeating: 0, count: 49)
        pkt[0] = 0x30; pkt[2] = 0x60; pkt[3] = 1 << 3
        pkt[9] = 0x00; pkt[10] = 0x08; pkt[11] = 0x80
        pkt.withUnsafeBufferPointer { _ = proc.processReport($0, settings: NativeHIDSettings(), now: now) }
        try assertTrue(statuses.last?.connected == true && statuses.last?.batteryLevel == 3, "status not updated")

        // Hold past long-press (shift+enter throws), then controller disconnects externally mid-hold.
        now += 0.5
        pkt.withUnsafeBufferPointer { _ = proc.processReport($0, settings: NativeHIDSettings(), now: now) }
        proc.handleDetached(isSleep: false, externalDisconnect: true, now: now + 12.0)
        try assertTrue(out.discreteActions.count == 1 && out.discreteActions[0].1 == "shift+enter",
                       "disconnect cleanup misfired: \(out.discreteActions)")
        try assertTrue(uiInputs.contains(where: { $0.0 == "A" && $0.1 == "up" }), "UI up observer missing")
        try assertTrue(statuses.last?.connected == false, "status did not disconnect")
        try assertTrue(logs.contains(where: { $0.contains("disconnected by controller/OS") && $0.contains("since last host write") }),
                       "missing external disconnect audit log with host-write timestamp")

        // Trigger non-blocking buzz and verify paired 0x48 [0x01] -> 0x10 buzz -> 0x10 neutral -> 0x48 [0x00] (JH-05),
        // then verify 45s keep-alive sends ONLY read-only 0x02 (never resends 0x30) and respects keep_alive_enabled=false.
        now += 20.0
        proc.handleAttached(now: now)
        var idlePkt = pkt
        idlePkt[3] = 0
        let noSleepKAOn = NativeHIDSettings(deadzone: 0.2, stickMode: "4dir", idleSleepMinutes: 0.0,
                                            idleSleepIMUEnabled: false, idleSleepBuzzEnabled: false,
                                            keepAliveEnabled: true)
        idlePkt.withUnsafeBufferPointer { _ = proc.processReport($0, settings: noSleepKAOn, now: now) }
        let beforeBuzz = sentReports.count
        proc.triggerBuzz(long: false, now: now)
        let buzzStartPkts = Array(sentReports.dropFirst(beforeBuzz))
        try assertTrue(buzzStartPkts.count == 2
                       && buzzStartPkts[0][0] == 0x01 && buzzStartPkts[0][10] == 0x48 && buzzStartPkts[0][11] == 0x01
                       && buzzStartPkts[1][0] == 0x10 && Array(buzzStartPkts[1][2..<10]) == JoyConProtocol.buzzRumble,
                       "buzz start must send 0x48 [0x01] then 0x10 buzzRumble (JH-05)")
        try assertTrue(proc.isVibrationEnabled, "vibration flag should be active while buzzing")
        now += 0.06
        proc.tick(now: now, settings: noSleepKAOn)
        let buzzStopPkts = Array(sentReports.dropFirst(beforeBuzz + 2))
        try assertTrue(buzzStopPkts.count == 2
                       && buzzStopPkts[0][0] == 0x10 && Array(buzzStopPkts[0][2..<10]) == JoyConProtocol.neutralRumble
                       && buzzStopPkts[1][0] == 0x01 && buzzStopPkts[1][10] == 0x48 && buzzStopPkts[1][11] == 0x00,
                       "buzz stop must send 0x10 neutralRumble then 0x48 [0x00] (JH-05)")
        try assertTrue(!proc.isVibrationEnabled, "vibration flag must return to false immediately after buzz")

        // Advance 3 consecutive 46s cycles with keep_alive_enabled=true:
        // every keep-alive MUST be read-only 0x02 and NEVER resend 0x30 (Player Lights).
        for cycle in 1...3 {
            let beforeKA = sentReports.count
            now += 46.0
            idlePkt.withUnsafeBufferPointer { _ = proc.processReport($0, settings: noSleepKAOn, now: now) }
            let kaPkts = Array(sentReports.dropFirst(beforeKA))
            try assertTrue(kaPkts.count == 1
                           && kaPkts[0][0] == 0x01
                           && kaPkts[0][10] == JoyConProtocol.subcmdRequestDeviceInfo,
                           "keep-alive cycle \(cycle) must send only 0x02, got \(kaPkts.map { $0.prefix(12) })")
            try assertTrue(!kaPkts.contains(where: { $0[0] == 0x01 && $0[10] == JoyConProtocol.subcmdSetPlayerLights }),
                           "keep-alive cycle \(cycle) must NEVER resend 0x30 (JH-05)")
        }

        // Hot-reload keep_alive_enabled=false: neither processReport nor tick may emit any packet!
        let noSleepKAOff = NativeHIDSettings(deadzone: 0.2, stickMode: "4dir", idleSleepMinutes: 0.0,
                                             idleSleepIMUEnabled: false, idleSleepBuzzEnabled: false,
                                             keepAliveEnabled: false)
        let beforeDisabled = sentReports.count
        now += 100.0
        idlePkt.withUnsafeBufferPointer { _ = proc.processReport($0, settings: noSleepKAOff, now: now) }
        _ = proc.tick(now: now + 0.5, settings: noSleepKAOff)
        try assertTrue(sentReports.count == beforeDisabled,
                       "keep_alive_enabled=false emitted \(sentReports.count - beforeDisabled) unexpected packets (JH-05)")
        print("  ok   JH-05 on-demand 0x48 vibration, read-only 0x02 keepalive, keep_alive_enabled=false & disconnect audit")
    }

    static func testCallbackBridgeSafetyAndLateReports(_ config: [String: Any]) throws {
        // JH-01 regression: permanent per-side HIDInputCallbackBridge keeps exact
        // matching opaqueContext pointer & valid rawBuffer across detach/reattach,
        // and safely drops late in-flight reports delivered after sleep/detach.
        let bridge = HIDInputCallbackBridge(side: .right)
        let regContext = bridge.opaqueContext
        var receivedCount = 0
        let gen1 = bridge.activate { _, _, _ in receivedCount += 1 }
        var sampleReport = [UInt8](repeating: 0, count: 49)
        sampleReport[0] = 0x30

        sampleReport.withUnsafeMutableBufferPointer { buf in
            bridge.deliver(reportID: 0x30, ptr: buf.baseAddress!, length: buf.count)
        }
        try assertTrue(receivedCount == 1, "active bridge did not deliver report")

        // Simulate sleep detach: verify exact same non-nil context pointer is used
        // for unregistration, then deliver a late in-flight 0x30 packet.
        let unregContext = bridge.opaqueContext
        try assertTrue(regContext == unregContext, "unregister context pointer drifted from register pointer")
        bridge.deactivate(expectedGeneration: gen1)
        try assertTrue(bridge.activeGeneration == nil, "bridge remained active after deactivate")

        sampleReport.withUnsafeMutableBufferPointer { buf in
            // Late report arrives 99ms after sleep: must be ignored safely, never crash.
            bridge.deliver(reportID: 0x30, ptr: buf.baseAddress!, length: buf.count)
        }
        try assertTrue(receivedCount == 1, "late report after sleep/detach invoked stale handler")

        // Simulate manual wake reattach (gen2), then stale gen1 cleanup must NOT deactivate gen2.
        var gen2Count = 0
        let gen2 = bridge.activate { _, _, _ in gen2Count += 1 }
        try assertTrue(gen2 != gen1, "generation did not advance on reattach")
        bridge.deactivate(expectedGeneration: gen1) // stale cleanup
        sampleReport.withUnsafeMutableBufferPointer { buf in
            bridge.deliver(reportID: 0x30, ptr: buf.baseAddress!, length: buf.count)
        }
        try assertTrue(gen2Count == 1, "stale gen1 deactivate killed newly woken gen2 session")
        bridge.deactivate(expectedGeneration: gen2)

        // Verify NativeJoyConHIDManager start -> synchronous stop lifecycle completes cleanly.
        let cg = NoopCGEventEmitter()
        let out = InProcessKeyOutput(emitter: cg, synchronous: true)
        let leftMapper = NativeKeyMapper(side: .left, config: config, output: out, keyRepeatProvider: { (0.375, 0.09) })
        let rightMapper = NativeKeyMapper(side: .right, config: config, output: out, keyRepeatProvider: { (0.375, 0.09) })
        let mgr = NativeJoyConHIDManager(
            leftMapper: leftMapper,
            rightMapper: rightMapper,
            settings: NativeHIDSettings(),
            onInput: { _, _ in },
            onStatusChange: { _, _ in },
            log: { _ in }
        )
        mgr.start()
        mgr.stop()
        print("  ok   JH-01 IOKit callback bridge context parity, late-report safety & sync stop")
    }

    static func testInputFocusCandidateSelection() throws {
        let win = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let topHeaderSearch = InputFocus.CandidateDescriptor(
            role: kAXTextFieldRole as String,
            subrole: nil,
            hintText: "",
            frame: CGRect(x: 20, y: 154, width: 246, height: 31)
        )
        let explicitSearch = InputFocus.CandidateDescriptor(
            role: kAXTextFieldRole as String,
            subrole: kAXSearchFieldSubrole as String,
            hintText: "Search",
            frame: CGRect(x: 20, y: 600, width: 400, height: 40)
        )
        let chatComposer = InputFocus.CandidateDescriptor(
            role: kAXTextAreaRole as String,
            subrole: nil,
            hintText: "Ask anything",
            frame: CGRect(x: 820, y: 760, width: 560, height: 92)
        )

        // 1. Antigravity/Electron with both top narrow box and bottom composer -> picks bottom composer
        let idx1 = InputFocus.selectBestCandidateIndex(
            from: [topHeaderSearch, explicitSearch, chatComposer],
            windowFrame: win,
            isWebLikeApp: true
        )
        try assertTrue(idx1 == 2, "failed to pick bottom chat composer over top narrow field: \(String(describing: idx1))")

        // 2. Antigravity/Electron when ONLY top 246x31@154 field exists -> returns nil (refuses search misfire!)
        let idx2 = InputFocus.selectBestCandidateIndex(
            from: [topHeaderSearch, explicitSearch],
            windowFrame: win,
            isWebLikeApp: true
        )
        try assertTrue(idx2 == nil, "web/Electron window misfired onto top-bar 246x31 field: \(String(describing: idx2))")

        // 3. Explicit search-keyword single-line field rejected even in native app
        let keywordSearch = InputFocus.CandidateDescriptor(
            role: kAXTextFieldRole as String,
            subrole: nil,
            hintText: "搜索文件",
            frame: CGRect(x: 20, y: 500, width: 360, height: 32)
        )
        let idx3 = InputFocus.selectBestCandidateIndex(
            from: [keywordSearch],
            windowFrame: win,
            isWebLikeApp: false
        )
        try assertTrue(idx3 == nil, "Chinese search field was not filtered out")

        // 4. Native small dialog single-line TextField still works normally
        let smallDialogWin = CGRect(x: 200, y: 200, width: 420, height: 220)
        let dialogField = InputFocus.CandidateDescriptor(
            role: kAXTextFieldRole as String,
            subrole: nil,
            hintText: "Name",
            frame: CGRect(x: 230, y: 260, width: 240, height: 28)
        )
        let idx4 = InputFocus.selectBestCandidateIndex(
            from: [dialogField],
            windowFrame: smallDialogWin,
            isWebLikeApp: false
        )
        try assertTrue(idx4 == 0, "native small dialog text field was wrongly rejected")

        // 5. JoyHarness onboarding multi-line practice input (AXTextArea) selected cleanly
        let onboardingWin = CGRect(x: 100, y: 100, width: 720, height: 560)
        let practiceBox = InputFocus.CandidateDescriptor(
            role: kAXTextAreaRole as String,
            subrole: nil,
            hintText: "",
            frame: CGRect(x: 140, y: 420, width: 640, height: 84)
        )
        let idx5 = InputFocus.selectBestCandidateIndex(
            from: [practiceBox],
            windowFrame: onboardingWin,
            isWebLikeApp: false
        )
        try assertTrue(idx5 == 0, "onboarding practice text area was wrongly rejected")
        print("  ok   JH-02 InputFocus Electron/Antigravity candidate ranking & search-box guard")
    }

    static func testAppSwitchExplicitModifierFlags(_ config: [String: Any]) throws {
        final class FlagRecordingEmitter: KeyboardEventEmitting {
            struct Event { let key: String; let down: Bool; let flags: CGEventFlags }
            var events: [Event] = []
            func setKey(_ key: String, down: Bool) throws {
                events.append(Event(key: key, down: down, flags: []))
            }
            func setKey(_ key: String, down: Bool, adding flags: CGEventFlags) throws {
                events.append(Event(key: key, down: down, flags: flags))
            }
            func typeText(_ text: String) throws {}
        }

        let emitter = FlagRecordingEmitter()
        let out = InProcessKeyOutput(emitter: emitter, synchronous: true)
        var now: TimeInterval = 1.0
        var customConfig = config
        customConfig["app_switch_mode_timeout"] = 3.0
        let mapper = NativeKeyMapper(
            side: .right,
            config: customConfig,
            output: out,
            clock: { now },
            sleepMicros: { _ in },
            keyRepeatProvider: { (0.375, 0.09) }
        )
        // Enter app_switch_mode via long press Y on shipped mapping.
        try mapper.buttonDown("Y")
        now += 0.45
        try mapper.poll()

        let tabEvents = emitter.events.filter { $0.key == "tab" }
        try assertTrue(tabEvents.count == 2, "expected tab down+up on app_switch_mode entry, got \(tabEvents.count)")
        for ev in tabEvents {
            try assertTrue(ev.flags.contains(.maskCommand), "entry tab event must carry .maskCommand (JH-06), got \(ev.flags.rawValue)")
        }

        // Reverse step via stick left should carry both Command and Shift.
        emitter.events.removeAll()
        try mapper.stickDirection("left")
        let revTabs = emitter.events.filter { $0.key == "tab" }
        try assertTrue(revTabs.count == 2, "expected reverse tab down+up")
        for ev in revTabs {
            try assertTrue(ev.flags.contains(.maskCommand) && ev.flags.contains(.maskShift),
                           "reverse app switch tab must carry Cmd+Shift (JH-06), got \(ev.flags.rawValue)")
        }

        // Release Y, then advance past app_switch_mode_timeout so cmd is released.
        try mapper.buttonUp("Y")
        now += 3.2
        try mapper.poll()
        emitter.events.removeAll()
        try out.tap("tab", durationMs: 1)
        let plainTabs = emitter.events.filter { $0.key == "tab" }
        try assertTrue(plainTabs.count == 2 && plainTabs.allSatisfy { !$0.flags.contains(.maskCommand) },
                       "plain tab after exiting app_switch_mode must not carry .maskCommand")
        print("  ok   JH-06 app_switch_mode explicit Cmd / Cmd+Shift CGEvent flags")
    }

    static func testSilenceVibration(_ config: [String: Any]) throws {
        var sentReports: [[UInt8]] = []
        let cg = NoopCGEventEmitter()
        let out = InProcessKeyOutput(emitter: cg, synchronous: true)
        let mapper = NativeKeyMapper(side: .right, config: config, output: out, keyRepeatProvider: { (0.375, 0.09) })
        let proc = JoyConDeviceProcessor(
            side: .right,
            mapper: mapper,
            sendReport: { bytes in
                sentReports.append(bytes)
                return true
            },
            onInput: { _, _ in },
            onStateChange: { _ in },
            log: { _ in }
        )
        proc.handleAttached(now: 1.0)
        // Start a buzz, then force silence (JH-07 emergency stop).
        proc.triggerBuzz(long: true, now: 2.0)
        sentReports.removeAll()
        proc.silenceVibration(now: 2.05)

        try assertTrue(sentReports.count == 2, "silenceVibration must emit 0x10 neutral + 0x48 [0x00], got \(sentReports.count)")
        let rumble = sentReports[0]
        try assertTrue(rumble[0] == 0x10 && Array(rumble[2..<10]) == JoyConProtocol.neutralRumble,
                       "first report must be neutral 0x10 rumble, got \(rumble)")
        let disable = sentReports[1]
        try assertTrue(disable[0] == 0x01 && disable[10] == JoyConProtocol.subcmdEnableVibration && disable[11] == 0x00,
                       "second report must be 0x48 [0x00], got \(disable)")

        // Calling silenceVibration again even when already disabled must still force both packets.
        sentReports.removeAll()
        proc.silenceVibration(now: 3.0)
        try assertTrue(sentReports.count == 2, "repeated silenceVibration must force-send both packets")
        print("  ok   silenceVibration emits 0x10 neutral + 0x48 [0x00] (JH-07)")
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
