import Foundation

/// Pure Nintendo Switch Joy-Con HID protocol definitions, zero-allocation report
/// decoders, stick deadzone/direction math, battery decoding, and multi-round
/// pre-sleep IMU motion detection.
///
/// Byte offsets and bit masks match Nintendo's standard 0x30 input report and
/// `src/side_button_reader.py` bit-for-bit.
enum JoyConProtocol {
    static let vendorID: Int = 0x057E
    static let productIDLeft: Int = 0x2006
    static let productIDRight: Int = 0x2007

    static let standardInputReportID: UInt8 = 0x30
    static let subcmdReplyInputReportID: UInt8 = 0x21
    static let outputSubcommandReportID: UInt8 = 0x01
    static let outputRumbleOnlyReportID: UInt8 = 0x10

    static let subcmdRequestDeviceInfo: UInt8 = 0x02
    static let subcmdSetReportMode: UInt8 = 0x03
    static let subcmdSetHCIState: UInt8 = 0x06
    static let subcmdSetLowPowerState: UInt8 = 0x08
    static let subcmdSetPlayerLights: UInt8 = 0x30
    static let subcmdEnableIMU: UInt8 = 0x40
    static let subcmdEnableVibration: UInt8 = 0x48
    static let hciStateSleep: UInt8 = 0x00
    /// Lower nibble = solid ON (bit 0 = Player LED 1), upper nibble = flashing (0).
    static let playerLightSolidOne: UInt8 = 0x01
    static let keepAliveIntervalSeconds: TimeInterval = 45.0

    static let outputReportLength = 49
    static let snapbackFrames = 2

    static let neutralRumble: [UInt8] = [0x00, 0x01, 0x40, 0x40, 0x00, 0x01, 0x40, 0x40]
    static let buzzRumble: [UInt8] = [0x00, 0x01, 0x40, 0x60, 0x00, 0x01, 0x40, 0x60]

    static let shortBuzzSeconds: TimeInterval = 0.05
    static let warningBuzzSeconds: TimeInterval = 0.12
    static let warningSettleSeconds: TimeInterval = 0.35
    static let warningRescueWindowSeconds: TimeInterval = 4.5
    static let longBuzzSeconds: TimeInterval = 0.28
    static let sleepBuzzSettleSeconds: TimeInterval = 0.12

    static let preSleepIMULeadSeconds: TimeInterval = 20.0
    static let imuCheckRounds = 3
    static let imuWarmupSeconds: TimeInterval = 0.20
    static let imuSubWindowSeconds: TimeInterval = 0.40
    static let tiltAngleThresholdDegrees: Double = 12.0
    static let tiltBoostMaxIdleMultiplier: Double = 2.5

    // LSM6DS3H (±8G / ±2000 dps) 180Hz windowed thresholds separating flat-desk
    // thermal noise (gyro_std ~1-2.5, accel_std ~3-6) from quiet handheld tremor
    // and slow breathing/wrist drift while remaining immune to single desk bumps.
    static let imuFlatGyroStdThreshold: Double = 4.2
    static let imuFlatAccelStdThreshold: Double = 15.0
    static let imuFlatDriftGyroThreshold: Double = 7.5
    static let imuFlatDriftAccelThreshold: Double = 20.0

    static let imuTiltedGyroStdThreshold: Double = 3.4
    static let imuTiltedAccelStdThreshold: Double = 12.0
    static let imuTiltedDriftGyroThreshold: Double = 5.5
    static let imuTiltedDriftAccelThreshold: Double = 14.0

    static let imuGrossGyroStdThreshold: Double = 60.0
    static let imuGrossAccelStdThreshold: Double = 200.0
    static let imuRescueTwitchGyroRange: Int32 = 90
    static let imuRescueTwitchAccelRange: Int32 = 260

    static let postSleepGraceSeconds: TimeInterval = 20.0
    static let inputReportTimeoutSeconds: TimeInterval = 4.0
    static let staleReportTimeoutSeconds: TimeInterval = 3.0

    struct ButtonSpec: Sendable {
        let bitIndex: Int
        let name: String
        let byteIndex: Int
        let mask: UInt8
    }

    /// Ordered alphabetically by button name so iterating set bits matches
    /// Python's `sorted(pressed)` / `sorted(released)` deterministically.
    static let rightButtons: [ButtonSpec] = [
        ButtonSpec(bitIndex: 0, name: "A", byteIndex: 3, mask: 1 << 3),
        ButtonSpec(bitIndex: 1, name: "B", byteIndex: 3, mask: 1 << 2),
        ButtonSpec(bitIndex: 2, name: "Home", byteIndex: 4, mask: 1 << 4),
        ButtonSpec(bitIndex: 3, name: "Plus", byteIndex: 4, mask: 1 << 1),
        ButtonSpec(bitIndex: 4, name: "R", byteIndex: 3, mask: 1 << 6),
        ButtonSpec(bitIndex: 5, name: "RStick", byteIndex: 4, mask: 1 << 2),
        ButtonSpec(bitIndex: 6, name: "SL", byteIndex: 3, mask: 1 << 5),
        ButtonSpec(bitIndex: 7, name: "SR", byteIndex: 3, mask: 1 << 4),
        ButtonSpec(bitIndex: 8, name: "X", byteIndex: 3, mask: 1 << 1),
        ButtonSpec(bitIndex: 9, name: "Y", byteIndex: 3, mask: 1 << 0),
        ButtonSpec(bitIndex: 10, name: "ZR", byteIndex: 3, mask: 1 << 7),
    ]

