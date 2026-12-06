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
    private static let maxOutputBytes = 8192

    /// Fire-and-forget trigger for button presses. Rejects concurrent duplicate
    /// triggers of the same script ID until the in-flight run finishes.
    func trigger(
        scriptID: String,
        kind: CustomScriptKind,
        content: String,
        timeoutMs: Int
    ) -> String {
        guard acquire(scriptID) else {
            return "busy"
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
        guard acquire(scriptID) else {
            return ScriptRunResult(
                ok: false,
                exitCode: -1,
                stdout: "",
                stderr: String(localized: "这个脚本正在运行中，请稍等。"),
                timedOut: false
            )
        }
        defer { release(scriptID) }
        return Self.executeSync(kind: kind, content: content, timeoutMs: timeoutMs)
    }

    private func acquire(_ scriptID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return runningIDs.insert(scriptID).inserted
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
        let task = Process()
        var stdinData: Data?

        var env = ProcessInfo.processInfo.environment
        let defaultPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if let existing = env["PATH"], !existing.isEmpty {
            env["PATH"] = "\(defaultPath):\(existing)"
        } else {
            env["PATH"] = defaultPath
        }
        task.environment = env

        switch kind {
        case .applescript:
            task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            task.arguments = ["-"]
            stdinData = Data(content.utf8)
        case .shell:
            task.executableURL = URL(fileURLWithPath: "/bin/zsh")
            task.arguments = ["-c", content]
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
                task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                task.arguments = [expanded]
            } else if FileManager.default.isExecutableFile(atPath: expanded) {
                task.executableURL = URL(fileURLWithPath: expanded)
                task.arguments = []
            } else {
                task.executableURL = URL(fileURLWithPath: "/bin/zsh")
                task.arguments = [expanded]
            }
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        task.standardOutput = stdoutPipe
        task.standardError = stderrPipe
        let stdinPipe = Pipe()
        if stdinData != nil {
            task.standardInput = stdinPipe
        }

        do {
            try task.run()
        } catch {
            return ScriptRunResult(
                ok: false,
                exitCode: -1,
                stdout: "",
                stderr: error.localizedDescription,
                timedOut: false
            )
        }

        if let stdinData {
            stdinPipe.fileHandleForWriting.write(stdinData)
            try? stdinPipe.fileHandleForWriting.close()
        }

        let stateLock = NSLock()
        var timedOut = false
        let timeoutWork = DispatchWorkItem {
            guard task.isRunning else { return }
            stateLock.lock()
            timedOut = true
            stateLock.unlock()
            let pid = task.processIdentifier
            task.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3) {
                if task.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + .milliseconds(clampedTimeout),
            execute: timeoutWork
        )

        let readGroup = DispatchGroup()
        let pipeLock = NSLock()
        var stdoutData = Data()
        var stderrData = Data()

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = readCapped(stdoutPipe.fileHandleForReading)
            pipeLock.lock(); stdoutData = data; pipeLock.unlock()
            readGroup.leave()
        }
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = readCapped(stderrPipe.fileHandleForReading)
            pipeLock.lock(); stderrData = data; pipeLock.unlock()
            readGroup.leave()
        }

        task.waitUntilExit()
        timeoutWork.cancel()
        _ = readGroup.wait(timeout: .now() + .seconds(1))

        stateLock.lock()
        let didTimeout = timedOut
        stateLock.unlock()

        pipeLock.lock()
        let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
        let stderr = String(data: stderrData, encoding: .utf8) ?? ""
        pipeLock.unlock()
        let status = task.terminationStatus
        return ScriptRunResult(
            ok: !didTimeout && status == 0,
            exitCode: status,
            stdout: stdout,
            stderr: stderr,
            timedOut: didTimeout
        )
    }

    private static func readCapped(_ handle: FileHandle) -> Data {
        var collected = Data()
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            if collected.count < maxOutputBytes {
                let remaining = maxOutputBytes - collected.count
                collected.append(chunk.prefix(remaining))
            }
        }
        return collected
    }
}
