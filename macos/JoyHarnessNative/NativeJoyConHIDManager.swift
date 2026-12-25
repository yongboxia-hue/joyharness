import Foundation
import IOKit
import IOKit.hid

/// Live runtime settings snapshot read lock-free on the HID thread.
struct NativeHIDSettings: Sendable, Equatable {
    var deadzone: Double = 0.2
    var stickMode: String = "4dir"
    var idleSleepMinutes: Double = 10.0
    var idleSleepIMUEnabled: Bool = true
    var idleSleepBuzzEnabled: Bool = true
    var keepAliveEnabled: Bool = true

    static func from(config: [String: Any]) -> NativeHIDSettings {
        func finiteDouble(_ raw: Any?, fallback: Double) -> Double {
            guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return fallback }
            let val = num.doubleValue
            return val.isFinite ? val : fallback
        }
        let dz = max(0.0, min(0.99, finiteDouble(config["deadzone"], fallback: 0.2)))
        let rawMode = (config["stick_mode"] as? String) ?? "4dir"
        let mode = (rawMode == "8dir") ? "8dir" : "4dir"
        let sleepMin = max(0.0, min(1440.0, finiteDouble(config["idle_sleep_minutes"], fallback: 0.0)))
        let imu = (config["idle_sleep_imu_enabled"] as? Bool) ?? true
        let buzz = (config["idle_sleep_buzz_enabled"] as? Bool) ?? true
        let keepAlive = (config["keep_alive_enabled"] as? Bool) ?? true
        return NativeHIDSettings(
            deadzone: dz,
            stickMode: mode,
            idleSleepMinutes: sleepMin,
            idleSleepIMUEnabled: imu,
            idleSleepBuzzEnabled: buzz,
            keepAliveEnabled: keepAlive
        )
    }
}

/// Hardware-independent per-controller report processor (driven either by real
/// `IOHIDDeviceRegisterInputReportCallback` or directly by unit/property tests).
final class JoyConDeviceProcessor {
    private enum SleepPhase {
        case monitoring
        case preSleepIMU(JoyConProtocol.PreSleepIMUChecker)
        case warningBuzzing(buzzEndAt: TimeInterval, settleSeconds: TimeInterval, rescueSeconds: TimeInterval, allowTiltBoost: Bool)
        case warningSettling(settleEndAt: TimeInterval, rescueSeconds: TimeInterval, allowTiltBoost: Bool)
        case warningRescue(JoyConProtocol.PreSleepIMUChecker)
    }

    let side: JoyConProtocol.Side
    private let mapper: NativeKeyMapper
    private let sendReport: ([UInt8]) -> Bool
    private let onInput: (String, String) -> Void
    private let onStateChange: (ControllerStatus) -> Void
    private let log: (String) -> Void
    private let sleepMicros: (UInt32) -> Void

    private var commandCounter: UInt8 = 0
    private var prevButtonMask: UInt16 = 0
    private var prevDirection: String?
    private var centerCount = 0
    private var baseline: (x: Double, y: Double)?

    private var sawStandardReport = false
    private var loggedDeviceInfo = false
    private var connectedAt: TimeInterval = 0
    private var lastReportAt: TimeInterval = 0
    private var lastActivityAt: TimeInterval = 0
    private var lastRealInputAt: TimeInterval = 0
    private var lastHostWriteAt: TimeInterval = 0
    private var initRetries = 0
    private var lastInitAttemptAt: TimeInterval = 0

    private var buzzStopAt: TimeInterval?
    private var vibrationEnabled = false
    private var imuEnabled = false
    private var sleepPhase: SleepPhase = .monitoring
    private var lastPublishedStatus = ControllerStatus()
    private(set) var asleep = false
    private(set) var sleepUntil: TimeInterval = 0

    init(
        side: JoyConProtocol.Side,
        mapper: NativeKeyMapper,
        sendReport: @escaping ([UInt8]) -> Bool,
        onInput: @escaping (String, String) -> Void,
        onStateChange: @escaping (ControllerStatus) -> Void,
        log: @escaping (String) -> Void,
        sleepMicros: @escaping (UInt32) -> Void = { usleep($0) }
    ) {
        self.side = side
        self.mapper = mapper
        self.sendReport = sendReport
        self.onInput = onInput
        self.onStateChange = onStateChange
        self.log = log
        self.sleepMicros = sleepMicros
    }

    var currentStatus: ControllerStatus { lastPublishedStatus }
    var isIMUEnabled: Bool { imuEnabled }
    var isVibrationEnabled: Bool { vibrationEnabled }
    var hasActiveBuzz: Bool { buzzStopAt != nil }
    var sleepPhaseLabel: String {
        switch sleepPhase {
        case .monitoring: return "monitoring"
        case .preSleepIMU: return "preSleepIMU"
        case .warningBuzzing: return "warningBuzzing"
        case .warningSettling: return "warningSettling"
        case .warningRescue: return "warningRescue"
        }
    }

    func handleAttached(now: TimeInterval) {
        if asleep {
            log("Raw Joy-Con (\(side.rawValue)) woke up")
            asleep = false
        }
        prevButtonMask = 0
        prevDirection = nil
        centerCount = 0
        baseline = nil
        sawStandardReport = false
        loggedDeviceInfo = false
        connectedAt = now
        lastReportAt = now
        lastActivityAt = now
        lastRealInputAt = now
        lastHostWriteAt = now
        initRetries = 0
        lastInitAttemptAt = now
        vibrationEnabled = false
        imuEnabled = false
        sleepPhase = .monitoring
        buzzStopAt = nil

        sendInitSubcommands(initialAttach: true, now: now)
        log("Raw Joy-Con (\(side.rawValue)) reader started (IOKit event-driven)")
    }

    func handleDetached(
        isSleep: Bool = false,
        externalDisconnect: Bool = false,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        if externalDisconnect && !asleep && connectedAt > 0 {
            let uptime = max(0.0, now - connectedAt)
            let idleFor = max(0.0, now - lastRealInputAt)
            let sinceWrite = max(0.0, now - lastHostWriteAt)
            log(String(
                format: "Raw Joy-Con (%@) disconnected by controller/OS after %.0fs connected (%.0fs since last input, %.0fs since last host write)",
                side.rawValue, uptime, idleFor, sinceWrite
            ))
        }
        let oldMask = prevButtonMask
        prevButtonMask = 0
        prevDirection = nil
        centerCount = 0
        baseline = nil
        sawStandardReport = false
        loggedDeviceInfo = false
        vibrationEnabled = false
        imuEnabled = false
        sleepPhase = .monitoring
        buzzStopAt = nil
        if isSleep {
            asleep = true
            sleepUntil = now + JoyConProtocol.postSleepGraceSeconds
        }
        // Emit synthetic "up" for UI observer only; cancelAllInputs() never fires
        // discrete short-press release actions (preventing Enter misfire).
        if oldMask != 0 {
            for spec in side.buttons where (oldMask & UInt16(1 << spec.bitIndex)) != 0 {
                onInput(spec.name, "up")
            }
        }
        mapper.cancelAllInputs()
        publishStatus(ControllerStatus(connected: false, asleep: asleep, batteryLevel: nil, charging: false))
    }