    /// Left Joy-Con D-pad maps to right-hand diamond names (Up=X, Right=A, Down=B, Left=Y).
    static let leftButtons: [ButtonSpec] = [
        ButtonSpec(bitIndex: 0, name: "A", byteIndex: 5, mask: 1 << 2),
        ButtonSpec(bitIndex: 1, name: "B", byteIndex: 5, mask: 1 << 0),
        ButtonSpec(bitIndex: 2, name: "Capture", byteIndex: 4, mask: 1 << 5),
        ButtonSpec(bitIndex: 3, name: "L", byteIndex: 5, mask: 1 << 6),
        ButtonSpec(bitIndex: 4, name: "LStick", byteIndex: 4, mask: 1 << 3),
        ButtonSpec(bitIndex: 5, name: "Minus", byteIndex: 4, mask: 1 << 0),
        ButtonSpec(bitIndex: 6, name: "SL", byteIndex: 5, mask: 1 << 5),
        ButtonSpec(bitIndex: 7, name: "SR", byteIndex: 5, mask: 1 << 4),
        ButtonSpec(bitIndex: 8, name: "X", byteIndex: 5, mask: 1 << 1),
        ButtonSpec(bitIndex: 9, name: "Y", byteIndex: 5, mask: 1 << 3),
        ButtonSpec(bitIndex: 10, name: "ZL", byteIndex: 5, mask: 1 << 7),
    ]

    enum Side: String, Sendable, CaseIterable {
        case left = "L"
        case right = "R"

        var productID: Int {
            self == .left ? JoyConProtocol.productIDLeft : JoyConProtocol.productIDRight
        }

        var profileName: String {
            self == .left ? "single_left" : "single_right"
        }

        var stickByteOffset: Int {
            self == .left ? 6 : 9
        }

        var buttons: [ButtonSpec] {
            self == .left ? JoyConProtocol.leftButtons : JoyConProtocol.rightButtons
        }
    }

    /// Zero-allocation extraction of pressed button bitmask from a standard 0x30 report.
    @inline(__always)
    static func extractButtonMask(from report: UnsafeBufferPointer<UInt8>, side: Side) -> UInt16 {
        var mask: UInt16 = 0
        let count = report.count
        for spec in side.buttons {
            if count > spec.byteIndex && (report[spec.byteIndex] & spec.mask) != 0 {
                mask |= UInt16(1 << spec.bitIndex)
            }
        }
        return mask
    }

    static func extractButtonMask(from bytes: [UInt8], side: Side) -> UInt16 {
        bytes.withUnsafeBufferPointer { extractButtonMask(from: $0, side: side) }
    }

    /// Unpack 12-bit-per-axis analog stick (bytes 6..8 for L, 9..11 for R).
    @inline(__always)
    static func extractStick(from report: UnsafeBufferPointer<UInt8>, side: Side) -> (x: Int, y: Int)? {
        let offset = side.stickByteOffset
        guard report.count >= offset + 3 else { return nil }
        let lo = Int(report[offset])
        let mid = Int(report[offset + 1])
        let hi = Int(report[offset + 2])
        let x = lo | ((mid & 0x0F) << 8)
        let y = (mid >> 4) | (hi << 4)
        return (x, y)
    }

    static func extractStick(from bytes: [UInt8], side: Side) -> (x: Int, y: Int)? {
        bytes.withUnsafeBufferPointer { extractStick(from: $0, side: side) }
    }

    /// Decode Joy-Con's 4-bit power nibble from byte 2 >> 4.
    @inline(__always)
    static func decodeBattery(nibble: UInt8) -> (status: String, level: Int) {
        guard nibble <= 0x09 else { return ("unknown", -1) }
        let level = min(Int(nibble >> 1), 4)
        return ((nibble & 0x01) != 0 ? "charging" : "discharging", level)
    }

    /// Circular deadzone filter with guards for zero-magnitude, NaN/Inf, and deadzone >= 1.
    @inline(__always)
    static func applyDeadzone(x: Double, y: Double, deadzone: Double) -> (Double, Double) {
        guard x.isFinite, y.isFinite, deadzone.isFinite, deadzone < 1.0 else {
            return (0.0, 0.0)
        }
        let dz = max(0.0, deadzone)
        let magnitude = hypot(x, y)
        if magnitude == 0.0 || magnitude < dz {
            return (0.0, 0.0)
        }
        let scale = min((magnitude - dz) / (1.0 - dz), 1.0)
        return (x / magnitude * scale, y / magnitude * scale)
    }

