import Darwin
import Foundation

enum CustomScriptKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case applescript
    case shell
    case file

    var id: String { rawValue }

    var title: String {
        switch self {
        case .applescript: return "AppleScript"
        case .shell: return "Shell (zsh)"
        case .file: return String(localized: "脚本文件")
        }
    }

    var placeholder: String {
        switch self {
        case .applescript:
            return "tell application \"System Events\" to keystroke \"k\" using command down"
        case .shell:
            return "open -a \"Safari\""
        case .file:
            return "~/Scripts/my-action.sh"
        }
    }
}

struct CustomScriptDefinition: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var kind: CustomScriptKind
    var content: String
    var timeoutSeconds: Double

    init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        kind: CustomScriptKind,
        content: String,
        timeoutSeconds: Double = 5.0
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.content = content
        self.timeoutSeconds = max(1.0, min(60.0, timeoutSeconds))
    }

    var dictionary: [String: Any] {
        [
            "name": name,
            "kind": kind.rawValue,
            "content": content,
            "timeout_seconds": timeoutSeconds
        ]
    }

    static func from(id: String, dictionary: [String: Any]) -> CustomScriptDefinition? {
        guard let name = dictionary["name"] as? String,
              let rawKind = dictionary["kind"] as? String,
              let kind = CustomScriptKind(rawValue: rawKind),
              let content = dictionary["content"] as? String else { return nil }
        let timeout = (dictionary["timeout_seconds"] as? NSNumber)?.doubleValue ?? 5.0
        return CustomScriptDefinition(
            id: id,
            name: name,
            kind: kind,
            content: content,
            timeoutSeconds: timeout
        )
    }
}

struct CustomScriptTemplate: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let name: String
    let kind: CustomScriptKind
    let content: String
    let timeoutSeconds: Double

    static var builtIn: [CustomScriptTemplate] {
        [
            CustomScriptTemplate(
                id: "browser-select-element",
                title: String(localized: "浏览器选择元素（Antigravity / 通用）"),
                subtitle: String(localized: "在当前前台窗口里查找并点击「选择元素 / Select element」按钮。"),
                name: String(localized: "选元素"),
                kind: .applescript,
                content: """
-- Find and click a button matching these keywords in the frontmost app window.
-- Adjust the keywords list to match the button's accessibility title or description.
set keywords to {"Select element", "\(String(localized: "选择元素"))", "Inspect", "Element"}
tell application "System Events"
    set frontProc to first process whose frontmost is true
    if name of frontProc is "JoyHarness" then
        return "\(String(localized: "当前前台是 JoyHarness 窗口。请绑定到手柄按键后，切到目标应用再按手柄触发。"))"
    end if
    tell frontProc
        if (count of windows) is 0 then error "No active window"
        set allElems to entire contents of front window
        repeat with elem in allElems
            try
                set r to role of elem
                if r is "AXButton" or r is "AXCheckBox" then
                    set descText to ""
                    set titleText to ""
                    try
                        set descText to description of elem as text
                    end try
                    try
                        set titleText to title of elem as text
                    end try
                    set combined to descText & " " & titleText
                    repeat with kw in keywords
                        if combined contains (kw as text) then
                            click elem
                            return "Clicked: " & combined
                        end if
                    end repeat
                end if
            end try
        end repeat
    end tell
end tell
error "Element picker button not found in front window"
""",
                timeoutSeconds: 10
            ),
            CustomScriptTemplate(
                id: "open-app",
                title: String(localized: "打开或切换应用"),
                subtitle: String(localized: "一键唤起指定 macOS 应用，把应用名改成你常用的即可。"),
                name: String(localized: "打开应用"),
                kind: .shell,
                content: "open -a \"Notes\"",
                timeoutSeconds: 5
            ),
            CustomScriptTemplate(
                id: "run-local-file",
                title: String(localized: "运行本机脚本文件"),
                subtitle: String(localized: "指向本地 .sh 或 .scpt 文件，方便在外部编辑器里维护。"),
                name: String(localized: "本地脚本"),
                kind: .file,
                content: "~/Scripts/joyharness-action.sh",
                timeoutSeconds: 10
            )
        ]
    }
}

