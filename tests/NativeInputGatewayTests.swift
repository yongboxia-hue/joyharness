import CoreGraphics
import Darwin
import Foundation

final class RecordingEmitter: KeyboardEventEmitting {
    private let lock = NSLock()
    private(set) var events: [String] = []
    private(set) var flagEvents: [(String, Bool, CGEventFlags)] = []
    var failKey: String? = "invalid"
    var failReleaseKey: String?
    var delayMicros: useconds_t = 0

    func setKey(_ key: String, down: Bool) throws {
        try setKey(key, down: down, adding: [])
    }

    func setKey(_ key: String, down: Bool, adding flags: CGEventFlags) throws {
        if delayMicros > 0 { usleep(delayMicros) }
        if key == failKey { throw InputGatewayError.unsupportedKey(key) }
        if !down, key == failReleaseKey { throw InputGatewayError.eventCreationFailed }
        lock.lock()
        events.append("\(down ? "down" : "up"):\(key)")
        flagEvents.append((key, down, flags))
        lock.unlock()
    }

    func typeText(_ text: String) throws {
        lock.lock(); events.append("text:\(text)"); lock.unlock()
    }

    func reset() {
        lock.lock()
        events.removeAll()
        flagEvents.removeAll()
        lock.unlock()
    }
}

@main
enum NativeInputGatewayTests {
    static func main() throws {
        try expect(try ShortcutDefinition.parse("⌘V").keys == ["cmd", "v"], "symbol shortcut parsing failed")
        try expect(try ShortcutDefinition.parse("Command+V").displayLabel == "⌘V", "named shortcut parsing failed")
        // A whole button declares passthrough; one slot of a gesture split
        // carries only keys, because it has no behaviour of its own.
        try expect(try ShortcutDefinition.parse("Option+A").passthroughMapping["keys"] as? [String] == ["alt", "a"], "passthrough keys failed")
        try expect(try ShortcutDefinition.parse("Option+A").passthroughMapping["action"] as? String == "passthrough", "passthrough action failed")
        try expect(try ShortcutDefinition.parse("fn").slotMapping["keys"] as? [String] == ["fn"], "slot keys failed")
        try expect(try ShortcutDefinition.parse("fn").slotMapping["action"] == nil, "a gesture slot names no action")

        guard CommandLine.arguments.count == 2 else { throw TestFailure("missing repository root") }
        let repository = CommandLine.arguments[1]
        let manager = FileManager.default
        let identifier = UUID().uuidString.prefix(8)
        let socketURL = URL(fileURLWithPath: "/tmp/jh-\(identifier).sock")
        defer { try? manager.removeItem(at: socketURL) }
        let emitter = RecordingEmitter()
        let gateway = InputGateway(socketURL: socketURL, emitter: emitter)
        try gateway.start()
        defer { gateway.stop() }

        let python = Process()
        python.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        python.arguments = ["-c", pythonProgram]
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = repository
        environment["JOYHARNESS_TEST_SOCKET"] = socketURL.path
        python.environment = environment
        let errorPipe = Pipe()
        python.standardError = errorPipe
        try python.run()
        python.waitUntilExit()
        if python.terminationStatus != 0 {
            let error = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw TestFailure("Python gateway client failed: \(error)")
        }

        let expected = [
            "down:cmd",
            "up:cmd", "down:cmd", "up:cmd", "down:cmd",
            "up:cmd", "down:cmd", "down:v", "up:v", "up:cmd", "down:cmd",
            "text:hello", "up:cmd"
        ]
        if emitter.events != expected {
            throw TestFailure("unexpected event sequence:\n\(emitter.events)")
        }

        // Regression for 2026-10-16 / 2026-12-07 / 2026-12-09 SIGPIPE silent exit:
        // Simulate 25 clients timing out and closing immediately while the gateway
        // is still emitting keys, then verify the gateway process survived and
        // still returns ok: true. Also verify keep-alive, HOL isolation, duration
        // overflow rejection, auth token enforcement, and process-group kill.
        try runHardeningTests(repository: repository)
        try runCombinationFlagProperties()
        try runPartialReleaseAllRecovery()

        print("Native input gateway Python/Swift round-trip & property tests passed.")
    }

