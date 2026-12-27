import CoreGraphics
import Darwin
import Foundation

enum InputGatewayError: LocalizedError {
    case invalidRequest(String)
    case unauthorized
    case unsupportedKey(String)
    case eventCreationFailed
    case socketFailure(String)

    var errorDescription: String? {
        switch self {
        case .invalidRequest(let message): return message
        case .unauthorized: return "Unauthorized input gateway client"
        case .unsupportedKey(let key): return "Unsupported key: \(key)"
        case .eventCreationFailed: return "Unable to create a keyboard event"
        case .socketFailure(let message): return message
        }
    }
}

protocol KeyboardEventEmitting: AnyObject {
    func setKey(_ key: String, down: Bool) throws
    /// The same, with modifier flags stated on the event itself.
    func setKey(_ key: String, down: Bool, adding flags: CGEventFlags) throws
    func typeText(_ text: String) throws
}

extension KeyboardEventEmitting {
    func setKey(_ key: String, down: Bool, adding flags: CGEventFlags) throws {
        try setKey(key, down: down)
    }
}

extension KeyboardKeyCatalog {
    /// The flag a modifier key sets, or nil for a regular key.
    static func modifierFlag(for rawKey: String) -> CGEventFlags? {
        switch normalize(rawKey) {
        case "cmd", "cmd_r": return .maskCommand
        case "ctrl", "ctrl_r": return .maskControl
        case "alt", "alt_r": return .maskAlternate
        case "shift", "shift_l", "shift_r": return .maskShift
        case "fn": return .maskSecondaryFn
        default: return nil
        }
    }
}

final class CoreGraphicsKeyboardEmitter: KeyboardEventEmitting {
    /// Shared event source so sequential modifier-down -> key-tap -> modifier-up
    /// streams (e.g. `app_switch_mode` Cmd+Tab) stay coherent inside WindowServer (JH-06).
    private let eventSource = CGEventSource(stateID: .hidSystemState)

    func setKey(_ key: String, down: Bool) throws {
        try setKey(key, down: down, adding: [])
    }

    func setKey(_ key: String, down: Bool, adding flags: CGEventFlags) throws {
        guard let keyCode = Self.keyCode(for: key) else { throw InputGatewayError.unsupportedKey(key) }
        guard let event = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: down) else {
            throw InputGatewayError.eventCreationFailed
        }
        // REVERTED: an earlier pass here set event.flags = [] on every
        // posted event, on the theory that a modifier held via a separate
        // "hold" mapping (e.g. R -> Option) could leak into an unrelated
        // tap. That was wrong -- "combination" (e.g. Cmd+V) depends on
        // exactly this ambient-flags propagation: pressing "cmd" down does
        // not, by itself, make the OS report Cmd as active on the "v" event
        // that follows unless the ambient CGEventSourceStateID.combinedSessionState
        // carries it through, which explicitly zeroing flags here defeated.
        // Confirmed via real hardware: with flags forced to [], Plus (short
        // press = Cmd+V) posted a bare "v" with no modifier. If the original
        // stray-modifier leak into a plain tap turns out to be real, it
        // needs a fix that only touches tap/press/release, not combination.
        //
        // The ambient state is also not enough on its own: it catches up
        // asynchronously, and a "v" posted 10ms after "cmd" went down can
        // still be read before it has -- the walkthrough's paste step typed
        // a bare "v" that way. A combination therefore also names its own
        // modifiers on each key, on top of whatever is ambient.
        if !flags.isEmpty { event.flags.formUnion(flags) }
        event.post(tap: .cghidEventTap)
    }

    func typeText(_ text: String) throws {
        var characters = Array(text.utf16)
        guard !characters.isEmpty else { return }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
            throw InputGatewayError.eventCreationFailed
        }
        down.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: &characters)
        up.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: &characters)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private static func keyCode(for rawKey: String) -> CGKeyCode? {
        KeyboardKeyCatalog.keyCode(for: rawKey)
    }
}