    func triggerBuzz(long: Bool, now: TimeInterval) {
        let duration = long ? JoyConProtocol.longBuzzSeconds : JoyConProtocol.shortBuzzSeconds
        enableVibrationIfNeeded(now: now)
        let packet = JoyConProtocol.buildRumbleReport(counter: nextCounter(), rumble: JoyConProtocol.buzzRumble)
        if sendReport(packet) {
            buzzStopAt = now + duration
            lastHostWriteAt = now
        } else {
            buzzStopAt = nil
            disableVibrationIfNeeded(now: now)
        }
    }

    /// Process a single raw 0x30 (standard full) or 0x21 (subcommand reply) report
    /// buffer. Returns `true` if the controller was just instructed to enter HCI sleep
    /// (caller should detach the handle).
    @discardableResult
    func processReport(
        _ report: UnsafeBufferPointer<UInt8>,
        settings: NativeHIDSettings,
        now: TimeInterval
    ) -> Bool {
        guard report.count >= 12 else { return false }
        let reportID = report[0]
        let isStandard = (reportID == JoyConProtocol.standardInputReportID)
        let isSubcmdReply = (reportID == JoyConProtocol.subcmdReplyInputReportID)
        guard isStandard || isSubcmdReply else {
            return false
        }
        if isStandard && !sawStandardReport {
            sawStandardReport = true
            log("Raw Joy-Con (\(side.rawValue)) standard input reports active")
        }
        if isSubcmdReply && !loggedDeviceInfo,
           let info = JoyConProtocol.parseDeviceInfoReply(from: report) {
            loggedDeviceInfo = true
            log("Joy-Con (\(side.rawValue)) device info: \(info.logDescription)")
        }
        lastReportAt = now

        let btnChanged = handleButtons(report)
        let stickChanged = handleStick(report, deadzone: settings.deadzone, stickMode: settings.stickMode)
        if btnChanged || stickChanged || prevButtonMask != 0 || prevDirection != nil {
            lastActivityAt = now
            lastRealInputAt = now
            cancelSleepFlow(now: now, reason: "user input")
        }

        // Decode battery nibble (byte 2 >> 4).
        let nibble = (report[2] >> 4) & 0x0F
        let decoded = JoyConProtocol.decodeBattery(nibble: nibble)
        let status = ControllerStatus(
            connected: true,
            asleep: false,
            batteryLevel: decoded.level >= 0 ? decoded.level : nil,
            charging: decoded.status == "charging"
        )
        publishStatus(status)

        // Idle sleep evaluation: full-rate 180Hz IMU guard + warning buzz rescue window.
        let idleSleepSeconds = max(0.0, settings.idleSleepMinutes) * 60.0
        if idleSleepSeconds <= 0 || !settings.idleSleepIMUEnabled {
            cancelSleepFlow(now: now, reason: "settings changed")
        }

        if idleSleepSeconds > 0 {
            let idleElapsed = now - lastActivityAt
            if settings.idleSleepIMUEnabled {
                let lead = min(JoyConProtocol.preSleepIMULeadSeconds, idleSleepSeconds * 0.4)
                let allowTiltBoost = (now - lastRealInputAt) < (idleSleepSeconds * JoyConProtocol.tiltBoostMaxIdleMultiplier)

                // Advance non-blocking buzz -> settle -> rescue deadlines first.
                advanceWarningTimers(now: now)

                switch sleepPhase {
                case .monitoring:
                    if idleElapsed >= max(0.0, idleSleepSeconds - lead) {
                        let roundSeconds = max(0.03, (lead * 0.8) / Double(JoyConProtocol.imuCheckRounds))
                        if sendSubcommand(JoyConProtocol.subcmdEnableIMU, payload: [0x01]) {
                            imuEnabled = true
                            let checker = JoyConProtocol.PreSleepIMUChecker(
                                startedAt: now,
                                rounds: JoyConProtocol.imuCheckRounds,
                                roundSeconds: roundSeconds,
                                mode: .preSleep,
                                allowTiltBoost: allowTiltBoost
                            )
                            sleepPhase = .preSleepIMU(checker)
                            log(String(
                                format: "Raw Joy-Con (%@) starting %d-round pre-sleep IMU check (%.2fs/round, tilt_boost=%@)",
                                side.rawValue,
                                JoyConProtocol.imuCheckRounds,
                                roundSeconds,
                                allowTiltBoost ? "on" : "off"
                            ))
                        } else if idleElapsed > idleSleepSeconds {
                            return performSleep(
                                idleSleepSeconds: idleSleepSeconds,
                                emitFinalBuzz: settings.idleSleepBuzzEnabled,
                                now: now
                            )
                        }
                    }

                case .preSleepIMU(var checker):
                    guard isStandard else { break }
                    switch checker.observe(report: report, now: now) {
                    case .active:
                        let summary = checker.summary
                        disableIMUIfNeeded(now: now)
                        sleepPhase = .monitoring
                        lastActivityAt = now
                        refreshAwakeHostSession(settings: settings, now: now)
                        log("Raw Joy-Con (\(side.rawValue)) pre-sleep IMU check: \(summary.logDescription); staying awake")
                    case .idle:
                        let summary = checker.summary
                        log("Raw Joy-Con (\(side.rawValue)) pre-sleep IMU check: \(summary.logDescription)")
                        if settings.idleSleepBuzzEnabled {
                            // Keep IMU enabled through buzz -> settle -> rescue; all IMU
                            // samples during buzz and settle are strictly ignored.
                            let buzzSeconds = min(JoyConProtocol.warningBuzzSeconds, max(0.01, idleSleepSeconds * 0.1))
                            let settleSeconds = min(JoyConProtocol.warningSettleSeconds, max(0.02, idleSleepSeconds * 0.15))
                            let rescueSeconds = min(JoyConProtocol.warningRescueWindowSeconds, max(0.06, idleSleepSeconds * 0.25))
                            stopBuzzIfDue(now: now, force: true)
                            enableVibrationIfNeeded(now: now)
                            let buzzPacket = JoyConProtocol.buildRumbleReport(
                                counter: nextCounter(),
                                rumble: JoyConProtocol.buzzRumble
                            )
                            if sendReport(buzzPacket) {
                                lastHostWriteAt = now
                                sleepPhase = .warningBuzzing(
                                    buzzEndAt: now + buzzSeconds,
                                    settleSeconds: settleSeconds,
                                    rescueSeconds: rescueSeconds,
                                    allowTiltBoost: allowTiltBoost
                                )
                                log(String(
                                    format: "Raw Joy-Con (%@) warning buzz sent (%.2fs buzz + %.2fs settle + %.1fs rescue window)",
                                    side.rawValue, buzzSeconds, settleSeconds, rescueSeconds
                                ))
                            } else {
                                disableVibrationIfNeeded(now: now)
                                disableIMUIfNeeded(now: now)
                                sleepPhase = .monitoring
                                return performSleep(idleSleepSeconds: idleSleepSeconds, emitFinalBuzz: false, now: now)
                            }
                        } else {
                            disableIMUIfNeeded(now: now)
                            sleepPhase = .monitoring
                            return performSleep(idleSleepSeconds: idleSleepSeconds, emitFinalBuzz: false, now: now)
                        }
                    case .pending:
                        sleepPhase = .preSleepIMU(checker)
                    }

                case .warningBuzzing, .warningSettling:
                    // Strictly ignore all IMU packets while motor is vibrating or
                    // settling on a hard surface so residual buzz never cancels sleep.
                    break

                case .warningRescue(var rescueChecker):
                    guard isStandard else { break }
                    switch rescueChecker.observe(report: report, now: now) {
                    case .active:
                        let summary = rescueChecker.summary
                        disableIMUIfNeeded(now: now)
                        sleepPhase = .monitoring
                        lastActivityAt = now
                        refreshAwakeHostSession(settings: settings, now: now)
                        log("Raw Joy-Con (\(side.rawValue)) warning rescue motion detected (\(summary.logDescription)); cancelling sleep")
                    case .idle:
                        let summary = rescueChecker.summary
                        log("Raw Joy-Con (\(side.rawValue)) warning rescue remained idle (\(summary.logDescription)); sleeping")
                        disableIMUIfNeeded(now: now)
                        sleepPhase = .monitoring
                        return performSleep(idleSleepSeconds: idleSleepSeconds, emitFinalBuzz: false, now: now)
                    case .pending:
                        sleepPhase = .warningRescue(rescueChecker)
                    }
                }
            } else if idleElapsed > idleSleepSeconds {
                return performSleep(
                    idleSleepSeconds: idleSleepSeconds,
                    emitFinalBuzz: settings.idleSleepBuzzEnabled,
                    now: now
                )
            }
        }

        stopBuzzIfDue(now: now)
        sendKeepAliveIfDue(settings: settings, now: now)
        do { try mapper.poll() } catch { log("mapper.poll error (\(side.rawValue)): \(error.localizedDescription)") }
        return false
    }