    private static func runHardeningTests(repository: String) throws {
        let manager = FileManager.default
        let id = UUID().uuidString.prefix(8)
        let sockURL = URL(fileURLWithPath: "/tmp/jh-hard-\(id).sock")
        defer { try? manager.removeItem(at: sockURL) }

        let emitter = RecordingEmitter()
        emitter.delayMicros = 2_000
        let token = "test-secret-token-20261209"
        let gateway = InputGateway(socketURL: sockURL, emitter: emitter, authToken: token)
        try gateway.start()
        defer { gateway.stop() }

        let python = Process()
        python.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        python.arguments = ["-c", hardeningPythonProgram]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONPATH"] = repository
        env["JOYHARNESS_TEST_SOCKET"] = sockURL.path
        env["JOYHARNESS_TEST_TOKEN"] = token
        python.environment = env
        let errPipe = Pipe()
        python.standardError = errPipe
        try python.run()
        python.waitUntilExit()
        if python.terminationStatus != 0 {
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw TestFailure("Hardening suite failed: \(err)")
        }
    }

    private static func runCombinationFlagProperties() throws {
        let manager = FileManager.default
        let sockURL = URL(fileURLWithPath: "/tmp/jh-prop-\(UUID().uuidString.prefix(8)).sock")
        defer { try? manager.removeItem(at: sockURL) }
        let emitter = RecordingEmitter()
        let gateway = InputGateway(socketURL: sockURL, emitter: emitter)
        try gateway.start()
        defer { gateway.stop() }

        let modifiers = ["cmd", "shift", "alt", "ctrl"]
        let regulars = ["a", "c", "v", "enter", "tab", "space", "k", "l"]
        var state: UInt64 = 0x20261209ABCDEF01
        func nextRand() -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) & 0x7FFFFFFF)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TestFailure("socket failed") }
        defer { Darwin.close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        sockURL.path.withCString { src in
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: cap) { _ = strlcpy($0, src, cap) }
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { throw TestFailure("connect failed") }

        func send(_ obj: [String: Any]) throws -> [String: Any] {
            var payload = try JSONSerialization.data(withJSONObject: obj)
            payload.append(0x0A)
            payload.withUnsafeBytes { raw in
                _ = Darwin.write(fd, raw.baseAddress!, raw.count)
            }
            var buf = Data()
            var tmp = [UInt8](repeating: 0, count: 1024)
            while !buf.contains(0x0A) {
                let n = Darwin.read(fd, &tmp, tmp.count)
                guard n > 0 else { throw TestFailure("unexpected EOF") }
                buf.append(tmp, count: n)
            }
            let nl = buf.firstIndex(of: 0x0A)!
            return try JSONSerialization.jsonObject(with: Data(buf[..<nl])) as! [String: Any]
        }

        for i in 0..<20 {
            emitter.reset()
            let modCount = (nextRand() % 2) + 1
            var combo: [String] = []
            for _ in 0..<modCount {
                let m = modifiers[nextRand() % modifiers.count]
                if !combo.contains(m) { combo.append(m) }
            }
            let reg = regulars[nextRand() % regulars.count]
            combo.append(reg)
            let expectedFlags = combo.reduce(into: CGEventFlags()) { acc, k in
                if let f = KeyboardKeyCatalog.modifierFlag(for: k) { acc.insert(f) }
            }
            let resp = try send(["id": "c-\(i)", "operation": "combination", "keys": combo, "hold_ms": 1])
            try expect(resp["ok"] as? Bool == true, "combo \(combo) failed: \(resp)")
            for (k, down, flags) in emitter.flagEvents {
                if down {
                    try expect(flags.contains(expectedFlags), "key-down \(k) missing flags \(expectedFlags)")
                } else if KeyboardKeyCatalog.modifierFlag(for: k) != nil {
                    try expect(flags.isEmpty, "modifier key-up \(k) kept stale flags \(flags)")
                } else {
                    try expect(flags.contains(expectedFlags), "regular key-up \(k) missing combo flags")
                }
            }
        }
    }

    private static func runPartialReleaseAllRecovery() throws {
        let manager = FileManager.default
        let sockURL = URL(fileURLWithPath: "/tmp/jh-rel-\(UUID().uuidString.prefix(8)).sock")
        defer { try? manager.removeItem(at: sockURL) }
        let emitter = RecordingEmitter()
        let gateway = InputGateway(socketURL: sockURL, emitter: emitter)
        try gateway.start()
        defer { gateway.stop() }

        let python = Process()
        python.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        python.arguments = ["-c", """
import json, socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sys.argv[1])
def call(op, **kw):
    req = {"id": op + str(kw), "operation": op, **kw}
    s.sendall((json.dumps(req) + "\\n").encode())
    buf = b""
    while b"\\n" not in buf:
        buf += s.recv(4096)
    return json.loads(buf.split(b"\\n", 1)[0])
assert call("press", key="cmd")["ok"]
assert call("press", key="shift")["ok"]
assert call("press", key="alt")["ok"]
s.close()
""", sockURL.path]
        try python.run()
        python.waitUntilExit()
        try expect(python.terminationStatus == 0, "press setup failed")

        // Fail releasing `cmd` only: `alt` and `shift` must STILL be released,
        // and `cmd` must stay tracked so a retry releases it once healthy.
        emitter.reset()
        emitter.failReleaseKey = "cmd"
        let retry1 = Process()
        retry1.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        retry1.arguments = ["-c", """
import json, socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sys.argv[1])
s.sendall(b'{"id":"r1","operation":"release_all"}\\n')
resp = json.loads(s.recv(4096).split(b"\\n", 1)[0])
assert resp["ok"] is False and "cmd" in resp["error"], resp
s.close()
""", sockURL.path]
        try retry1.run()
        retry1.waitUntilExit()
        try expect(retry1.terminationStatus == 0, "first release_all should report cmd failure")
        try expect(emitter.events.contains("up:alt") && emitter.events.contains("up:shift"),
                   "remaining held keys were skipped on partial failure: \(emitter.events)")

        emitter.reset()
        emitter.failReleaseKey = nil
        let retry2 = Process()
        retry2.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        retry2.arguments = ["-c", """
import json, socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sys.argv[1])
s.sendall(b'{"id":"r2","operation":"release_all"}\\n')
resp = json.loads(s.recv(4096).split(b"\\n", 1)[0])
assert resp["ok"] is True, resp
s.close()
""", sockURL.path]
        try retry2.run()
        retry2.waitUntilExit()
        try expect(retry2.terminationStatus == 0, "second release_all should succeed")
        try expect(emitter.events == ["up:cmd"], "expected retry to release only cmd, got \(emitter.events)")
    }

    private static let hardeningPythonProgram = #"""