    /// Map filtered stick vector to cardinal (`4dir`) or 8-way (`8dir`) direction name.
    @inline(__always)
    static func stickDirection(x: Double, y: Double, mode: String = "4dir") -> String? {
        guard x.isFinite, y.isFinite else { return nil }
        let magnitude = hypot(x, y)
        if magnitude < 0.1 { return nil }
        var angle = atan2(y, x) * (180.0 / .pi)
        // Normalize to [-180, 180)
        angle = (angle + 180.0).truncatingRemainder(dividingBy: 360.0)
        if angle < 0 { angle += 360.0 }
        angle -= 180.0

        if mode == "4dir" {
            if angle >= -135.0 && angle < -45.0 { return "up" }
            if angle >= -45.0 && angle < 45.0 { return "right" }
            if angle >= 45.0 && angle < 135.0 { return "down" }
            return "left"
        }
        if angle < -157.5 { return "left" }
        if angle < -112.5 { return "up-left" }
        if angle < -67.5 { return "up" }
        if angle < -22.5 { return "up-right" }
        if angle < 22.5 { return "right" }
        if angle < 67.5 { return "down-right" }
        if angle < 112.5 { return "down" }
        if angle < 157.5 { return "down-left" }
        return "left"
    }

    struct IMUSample: Equatable, Sendable {
        let ax: Int16
        let ay: Int16
        let az: Int16
        let gx: Int16
        let gy: Int16
        let gz: Int16
    }

    @inline(__always)
    static func extractIMUSample(from report: UnsafeBufferPointer<UInt8>, frameIndex: Int = 0) -> IMUSample? {
        guard frameIndex >= 0, frameIndex < 3 else { return nil }
        let base = 13 + frameIndex * 12
        guard report.count >= base + 12 else { return nil }
        @inline(__always)
        func i16(_ index: Int) -> Int16 {
            let lo = UInt16(report[index])
            let hi = UInt16(report[index + 1])
            return Int16(bitPattern: lo | (hi << 8))
        }
        return IMUSample(
            ax: i16(base), ay: i16(base + 2), az: i16(base + 4),
            gx: i16(base + 6), gy: i16(base + 8), gz: i16(base + 10)
        )
    }

    static func extractIMUSample(from bytes: [UInt8], frameIndex: Int = 0) -> IMUSample? {
        bytes.withUnsafeBufferPointer { extractIMUSample(from: $0, frameIndex: frameIndex) }
    }

    /// Zero-allocation iteration over all valid IMU frames in a 0x30 packet
    /// (up to 3 consecutive 6-axis samples at offsets 13, 25, 37 = 180Hz).
    @inline(__always)
    @discardableResult
    static func forEachIMUSample(
        in report: UnsafeBufferPointer<UInt8>,
        _ body: (IMUSample) -> Void
    ) -> Int {
        var count = 0
        if let s0 = extractIMUSample(from: report, frameIndex: 0) {
            body(s0)
            count = 1
            if let s1 = extractIMUSample(from: report, frameIndex: 1) {
                body(s1)
                count = 2
                if let s2 = extractIMUSample(from: report, frameIndex: 2) {
                    body(s2)
                    count = 3
                }
            }
        }
        return count
    }

    static func extractIMUSamples(from bytes: [UInt8]) -> [IMUSample] {
        var result: [IMUSample] = []
        result.reserveCapacity(3)
        bytes.withUnsafeBufferPointer { buf in
            _ = forEachIMUSample(in: buf) { result.append($0) }
        }
        return result
    }

    /// Hardware fingerprint returned by subcommand 0x02 (Request Device Info)
    /// inside an 0x21 input report (bytes 15..26).
    struct DeviceInfo: Equatable, Sendable {
        let firmwareMajor: UInt8
        let firmwareMinor: UInt8
        let controllerType: UInt8
        let macBytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)
        let spiColors: UInt8

        static func == (lhs: DeviceInfo, rhs: DeviceInfo) -> Bool {
            lhs.firmwareMajor == rhs.firmwareMajor
                && lhs.firmwareMinor == rhs.firmwareMinor
                && lhs.controllerType == rhs.controllerType
                && lhs.macBytes.0 == rhs.macBytes.0
                && lhs.macBytes.1 == rhs.macBytes.1
                && lhs.macBytes.2 == rhs.macBytes.2
                && lhs.macBytes.3 == rhs.macBytes.3
                && lhs.macBytes.4 == rhs.macBytes.4
                && lhs.macBytes.5 == rhs.macBytes.5
                && lhs.spiColors == rhs.spiColors
        }

        var firmwareVersion: String {
            String(format: "%u.%02u", firmwareMajor, firmwareMinor)
        }

