import Darwin
import Foundation

struct DiagnosticSnapshot: Sendable {
    let buildFlavor: String
    let runtimeURL: URL
    let ipcURL: URL
    let serviceRunning: Bool
    let paused: Bool
    let connectionMode: String
    let leftController: ControllerStatus
    let rightController: ControllerStatus
    let accessibilityGranted: Bool
    let launchAtLoginStatus: String
    let appearance: String
}

enum DiagnosticsExporter {
    static func export(snapshot: DiagnosticSnapshot, to destination: URL) throws {
        let manager = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("JoyHarness-Diagnostics-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        let summary: [String: Any] = [
            "created_at": ISO8601DateFormatter().string(from: Date()),
            "app_version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            "bundle_id": Bundle.main.bundleIdentifier ?? "unknown",
            "build_flavor": snapshot.buildFlavor,
            "macos": ProcessInfo.processInfo.operatingSystemVersionString,
            "architecture": ProcessInfo.processInfo.machineArchitecture,
            "runtime_path": abbreviateHome(snapshot.runtimeURL.path),
            "service_running": snapshot.serviceRunning,
            "paused": snapshot.paused,
            "connection_mode": snapshot.connectionMode,
            "left_controller": controllerPayload(snapshot.leftController),
            "right_controller": controllerPayload(snapshot.rightController),
            "accessibility_granted": snapshot.accessibilityGranted,
            "launch_at_login": snapshot.launchAtLoginStatus,
            "appearance": snapshot.appearance
        ]
        try writeJSON(summary, to: root.appendingPathComponent("summary.json"))

        copyIfPresent(snapshot.ipcURL.appendingPathComponent("status.json"), to: root.appendingPathComponent("runtime-status.json"))
        copySanitizedConfig(from: snapshot.runtimeURL.appendingPathComponent("config/user.json"), to: root.appendingPathComponent("mapping-config.json"))
        copyLogTail(from: snapshot.runtimeURL.appendingPathComponent("Logs/runtime.log"), to: root.appendingPathComponent("native-runtime.log"))

        let tempArchive = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? manager.removeItem(at: tempArchive) }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        task.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", root.path, tempArchive.path]
        let errorPipe = Pipe()
        task.standardError = errorPipe
        try task.run()

        // Drain stderr concurrently so a verbose ditto failure cannot deadlock
        // when filling the OS pipe buffer before waitUntilExit().
        var stderrData = Data()
        let errGroup = DispatchGroup()
        errGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            errGroup.leave()
        }
        task.waitUntilExit()
        errGroup.wait()

        guard task.terminationStatus == 0 else {
            let message = String(decoding: stderrData, as: UTF8.self)
            throw NSError(
                domain: "JoyHarness.Diagnostics",
                code: Int(task.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: message.isEmpty ? "ditto failed" : message]
            )
        }
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: tempArchive)
        } else {
            try manager.moveItem(at: tempArchive, to: destination)
        }
    }

    private static func controllerPayload(_ status: ControllerStatus) -> [String: Any] {
        var payload: [String: Any] = [
            "connected": status.connected,
            "charging": status.charging
        ]
        payload["battery_level"] = status.batteryLevel.map { $0 as Any } ?? NSNull()
        return payload
    }

    private static func copySanitizedConfig(from source: URL, to destination: URL) {
        guard let data = try? Data(contentsOf: source),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        root.removeValue(forKey: "known_apps")
        root.removeValue(forKey: "selected_apps")
        if let rawScripts = root["scripts"] as? [String: Any] {
            var redacted: [String: Any] = [:]
            for (id, value) in rawScripts {
                guard var entry = value as? [String: Any] else { continue }
                entry["content"] = "<redacted>"
                redacted[id] = entry
            }
            root["scripts"] = redacted
        }
        if let profiles = root["profiles"] as? [String: Any] {
            root["profiles"] = redactLegacyInlinePayloads(profiles)
        }
        try? writeJSON(root, to: destination)
    }

    /// Also redact any legacy inline `exec.command` or `macro` `type.text` payloads
    /// so hand-edited configs never leak shell commands or typed secrets.
    private static func redactLegacyInlinePayloads(_ value: Any) -> Any {
        if var dict = value as? [String: Any] {
            if (dict["action"] as? String) == "exec", dict["command"] != nil {
                dict["command"] = "<redacted>"
            }
            if (dict["type"] as? String) == "type", dict["text"] != nil {
                dict["text"] = "<redacted>"
            }
            for (key, nested) in dict {
                dict[key] = redactLegacyInlinePayloads(nested)
            }
            return dict
        }
        if let array = value as? [Any] {
            return array.map { redactLegacyInlinePayloads($0) }
        }
        return value
    }

    private static func copyLogTail(from source: URL, to destination: URL) {
        guard let handle = try? FileHandle(forReadingFrom: source) else { return }
        defer { try? handle.close() }
        let limit: UInt64 = 400_000
        let fileSize = (try? handle.seekToEnd()) ?? 0
        let truncated = fileSize > limit
        if truncated {
            try? handle.seek(toOffset: fileSize - limit)
        } else {
            try? handle.seek(toOffset: 0)
        }
        guard var tail = try? handle.read(upToCount: Int(limit)), !tail.isEmpty else { return }
        // Advance past any UTF-8 continuation bytes so slicing a multi-byte
        // Chinese log file never discards the entire log attachment.
        if truncated {
            if let firstNewline = tail.firstIndex(of: 0x0A), firstNewline + 1 < tail.endIndex {
                tail = Data(tail[(firstNewline + 1)...])
            } else {
                var idx = tail.startIndex
                while idx < tail.endIndex && (tail[idx] & 0xC0) == 0x80 {
                    idx = tail.index(after: idx)
                }
                if idx > tail.startIndex { tail = Data(tail[idx...]) }
            }
        }
        let text = String(decoding: tail, as: UTF8.self)
        let sensitiveTerms = ["authorization", "cookie", "password", "secret", "token"]
        let sanitized = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { line in
                let lowercased = line.lowercased()
                return !sensitiveTerms.contains { lowercased.contains($0) }
            }
            .map { abbreviateHome(String($0)) }
            .joined(separator: "\n")
        try? Data((sanitized + "\n").utf8).write(to: destination, options: .atomic)
    }

    private static func copyIfPresent(_ source: URL, to destination: URL) {
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        try? FileManager.default.copyItem(at: source, to: destination)
    }

    private static func writeJSON(_ object: Any, to destination: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try (data + Data("\n".utf8)).write(to: destination, options: .atomic)
    }

    private static func abbreviateHome(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.replacingOccurrences(of: home, with: "~")
    }
}

private extension ProcessInfo {
    var machineArchitecture: String {
        var info = utsname()
        uname(&info)
        let mirror = Mirror(reflecting: info.machine)
        return mirror.children.reduce(into: "") { value, element in
            guard let byte = element.value as? Int8, byte != 0 else { return }
            value.append(Character(UnicodeScalar(UInt8(byte))))
        }
    }
}

private func + (lhs: Data, rhs: Data) -> Data {
    var value = lhs
    value.append(rhs)
    return value
}