struct ScriptRunResult: Equatable, Sendable {
    let ok: Bool
    let exitCode: Int32
    let stdout: String
    let stderr: String
    let timedOut: Bool

    var summary: String {
        if timedOut {
            return String(localized: "执行超时，已强制中止。")
        }
        let output = [stdout, stderr]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        if ok {
            return output ?? String(localized: "执行成功。")
        }
        if let output {
            return output
        }
        return String(localized: "执行失败（退出码 \(exitCode)）。")
    }
}

/// Runs user-defined scripts asynchronously inside the native app process so
/// they inherit macOS Accessibility/Automation grants without blocking HID I/O.
final class ScriptRunner: @unchecked Sendable {
    static let shared = ScriptRunner()

    private let queue = DispatchQueue(
        label: "com.yongboxia.joyharness.script-runner",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let lock = NSLock()
    private var runningIDs = Set<String>()
    private static let maxConcurrentScripts = 8
    private static let maxOutputBytes = 8192

    private enum AcquireStatus {
        case acquired
        case duplicate
        case limitReached
    }

    /// Fire-and-forget trigger for button presses. Rejects concurrent duplicate
    /// triggers of the same script ID and enforces a global concurrency cap.
    func trigger(
        scriptID: String,
        kind: CustomScriptKind,
        content: String,
        timeoutMs: Int
    ) -> String {
        switch acquire(scriptID) {
        case .duplicate, .limitReached:
            return "busy"
        case .acquired:
            break
        }
        queue.async { [weak self] in
            defer { self?.release(scriptID) }
            let result = Self.executeSync(kind: kind, content: content, timeoutMs: timeoutMs)
            if result.ok {
                NSLog("JoyHarness script [%@] ok: %@", scriptID, result.summary)
            } else {
                NSLog("JoyHarness script [%@] failed: %@", scriptID, result.summary)
            }
        }
        return "started"
    }

    /// Synchronous execution for interactive "Test Run" and automated tests.
    func runAndWait(
        scriptID: String,
        kind: CustomScriptKind,
        content: String,
        timeoutMs: Int
    ) -> ScriptRunResult {
        switch acquire(scriptID) {
        case .duplicate:
            return ScriptRunResult(
                ok: false,
                exitCode: -1,
                stdout: "",
                stderr: String(localized: "这个脚本正在运行中，请稍等。"),
                timedOut: false
            )
        case .limitReached:
            return ScriptRunResult(
                ok: false,
                exitCode: -1,
                stdout: "",
                stderr: String(localized: "同时运行的脚本太多，请稍等。"),
                timedOut: false
            )
        case .acquired:
            break
        }
        defer { release(scriptID) }
        return Self.executeSync(kind: kind, content: content, timeoutMs: timeoutMs)
    }

    private func acquire(_ scriptID: String) -> AcquireStatus {
        lock.lock()
        defer { lock.unlock() }
        if runningIDs.contains(scriptID) { return .duplicate }
        if runningIDs.count >= Self.maxConcurrentScripts { return .limitReached }
        runningIDs.insert(scriptID)
        return .acquired
    }

    private func release(_ scriptID: String) {
        lock.lock()
        runningIDs.remove(scriptID)
        lock.unlock()
    }

    private static func executeSync(
        kind: CustomScriptKind,
        content: String,
        timeoutMs: Int
    ) -> ScriptRunResult {
        let clampedTimeout = max(200, min(60_000, timeoutMs))
        let executablePath: String
        let arguments: [String]
        var stdinData: Data?

        switch kind {
        case .applescript:
            executablePath = "/usr/bin/osascript"
            arguments = ["-"]
            stdinData = Data(content.utf8)
        case .shell:
            executablePath = "/bin/zsh"
            arguments = ["-c", content]
        case .file:
            let expanded = NSString(string: content.trimmingCharacters(in: .whitespacesAndNewlines)).expandingTildeInPath
            guard !expanded.isEmpty, FileManager.default.fileExists(atPath: expanded) else {
                return ScriptRunResult(
                    ok: false,
                    exitCode: 127,
                    stdout: "",
                    stderr: String(localized: "找不到脚本文件：\(expanded)"),
                    timedOut: false
                )
            }
            let lower = expanded.lowercased()
            if lower.hasSuffix(".scpt") || lower.hasSuffix(".applescript") {
                executablePath = "/usr/bin/osascript"
                arguments = [expanded]
            } else if FileManager.default.isExecutableFile(atPath: expanded) {
                executablePath = expanded
                arguments = []
            } else {
                executablePath = "/bin/zsh"
                arguments = [expanded]
            }
        }

        var env = ProcessInfo.processInfo.environment
        let defaultPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if let existing = env["PATH"], !existing.isEmpty {
            env["PATH"] = "\(defaultPath):\(existing)"
        } else {
            env["PATH"] = defaultPath
        }

        // Create stdout/stderr pipes and an optional stdin pipe only when needed.
        var stdoutFDs: [Int32] = [-1, -1]
        var stderrFDs: [Int32] = [-1, -1]
        var stdinFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&stdoutFDs) == 0 else {
            return ScriptRunResult(ok: false, exitCode: -1, stdout: "", stderr: String(cString: strerror(errno)), timedOut: false)
        }
        guard Darwin.pipe(&stderrFDs) == 0 else {
            Darwin.close(stdoutFDs[0]); Darwin.close(stdoutFDs[1])
            return ScriptRunResult(ok: false, exitCode: -1, stdout: "", stderr: String(cString: strerror(errno)), timedOut: false)
        }
        if stdinData != nil, Darwin.pipe(&stdinFDs) != 0 {
            Darwin.close(stdoutFDs[0]); Darwin.close(stdoutFDs[1])
            Darwin.close(stderrFDs[0]); Darwin.close(stderrFDs[1])
            return ScriptRunResult(ok: false, exitCode: -1, stdout: "", stderr: String(cString: strerror(errno)), timedOut: false)
        }

        // Spawn inside its own process group (POSIX_SPAWN_SETPGROUP, pgroup=0)
        // so timeouts terminate the entire descendant process tree instead of
        // leaving background shell children holding stdout/stderr open.
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_adddup2(&fileActions, stdoutFDs[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stderrFDs[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, stdoutFDs[0])
        posix_spawn_file_actions_addclose(&fileActions, stdoutFDs[1])
        posix_spawn_file_actions_addclose(&fileActions, stderrFDs[0])
        posix_spawn_file_actions_addclose(&fileActions, stderrFDs[1])
        if stdinData != nil {
            posix_spawn_file_actions_adddup2(&fileActions, stdinFDs[0], STDIN_FILENO)
            posix_spawn_file_actions_addclose(&fileActions, stdinFDs[0])
            posix_spawn_file_actions_addclose(&fileActions, stdinFDs[1])
        } else {
            posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)

        let argvStrings = [executablePath] + arguments
        let envStrings = env.map { "\($0.key)=\($0.value)" }
        let cArgv = argvStrings.map { strdup($0) } + [nil]
        let cEnv = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgv where ptr != nil { free(ptr) }
            for ptr in cEnv where ptr != nil { free(ptr) }
        }

        var pid: pid_t = -1
        let spawnErr = posix_spawn(&pid, executablePath, &fileActions, &attr, cArgv, cEnv)

        // Parent closes child-owned pipe ends immediately.
        Darwin.close(stdoutFDs[1])
        Darwin.close(stderrFDs[1])
        if stdinFDs[0] >= 0 { Darwin.close(stdinFDs[0]) }

        guard spawnErr == 0, pid > 0 else {
            Darwin.close(stdoutFDs[0])
            Darwin.close(stderrFDs[0])
            if stdinFDs[1] >= 0 { Darwin.close(stdinFDs[1]) }
            return ScriptRunResult(
                ok: false,
                exitCode: -1,
                stdout: "",
                stderr: String(cString: strerror(spawnErr)),
                timedOut: false
            )
        }

        // Write stdin asynchronously with POSIX write so large AppleScripts
        // cannot deadlock the stdout reader and early child exit returns EPIPE
        // instead of throwing an ObjC NSFileHandleOperationException.
        if let stdinData, stdinFDs[1] >= 0 {
            let writeFD = stdinFDs[1]
            DispatchQueue.global(qos: .userInitiated).async {
                defer { Darwin.close(writeFD) }
                var one: Int32 = 1
                _ = Darwin.setsockopt(writeFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                stdinData.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var offset = 0
                    while offset < raw.count {
                        let written = Darwin.write(writeFD, base.advanced(by: offset), raw.count - offset)
                        if written > 0 { offset += written; continue }
                        if written < 0 && errno == EINTR { continue }
                        return
                    }
                }
            }
        }

        let readGroup = DispatchGroup()
        let pipeLock = NSLock()
        var stdoutData = Data()
        var stderrData = Data()
        let outReadFD = stdoutFDs[0]
        let errReadFD = stderrFDs[0]

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = readCapped(outReadFD)
            pipeLock.lock(); stdoutData = data; pipeLock.unlock()
            readGroup.leave()
        }
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = readCapped(errReadFD)
            pipeLock.lock(); stderrData = data; pipeLock.unlock()
            readGroup.leave()
        }