    /// Periodic tick while connected. Returns `true` if the stream went stale
    /// and the device handle should be reset.
    @discardableResult
    func tick(now: TimeInterval, settings: NativeHIDSettings = NativeHIDSettings()) -> Bool {
        advanceWarningTimers(now: now)
        stopBuzzIfDue(now: now)
        sendKeepAliveIfDue(settings: settings, now: now)
        do { try mapper.poll() } catch { log("mapper.poll error (\(side.rawValue)): \(error.localizedDescription)") }

        // Retry 0x03 0x30 init shortly after Bluetooth connect in case the stack
        // wasn't ready on the very first millisecond of device matching.
        if !sawStandardReport, initRetries < 3, (now - lastInitAttemptAt) >= 0.8 {
            initRetries += 1
            lastInitAttemptAt = now
            sendInitSubcommands(initialAttach: false, now: now)
        }

        let timeout = sawStandardReport
            ? JoyConProtocol.staleReportTimeoutSeconds
            : JoyConProtocol.inputReportTimeoutSeconds
        if (now - lastReportAt) > timeout {
            log(String(format: "Raw Joy-Con (%@) sent no input reports for %.0fs; resetting", side.rawValue, timeout))
            handleDetached(isSleep: false, now: now)
            return true
        }
        return false
    }

    var needsFastTick: Bool {
        if buzzStopAt != nil || mapper.hasActiveTimers { return true }
        if case .monitoring = sleepPhase { return false }
        return true
    }

    // MARK: - Helpers

    private func advanceWarningTimers(now: TimeInterval) {
        switch sleepPhase {
        case let .warningBuzzing(buzzEndAt, settleSeconds, rescueSeconds, allowTiltBoost):
            if now >= buzzEndAt {
                if sendReport(JoyConProtocol.buildRumbleReport(counter: nextCounter(), rumble: JoyConProtocol.neutralRumble)) {
                    lastHostWriteAt = now
                }
                disableVibrationIfNeeded(now: now)
                sleepPhase = .warningSettling(
                    settleEndAt: now + settleSeconds,
                    rescueSeconds: rescueSeconds,
                    allowTiltBoost: allowTiltBoost
                )
            }
        case let .warningSettling(settleEndAt, rescueSeconds, allowTiltBoost):
            if now >= settleEndAt {
                let rescueChecker = JoyConProtocol.PreSleepIMUChecker(
                    startedAt: now,
                    rounds: 1,
                    roundSeconds: rescueSeconds,
                    mode: .rescue,
                    allowTiltBoost: allowTiltBoost
                )
                sleepPhase = .warningRescue(rescueChecker)
            }
        case .monitoring, .preSleepIMU, .warningRescue:
            break
        }
    }

    private func cancelSleepFlow(now: TimeInterval, reason: String) {
        switch sleepPhase {
        case .monitoring:
            return
        case .preSleepIMU:
            disableIMUIfNeeded(now: now)
            sleepPhase = .monitoring
        case .warningBuzzing:
            if sendReport(JoyConProtocol.buildRumbleReport(counter: nextCounter(), rumble: JoyConProtocol.neutralRumble)) {
                lastHostWriteAt = now
            }
            disableVibrationIfNeeded(now: now)
            disableIMUIfNeeded(now: now)
            sleepPhase = .monitoring
            log("Raw Joy-Con (\(side.rawValue)) sleep warning cancelled by \(reason); staying awake")
        case .warningSettling, .warningRescue:
            disableIMUIfNeeded(now: now)
            sleepPhase = .monitoring
            log("Raw Joy-Con (\(side.rawValue)) sleep warning cancelled by \(reason); staying awake")
        }
    }

