import Foundation

/// The runtime's exit code for "another runtime already holds the lock".
///
/// Defined by the runtime, in src/process_guard.py. The contract check asserts
/// the two agree, because a drift here is silent: the app would describe a
/// duplicate launch as a crash and tell the user to restart something that is
/// already running.
let runtimeAlreadyRunningExitCode: Int32 = 3

@MainActor
final class RuntimeManager {
    private let state: AppState
    private let gatewayToken: String?
    private let onUnexpectedExit: (() -> Void)?
    private var process: Process?
    private var logHandle: FileHandle?
    private var stopping = false
    private var autoRestartTask: Task<Void, Never>?
    private var recentCrashTimestamps: [Date] = []
    private static let maxAutoRestartsPerWindow = 5
    private static let autoRestartWindowSeconds: TimeInterval = 60

    init(
        state: AppState,
        gatewayToken: String? = nil,
        onUnexpectedExit: (() -> Void)? = nil
    ) {
        self.state = state
        self.gatewayToken = gatewayToken
        self.onUnexpectedExit = onUnexpectedExit
    }

    func startIfNeeded() {
        guard state.buildFlavor == "production" else { return }
        guard process?.isRunning != true else { return }
        autoRestartTask?.cancel()
        autoRestartTask = nil

        do {
            let executable = try runtimeExecutableURL()
            let configURL = try prepareDataDirectory()
            terminateRuntimesNotOwnedByUs(configPath: configURL.path)
            let logsURL = state.runtimeURL.appendingPathComponent("Logs", isDirectory: true)
            let logURL = logsURL.appendingPathComponent("runtime.log")
            rotateLogIfLarge(at: logURL)
            if !FileManager.default.fileExists(atPath: logURL.path) {
                FileManager.default.createFile(atPath: logURL.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: logURL)
            try handle.seekToEnd()

            try? FileManager.default.removeItem(at: state.ipcURL.appendingPathComponent("status.json"))
            let task = Process()
            task.executableURL = executable
            task.arguments = ["--native-client", "--no-admin-warn", "--config", configURL.path]
            task.currentDirectoryURL = state.runtimeURL
            var environment = ProcessInfo.processInfo.environment
            environment["JOYHARNESS_INPUT_BACKEND"] = "native"
            environment["JOYHARNESS_NATIVE_INPUT_SOCKET"] = state.ipcURL.appendingPathComponent("input.sock").path
            environment["JOYHARNESS_IPC_DIR"] = state.ipcURL.path
            if let gatewayToken {
                environment["JOYHARNESS_GATEWAY_TOKEN"] = gatewayToken
            }
            task.environment = environment
            task.standardOutput = handle
            task.standardError = handle
            stopping = false
            task.terminationHandler = { [weak self, weak task] terminated in
                guard let self, let task else { return }
                Task { @MainActor in
                    guard self.process === task else { return }
                    self.process = nil
                    try? self.logHandle?.close()
                    self.logHandle = nil
                    let exitCode = terminated.terminationStatus
                    if !self.stopping && exitCode != 0 {
                        // Release any keys held by the gateway before the runtime died
                        // so a crash never leaves Cmd/Shift/Option stuck down.
                        self.onUnexpectedExit?()
                        if exitCode != runtimeAlreadyRunningExitCode, self.scheduleAutoRestart(exitCode: exitCode) {
                            NSLog("JoyHarness: runtime exited with code %d; auto-restarting", exitCode)
                        } else {
                            self.state.lastError = Self.stopReason(for: exitCode)
                        }
                    }
                    self.state.refreshStatus()
                }
            }
            try task.run()
            process = task
            logHandle = handle
            state.reloadMappingConfiguration()
            state.refreshStatus()
        } catch {
            try? logHandle?.close()
            logHandle = nil
            state.lastError = String(localized: "JoyHarness 没能启动：\(error.localizedDescription)")
        }
    }

    func restart() {
        recentCrashTimestamps.removeAll()
        stop()
        startIfNeeded()
    }

    func stop() {
        autoRestartTask?.cancel()
        autoRestartTask = nil
        guard let task = process else { return }
        stopping = true
        if task.isRunning {
            task.terminate()
            // Bounded, then insist.
            //
            // This was waitUntilExit(), which has no timeout, called from
            // applicationWillTerminate on the main thread -- so a runtime that
            // did not exit took the whole app down with it and "quit" simply
            // hung. A runtime can stall on shutdown for reasons outside its
            // control: a reader thread parked inside hidapi's C code keeps the
            // interpreter from finishing, and that needs a real device to
            // happen, which is why it shows up on a machine with a Joy-Con
            // paired and not on one without.
            //
            // Leaving a killed runtime behind is recoverable -- the next
            // launch clears leftovers. An app that cannot be quit is not.
            if !waitForExit(task, timeout: 3) {
                NSLog("JoyHarness: runtime did not exit on request; killing it")
                kill(task.processIdentifier, SIGKILL)
                _ = waitForExit(task, timeout: 1)
            }
        }
        process = nil
        try? logHandle?.close()
        logHandle = nil
    }

    private func scheduleAutoRestart(exitCode: Int32) -> Bool {
        let now = Date()
        recentCrashTimestamps.removeAll { now.timeIntervalSince($0) > Self.autoRestartWindowSeconds }
        guard recentCrashTimestamps.count < Self.maxAutoRestartsPerWindow else {
            return false
        }
        recentCrashTimestamps.append(now)
        let attempt = recentCrashTimestamps.count
        let delaySeconds: Double
        switch attempt {
        case 1: delaySeconds = 0.8
        case 2: delaySeconds = 2.0
        default: delaySeconds = 4.0
        }
        autoRestartTask?.cancel()
        autoRestartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.stopping, self.process == nil else { return }
            NSLog("JoyHarness: restarting runtime (attempt %d after exit %d)", attempt, exitCode)
            self.startIfNeeded()
        }
        return true
    }

