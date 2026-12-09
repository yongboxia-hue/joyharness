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
    static let outputSubcommandReportID: UInt8 = 0x01
    static let outputRumbleOnlyReportID: UInt8 = 0x10

    static let subcmdSetReportMode: UInt8 = 0x03
    static let subcmdSetHCIState: UInt8 = 0x06
    static let subcmdEnableIMU: UInt8 = 0x40
    static let subcmdEnableVibration: UInt8 = 0x48
    static let hciStateSleep: UInt8 = 0x00

    static let outputReportLength = 49
    static let snapbackFrames = 2

    static let neutralRumble: [UInt8] = [0x00, 0x01, 0x40, 0x40, 0x00, 0x01, 0x40, 0x40]
    static let buzzRumble: [UInt8] = [0x00, 0x01, 0x40, 0x60, 0x00, 0x01, 0x40, 0x60]

    static let shortBuzzSeconds: TimeInterval = 0.05
    static let longBuzzSeconds: TimeInterval = 0.28
    static let sleepBuzzSettleSeconds: TimeInterval = 0.12

    static let preSleepIMULeadSeconds: TimeInterval = 15.0
    static let imuCheckRounds = 3
    static let imuSampleInterval: TimeInterval = 0.25
    static let imuGyroDeltaThreshold: Int32 = 45
    static let imuAccelDeltaThreshold: Int32 = 140
    static let imuHitsPerRound = 2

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
    static func extractIMUSample(from report: UnsafeBufferPointer<UInt8>) -> IMUSample? {
        guard report.count >= 25 else { return nil }
        @inline(__always)
        func i16(_ index: Int) -> Int16 {
            let lo = UInt16(report[index])
            let hi = UInt16(report[index + 1])
            return Int16(bitPattern: lo | (hi << 8))
        }
        return IMUSample(
            ax: i16(13), ay: i16(15), az: i16(17),
            gx: i16(19), gy: i16(21), gz: i16(23)
        )
    }

    static func extractIMUSample(from bytes: [UInt8]) -> IMUSample? {
        bytes.withUnsafeBufferPointer { extractIMUSample(from: $0) }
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

    /// Multi-round pre-sleep motion verifier. Requires at least one valid IMU
    /// sample in a round before counting it as quiet.
    struct PreSleepIMUChecker: Sendable {
        private let rounds: Int
        private let roundSeconds: TimeInterval
        private let sampleInterval: TimeInterval
        private let gyroThreshold: Int32
        private let accelThreshold: Int32
        private let hitsPerRound: Int

        private var roundStartedAt: TimeInterval
        private var lastSampleAt: TimeInterval = 0
        private var prevSample: IMUSample?
        private var hitsInRound = 0
        private var samplesInRound = 0
        private var quietRounds = 0

        init(
            startedAt: TimeInterval,
            rounds: Int = JoyConProtocol.imuCheckRounds,
            roundSeconds: TimeInterval = 4.0,
            sampleInterval: TimeInterval = JoyConProtocol.imuSampleInterval,
            gyroThreshold: Int32 = JoyConProtocol.imuGyroDeltaThreshold,
            accelThreshold: Int32 = JoyConProtocol.imuAccelDeltaThreshold,
            hitsPerRound: Int = JoyConProtocol.imuHitsPerRound
        ) {
            self.rounds = max(1, rounds)
            self.roundSeconds = max(0.01, roundSeconds)
            self.sampleInterval = max(0.005, sampleInterval)
            self.gyroThreshold = gyroThreshold
            self.accelThreshold = accelThreshold
            self.hitsPerRound = max(1, hitsPerRound)
            self.roundStartedAt = startedAt
        }

        mutating func observe(report: UnsafeBufferPointer<UInt8>, now: TimeInterval) -> IMUVerdict {
            if lastSampleAt == 0 || (now - lastSampleAt) >= sampleInterval {
                lastSampleAt = now
                if let sample = JoyConProtocol.extractIMUSample(from: report) {
                    samplesInRound += 1
                    if let prev = prevSample, isMotion(prev: prev, curr: sample) {
                        hitsInRound += 1
                        if hitsInRound >= hitsPerRound {
                            return .active
                        }
                    }
                    prevSample = sample
                }
            }

            if now - roundStartedAt >= roundSeconds {
                if samplesInRound > 0 {
                    quietRounds += 1
                    if quietRounds >= rounds {
                        return .idle
                    }
                }
                roundStartedAt = now
                hitsInRound = 0
                samplesInRound = 0
            }
            return .pending
        }

        mutating func observe(bytes: [UInt8], now: TimeInterval) -> IMUVerdict {
            bytes.withUnsafeBufferPointer { observe(report: $0, now: now) }
        }

        private func isMotion(prev: IMUSample, curr: IMUSample) -> Bool {
            let dax = abs(Int32(curr.ax) - Int32(prev.ax))
            let day = abs(Int32(curr.ay) - Int32(prev.ay))
            let daz = abs(Int32(curr.az) - Int32(prev.az))
            let dgx = abs(Int32(curr.gx) - Int32(prev.gx))
            let dgy = abs(Int32(curr.gy) - Int32(prev.gy))
            let dgz = abs(Int32(curr.gz) - Int32(prev.gz))
            return max(dgx, max(dgy, dgz)) >= gyroThreshold || max(dax, max(day, daz)) >= accelThreshold
        }
    }
}