        var controllerTypeLabel: String {
            switch controllerType {
            case 0x01: return "Joy-Con(L)"
            case 0x02: return "Joy-Con(R)"
            case 0x03: return "ProController"
            default: return String(format: "0x%02X", controllerType)
            }
        }

        var macSuffix: String {
            String(format: "%02X:%02X:%02X", macBytes.3, macBytes.4, macBytes.5)
        }

        var logDescription: String {
            String(
                format: "fw=%@ type=%@ mac=..:%@ spi_colors=0x%02X",
                firmwareVersion, controllerTypeLabel, macSuffix, spiColors
            )
        }
    }

    /// Zero-allocation parser for an 0x21 reply to subcommand 0x02 (Device Info).
    @inline(__always)
    static func parseDeviceInfoReply(from report: UnsafeBufferPointer<UInt8>) -> DeviceInfo? {
        guard report.count >= 27,
              report[0] == subcmdReplyInputReportID,
              (report[13] & 0x80) != 0,
              report[14] == subcmdRequestDeviceInfo else {
            return nil
        }
        return DeviceInfo(
            firmwareMajor: report[15],
            firmwareMinor: report[16],
            controllerType: report[17],
            macBytes: (report[19], report[20], report[21], report[22], report[23], report[24]),
            spiColors: report[26]
        )
    }

    static func parseDeviceInfoReply(from bytes: [UInt8]) -> DeviceInfo? {
        bytes.withUnsafeBufferPointer { parseDeviceInfoReply(from: $0) }
    }

    /// Fixed 49-byte Joy-Con subcommand output report.
    static func buildSubcommandReport(counter: UInt8, subcommand: UInt8, payload: [UInt8] = []) -> [UInt8] {
        var report = [UInt8](repeating: 0, count: outputReportLength)
        report[0] = outputSubcommandReportID
        report[1] = counter & 0x0F
        for i in 0..<8 { report[2 + i] = neutralRumble[i] }
        report[10] = subcommand
        let copyLen = min(payload.count, outputReportLength - 11)
        for i in 0..<copyLen { report[11 + i] = payload[i] }
        return report
    }

    /// 10-byte Joy-Con rumble-only output report.
    static func buildRumbleReport(counter: UInt8, rumble: [UInt8]) -> [UInt8] {
        var report = [UInt8](repeating: 0, count: 10)
        report[0] = outputRumbleOnlyReportID
        report[1] = counter & 0x0F
        for i in 0..<min(8, rumble.count) { report[2 + i] = rumble[i] }
        return report
    }

    enum IMUVerdict: Equatable, Sendable {
        case pending
        case active
        case idle
    }

    enum IMUCheckMode: Equatable, Sendable {
        /// Multi-round pre-sleep check: strict single-bump immunity.
        case preSleep
        /// Post-warning-buzz rescue window (after motor settle): catches both
        /// immediate reflexive wrist flicks and quiet handheld tremor/drift.
        case rescue
    }

    /// Single-line calibratable diagnostic summary emitted once per IMU check.
    struct IMUSummary: Equatable, Sendable {
        let verdict: IMUVerdict
        let reason: String
        let gyroRange: Int32
        let accelRange: Int32
        let maxGyroStd: Double
        let maxAccelStd: Double
        let driftGyroRange: Double
        let driftAccelRange: Double
        let tiltDegrees: Double
        let tiltBoostUsed: Bool
        let roundsCompleted: Int
        let totalSamples: Int
        let activeSubWindows: Int

        var logDescription: String {
            let verdictText: String
            switch verdict {
            case .active: verdictText = "active"
            case .idle: verdictText = "idle"
            case .pending: verdictText = "pending"
            }
            return String(
                format: "verdict=%@ reason=%@ gyro_range=%d accel_range=%d gyro_std=%.2f accel_std=%.2f drift_gyro=%.2f drift_accel=%.2f tilt_deg=%.1f tilt_boost=%@ active_win=%d rounds=%d samples=%d",
                verdictText,
                reason,
                gyroRange,
                accelRange,
                maxGyroStd,
                maxAccelStd,
                driftGyroRange,
                driftAccelRange,
                tiltDegrees,
                tiltBoostUsed ? "on" : "off",
                activeSubWindows,
                roundsCompleted,
                totalSamples
            )
        }
    }

    /// Full-rate (180Hz, all 3 frames per 0x30 packet) windowed IMU motion
    /// detector distinguishing flat-desk rest (even with single desk bumps)
    /// from quiet handheld physiological micro-tremor and slow wrist/breathing drift.
    struct PreSleepIMUChecker: Sendable {
        private struct AxisMeans: Sendable {
            let ax: Double
            let ay: Double
            let az: Double
            let gx: Double
            let gy: Double
            let gz: Double
        }

        private let rounds: Int
        private let roundSeconds: TimeInterval
        private let subWindowSeconds: TimeInterval
        private let warmupEndAt: TimeInterval
        private let mode: IMUCheckMode
        private let allowTiltBoost: Bool

        private var warmupCompleted: Bool
        private var finishedVerdict: IMUVerdict = .pending
        private var finalSummary: IMUSummary?

        private var roundStartedAt: TimeInterval
        private var quietRounds = 0
        private var samplesInRound = 0

        // Current sub-window online shifted statistics (zero alloc, no cancellation).
        private var subWindowStartedAt: TimeInterval
        private var subWindowIndex = 0
        private var subSamples = 0
        private var baseAx = 0.0, baseAy = 0.0, baseAz = 0.0
        private var baseGx = 0.0, baseGy = 0.0, baseGz = 0.0
        private var sumAx = 0.0, sumAy = 0.0, sumAz = 0.0
        private var sumGx = 0.0, sumGy = 0.0, sumGz = 0.0
        private var sqAx = 0.0, sqAy = 0.0, sqAz = 0.0
        private var sqGx = 0.0, sqGy = 0.0, sqGz = 0.0
        private var subMinAx: Int16 = 0, subMaxAx: Int16 = 0
        private var subMinAy: Int16 = 0, subMaxAy: Int16 = 0
        private var subMinAz: Int16 = 0, subMaxAz: Int16 = 0
        private var subMinGx: Int16 = 0, subMaxGx: Int16 = 0
        private var subMinGy: Int16 = 0, subMaxGy: Int16 = 0
        private var subMinGz: Int16 = 0, subMaxGz: Int16 = 0

        // Check-wide accumulators & diagnostic stats.
        private var totalSamples = 0
        private var totalSumAx = 0.0, totalSumAy = 0.0, totalSumAz = 0.0
        private var gMinAx: Int16 = 0, gMaxAx: Int16 = 0
        private var gMinAy: Int16 = 0, gMaxAy: Int16 = 0
        private var gMinAz: Int16 = 0, gMaxAz: Int16 = 0
        private var gMinGx: Int16 = 0, gMaxGx: Int16 = 0
        private var gMinGy: Int16 = 0, gMaxGy: Int16 = 0
        private var gMinGz: Int16 = 0, gMaxGz: Int16 = 0

        private var maxGyroStd = 0.0
        private var maxAccelStd = 0.0
        private var lastDriftGyro = 0.0
        private var lastDriftAccel = 0.0

        private var meanHistory: [AxisMeans] = []
        private var activeInRound = 0
        private var firstActiveInRound = -1
        private var lastActiveInRound = -1
        private var activeTotal = 0
        private var firstActiveTotal = -1
        private var lastActiveTotal = -1
        private var grossSubWindows = 0

        init(
            startedAt: TimeInterval,
            rounds: Int = JoyConProtocol.imuCheckRounds,
            roundSeconds: TimeInterval = 5.33,
            subWindowSeconds: TimeInterval? = nil,
            warmupSeconds: TimeInterval? = nil,
            mode: IMUCheckMode = .preSleep,
            allowTiltBoost: Bool = true
        ) {
            self.rounds = max(1, rounds)
            self.roundSeconds = max(0.01, roundSeconds)
            let defaultSub = min(JoyConProtocol.imuSubWindowSeconds, max(0.005, self.roundSeconds / 4.0))
            self.subWindowSeconds = max(0.005, subWindowSeconds ?? defaultSub)
            // LSM6DS3H takes ~70ms to power up after 0x40 0x01; ignore the first
            // 0.20s in preSleep mode so the 0->1G startup jump never pollutes stats.
            // In rescue mode IMU is already warm so no warmup delay is needed.
            let defaultWarmup = (mode == .preSleep)
                ? min(JoyConProtocol.imuWarmupSeconds, self.roundSeconds * 0.15)
                : 0.0
            let effectiveWarmup = max(0.0, warmupSeconds ?? defaultWarmup)
            self.warmupEndAt = startedAt + effectiveWarmup
            self.warmupCompleted = (effectiveWarmup <= 0.0)
            self.mode = mode
            self.allowTiltBoost = allowTiltBoost
            self.roundStartedAt = startedAt
            self.subWindowStartedAt = startedAt
            self.meanHistory.reserveCapacity(48)
        }

        var summary: IMUSummary {
            if let finalSummary { return finalSummary }
            return buildSummary(verdict: finishedVerdict, reason: "pending", tiltBoost: isTiltBoostActive())
        }

        mutating func observe(report: UnsafeBufferPointer<UInt8>, now: TimeInterval) -> IMUVerdict {
            if finishedVerdict != .pending {
                return finishedVerdict
            }

            if !warmupCompleted {
                if now < warmupEndAt {
                    return .pending
                }
                warmupCompleted = true
                roundStartedAt = now
                subWindowStartedAt = now
            }

            let ingested = JoyConProtocol.forEachIMUSample(in: report) { sample in
                ingest(sample)
            }

            if ingested > 0 {
                // Fast rescue reaction: if the user flicks/moves the controller
                // right after feeling the warning buzz, cancel sleep within ~33-100ms.
                if mode == .rescue && subSamples >= 6 {
                    let sGyroRange = currentSubGyroRange()
                    let sAccelRange = currentSubAccelRange()
                    if sGyroRange >= JoyConProtocol.imuRescueTwitchGyroRange
                        || sAccelRange >= JoyConProtocol.imuRescueTwitchAccelRange {
                        finalizeSubWindowStatsOnly()
                        return finish(.active, reason: "rescue_twitch", tiltBoost: isTiltBoostActive())
                    }
                }

                if (now - subWindowStartedAt) >= subWindowSeconds && subSamples >= 2 {
                    if let activeReason = evaluateAndCloseSubWindow(now: now) {
                        return finish(.active, reason: activeReason, tiltBoost: isTiltBoostActive())
                    }
                }
            }

            if (now - roundStartedAt) >= roundSeconds {
                if subSamples >= 2 {
                    if let activeReason = evaluateAndCloseSubWindow(now: now) {
                        return finish(.active, reason: activeReason, tiltBoost: isTiltBoostActive())
                    }
                } else if subSamples > 0 {
                    resetSubWindow(now: now)
                }

                if samplesInRound > 0 {
                    quietRounds += 1
                    if quietRounds >= rounds {
                        return finish(.idle, reason: "quiet", tiltBoost: isTiltBoostActive())
                    }
                }
                roundStartedAt = now
                samplesInRound = 0
                activeInRound = 0
                firstActiveInRound = -1
                lastActiveInRound = -1
            }

            return .pending
        }

        mutating func observe(bytes: [UInt8], now: TimeInterval) -> IMUVerdict {
            bytes.withUnsafeBufferPointer { observe(report: $0, now: now) }
        }

        // MARK: - Online statistics

        @inline(__always)
        private mutating func ingest(_ s: IMUSample) {
            if totalSamples == 0 {
                gMinAx = s.ax; gMaxAx = s.ax
                gMinAy = s.ay; gMaxAy = s.ay
                gMinAz = s.az; gMaxAz = s.az
                gMinGx = s.gx; gMaxGx = s.gx
                gMinGy = s.gy; gMaxGy = s.gy
                gMinGz = s.gz; gMaxGz = s.gz
            } else {
                if s.ax < gMinAx { gMinAx = s.ax } else if s.ax > gMaxAx { gMaxAx = s.ax }
                if s.ay < gMinAy { gMinAy = s.ay } else if s.ay > gMaxAy { gMaxAy = s.ay }
                if s.az < gMinAz { gMinAz = s.az } else if s.az > gMaxAz { gMaxAz = s.az }
                if s.gx < gMinGx { gMinGx = s.gx } else if s.gx > gMaxGx { gMaxGx = s.gx }
                if s.gy < gMinGy { gMinGy = s.gy } else if s.gy > gMaxGy { gMaxGy = s.gy }
                if s.gz < gMinGz { gMinGz = s.gz } else if s.gz > gMaxGz { gMaxGz = s.gz }
            }
            totalSamples += 1
            samplesInRound += 1
            totalSumAx += Double(s.ax)
            totalSumAy += Double(s.ay)
            totalSumAz += Double(s.az)

            if subSamples == 0 {
                baseAx = Double(s.ax); baseAy = Double(s.ay); baseAz = Double(s.az)
                baseGx = Double(s.gx); baseGy = Double(s.gy); baseGz = Double(s.gz)
                sumAx = 0; sumAy = 0; sumAz = 0
                sumGx = 0; sumGy = 0; sumGz = 0
                sqAx = 0; sqAy = 0; sqAz = 0
                sqGx = 0; sqGy = 0; sqGz = 0
                subMinAx = s.ax; subMaxAx = s.ax
                subMinAy = s.ay; subMaxAy = s.ay
                subMinAz = s.az; subMaxAz = s.az
                subMinGx = s.gx; subMaxGx = s.gx
                subMinGy = s.gy; subMaxGy = s.gy
                subMinGz = s.gz; subMaxGz = s.gz
                subSamples = 1
            } else {
                let dax = Double(s.ax) - baseAx
                let day = Double(s.ay) - baseAy
                let daz = Double(s.az) - baseAz
                let dgx = Double(s.gx) - baseGx
                let dgy = Double(s.gy) - baseGy
                let dgz = Double(s.gz) - baseGz
                sumAx += dax; sumAy += day; sumAz += daz
                sumGx += dgx; sumGy += dgy; sumGz += dgz
                sqAx += dax * dax; sqAy += day * day; sqAz += daz * daz
                sqGx += dgx * dgx; sqGy += dgy * dgy; sqGz += dgz * dgz

                if s.ax < subMinAx { subMinAx = s.ax } else if s.ax > subMaxAx { subMaxAx = s.ax }
                if s.ay < subMinAy { subMinAy = s.ay } else if s.ay > subMaxAy { subMaxAy = s.ay }
                if s.az < subMinAz { subMinAz = s.az } else if s.az > subMaxAz { subMaxAz = s.az }
                if s.gx < subMinGx { subMinGx = s.gx } else if s.gx > subMaxGx { subMaxGx = s.gx }
                if s.gy < subMinGy { subMinGy = s.gy } else if s.gy > subMaxGy { subMaxGy = s.gy }
                if s.gz < subMinGz { subMinGz = s.gz } else if s.gz > subMaxGz { subMaxGz = s.gz }
                subSamples += 1
            }
        }

        private mutating func evaluateAndCloseSubWindow(now: TimeInterval) -> String? {
            let n = Double(subSamples)
            @inline(__always)
            func axisStd(_ sum: Double, _ sq: Double) -> Double {
                let mean = sum / n
                return sqrt(max(0.0, (sq / n) - (mean * mean)))
            }

            let subGyroStd = max(axisStd(sumGx, sqGx), max(axisStd(sumGy, sqGy), axisStd(sumGz, sqGz)))
            let subAccelStd = max(axisStd(sumAx, sqAx), max(axisStd(sumAy, sqAy), axisStd(sumAz, sqAz)))
            let sGyroRange = currentSubGyroRange()
            let sAccelRange = currentSubAccelRange()

            if subGyroStd > maxGyroStd { maxGyroStd = subGyroStd }
            if subAccelStd > maxAccelStd { maxAccelStd = subAccelStd }

            let means = AxisMeans(
                ax: baseAx + sumAx / n,
                ay: baseAy + sumAy / n,
                az: baseAz + sumAz / n,
                gx: baseGx + sumGx / n,
                gy: baseGy + sumGy / n,
                gz: baseGz + sumGz / n
            )
            if meanHistory.count < 128 {
                meanHistory.append(means)
            }

            let idx = subWindowIndex
            resetSubWindow(now: now)

            let tiltBoost = isTiltBoostActive()

            // 1. Rescue-mode immediate twitch (single sub-window peak-to-peak).
            if mode == .rescue && (sGyroRange >= JoyConProtocol.imuRescueTwitchGyroRange
                || sAccelRange >= JoyConProtocol.imuRescueTwitchAccelRange) {
                return "rescue_twitch"
            }

            // 2. Sustained gross motion / pickup (> 0.4s across >= 2 sub-windows).
            if subGyroStd >= JoyConProtocol.imuGrossGyroStdThreshold
                || subAccelStd >= JoyConProtocol.imuGrossAccelStdThreshold {
                grossSubWindows += 1
                if grossSubWindows >= 2 {
                    return "gross_motion"
                }
            }

            // 3. Sustained physiological micro-tremor (2-10Hz):
            //    Require >= 3 active sub-windows, OR >= 2 non-adjacent sub-windows
            //    (span >= 2) so a single desk bump straddling a 0.4s boundary
            //    (touching at most k and k+1) is always ignored.
            let gyroStdThr = tiltBoost
                ? JoyConProtocol.imuTiltedGyroStdThreshold
                : JoyConProtocol.imuFlatGyroStdThreshold
            let accelStdThr = tiltBoost
                ? JoyConProtocol.imuTiltedAccelStdThreshold
                : JoyConProtocol.imuFlatAccelStdThreshold

            if subGyroStd >= gyroStdThr || subAccelStd >= accelStdThr {
                activeInRound += 1
                if firstActiveInRound < 0 { firstActiveInRound = idx }
                lastActiveInRound = idx

                activeTotal += 1
                if firstActiveTotal < 0 { firstActiveTotal = idx }
                lastActiveTotal = idx

                if activeInRound >= 3
                    || (activeInRound >= 2 && (lastActiveInRound - firstActiveInRound) >= 2)
                    || (activeTotal >= 3 && (lastActiveTotal - firstActiveTotal) >= 2) {
                    return "tremor"
                }
            }

            // 4. Slow breathing / wrist-tilt drift via trimmed sub-window means.
            //    In preSleep mode require >= 8 sub-windows and trim 2 from each tail,
            //    guaranteeing zero drift contribution from any single desk bump even
            //    if it straddles two adjacent sub-windows.
            let minMeansForDrift = (mode == .rescue) ? 6 : 8
            if meanHistory.count >= minMeansForDrift {
                let trim = (meanHistory.count >= 8) ? 2 : 1
                let (dGyro, dAccel) = computeTrimmedDrift(trim: trim)
                lastDriftGyro = dGyro
                lastDriftAccel = dAccel

                let driftGyroThr = tiltBoost
                    ? JoyConProtocol.imuTiltedDriftGyroThreshold
                    : JoyConProtocol.imuFlatDriftGyroThreshold
                let driftAccelThr = tiltBoost
                    ? JoyConProtocol.imuTiltedDriftAccelThreshold
                    : JoyConProtocol.imuFlatDriftAccelThreshold

                if dGyro >= driftGyroThr || dAccel >= driftAccelThr {
                    return "drift"
                }
            }

            return nil
        }

        private mutating func finalizeSubWindowStatsOnly() {
            guard subSamples >= 2 else { return }
            let n = Double(subSamples)
            @inline(__always)
            func axisStd(_ sum: Double, _ sq: Double) -> Double {
                let mean = sum / n
                return sqrt(max(0.0, (sq / n) - (mean * mean)))
            }
            let subGyroStd = max(axisStd(sumGx, sqGx), max(axisStd(sumGy, sqGy), axisStd(sumGz, sqGz)))
            let subAccelStd = max(axisStd(sumAx, sqAx), max(axisStd(sumAy, sqAy), axisStd(sumAz, sqAz)))
            if subGyroStd > maxGyroStd { maxGyroStd = subGyroStd }
            if subAccelStd > maxAccelStd { maxAccelStd = subAccelStd }
        }

        private mutating func resetSubWindow(now: TimeInterval) {
            subSamples = 0
            subWindowStartedAt = now
            subWindowIndex += 1
        }

        private func currentSubGyroRange() -> Int32 {
            let rx = Int32(subMaxGx) - Int32(subMinGx)
            let ry = Int32(subMaxGy) - Int32(subMinGy)
            let rz = Int32(subMaxGz) - Int32(subMinGz)
            return max(rx, max(ry, rz))
        }

        private func currentSubAccelRange() -> Int32 {
            let rx = Int32(subMaxAx) - Int32(subMinAx)
            let ry = Int32(subMaxAy) - Int32(subMinAy)
            let rz = Int32(subMaxAz) - Int32(subMinAz)
            return max(rx, max(ry, rz))
        }

        private func computeTrimmedDrift(trim: Int) -> (gyro: Double, accel: Double) {
            let count = meanHistory.count
            guard count > 2 * trim + 1 else { return (0.0, 0.0) }
            func trimmedRange(_ extractor: (AxisMeans) -> Double) -> Double {
                var vals = meanHistory.map(extractor)
                vals.sort()
                return max(0.0, vals[vals.count - 1 - trim] - vals[trim])
            }
            let dGyro = max(
                trimmedRange { $0.gx },
                max(trimmedRange { $0.gy }, trimmedRange { $0.gz })
            )
            let dAccel = max(
                trimmedRange { $0.ax },
                max(trimmedRange { $0.ay }, trimmedRange { $0.az })
            )
            return (dGyro, dAccel)
        }

        /// Angle in degrees between mean gravity vector and nearest principal axis.
        /// Flat on desk ≈ 0-6°; handheld grip ≈ 15-55°.
        private func currentTiltDegrees() -> Double {
            guard totalSamples > 0 else { return 0.0 }
            let n = Double(totalSamples)
            let mx = totalSumAx / n
            let my = totalSumAy / n
            let mz = totalSumAz / n
            let gMag = sqrt(mx * mx + my * my + mz * mz)
            // LSM6DS3H ±8G: 1G ≈ 4096 LSB. Ignore synthetic all-zero accel packets.
            guard gMag >= 2000.0 && gMag <= 6500.0 else { return 0.0 }
            let dominant = max(abs(mx), max(abs(my), abs(mz)))
            let cosTheta = min(1.0, max(0.0, dominant / gMag))
            return acos(cosTheta) * (180.0 / .pi)
        }

        private func isTiltBoostActive() -> Bool {
            allowTiltBoost && currentTiltDegrees() >= JoyConProtocol.tiltAngleThresholdDegrees
        }

        private mutating func finish(_ verdict: IMUVerdict, reason: String, tiltBoost: Bool) -> IMUVerdict {
            finishedVerdict = verdict
            finalSummary = buildSummary(verdict: verdict, reason: reason, tiltBoost: tiltBoost)
            return verdict
        }

        private func buildSummary(verdict: IMUVerdict, reason: String, tiltBoost: Bool) -> IMUSummary {
            let gRange: Int32 = totalSamples > 0
                ? max(Int32(gMaxGx) - Int32(gMinGx), max(Int32(gMaxGy) - Int32(gMinGy), Int32(gMaxGz) - Int32(gMinGz)))
                : 0
            let aRange: Int32 = totalSamples > 0
                ? max(Int32(gMaxAx) - Int32(gMinAx), max(Int32(gMaxAy) - Int32(gMinAy), Int32(gMaxAz) - Int32(gMinAz)))
                : 0
            let completedRounds = (verdict == .idle) ? quietRounds : max(1, quietRounds + 1)
            return IMUSummary(
                verdict: verdict,
                reason: reason,
                gyroRange: gRange,
                accelRange: aRange,
                maxGyroStd: maxGyroStd,
                maxAccelStd: maxAccelStd,
                driftGyroRange: lastDriftGyro,
                driftAccelRange: lastDriftAccel,
                tiltDegrees: currentTiltDegrees(),
                tiltBoostUsed: tiltBoost,
                roundsCompleted: completedRounds,
                totalSamples: totalSamples,
                activeSubWindows: activeTotal
            )
        }
    }
}