final class InputGateway {
    private static let maxActiveClients = 32
    private static let maxFrameBytes = 65_536
    private static let maxDurationMs = 10_000
    private static let idleReadTimeoutSec = 30
    private static let partialFrameTimeoutSec = 2
    private static let writeTimeoutSec = 2

    private let socketURL: URL
    private let emitter: KeyboardEventEmitting
    private let authToken: String?
    private let acceptQueue = DispatchQueue(label: "com.yongboxia.joyharness.input-gateway", qos: .userInitiated)
    /// Per-connection readers run concurrently so a slow or stalled socket,
    /// an Accessibility tree walk (`focus_input`), or `run_script(wait: true)`
    /// never head-of-line blocks real-time keyboard events.
    private let ioQueue = DispatchQueue(
        label: "com.yongboxia.joyharness.input-io",
        qos: .userInitiated,
        attributes: .concurrent
    )
    /// Strictly serial queue for CoreGraphics key synthesis ONLY. Never calls
    /// `DispatchQueue.main.sync`, so `stop()` on the main thread cannot deadlock.
    private let keyQueue = DispatchQueue(label: "com.yongboxia.joyharness.input-keys", qos: .userInteractive)
    private let stateLock = NSLock()
    private var serverFD: Int32 = -1
    private var isStopping = false
    private var activeClients = Set<Int32>()
    private var heldKeys = Set<String>()

    init(
        socketURL: URL,
        emitter: KeyboardEventEmitting = CoreGraphicsKeyboardEmitter(),
        authToken: String? = nil
    ) {
        self.socketURL = socketURL
        self.emitter = emitter
        self.authToken = authToken
    }