    private func enableVibrationIfNeeded(now: TimeInterval? = nil) {
        guard !vibrationEnabled else { return }
        if sendSubcommand(JoyConProtocol.subcmdEnableVibration, payload: [0x01], now: now, quiet: true) {
            vibrationEnabled = true
        }
    }

    private func disableVibrationIfNeeded(now: TimeInterval? = nil) {
        guard vibrationEnabled else { return }
        vibrationEnabled = false
        _ = sendSubcommand(JoyConProtocol.subcmdEnableVibration, payload: [0x00], now: now, quiet: true)
    }

    /// Force-silence the motor regardless of tracked `vibrationEnabled` state.
    /// Used by the menu-bar emergency stop action when a third-party controller
    /// is stuck vibrating (e.g. due to concurrent Chromium HID access, JH-07).
    func silenceVibration(now: TimeInterval) {
        buzzStopAt = nil
        vibrationEnabled = false
        if sendReport(JoyConProtocol.buildRumbleReport(counter: nextCounter(), rumble: JoyConProtocol.neutralRumble)) {
            lastHostWriteAt = now
        }
        _ = sendSubcommand(JoyConProtocol.subcmdEnableVibration, payload: [0x00], now: now)
        log("Joy-Con (\(side.rawValue)) vibration silenced (0x10 neutral + 0x48 [0x00])")
    }

    private func disableIMUIfNeeded(now: TimeInterval? = nil) {
        guard imuEnabled else { return }
        imuEnabled = false
        _ = sendSubcommand(JoyConProtocol.subcmdEnableIMU, payload: [0x00], now: now)
    }

    private func performSleep(
        idleSleepSeconds: TimeInterval,
        emitFinalBuzz: Bool,
        now: TimeInterval
    ) -> Bool {
        stopBuzzIfDue(now: now, force: true)
        disableVibrationIfNeeded(now: now)
        disableIMUIfNeeded(now: now)
        sleepPhase = .monitoring
        let label = idleSleepSeconds >= 60
            ? String(format: "%.0f min", idleSleepSeconds / 60.0)
            : String(format: "%.0fs", idleSleepSeconds)
        log("Raw Joy-Con (\(side.rawValue)) idle for \(label); asking it to sleep")
        if emitFinalBuzz {
            emitBlockingBuzz(long: true, now: now)
            sleepMicros(UInt32(JoyConProtocol.sleepBuzzSettleSeconds * 1_000_000))
        }
        let slept = sendSubcommand(JoyConProtocol.subcmdSetHCIState, payload: [JoyConProtocol.hciStateSleep], now: now)
        handleDetached(isSleep: slept, now: now)
        return slept
    }

    private func sendInitSubcommands(initialAttach: Bool, now: TimeInterval) {
        _ = sendSubcommand(JoyConProtocol.subcmdSetReportMode, payload: [JoyConProtocol.standardInputReportID], now: now)
        // Keep vibration disabled by default (0x48 [0x00]) and enable it strictly
        // on-demand around actual buzz pulses so third-party ERM controllers never
        // spuriously vibrate on neutral-rumble subcommand packets (JH-05).
        if initialAttach {
            vibrationEnabled = false
            _ = sendSubcommand(JoyConProtocol.subcmdEnableVibration, payload: [0x00], now: now)
            // Clear shipment deep-sleep flag (SPI 0x5000 -> 0xFF) once on attach, matching
            // Nintendo Switch handshake so button-wake / Fast Connect always stays enabled.
            _ = sendSubcommand(JoyConProtocol.subcmdSetLowPowerState, payload: [0x00], now: now)
            // Query firmware version, controller type & MAC once for hardware diagnostics.
            _ = sendSubcommand(JoyConProtocol.subcmdRequestDeviceInfo, payload: [], now: now)
        }
        // Assign solid Player 1 LED during initial handshake only (never resent in
        // periodic keep-alive, as third-party firmwares treat repeated 0x30 as a new
        // pairing confirmation and vibrate).
        _ = sendSubcommand(JoyConProtocol.subcmdSetPlayerLights, payload: [JoyConProtocol.playerLightSolidOne], now: now)
    }

    /// Re-assert host session via a read-only 0x02 Device Info query after IMU
    /// detects handheld activity and cancels sleep (zero LED/rumble side effects).
    private func refreshAwakeHostSession(settings: NativeHIDSettings, now: TimeInterval) {
        guard settings.keepAliveEnabled else { return }
        _ = sendSubcommand(JoyConProtocol.subcmdRequestDeviceInfo, payload: [], now: now, quiet: true)
    }

    /// Periodically send a pure read-only 0x02 (Request Device Info) subcommand
    /// every 45s while awake and idle when `keep_alive_enabled` is true.
    /// Never resends 0x30 (Player Lights) and runs with 0x48 vibration disabled
    /// so third-party firmwares never vibrate on keep-alive packets (JH-05).
    private func sendKeepAliveIfDue(settings: NativeHIDSettings, now: TimeInterval) {
        guard settings.keepAliveEnabled else { return }
        guard sawStandardReport, buzzStopAt == nil else { return }
        guard case .monitoring = sleepPhase else { return }
        guard (now - lastHostWriteAt) >= JoyConProtocol.keepAliveIntervalSeconds else { return }
        _ = sendSubcommand(JoyConProtocol.subcmdRequestDeviceInfo, payload: [], now: now, quiet: true)
    }

    @discardableResult
    private func sendSubcommand(
        _ subcommand: UInt8,
        payload: [UInt8],
        now: TimeInterval? = nil,
        quiet: Bool = false
    ) -> Bool {
        let report = JoyConProtocol.buildSubcommandReport(
            counter: nextCounter(),
            subcommand: subcommand,
            payload: payload
        )
        let ok = sendReport(report)
        if ok {
            if let now { lastHostWriteAt = now }
            if !quiet {
                log(String(format: "Joy-Con (%@) subcommand 0x%02X sent (%d bytes)", side.rawValue, subcommand, report.count))
            }
        }
        return ok
    }

    private func stopBuzzIfDue(now: TimeInterval, force: Bool = false) {
        guard let stopAt = buzzStopAt else { return }
        guard force || now >= stopAt else { return }
        buzzStopAt = nil
        if sendReport(JoyConProtocol.buildRumbleReport(counter: nextCounter(), rumble: JoyConProtocol.neutralRumble)) {
            lastHostWriteAt = now
        }
        disableVibrationIfNeeded(now: now)
    }