import json, os, signal, socket, tempfile, threading, time
from src.native_input_client import NativeInputClient, NativeInputError

sock_path = os.environ["JOYHARNESS_TEST_SOCKET"]
token = os.environ["JOYHARNESS_TEST_TOKEN"]

# 1. Auth token rejection
unauth = NativeInputClient(sock_path, timeout=2.0)
try:
    unauth.request("ping")
except NativeInputError as e:
    assert "Unauthorized" in str(e), e
else:
    raise AssertionError("unauthenticated client was accepted")

bad_auth = NativeInputClient(sock_path, timeout=2.0, auth_token="wrong-token")
try:
    bad_auth.request("run_script", script_id="x", kind="shell", content="echo pwn")
except NativeInputError as e:
    assert "Unauthorized" in str(e), e
else:
    raise AssertionError("wrong token was accepted")

# 2. SIGPIPE torture: send combination/tap and IMMEDIATELY close client socket
for i in range(25):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    req = {"id": f"sigpipe-{i}", "operation": "combination", "keys": ["shift", "enter"], "hold_ms": 5, "token": token}
    s.sendall((json.dumps(req) + "\n").encode())
    s.close()

# Also send half-open garbage / oversized frame
s_bad = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s_bad.connect(sock_path)
s_bad.sendall(b"not-valid-json\n")
s_bad.close()