    func start() throws {
        // Also defend standalone callers (tests, helpers) against SIGPIPE.
        Darwin.signal(SIGPIPE, SIG_IGN)
        stateLock.lock()
        let alreadyRunning = serverFD >= 0
        stateLock.unlock()
        guard !alreadyRunning else { return }

        let path = socketURL.path
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw InputGatewayError.socketFailure("Input socket path is too long")
        }
        try FileManager.default.createDirectory(at: socketURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: socketURL)

        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw InputGatewayError.socketFailure("Unable to create input socket") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathCapacity = MemoryLayout.size(ofValue: address.sun_path)
        path.withCString { source in
            withUnsafeMutablePointer(to: &address.sun_path) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: pathCapacity) {
                    _ = strlcpy($0, source, pathCapacity)
                }
            }
        }
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(descriptor, 32) == 0 else {
            Darwin.close(descriptor)
            throw InputGatewayError.socketFailure("Unable to bind input socket")
        }
        chmod(path, S_IRUSR | S_IWUSR)

        stateLock.lock()
        serverFD = descriptor
        isStopping = false
        stateLock.unlock()

        acceptQueue.async { [weak self] in self?.acceptLoop(descriptor: descriptor) }
    }

    func stop() {
        stateLock.lock()
        isStopping = true
        let descriptor = serverFD
        serverFD = -1
        let clients = Array(activeClients)
        stateLock.unlock()

        if descriptor >= 0 {
            Darwin.shutdown(descriptor, SHUT_RDWR)
            Darwin.close(descriptor)
        }
        // Wake up any client thread blocked in read() or write() immediately.
        for client in clients {
            Darwin.shutdown(client, SHUT_RDWR)
        }
        keyQueue.sync {
            _ = self.releaseAllHeldKeysOnKeyQueue()
        }
        try? FileManager.default.removeItem(at: socketURL)
    }

    /// Release every key the gateway believes is held without blocking the caller.
    /// Used when the Python runtime exits unexpectedly or when the user chooses
    /// "释放所有按键" from the menu bar.
    func releaseAllHeldKeysAsync() {
        keyQueue.async { [weak self] in
            guard let self else { return }
            let failed = self.releaseAllHeldKeysOnKeyQueue()
            if !failed.isEmpty {
                NSLog("JoyHarness InputGateway: failed to release keys: %@", failed.joined(separator: ", "))
            }
        }
    }

    private func currentServerFD() -> Int32 {
        stateLock.lock()
        let fd = serverFD
        stateLock.unlock()
        return fd
    }

    private func acceptLoop(descriptor: Int32) {
        while currentServerFD() == descriptor {
            let client = Darwin.accept(descriptor, nil, nil)
            if client < 0 {
                let err = errno
                if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                    continue
                }
                break
            }

            // Set SO_NOSIGPIPE immediately on every accepted client socket so
            // writing after a client timeout/close returns EPIPE instead of
            // killing JoyHarness.app with SIGPIPE.
            var one: Int32 = 1
            _ = Darwin.setsockopt(
                client,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &one,
                socklen_t(MemoryLayout<Int32>.size)
            )

            // Reject connections from any other local UID.
            var peerUID: uid_t = 0
            var peerGID: gid_t = 0
            guard Darwin.getpeereid(client, &peerUID, &peerGID) == 0,
                  peerUID == Darwin.geteuid() else {
                Darwin.close(client)
                continue
            }

            stateLock.lock()
            let accepted = !isStopping && activeClients.count < Self.maxActiveClients
            if accepted {
                activeClients.insert(client)
            }
            stateLock.unlock()

            if !accepted {
                Darwin.close(client)
                continue
            }

            ioQueue.async { [weak self] in self?.handleClient(client) }
        }
    }

    private func handleClient(_ descriptor: Int32) {
        defer {
            stateLock.lock()
            activeClients.remove(descriptor)
            stateLock.unlock()
            Darwin.close(descriptor)
        }

        Self.setSocketTimeout(descriptor, option: SO_SNDTIMEO, seconds: Self.writeTimeoutSec)
        Self.setSocketTimeout(descriptor, option: SO_RCVTIMEO, seconds: Self.idleReadTimeoutSec)

        var data = Data()
        data.reserveCapacity(1024)
        var buffer = [UInt8](repeating: 0, count: 4096)
        var partialFrameStartedAt: CFAbsoluteTime?

        // Persistent keep-alive loop: serves multiple newline-delimited JSON
        // requests over one socket (10x+ lower IPC overhead) while remaining
        // fully compatible with one-shot clients that close after one response.
        while true {
            if let newline = data.firstIndex(of: 0x0A) {
                let requestData = Data(data[..<newline])
                data.removeSubrange(...newline)
                partialFrameStartedAt = data.isEmpty ? nil : CFAbsoluteTimeGetCurrent()
                Self.setSocketTimeout(
                    descriptor,
                    option: SO_RCVTIMEO,
                    seconds: data.isEmpty ? Self.idleReadTimeoutSec : Self.partialFrameTimeoutSec
                )

                let response = process(requestData)
                guard let encoded = try? JSONSerialization.data(withJSONObject: response),
                      !encoded.isEmpty else { return }
                var payload = encoded
                payload.append(0x0A)
                if !Self.writeAll(descriptor, payload) {
                    return
                }
                continue
            }

            if data.count > Self.maxFrameBytes {
                return
            }
            if let started = partialFrameStartedAt,
               CFAbsoluteTimeGetCurrent() - started >= Double(Self.partialFrameTimeoutSec) {
                return
            }

            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0 {
                let err = errno
                if err == EINTR { continue }
                return
            }
            if count == 0 {
                return
            }
            if data.isEmpty {
                partialFrameStartedAt = CFAbsoluteTimeGetCurrent()
                Self.setSocketTimeout(descriptor, option: SO_RCVTIMEO, seconds: Self.partialFrameTimeoutSec)
            }
            data.append(buffer, count: count)
        }
    }

    private static func setSocketTimeout(_ descriptor: Int32, option: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        _ = Darwin.setsockopt(
            descriptor,
            SOL_SOCKET,
            option,
            &tv,
            socklen_t(MemoryLayout<timeval>.size)
        )
    }

    /// Write the full response buffer, retrying on EINTR and handling partial
    /// writes. Returns false on EPIPE / peer disconnect / error without crashing.
    private static func writeAll(_ descriptor: Int32, _ payload: Data) -> Bool {
        payload.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return false }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = Darwin.write(
                    descriptor,
                    base.advanced(by: totalWritten),
                    rawBuffer.count - totalWritten
                )
                if written > 0 {
                    totalWritten += written
                    continue
                }
                if written < 0 && errno == EINTR {
                    continue
                }
                // EPIPE, ECONNRESET, EAGAIN (timeout), EBADF: client went away.
                return false
            }
            return true
        }
    }

    private func process(_ data: Data) -> [String: Any] {
        var identifier = ""
        var operation = ""
        do {
            guard let request = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw InputGatewayError.invalidRequest("Request must be a JSON object")
            }
            identifier = request["id"] as? String ?? ""
            operation = request["operation"] as? String ?? ""
            guard !identifier.isEmpty, !operation.isEmpty else {
                throw InputGatewayError.invalidRequest("Request requires id and operation")
            }
            if let expectedToken = authToken {
                let provided = request["token"] as? String ?? ""
                guard Self.constantTimeEqual(provided, expectedToken) else {
                    throw InputGatewayError.unauthorized
                }
            }

            let detail: String?
            switch operation {
            case "ping":
                detail = nil
            case "focus_input":
                // Runs on the concurrent ioQueue so slow AX trees never block keystrokes.
                detail = try InputFocus.focusFrontmostInput()
            case "run_script":
                // Runs on the concurrent ioQueue so wait=true scripts never block keystrokes.
                detail = try executeScript(request: request)
            default:
                detail = try keyQueue.sync {
                    try self.executeKeyOperation(operation: operation, request: request)
                }
            }

            var response: [String: Any] = ["id": identifier, "operation": operation, "ok": true]
            if let detail { response["detail"] = detail }
            return response
        } catch {
            return ["id": identifier, "operation": operation, "ok": false, "error": error.localizedDescription]
        }
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    private func executeScript(request: [String: Any]) throws -> String {
        guard let scriptID = request["script_id"] as? String, !scriptID.isEmpty else {
            throw InputGatewayError.invalidRequest("run_script requires script_id")
        }
        guard let rawKind = request["kind"] as? String,
              let kind = CustomScriptKind(rawValue: rawKind) else {
            throw InputGatewayError.invalidRequest("run_script requires valid kind")
        }
        guard let content = request["content"] as? String,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw InputGatewayError.invalidRequest("run_script requires content")
        }
        let timeoutMs = request["timeout_ms"] as? Int ?? 5000
        if (request["wait"] as? Bool) == true {
            let result = ScriptRunner.shared.runAndWait(
                scriptID: scriptID,
                kind: kind,
                content: content,
                timeoutMs: timeoutMs
            )
            guard result.ok else {
                throw InputGatewayError.invalidRequest(result.summary)
            }
            return result.summary
        }
        return ScriptRunner.shared.trigger(
            scriptID: scriptID,
            kind: kind,
            content: content,
            timeoutMs: timeoutMs
        )
    }

    @discardableResult
    private func executeKeyOperation(operation: String, request: [String: Any]) throws -> String? {
        switch operation {
        case "press":
            try press(requiredKey(request))
        case "release":
            try release(requiredKey(request))
        case "tap":
            let key = try requiredKey(request)
            let durationUs = try validatedDurationMicros(request["duration_ms"], field: "duration_ms", defaultMs: 20)
            stateLock.lock(); let wasHeld = heldKeys.contains(key); stateLock.unlock()
            do {
                if wasHeld { try emitter.setKey(key, down: false) }
                try emitter.setKey(key, down: true)
                usleep(durationUs)
                try emitter.setKey(key, down: false)
                if wasHeld { try emitter.setKey(key, down: true) }
            } catch {
                try? emitter.setKey(key, down: false)
                if wasHeld { try? emitter.setKey(key, down: true) }
                throw error
            }
        case "combination":
            guard let rawKeys = request["keys"] as? [String], !rawKeys.isEmpty else {
                throw InputGatewayError.invalidRequest("combination requires keys")
            }
            let keys = rawKeys.map { KeyboardKeyCatalog.normalize($0) }
            guard keys.allSatisfy({ !$0.isEmpty }) else {
                throw InputGatewayError.invalidRequest("combination contains empty key")
            }
            let holdUs = try validatedDurationMicros(request["hold_ms"], field: "hold_ms", defaultMs: 50)
            stateLock.lock()
            var seenHeld = Set<String>()
            let heldInCombination = keys.filter { heldKeys.contains($0) && seenHeld.insert($0).inserted }
            stateLock.unlock()
            var pressedKeys: [String] = []
            let comboFlags = keys.reduce(into: CGEventFlags()) { flags, key in
                if let flag = KeyboardKeyCatalog.modifierFlag(for: key) { flags.insert(flag) }
            }
            do {
                for key in heldInCombination { try emitter.setKey(key, down: false) }
                for key in keys {
                    try emitter.setKey(key, down: true, adding: comboFlags)
                    pressedKeys.append(key)
                    usleep(10_000)
                }
                usleep(holdUs)
                for key in pressedKeys.reversed() {
                    // Released modifiers stop being named on the keys after them.
                    try emitter.setKey(key, down: false, adding: KeyboardKeyCatalog.modifierFlag(for: key) == nil ? comboFlags : [])
                }
                pressedKeys.removeAll()
                for key in heldInCombination { try emitter.setKey(key, down: true) }
            } catch {
                for key in pressedKeys.reversed() { try? emitter.setKey(key, down: false) }
                for key in heldInCombination { try? emitter.setKey(key, down: true) }
                throw error
            }
        case "type_text":
            guard let text = request["text"] as? String else {
                throw InputGatewayError.invalidRequest("type_text requires text")
            }
            try emitter.typeText(text)
        case "release_all":
            let failed = releaseAllHeldKeysOnKeyQueue()
            if !failed.isEmpty {
                throw InputGatewayError.invalidRequest("Failed to release keys: \(failed.joined(separator: ", "))")
            }
        default:
            throw InputGatewayError.invalidRequest("Unsupported operation: \(operation)")
        }
        return nil
    }

    /// Best-effort release of every held key. Only removes a key from `heldKeys`
    /// once `setKey(key, down: false)` succeeds so a partial failure never loses
    /// track of remaining pressed keys.
    private func releaseAllHeldKeysOnKeyQueue() -> [String] {
        stateLock.lock()
        let keys = Array(heldKeys).sorted()
        stateLock.unlock()

        var failed: [String] = []
        for key in keys {
            do {
                try emitter.setKey(key, down: false)
                stateLock.lock()
                heldKeys.remove(key)
                stateLock.unlock()
            } catch {
                failed.append(key)
            }
        }
        return failed
    }

    private func validatedDurationMicros(_ raw: Any?, field: String, defaultMs: Int) throws -> useconds_t {
        guard let raw, !(raw is NSNull) else {
            return useconds_t(defaultMs * 1000)
        }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw InputGatewayError.invalidRequest("\(field) must be an integer")
        }
        let value = number.doubleValue
        guard value.isFinite, value >= 0, value <= Double(Self.maxDurationMs) else {
            throw InputGatewayError.invalidRequest("\(field) out of range (1...\(Self.maxDurationMs))")
        }
        let clampedMs = max(1, Int(value.rounded()))
        return useconds_t(clampedMs * 1000)
    }

    private func requiredKey(_ request: [String: Any]) throws -> String {
        guard let raw = request["key"] as? String else {
            throw InputGatewayError.invalidRequest("operation requires key")
        }
        let key = KeyboardKeyCatalog.normalize(raw)
        guard !key.isEmpty else {
            throw InputGatewayError.invalidRequest("operation requires key")
        }
        return key
    }

    private func press(_ key: String) throws {
        stateLock.lock(); let inserted = heldKeys.insert(key).inserted; stateLock.unlock()
        if inserted {
            do { try emitter.setKey(key, down: true) }
            catch { stateLock.lock(); heldKeys.remove(key); stateLock.unlock(); throw error }
        }
    }

    private func release(_ key: String) throws {
        stateLock.lock(); let existed = heldKeys.remove(key) != nil; stateLock.unlock()
        if existed {
            do { try emitter.setKey(key, down: false) }
            catch { stateLock.lock(); heldKeys.insert(key); stateLock.unlock(); throw error }
        }
    }
}