    private func emitBlockingBuzz(long: Bool, now: TimeInterval) {
        let duration = long ? JoyConProtocol.longBuzzSeconds : JoyConProtocol.shortBuzzSeconds
        buzzStopAt = nil
        enableVibrationIfNeeded(now: now)
        _ = sendReport(JoyConProtocol.buildRumbleReport(counter: nextCounter(), rumble: JoyConProtocol.buzzRumble))
        sleepMicros(UInt32(duration * 1_000_000))
        _ = sendReport(JoyConProtocol.buildRumbleReport(counter: nextCounter(), rumble: JoyConProtocol.neutralRumble))
        disableVibrationIfNeeded(now: now)
    }

    @inline(__always)
    private func nextCounter() -> UInt8 {
        let value = commandCounter & 0x0F
        commandCounter = (commandCounter &+ 1) & 0x0F
        return value
    }

    @inline(__always)
    private func handleButtons(_ report: UnsafeBufferPointer<UInt8>) -> Bool {
        let current = JoyConProtocol.extractButtonMask(from: report, side: side)
        let diff = current ^ prevButtonMask
        if diff == 0 { return false }
        let pressed = current & ~prevButtonMask
        let released = prevButtonMask & ~current
        // Commit mask BEFORE dispatching callbacks so errors never desync state.
        prevButtonMask = current

        for spec in side.buttons {
            let bit = UInt16(1 << spec.bitIndex)
            if (pressed & bit) != 0 {
                onInput(spec.name, "down")
                do { try mapper.buttonDown(spec.name) }
                catch { log("buttonDown [\(spec.name)] failed: \(error.localizedDescription)") }
            }
        }
        for spec in side.buttons {
            let bit = UInt16(1 << spec.bitIndex)
            if (released & bit) != 0 {
                onInput(spec.name, "up")
                do { try mapper.buttonUp(spec.name) }
                catch { log("buttonUp [\(spec.name)] failed: \(error.localizedDescription)") }
            }
        }
        return true
    }

    @inline(__always)
    private func handleStick(_ report: UnsafeBufferPointer<UInt8>, deadzone: Double, stickMode: String) -> Bool {
        guard let raw = JoyConProtocol.extractStick(from: report, side: side) else { return false }
        let x = Double(raw.x)
        let y = Double(raw.y)
        guard let base = baseline else {
            baseline = (x, y)
            log(String(format: "Raw stick baseline (%@): x=%.1f, y=%.1f", side.rawValue, x, y))
            return false
        }
        let normX = (x - base.x) / 2048.0
        let normY = -(y - base.y) / 2048.0
        let (fx, fy) = JoyConProtocol.applyDeadzone(x: normX, y: normY, deadzone: deadzone)
        let direction = JoyConProtocol.stickDirection(x: fx, y: fy, mode: stickMode)

        if direction != nil {
            centerCount = 0
        }
        if direction != prevDirection {
            if direction == nil {
                centerCount += 1
                if centerCount >= JoyConProtocol.snapbackFrames {
                    prevDirection = nil
                    do { try mapper.stickCentered() }
                    catch { log("stickCentered failed: \(error.localizedDescription)") }
                    return true
                }
            } else {
                prevDirection = direction
                do { try mapper.stickDirection(direction!) }
                catch { log("stickDirection failed: \(error.localizedDescription)") }
                return true
            }
        }
        return false
    }

    private func publishStatus(_ status: ControllerStatus) {
        guard status != lastPublishedStatus else { return }
        lastPublishedStatus = status
        onStateChange(status)
    }
}

/// Long-lived per-side buffer & C callback context owned by `NativeJoyConHIDManager`.
///
/// Never destroyed on sleep, disconnect, or stale timeout: its `rawBuffer`,
/// `scratchBuffer`, and `opaqueContext` stay valid until `NativeJoyConHIDManager`
/// finishes shutting down its HID RunLoop and closes `IOHIDManager`.
/// This eliminates both `IOHIDDeviceRegisterInputReportCallback` context UAF and
/// late-report heap corruption.
final class HIDInputCallbackBridge {
    let side: JoyConProtocol.Side
    let rawBuffer: UnsafeMutablePointer<UInt8>
    let scratchBuffer: UnsafeMutablePointer<UInt8>
    let bufferSize: Int

    private(set) var generation: UInt64 = 0
    private(set) var activeGeneration: UInt64?
    private var dispatchReport: ((UInt32, UnsafeMutablePointer<UInt8>, CFIndex) -> Void)?

    init(side: JoyConProtocol.Side, bufferSize: Int = 64) {
        self.side = side
        self.bufferSize = bufferSize
        self.rawBuffer = .allocate(capacity: bufferSize)
        self.rawBuffer.initialize(repeating: 0, count: bufferSize)
        self.scratchBuffer = .allocate(capacity: bufferSize)
        self.scratchBuffer.initialize(repeating: 0, count: bufferSize)
    }

    deinit {
        rawBuffer.deallocate()
        scratchBuffer.deallocate()
    }

    var opaqueContext: UnsafeMutableRawPointer {
        Unmanaged.passUnretained(self).toOpaque()
    }

    @discardableResult
    func activate(handler: @escaping (UInt32, UnsafeMutablePointer<UInt8>, CFIndex) -> Void) -> UInt64 {
        generation &+= 1
        activeGeneration = generation
        dispatchReport = handler
        return generation
    }

    func deactivate(expectedGeneration: UInt64? = nil) {
        if let expected = expectedGeneration, activeGeneration != expected {
            return
        }
        activeGeneration = nil
        dispatchReport = nil
    }

    @inline(__always)
    func deliver(reportID: UInt32, ptr: UnsafeMutablePointer<UInt8>, length: CFIndex) {
        guard activeGeneration != nil, let handler = dispatchReport else { return }
        handler(reportID, ptr, length)
    }
}

/// Pure-Swift event-driven macOS `IOKit.hid` `IOHIDManager` for Nintendo Switch
/// Joy-Con (L) & (R).
///
/// Runs on a dedicated `.userInteractive` RunLoop thread:
/// - **Zero** `hidapi` C global state concurrency bugs.
/// - **Zero** idle CPU wakeups when no controller is connected (pure OS hot-plug).
/// - **Zero** heap allocations per 60Hz `0x30` HID report.
final class NativeJoyConHIDManager {
    private final class SlotContext {
        let side: JoyConProtocol.Side
        let device: IOHIDDevice
        let bridge: HIDInputCallbackBridge
        var generation: UInt64
        var isDetached = false
        var seized = false

        init(side: JoyConProtocol.Side, device: IOHIDDevice, bridge: HIDInputCallbackBridge, generation: UInt64) {
            self.side = side
            self.device = device
            self.bridge = bridge
            self.generation = generation
        }
    }

