import Foundation

enum ConfigStoreError: LocalizedError {
    case invalidRoot
    case missingProfiles
    case missingProfile(String)
    /// The new config was written, the runtime would not take it, AND putting
    /// the old file back failed too -- the only case where the user's settings
    /// are actually at risk.
    case rollbackFailed(saveError: Error, rollbackError: Error)

    var errorDescription: String? {
        switch self {
        case .invalidRoot: return String(localized: "按键配置的格式不对。")
        case .missingProfiles: return String(localized: "按键配置里少了手柄那一部分。")
        case .missingProfile(let name): return String(localized: "按键配置里少了 \(name) 那一部分。")
        case .rollbackFailed(let saveError, let rollbackError):
            return String(localized: "改动没有生效，原来的设置也没能恢复（\(saveError.localizedDescription) / \(rollbackError.localizedDescription)）。备份在 config/backups 里。")
        }
    }
}

actor ConfigStore {
    private let configURL: URL
    private let runtimeClient: RuntimeClient
    private var saveInFlight = false
    private var saveWaiters: [CheckedContinuation<Void, Never>] = []

    init(configURL: URL, runtimeClient: RuntimeClient) {
        self.configURL = configURL
        self.runtimeClient = runtimeClient
    }

    private func acquireSaveSlot() async {
        if !saveInFlight {
            saveInFlight = true
            return
        }
        await withCheckedContinuation { continuation in
            saveWaiters.append(continuation)
        }
    }

    private func releaseSaveSlot() {
        if let next = saveWaiters.first {
            saveWaiters.removeFirst()
            next.resume()
        } else {
            saveInFlight = false
        }
    }

    func loadJSONObject() throws -> [String: Any] {
        let data = try Data(contentsOf: configURL)
        return try validate(data)
    }

    func save(_ object: [String: Any]) async throws {
        // Prevent Swift actor reentrancy from interleaving two saves / rollbacks
        // across `await runtimeClient.reloadConfig()`.
        await acquireSaveSlot()
        defer { releaseSaveSlot() }

        let newData = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) + Data("\n".utf8)
        _ = try validate(newData)
        let oldData = try Data(contentsOf: configURL)
        _ = try validate(oldData)

        try createBackup(from: oldData)
        try newData.write(to: configURL, options: .atomic)
        do {
            try await runtimeClient.reloadConfig()
        } catch {
            // Putting the file back is what "rollback" means, and it is the
            // only part that can actually lose the user's settings. Telling the
            // runtime about it afterwards is best effort: when the runtime is
            // the thing that stopped answering, it is also not running the
            // config we just withdrew, so there is nothing left to undo.
            //
            // Treating that second notify as part of the rollback is why a save
            // attempted while the service was down reported "自动恢复失败" on
            // top of a rollback that had in fact succeeded -- and said it twice,
            // because both halves carried the same timeout.
            do {
                try oldData.write(to: configURL, options: .atomic)
            } catch let rollbackError {
                throw ConfigStoreError.rollbackFailed(saveError: error, rollbackError: rollbackError)
            }
            try? await runtimeClient.reloadConfig()
            throw error
        }
    }

    private func validate(_ data: Data) throws -> [String: Any] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ConfigStoreError.invalidRoot
        }
        guard let profiles = root["profiles"] as? [String: Any] else {
            throw ConfigStoreError.missingProfiles
        }
        for name in ["single_left", "single_right"] {
            guard let profile = profiles[name] as? [String: Any],
                  let mappings = profile["mappings"] as? [String: Any],
                  mappings["buttons"] is [String: Any] else {
                throw ConfigStoreError.missingProfile(name)
            }
        }
        return root
    }

    private static let backupHistoryLimit = 20

    private func createBackup(from data: Data) throws {
        let backupURL = configURL.deletingLastPathComponent().appendingPathComponent("backups", isDirectory: true)
        try FileManager.default.createDirectory(at: backupURL, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let stem = configURL.deletingPathExtension().lastPathComponent
        let ext = configURL.pathExtension
        let filename = "\(stem)-\(formatter.string(from: Date())).\(ext)"
        try data.write(to: backupURL.appendingPathComponent(filename), options: .atomic)
        pruneBackups(in: backupURL, stem: stem, ext: ext)
    }

    private func pruneBackups(in backupURL: URL, stem: String, ext: String) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: backupURL,
            includingPropertiesForKeys: nil
        ) else { return }
        let matching = entries
            .filter { $0.lastPathComponent.hasPrefix("\(stem)-") && $0.pathExtension == ext }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard matching.count > Self.backupHistoryLimit else { return }
        for stale in matching.dropLast(Self.backupHistoryLimit) {
            try? FileManager.default.removeItem(at: stale)
        }
    }
}

private func + (lhs: Data, rhs: Data) -> Data {
    var result = lhs
    result.append(rhs)
    return result
}