    /// Wait for a process to exit, up to a deadline. True if it did.
    private func waitForExit(_ task: Process, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while task.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        return !task.isRunning
    }

    /// Kill any runtime already using this data directory that is not our own.
    ///
    /// Upgrades leave them behind. The app terminates its child on a clean
    /// quit, but replacing JoyHarness.app -- by dragging it over the old one,
    /// or through the updater -- does not go through that path, so the
    /// previous version's runtime keeps running, keeps reading the Joy-Cons
    /// and keeps rewriting status.json. The new one then starts beside it.
    ///
    /// The runtime's own single-instance lock does not help here: a runtime
    /// from before that lock existed never takes it, so it is invisible to
    /// every later version. Only the app can see it, and only by looking at
    /// the process list.
    ///
    /// Matching is on the --config path, so this touches exactly the
    /// processes that share this installation's data directory and nothing
    /// else -- a development runtime pointed at its own directory keeps
    /// running.
    /// Shared helper also used by the pure-Swift `NativeRuntimeEngine` on first
    /// launch after upgrading from v0.2.x so leftover Python runtimes are stopped.
    nonisolated static func terminateLegacyRuntimes(configPath: String, excluding ownPID: pid_t? = nil) {
        let stale = matchingRuntimePIDs(configPath: configPath, excluding: ownPID)
        guard !stale.isEmpty else { return }

        for pid in stale {
            NSLog("JoyHarness: terminating a leftover runtime (pid \(pid))")
            kill(pid, SIGTERM)
        }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline && stale.contains(where: { kill($0, 0) == 0 }) {
            Thread.sleep(forTimeInterval: 0.08)
        }
        let stillMatching = Set(matchingRuntimePIDs(configPath: configPath, excluding: ownPID))
        for pid in stale where stillMatching.contains(pid) && kill(pid, 0) == 0 {
            NSLog("JoyHarness: leftover runtime \(pid) ignored SIGTERM; killing")
            kill(pid, SIGKILL)
        }
    }

    private func terminateRuntimesNotOwnedByUs(configPath: String) {
        Self.terminateLegacyRuntimes(configPath: configPath, excluding: process?.processIdentifier)
    }