    private static let inputReportCallback: IOHIDReportCallback = { context, result, _, _, reportID, reportPtr, reportLength in
        guard result == kIOReturnSuccess, let context, reportLength > 0 else { return }
        let bridge = Unmanaged<HIDInputCallbackBridge>.fromOpaque(context).takeUnretainedValue()
        bridge.deliver(reportID: reportID, ptr: reportPtr, length: reportLength)
    }

    private let leftMapper: NativeKeyMapper
    private let rightMapper: NativeKeyMapper
    private let onInput: (String, String) -> Void
    private let onStatusChange: (JoyConProtocol.Side, ControllerStatus) -> Void
    private let log: (String) -> Void

    // Permanent per-side report buffers & C callback contexts (freed only in deinit
    // after `stop()` has joined the HID RunLoop and closed `IOHIDManager`).
    private let sideBridges: [JoyConProtocol.Side: HIDInputCallbackBridge]

    private let settingsLock = NSLock()
    private var settings: NativeHIDSettings
    private var pendingBuzz: [JoyConProtocol.Side: Bool] = [:]
    private var pendingSilence = false

    private let lifecycleLock = NSLock()
    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var isRunning = false
    private var startedSemaphore: DispatchSemaphore?

    // Owned exclusively by the HID RunLoop thread.
    private var hidManager: IOHIDManager?
    private var activeSlots: [JoyConProtocol.Side: SlotContext] = [:]
    private var processors: [JoyConProtocol.Side: JoyConDeviceProcessor] = [:]
    private var tickTimer: CFRunLoopTimer?
    private var graceTimers: [JoyConProtocol.Side: CFRunLoopTimer] = [:]
    private var sleepingDeviceID: [JoyConProtocol.Side: ObjectIdentifier] = [:]

    init(
        leftMapper: NativeKeyMapper,
        rightMapper: NativeKeyMapper,
        settings: NativeHIDSettings,
        onInput: @escaping (String, String) -> Void,
        onStatusChange: @escaping (JoyConProtocol.Side, ControllerStatus) -> Void,
        log: @escaping (String) -> Void
    ) {
        self.leftMapper = leftMapper
        self.rightMapper = rightMapper
        self.settings = settings
        self.onInput = onInput
        self.onStatusChange = onStatusChange
        self.log = log
        self.sideBridges = [
            .left: HIDInputCallbackBridge(side: .left),
            .right: HIDInputCallbackBridge(side: .right)
        ]
    }

    deinit {
        stop()
    }

    func updateSettings(_ updated: NativeHIDSettings) {
        settingsLock.lock()
        settings = updated
        settingsLock.unlock()
    }

    func requestBuzz(side: JoyConProtocol.Side, long: Bool) {
        settingsLock.lock()
        pendingBuzz[side] = long
        settingsLock.unlock()
        wakeRunLoop()
    }

    func requestBuzzConnected(long: Bool) -> [String] {
        var sides: [String] = []
        for side in [JoyConProtocol.Side.left, .right] {
            requestBuzz(side: side, long: long)
            sides.append(side.rawValue)
        }
        return sides
    }

    /// Emergency stop-vibration request for all connected controllers (JH-07).
    /// Drops any queued buzz requests and forces 0x10 neutral + 0x48 [0x00].
    func requestSilenceVibration() {
        settingsLock.lock()
        pendingBuzz.removeAll()
        pendingSilence = true
        settingsLock.unlock()
        wakeRunLoop()
    }

    func start() {
        lifecycleLock.lock()
        guard !isRunning else { lifecycleLock.unlock(); return }
        isRunning = true
        let sem = DispatchSemaphore(value: 0)
        startedSemaphore = sem
        let worker = Thread { [weak self] in
            self?.runLoopMain()
        }
        worker.name = "JoyHarnessIOKitHID"
        worker.qualityOfService = .userInteractive
        thread = worker
        lifecycleLock.unlock()
        worker.start()
        _ = sem.wait(timeout: .now() + .seconds(2))
    }