        let stateLock = NSLock()
        var timedOut = false
        var reaped = false
        let timeoutWork = DispatchWorkItem {
            stateLock.lock()
            if reaped { stateLock.unlock(); return }
            timedOut = true
            stateLock.unlock()
            // Terminate the entire process group, then escalate to SIGKILL.
            _ = Darwin.kill(-pid, SIGTERM)
            _ = Darwin.kill(pid, SIGTERM)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3) {
                stateLock.lock()
                let stillAlive = !reaped
                stateLock.unlock()
                if stillAlive {
                    _ = Darwin.kill(-pid, SIGKILL)
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + .milliseconds(clampedTimeout),
            execute: timeoutWork
        )

        var rawStatus: Int32 = 0
        while Darwin.waitpid(pid, &rawStatus, 0) < 0 {
            if errno == EINTR { continue }
            break
        }
        stateLock.lock()
        reaped = true
        let didTimeout = timedOut
        stateLock.unlock()
        timeoutWork.cancel()

        if didTimeout {
            // Re-send SIGKILL to the process group so no orphan descendant keeps
            // the stdout/stderr pipes open after the leader exited.
            _ = Darwin.kill(-pid, SIGKILL)
        }

        _ = readGroup.wait(timeout: .now() + .seconds(1))

        pipeLock.lock()
        let stdout = String(decoding: stdoutData, as: UTF8.self)
        let stderr = String(decoding: stderrData, as: UTF8.self)
        pipeLock.unlock()

        let exitCode: Int32
        if (rawStatus & 0x7F) == 0 {
            exitCode = (rawStatus >> 8) & 0xFF
        } else {
            exitCode = 128 + (rawStatus & 0x7F)
        }
        return ScriptRunResult(
            ok: !didTimeout && exitCode == 0,
            exitCode: exitCode,
            stdout: stdout,
            stderr: stderr,
            timedOut: didTimeout
        )
    }

    private static func readCapped(_ fd: Int32) -> Data {
        defer { Darwin.close(fd) }
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                if collected.count < maxOutputBytes {
                    let remaining = maxOutputBytes - collected.count
                    collected.append(buffer, count: min(count, remaining))
                }
                continue
            }
            if count < 0 && errno == EINTR {
                continue
            }
            break
        }
        return collected
    }
}
