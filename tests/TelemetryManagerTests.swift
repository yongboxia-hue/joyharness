import Foundation

// Standalone test harness for TelemetryManager.
// Compile & run:
//   swiftc macos/JoyHarnessNative/TelemetryManager.swift tests/TelemetryManagerTests.swift \
//     -o /tmp/telemetry-tests && /tmp/telemetry-tests
// Optional E2E live test:
//   JOYHARNESS_E2E_URL=http://127.0.0.1:18788/v1/heartbeat /tmp/telemetry-tests

private final class StubURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    static var capturedRequests: [URLRequest] = []
    static var capturedBodies: [Data] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.capturedRequests.append(request)
        if let body = Self.readBody(from: request) {
            Self.capturedBodies.append(body)
        }
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufSize = 1024
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
        defer { buf.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buf, maxLength: bufSize)
            if read > 0 {
                data.append(buf, count: read)
            } else {
                break
            }
        }
        return data
    }
}

private func makeStubSession() -> URLSession {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: cfg)
}

private func makeTempDefaults() -> (UserDefaults, String) {
    let suite = "com.joyharness.telemetry.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return (defaults, suite)
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct TelemetryManagerTests {
    @MainActor
    static func main() async {
        // 1. Payload contains strictly the 7 allow-listed keys
        do {
            let (defaults, suite) = makeTempDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            let cfg = TelemetryConfig(
                endpoint: URL(string: "https://example.invalid/v1/heartbeat"),
                buildFlavor: "production",
                appVersion: "0.3.3",
                osVersion: "15.2.0",
                arch: "arm64",
                locale: "zh-Hans"
            )
            let mgr = TelemetryManager(config: cfg, defaults: defaults, session: makeStubSession()) {
                (connected: true, count: 2)
            }
            let payload = mgr.buildPayload()
            let encoded = try! JSONEncoder().encode(payload)
            let json = try! JSONSerialization.jsonObject(with: encoded) as! [String: Any]
            let expectedKeys: Set<String> = [
                "install_id", "app_version", "os_version", "arch",
                "joycon_connected", "joycon_count", "locale"
            ]
            expect(Set(json.keys) == expectedKeys, "unexpected payload keys: \(json.keys)")
            expect(UUID(uuidString: payload.installID) != nil, "install_id must be valid UUID")
            expect(payload.joyconConnected == true && payload.joyconCount == 2, "controller state mismatch")
            expect(mgr.installID() == payload.installID, "install_id must persist across calls")
            print("PASS: payload allowlist & persistence")
        }

        // 2. Non-production buildFlavor is suppressed by default
        do {
            let (defaults, suite) = makeTempDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            StubURLProtocol.capturedRequests = []
            StubURLProtocol.capturedBodies = []
            let cfg = TelemetryConfig(
                endpoint: URL(string: "https://example.invalid/v1/heartbeat"),
                buildFlavor: "preview",
                appVersion: "0.3.3",
                osVersion: "15.2.0",
                arch: "arm64",
                locale: "en"
            )
            let mgr = TelemetryManager(config: cfg, defaults: defaults, session: makeStubSession())
            let ok = await mgr.sendIfDue()
            expect(ok == false, "preview build must not send")
            expect(StubURLProtocol.capturedRequests.isEmpty, "preview build made a network request")
            print("PASS: preview build suppression")
        }

        // 3. Opt-out toggle prevents sending
        do {
            let (defaults, suite) = makeTempDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            StubURLProtocol.capturedRequests = []
            StubURLProtocol.capturedBodies = []
            let cfg = TelemetryConfig(
                endpoint: URL(string: "https://example.invalid/v1/heartbeat"),
                buildFlavor: "production",
                appVersion: "0.3.3",
                osVersion: "15.2.0",
                arch: "arm64",
                locale: "en"
            )
            let mgr = TelemetryManager(config: cfg, defaults: defaults, session: makeStubSession())
            mgr.enabled = false
            let ok = await mgr.sendIfDue(force: true)
            expect(ok == false, "disabled telemetry must not send")
            expect(StubURLProtocol.capturedRequests.isEmpty, "disabled telemetry made a request")
            print("PASS: opt-out toggle")
        }

        // 4. Sends once and throttles within 23 hours
        do {
            let (defaults, suite) = makeTempDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            StubURLProtocol.capturedRequests = []
            StubURLProtocol.capturedBodies = []
            StubURLProtocol.handler = { req in
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data("{\"ok\":true}".utf8))
            }
            let cfg = TelemetryConfig(
                endpoint: URL(string: "https://example.invalid/v1/heartbeat"),
                buildFlavor: "production",
                appVersion: "0.3.3",
                osVersion: "15.2.0",
                arch: "arm64",
                locale: "zh-Hans"
            )
            let mgr = TelemetryManager(config: cfg, defaults: defaults, session: makeStubSession()) {
                (connected: true, count: 1)
            }
            let t0 = Date(timeIntervalSince1970: 1_760_000_000)
            let first = await mgr.sendIfDue(now: t0)
            let second = await mgr.sendIfDue(now: t0.addingTimeInterval(3600))
            let third = await mgr.sendIfDue(now: t0.addingTimeInterval(24 * 3600))
            expect(first == true, "first send should succeed")
            expect(second == false, "second send within 23h should be throttled")
            expect(third == true, "third send after 24h should succeed")
            expect(StubURLProtocol.capturedRequests.count == 2, "expected exactly 2 requests")
            print("PASS: 23h throttling")
        }

        // 5. Network failure fails silently without recording lastSentDate
        do {
            let (defaults, suite) = makeTempDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            StubURLProtocol.capturedRequests = []
            StubURLProtocol.handler = { _ in throw URLError(.timedOut) }
            let cfg = TelemetryConfig(
                endpoint: URL(string: "https://example.invalid/v1/heartbeat"),
                buildFlavor: "production",
                appVersion: "0.3.3",
                osVersion: "15.2.0",
                arch: "arm64",
                locale: "en"
            )
            let mgr = TelemetryManager(config: cfg, defaults: defaults, session: makeStubSession())
            let ok = await mgr.sendIfDue()
            expect(ok == false, "timeout should return false silently")
            expect(mgr.lastSentDate == nil, "failed send must not stamp lastSentDate")
            print("PASS: silent network failure")
        }

        // 6. Optional live E2E test against server via tunnel
        if let e2e = ProcessInfo.processInfo.environment["JOYHARNESS_E2E_URL"],
           let url = URL(string: e2e) {
            let (defaults, suite) = makeTempDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            let testID = ProcessInfo.processInfo.environment["JOYHARNESS_E2E_INSTALL_ID"]
                ?? "00000000-0000-4000-8000-00000000e2e1"
            defaults.set(testID, forKey: TelemetryManager.installIDDefaultsKey)
            let cfg = TelemetryConfig(
                endpoint: url,
                buildFlavor: "production",
                appVersion: "0.3.3-test",
                osVersion: "15.2.0",
                arch: "arm64",
                locale: "zh-Hans"
            )
            let mgr = TelemetryManager(config: cfg, defaults: defaults) {
                (connected: true, count: 1)
            }
            let ok = await mgr.sendIfDue(force: true)
            expect(ok == true, "live E2E heartbeat to \(e2e) failed")
            print("PASS: live E2E heartbeat -> \(e2e) (install_id=\(testID))")
        }
    }
}