    func stop() {
        lifecycleLock.lock()
        guard isRunning else { lifecycleLock.unlock(); return }
        isRunning = false
        let loop = runLoop
        let onHIDThread = (Thread.current == thread)
        lifecycleLock.unlock()
        guard let loop else { return }
        if onHIDThread {
            teardownOnHIDThread()
            CFRunLoopStop(loop)
        } else {
            let done = DispatchSemaphore(value: 0)
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
                self?.teardownOnHIDThread()
                CFRunLoopStop(loop)
                done.signal()
            }
            CFRunLoopWakeUp(loop)
            _ = done.wait(timeout: .now() + .seconds(2))
        }
    }

    private func wakeRunLoop() {
        lifecycleLock.lock()
        let loop = runLoop
        lifecycleLock.unlock()
        guard let loop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
            self?.drainPendingBuzzesOnHIDThread()
        }
        CFRunLoopWakeUp(loop)
    }

    private func currentSettings() -> NativeHIDSettings {
        settingsLock.lock()
        let copy = settings
        settingsLock.unlock()
        return copy
    }

    // MARK: - HID RunLoop Thread

    private func runLoopMain() {
        autoreleasepool {
            let currentLoop = CFRunLoopGetCurrent()!
            lifecycleLock.lock()
            runLoop = currentLoop
            let sem = startedSemaphore
            startedSemaphore = nil
            lifecycleLock.unlock()

            let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
            hidManager = manager

            let matching: [[String: Any]] = [
                [
                    kIOHIDVendorIDKey as String: JoyConProtocol.vendorID,
                    kIOHIDProductIDKey as String: JoyConProtocol.productIDRight
                ],
                [
                    kIOHIDVendorIDKey as String: JoyConProtocol.vendorID,
                    kIOHIDProductIDKey as String: JoyConProtocol.productIDLeft
                ]
            ]
            IOHIDManagerSetDeviceMatchingMultiple(manager, matching as CFArray)

            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
                guard let context else { return }
                let owner = Unmanaged<NativeJoyConHIDManager>.fromOpaque(context).takeUnretainedValue()
                owner.onDeviceMatched(device)
            }, selfPtr)

            IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
                guard let context else { return }
                let owner = Unmanaged<NativeJoyConHIDManager>.fromOpaque(context).takeUnretainedValue()
                owner.onDeviceRemoved(device)
            }, selfPtr)

            IOHIDManagerScheduleWithRunLoop(manager, currentLoop, CFRunLoopMode.defaultMode.rawValue)
            let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            if openResult == kIOReturnSuccess {
                log("IOKit IOHIDManager active (event-driven, 0 idle wakeups)")
            } else {
                log(String(format: "IOKit IOHIDManagerOpen returned 0x%08X", openResult))
            }

            // Wire mapper haptics onto our lock-free buzz queue.
            leftMapper.setHaptic { [weak self] in self?.requestBuzz(side: .left, long: false) }
            rightMapper.setHaptic { [weak self] in self?.requestBuzz(side: .right, long: false) }

            sem?.signal()
            CFRunLoopRun()
        }
    }

    private func teardownOnHIDThread() {
        stopTickTimerOnHIDThread()
        for (_, timer) in graceTimers {
            CFRunLoopTimerInvalidate(timer)
        }
        graceTimers.removeAll()
        for side in Array(activeSlots.keys) {
            detachSlotOnHIDThread(side: side, isSleep: false)
        }
        for bridge in sideBridges.values {
            bridge.deactivate()
        }
        if let manager = hidManager, let loop = CFRunLoopGetCurrent() {
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, selfPtr)
            IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, selfPtr)
            IOHIDManagerUnscheduleFromRunLoop(manager, loop, CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            hidManager = nil
        }
        lifecycleLock.lock()
        runLoop = nil
        thread = nil
        lifecycleLock.unlock()
    }

    private func side(for device: IOHIDDevice) -> JoyConProtocol.Side? {
        guard let pidVal = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber else {
            return nil
        }
        switch pidVal.intValue {
        case JoyConProtocol.productIDLeft: return .left
        case JoyConProtocol.productIDRight: return .right
        default: return nil
        }
    }

    private func onDeviceMatched(_ device: IOHIDDevice) {
        guard let side = side(for: device) else { return }
        if activeSlots[side] != nil { return }

        let now = ProcessInfo.processInfo.systemUptime
        let devID = ObjectIdentifier(device)
        if let existing = processors[side], existing.asleep, now < existing.sleepUntil,
           sleepingDeviceID[side] == devID {
            // Same IOHIDDevice handle we just asked to sleep; wait out grace.
            // A brand-new handle means the user pressed a button to wake it up.
            let remaining = existing.sleepUntil - now
            scheduleGraceReattach(side: side, after: remaining + 0.5)
            return
        }
        sleepingDeviceID.removeValue(forKey: side)

        attachDeviceOnHIDThread(device, side: side, now: now)
    }

    private func attachDeviceOnHIDThread(_ device: IOHIDDevice, side: JoyConProtocol.Side, now: TimeInterval) {
        guard let bridge = sideBridges[side] else { return }
        if let existing = activeSlots.removeValue(forKey: side) {
            unregisterInputReportCallback(for: existing)
        }

        // Activate permanent bridge with a weak slot capture so the bridge never
        // keeps a detached SlotContext alive.
        let slot = SlotContext(side: side, device: device, bridge: bridge, generation: 0)
        slot.generation = bridge.activate { [weak self, weak slot] reportID, ptr, length in
            guard let self, let slot, !slot.isDetached else { return }
            self.onInputReport(slot: slot, reportID: reportID, ptr: ptr, length: length)
        }
        // Detect any concurrent HID clients (e.g. Chromium/Electron/Steam)
        // before attempting exclusive seize so we can diagnose JH-07 contention.
        let otherClients = Self.otherHIDClients(for: device)
        if !otherClients.isEmpty {
            log("[WARN] Raw Joy-Con (\(side.rawValue)) also opened by: \(otherClients.joined(separator: ", "))")
        }
        // Attempt exclusive seize to prevent Chromium/Electron Gamepad fetchers
        // from entering a 3.0s 0x01 retry loop on third-party Joy-Cons (JH-07).
        let seizeResult = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        if seizeResult == kIOReturnSuccess {
            slot.seized = true
            log("Raw Joy-Con (\(side.rawValue)) opened exclusively (kIOHIDOptionsTypeSeizeDevice)")
        } else {
            log(String(format: "[WARN] Raw Joy-Con (%@) exclusive seize failed (0x%08X); falling back to shared open", side.rawValue, seizeResult))
            let sharedResult = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
            if sharedResult != kIOReturnSuccess {
                log(String(format: "[WARN] Raw Joy-Con (%@) shared open returned 0x%08X", side.rawValue, sharedResult))
            }
        }
        activeSlots[side] = slot

        let mapper = (side == .left) ? leftMapper : rightMapper
        let processor = JoyConDeviceProcessor(
            side: side,
            mapper: mapper,
            sendReport: { [weak slot] bytes in
                guard let slot, !slot.isDetached, !bytes.isEmpty else { return false }
                let reportID = CFIndex(bytes[0])
                let result = bytes.withUnsafeBufferPointer { ptr -> IOReturn in
                    guard let base = ptr.baseAddress else { return kIOReturnBadArgument }
                    return IOHIDDeviceSetReport(slot.device, kIOHIDReportTypeOutput, reportID, base, ptr.count)
                }
                return result == kIOReturnSuccess
            },
            onInput: onInput,
            onStateChange: { [weak self] status in
                self?.onStatusChange(side, status)
            },
            log: log
        )
        processors[side] = processor

        IOHIDDeviceRegisterInputReportCallback(
            device,
            bridge.rawBuffer,
            CFIndex(bridge.bufferSize),
            Self.inputReportCallback,
            bridge.opaqueContext
        )

        processor.handleAttached(now: now)
        ensureTickTimerOnHIDThread()
    }

    private func onDeviceRemoved(_ device: IOHIDDevice) {
        guard let side = side(for: device) else { return }
        if sleepingDeviceID[side] == ObjectIdentifier(device) {
            sleepingDeviceID.removeValue(forKey: side)
        }
        guard let slot = activeSlots[side], slot.device === device else { return }
        detachSlotOnHIDThread(side: side, isSleep: false, externalDisconnect: true)
    }

    /// Single authoritative unregistration path for `IOHIDDeviceRegisterInputReportCallback`.
    ///
    /// Apple IOKit indexes input-report callbacks in a CFSet keyed by `context`.
    /// Passing `nil` for `context` leaves the old entry active and causes a UAF
    /// crash when the next in-flight report arrives after sleep/detach (JH-01).
    private func unregisterInputReportCallback(for slot: SlotContext) {
        guard !slot.isDetached else { return }
        slot.isDetached = true
        slot.bridge.deactivate(expectedGeneration: slot.generation)
        IOHIDDeviceRegisterInputReportCallback(
            slot.device,
            slot.bridge.rawBuffer,
            CFIndex(slot.bridge.bufferSize),
            nil,
            slot.bridge.opaqueContext
        )
        if slot.seized {
            slot.seized = false
            _ = IOHIDDeviceClose(slot.device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
    }

    /// Enumerate other processes holding an `IOHIDLibUserClient` on the same
    /// `IOHIDUserDevice` / `IOHIDDevice` (excluding WindowServer and our own PID).
    static func otherHIDClients(for device: IOHIDDevice) -> [String] {
        let selfPID = Int32(getpid())
        let service = IOHIDDeviceGetService(device)
        guard service != 0 else { return [] }

        var entriesToScan: [io_registry_entry_t] = [service]
        var parent: io_registry_entry_t = 0
        if IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS, parent != 0 {
            entriesToScan.append(parent)
        }
        defer {
            if parent != 0 { IOObjectRelease(parent) }
        }

        var results: [String] = []
        var seen = Set<String>()
        for target in entriesToScan {
            var iterator: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(target, kIOServicePlane, &iterator) == KERN_SUCCESS else {
                continue
            }
            defer { IOObjectRelease(iterator) }
            while case let entry = IOIteratorNext(iterator), entry != 0 {
                defer { IOObjectRelease(entry) }
                guard let cfProp = IORegistryEntryCreateCFProperty(
                    entry,
                    "IOUserClientCreator" as CFString,
                    kCFAllocatorDefault,
                    0
                )?.takeRetainedValue(),
                      let creator = cfProp as? String else {
                    continue
                }
                if creator.contains("WindowServer") { continue }
                if creator.hasPrefix("pid \(selfPID),") { continue }
                if seen.insert(creator).inserted {
                    results.append(creator)
                }
            }
        }
        return results
    }

    private func detachSlotOnHIDThread(side: JoyConProtocol.Side, isSleep: Bool, externalDisconnect: Bool = false) {
        guard let slot = activeSlots.removeValue(forKey: side) else { return }
        unregisterInputReportCallback(for: slot)
        processors[side]?.handleDetached(
            isSleep: isSleep,
            externalDisconnect: externalDisconnect,
            now: ProcessInfo.processInfo.systemUptime
        )
        if activeSlots.isEmpty {
            stopTickTimerOnHIDThread()
        }
    }

    private func onInputReport(
        slot: SlotContext,
        reportID: UInt32,
        ptr: UnsafeMutablePointer<UInt8>,
        length: CFIndex
    ) {
        guard !slot.isDetached, let processor = processors[slot.side], activeSlots[slot.side] === slot else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let settings = currentSettings()

        // Normalize numbered report byte 0 identically to hidapi/mac/hid.c:
        // macOS normally includes reportID at ptr[0], but prepend if omitted.
        let idByte = UInt8(truncatingIfNeeded: reportID)
        let buffer: UnsafeBufferPointer<UInt8>
        if idByte != 0 && ptr[0] != idByte {
            let copyCount = min(Int(length), slot.bridge.bufferSize - 1)
            slot.bridge.scratchBuffer[0] = idByte
            slot.bridge.scratchBuffer.advanced(by: 1).update(from: ptr, count: copyCount)
            buffer = UnsafeBufferPointer(start: slot.bridge.scratchBuffer, count: copyCount + 1)
        } else {
            buffer = UnsafeBufferPointer(start: ptr, count: Int(length))
        }

        drainPendingBuzzesOnHIDThread()
        let slept = processor.processReport(buffer, settings: settings, now: now)
        if slept {
            // Detach callback without clearing `asleep` flag; remember handle so
            // a manual wake (new IOHIDDevice instance) reconnects instantly.
            sleepingDeviceID[slot.side] = ObjectIdentifier(slot.device)
            if let removed = activeSlots.removeValue(forKey: slot.side) {
                unregisterInputReportCallback(for: removed)
            }
            if activeSlots.isEmpty {
                stopTickTimerOnHIDThread()
            }
        }
    }

    private func drainPendingBuzzesOnHIDThread() {
        settingsLock.lock()
        let shouldSilence = pendingSilence
        pendingSilence = false
        let queued = shouldSilence ? [:] : pendingBuzz
        pendingBuzz.removeAll()
        settingsLock.unlock()

        let now = ProcessInfo.processInfo.systemUptime
        if shouldSilence {
            for side in activeSlots.keys {
                processors[side]?.silenceVibration(now: now)
            }
            return
        }
        guard !queued.isEmpty else { return }
        for (side, isLong) in queued {
            guard activeSlots[side] != nil else { continue }
            processors[side]?.triggerBuzz(long: isLong, now: now)
        }
    }

    /// Adaptive timer: only exists while at least one Joy-Con is attached.
    /// When disconnected, **0 wakeups/sec**.
    private func ensureTickTimerOnHIDThread() {
        guard tickTimer == nil, let loop = CFRunLoopGetCurrent() else { return }
        let timer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault,
            CFAbsoluteTimeGetCurrent() + 0.015,
            0.015, // ~66Hz while connected; matches 0x30 cadence for timely long-press fire
            0,
            0
        ) { [weak self] _ in
            self?.onTickOnHIDThread()
        }
        tickTimer = timer
        CFRunLoopAddTimer(loop, timer, CFRunLoopMode.defaultMode)
    }

    private func stopTickTimerOnHIDThread() {
        guard let timer = tickTimer else { return }
        CFRunLoopTimerInvalidate(timer)
        tickTimer = nil
    }

    private func onTickOnHIDThread() {
        drainPendingBuzzesOnHIDThread()
        let now = ProcessInfo.processInfo.systemUptime
        let settings = currentSettings()
        for side in Array(activeSlots.keys) {
            guard let processor = processors[side] else { continue }
            if processor.tick(now: now, settings: settings) {
                if let removed = activeSlots.removeValue(forKey: side) {
                    unregisterInputReportCallback(for: removed)
                }
                // If macOS Bluetooth kept the same IOHIDDevice open without a removal
                // callback, retry re-sending 0x03 0x30 after 2 seconds.
                scheduleGraceReattach(side: side, after: 2.0)
            }
        }
        if activeSlots.isEmpty {
            stopTickTimerOnHIDThread()
        }
    }

    private func scheduleGraceReattach(side: JoyConProtocol.Side, after delay: TimeInterval) {
        if let existing = graceTimers.removeValue(forKey: side) {
            CFRunLoopTimerInvalidate(existing)
        }
        guard let loop = CFRunLoopGetCurrent() else { return }
        let timer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault,
            CFAbsoluteTimeGetCurrent() + delay,
            0,
            0,
            0
        ) { [weak self] _ in
            guard let self, let manager = self.hidManager else { return }
            self.graceTimers.removeValue(forKey: side)
            guard self.activeSlots[side] == nil,
                  let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return }
            for device in devices where self.side(for: device) == side {
                self.attachDeviceOnHIDThread(device, side: side, now: ProcessInfo.processInfo.systemUptime)
                break
            }
        }
        graceTimers[side] = timer
        CFRunLoopAddTimer(loop, timer, CFRunLoopMode.defaultMode)
    }
}