    /// Match strictly processes owned by our UID whose executable basename is
    /// `JoyHarnessRuntime` and whose arguments contain `--config <configPath>`
    /// as a complete suffix or token (never matching grep/editors/other dirs).
    nonisolated private static func matchingRuntimePIDs(configPath: String, excluding ownPID: pid_t?) -> [pid_t] {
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
            guard parts.count == 2,
                  let pid = pid_t(parts[0]),
                  pid != ownPID, pid != selfPID else { continue }
            let command = String(parts[1])
            guard let configRange = command.range(of: needle) else { continue }
            // Ensure `--config <path>` ends at EOL or whitespace (not `.backup`).
            if configRange.upperBound != command.endIndex,
               !command[configRange.upperBound].isWhitespace {
                continue
            }
            // Executable segment before ` --` must end with `/JoyHarnessRuntime` or equal `JoyHarnessRuntime`.
            let beforeFlags = command.components(separatedBy: " --").first ?? command
            guard beforeFlags == "JoyHarnessRuntime" || beforeFlags.hasSuffix("/JoyHarnessRuntime") else {
                continue
            }
            matches.append(pid)
        }
        return matches
    }

    /// Why the backend stopped, in terms the user can act on.
    ///
    /// Exit code 3 is the runtime refusing to start because another one
    /// already holds the lock. That is not a crash, and telling the user it
    /// stopped unexpectedly would send them to restart a service that is in
    /// fact already running -- which is what they would have been told before
    /// this existed.
    static func stopReason(for status: Int32) -> String {
        if status == runtimeAlreadyRunningExitCode {
            return String(localized: "已经有一个 JoyHarness 在运行了。如果手柄没反应，退出 JoyHarness 再打开一次。")
        }
        return String(localized: "JoyHarness 意外停止了，可以在连接页重新启动。（代码 \(status)）")
    }

    /// Start a fresh log once the current one gets big.
    ///
    /// The app appends every runtime's output to this file, so without this it
    /// grows without limit and mixes processes and dates together: the file
    /// that had to be read to diagnose the 2026-09-14 crash was 14MB of 181k
    /// lines spanning several days and two different builds. One previous file
    /// is kept, which is enough to cover a crash that happened just before a
    /// restart.
    private func rotateLogIfLarge(at logURL: URL) {
        let maximumBytes = 8 * 1024 * 1024
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: logURL.path),
              let size = attributes[.size] as? Int, size > maximumBytes else { return }
        let previousURL = logURL.deletingLastPathComponent()
            .appendingPathComponent("runtime.previous.log")
        try? FileManager.default.removeItem(at: previousURL)
        try? FileManager.default.moveItem(at: logURL, to: previousURL)
    }

    /// The bundled Python runtime for the architecture we are running on.
    ///
    /// The app binary is universal, but the runtime cannot be: hidapi ships
    /// separate arm64 and x86_64 wheels and no universal2 build, so
    /// PyInstaller produces one slice per architecture. Both are bundled,
    /// under Runtime/<arch>/, and the right one is chosen here.
    ///
    /// Note this is the *process* architecture, not the hardware's. Under
    /// Rosetta a universal app runs as x86_64 and must launch the x86_64
    /// runtime, so asking the CPU what it is would pick the wrong one.
    private func runtimeExecutableURL() throws -> URL {
        guard let resourceURL = Bundle.main.resourceURL else {
            throw RuntimeManagerError.missingResources
        }

        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif

        let template = Bundle.main.object(forInfoDictionaryKey: "JoyHarnessRuntimeExecutable") as? String
            ?? "Runtime/{arch}/JoyHarnessRuntime/JoyHarnessRuntime"
        var candidates = [template.replacingOccurrences(of: "{arch}", with: architecture)]
        // A single-architecture build from before the universal layout.
        candidates.append("Runtime/JoyHarnessRuntime/JoyHarnessRuntime")

        for relativePath in candidates {
            let url = resourceURL.appendingPathComponent(relativePath)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        throw RuntimeManagerError.missingRuntimeForArchitecture(architecture)
    }

    private func prepareDataDirectory() throws -> URL {
        let manager = FileManager.default
        let configDirectory = state.runtimeURL.appendingPathComponent("config", isDirectory: true)
        let logsDirectory = state.runtimeURL.appendingPathComponent("Logs", isDirectory: true)
        try manager.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        try manager.createDirectory(at: logsDirectory, withIntermediateDirectories: true)
        try manager.createDirectory(at: state.ipcURL, withIntermediateDirectories: true)

        let destination = configDirectory.appendingPathComponent("user.json")
        guard let source = Bundle.main.url(forResource: "DefaultConfig", withExtension: "json") else {
            throw RuntimeManagerError.missingDefaultConfiguration
        }

        // The defaults this build ships, kept beside the user's file so a later
        // upgrade can tell a mapping the user chose from one they merely never
        // touched. Without it the two are indistinguishable and the only safe
        // move is to change nothing.
        let shipped = configDirectory.appendingPathComponent("shipped-default.json")

        if !manager.fileExists(atPath: destination.path) {
            try manager.copyItem(at: source, to: destination)
            try? manager.removeItem(at: shipped)
            try? manager.copyItem(at: source, to: shipped)
            return destination
        }

        // An installed config is never touched except when this build ships a
        // newer config_version. Without that check the very first install's
        // file lives forever: every later fix to the shipped mappings reached
        // the app bundle but never the file the runtime and the mapping editor
        // actually read, so the app kept running mappings that no longer
        // existed anywhere in the source tree.
        //
        // What it must not do is take the user's own mappings with it. Until
        // 0.2.0 an upgrade replaced the whole file, so anyone who had remapped
        // a button lost it to a timestamped backup they had no reason to look
        // for. An upgrade now merges: a value the user still shares with the
        // defaults they were given moves to the new default, and anything they
        // changed stays exactly as it is.
        if configVersion(at: source) > configVersion(at: destination) {
            let stamp = ISO8601DateFormatter().string(from: Date())
                .replacingOccurrences(of: ":", with: "-")
            let existingRaw = try Data(contentsOf: destination)
            let parsedInstalled = (try? JSONSerialization.jsonObject(with: existingRaw)) as? [String: Any]
            let backupName = parsedInstalled == nil
                ? "user-corrupt-\(stamp).json.backup"
                : "user-\(stamp).json.backup"
            let backup = configDirectory.appendingPathComponent(backupName)
            // Require the backup to persist before overwriting the user's file.
            try existingRaw.write(to: backup, options: .atomic)
            Self.pruneUpgradeBackups(in: configDirectory)

            let installed = parsedInstalled ?? [:]
            let incoming = try jsonObject(at: source)
            // No stored baseline means this install predates the merge, and
            // every difference could be the user's. Treating the new defaults
            // as the baseline keeps all of them: nothing is overwritten unless
            // it can be shown to be untouched.
            let baseline = (try? jsonObject(at: shipped)) ?? incoming
            let merged = ConfigMerge.merge(installed: installed, incoming: incoming, baseline: baseline)
            let data = try JSONSerialization.data(
                withJSONObject: merged, options: [.prettyPrinted, .sortedKeys]
            )
            try (data + Data("\n".utf8)).write(to: destination, options: .atomic)
            try? manager.removeItem(at: shipped)
            try? manager.copyItem(at: source, to: shipped)
        } else if !manager.fileExists(atPath: shipped.path) {
            // First run of a build that keeps a baseline, on a config that is
            // already current: record what this build ships so the *next*
            // upgrade has something to compare against.
            try? manager.copyItem(at: source, to: shipped)
        }

        return destination
    }

    private static func pruneUpgradeBackups(in configDirectory: URL, limit: Int = 20) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: configDirectory,
            includingPropertiesForKeys: nil
        ) else { return }
        let matching = entries
            .filter { $0.lastPathComponent.hasPrefix("user-") && $0.lastPathComponent.hasSuffix(".json.backup") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard matching.count > limit else { return }
        for stale in matching.dropLast(limit) {
            try? FileManager.default.removeItem(at: stale)
        }
    }

    private func jsonObject(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RuntimeManagerError.missingDefaultConfiguration
        }
        return root
    }

    /// `config_version` from a config file, or 0 when absent -- which is what
    /// every pre-versioning config reads as, so those always get upgraded.
    private func configVersion(at url: URL) -> Int {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = root["config_version"] as? Int else { return 0 }
        return version
    }
}

enum RuntimeManagerError: LocalizedError {
    case missingResources
    case missingRuntimeForArchitecture(String)
    case missingDefaultConfiguration

    var errorDescription: String? {
        switch self {
        case .missingResources:
            return String(localized: "JoyHarness 少了一些文件，可能是没装全。重新安装一次。")
        case .missingRuntimeForArchitecture(let architecture):
            // 说清楚是哪一半缺了：装错架构的包是这里唯一会发生的事，
            // 而"找不到运行时"本身不足以让人知道该换哪个下载。
            return String(localized: "这个安装包不包含 \(architecture) 版本的运行时，请下载通用版本的 JoyHarness。")
        case .missingDefaultConfiguration:
            return String(localized: "找不到默认的按键配置，可能是没装全。重新安装一次。")
        }
    }
}