# Gateway MUST still be alive and responsive
client = NativeInputClient(sock_path, timeout=3.0, auth_token=token)
for _ in range(10):
    assert client.request("ping")["ok"] is True

# 3. Duration overflow & invalid types must fail cleanly without trapping Swift
for bad_ms in (9_999_999_999_999, -5, 50_000, True, "10"):
    try:
        client.request("tap", key="a", duration_ms=bad_ms)
    except NativeInputError:
        pass
    else:
        raise AssertionError(f"bad duration_ms accepted: {bad_ms!r}")

# 4. Head-of-line blocking isolation: slow wait=True script must NOT block keystrokes
slow_done = threading.Event()
def run_slow():
    c_slow = NativeInputClient(sock_path, timeout=3.0, auth_token=token)
    c_slow.request("run_script", script_id="hol-slow", kind="shell", content="sleep 0.4", timeout_ms=2000, wait=True)
    c_slow.close()
    slow_done.set()

t = threading.Thread(target=run_slow)
t.start()
time.sleep(0.05)
t0 = time.perf_counter()
client.request("press", key="cmd")
client.request("release", key="cmd")
key_elapsed = time.perf_counter() - t0
t.join(timeout=3.0)
assert slow_done.is_set()
assert key_elapsed < 0.25, f"keystroke was head-of-line blocked by slow script: {key_elapsed:.3f}s"

# 5. Process-group timeout kill: descendant background `sleep` must also die
pid_file = os.path.join(tempfile.gettempdir(), f"jh-pgid-{os.getpid()}.pid")
try:
    os.unlink(pid_file)
except FileNotFoundError:
    pass
try:
    client.request(
        "run_script",
        script_id="pgid-test",
        kind="shell",
        content=f"sleep 30 & echo $! > {pid_file}; wait",
        timeout_ms=250,
        wait=True,
    )
except NativeInputError:
    pass
else:
    raise AssertionError("pgid test script should have timed out")
time.sleep(0.45)
if os.path.exists(pid_file):
    child_pid = int(open(pid_file).read().strip())
    os.unlink(pid_file)
    try:
        os.kill(child_pid, 0)
    except ProcessLookupError:
        pass  # Child died with process group!
    else:
        os.kill(child_pid, signal.SIGKILL)
        raise AssertionError(f"descendant sleep pid {child_pid} survived script timeout!")

client.close()
"""#

    private static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw TestFailure(message) }
    }

    private static let pythonProgram = #"""
import os
from src.native_input_client import NativeInputClient, NativeInputError

client = NativeInputClient(os.environ["JOYHARNESS_TEST_SOCKET"])
client.request("ping")
client.request("press", key="cmd")
client.request("tap", key="cmd", duration_ms=1)
client.request("combination", keys=["cmd", "v"], hold_ms=1)
client.request("type_text", text="hello")
client.request("release", key="cmd")
try:
    client.request("tap", key="invalid", duration_ms=1)
except NativeInputError as error:
    assert "Unsupported key" in str(error)
else:
    raise AssertionError("invalid key was accepted")
client.request("release_all")

# Test real custom script execution over the gateway (shell, AppleScript, timeout, async)
shell_res = client.request(
    "run_script",
    script_id="test-shell",
    kind="shell",
    content="echo hello-joyharness",
    timeout_ms=3000,
    wait=True,
)
assert "hello-joyharness" in shell_res.get("detail", ""), shell_res

as_res = client.request(
    "run_script",
    script_id="test-as",
    kind="applescript",
    content='return "ok-applescript"',
    timeout_ms=3000,
    wait=True,
)
assert "ok-applescript" in as_res.get("detail", ""), as_res

try:
    client.request(
        "run_script",
        script_id="test-timeout",
        kind="shell",
        content="sleep 3",
        timeout_ms=250,
        wait=True,
    )
except NativeInputError as error:
    assert error, "expected timeout error"
else:
    raise AssertionError("timed-out script unexpectedly succeeded")

async_res = client.request(
    "run_script",
    script_id="test-async",
    kind="shell",
    content="sleep 0.1",
    timeout_ms=2000,
)
assert async_res.get("detail") == "started", async_res
"""#
}

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
