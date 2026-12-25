import Foundation

/// Minimal, opt-out anonymous daily heartbeat.
///
/// Sends at most one tiny JSON payload per 24 hours containing only:
/// - `install_id`: random UUID stored in UserDefaults (not derived from hardware IDs)
/// - `app_version`: bundle short version string
/// - `os_version`: macOS major.minor.patch
/// - `arch`: `arm64` or `x86_64`
/// - `joycon_connected`: whether at least one controller is currently connected
/// - `joycon_count`: count of currently connected controllers (0..2)
/// - `locale`: active app interface locale identifier
///
/// Never sends keystrokes, dictated text, usernames, paths, or hardware serials.
/// Failures are silently ignored so offline or firewalled Macs are never affected.
struct TelemetryPayload: Codable, Equatable, Sendable {
    let installID: String
    let appVersion: String
    let osVersion: String
    let arch: String
    let joyconConnected: Bool
    let joyconCount: Int
    let locale: String

    enum CodingKeys: String, CodingKey {
        case installID = "install_id"
        case appVersion = "app_version"
        case osVersion = "os_version"
        case arch
        case joyconConnected = "joycon_connected"
        case joyconCount = "joycon_count"
        case locale
    }
}

struct TelemetryConfig: Equatable, Sendable {
    var endpoint: URL?
    var buildFlavor: String
    var appVersion: String
    var osVersion: String
    var arch: String
    var locale: String
    var minimumIntervalSeconds: TimeInterval = 23 * 3600
    var initialDelaySeconds: TimeInterval = 15

    static let defaultEndpointString = "https://joyharness-stats.anhelab.top/v1/heartbeat"

    static func live(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        locale: String = Locale.preferredLanguages.first ?? Locale.current.identifier
    ) -> TelemetryConfig {
        let info = bundle.infoDictionary ?? [:]
        let override = environment["JOYHARNESS_TELEMETRY_ENDPOINT"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlString: String
        if let override, !override.isEmpty {
            urlString = override
        } else if let plistURL = info["JoyHarnessTelemetryURL"] as? String, !plistURL.isEmpty {
            urlString = plistURL
        } else {
            urlString = defaultEndpointString
        }

        let ver = info["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let flavor = info["JoyHarnessBuildFlavor"] as? String ?? "preview"
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let osString = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"

        #if arch(arm64)
        let cpuArch = "arm64"
        #elseif arch(x86_64)
        let cpuArch = "x86_64"
        #else
        let cpuArch = "unknown"
        #endif

        return TelemetryConfig(
            endpoint: URL(string: urlString),
            buildFlavor: flavor,
            appVersion: sanitizeVersion(ver),
            osVersion: sanitizeVersion(osString),
            arch: cpuArch,
            locale: sanitizeLocale(locale)
        )
    }

    static func sanitizeVersion(_ raw: String) -> String {
        let allowed = raw.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "_" || $0 == "-"
        }
        let s = String(String.UnicodeScalarView(allowed))
        return s.isEmpty ? "0.0.0" : String(s.prefix(24))
    }

    static func sanitizeLocale(_ raw: String) -> String {
        let cleaned = raw.replacingOccurrences(of: "_", with: "-")
        let allowed = cleaned.unicodeScalars.filter {
            ($0.value >= 0x41 && $0.value <= 0x5A)
                || ($0.value >= 0x61 && $0.value <= 0x7A)
                || ($0.value >= 0x30 && $0.value <= 0x39)
                || $0 == "-"
        }
        let s = String(String.UnicodeScalarView(allowed))
        if s.isEmpty { return "unknown" }
        return String(s.prefix(16))
    }
}

@MainActor
final class TelemetryManager: ObservableObject {
    static let enabledDefaultsKey = "JoyHarnessTelemetryEnabled"
    static let installIDDefaultsKey = "JoyHarnessTelemetryInstallID"
    static let lastSentDefaultsKey = "JoyHarnessTelemetryLastSentDate"

    @Published var enabled: Bool {
        didSet {
            guard oldValue != enabled else { return }
            defaults.set(enabled, forKey: Self.enabledDefaultsKey)
            if enabled {
                scheduleIfNeeded()
            } else {
                cancelTimers()
            }
        }
    }

    @Published private(set) var lastSentDate: Date?

    private let config: TelemetryConfig
    private let defaults: UserDefaults
    private let session: URLSession
    private let allowNonProduction: Bool
    private var statusProvider: () -> (connected: Bool, count: Int)
    private var initialWorkItem: DispatchWorkItem?
    private var repeatTimer: Timer?
    private var inFlight = false

    init(
        config: TelemetryConfig = .live(),
        defaults: UserDefaults = .standard,
        session: URLSession? = nil,
        allowNonProduction: Bool = false,
        statusProvider: @escaping () -> (connected: Bool, count: Int) = { (false, 0) }
    ) {
        self.config = config
        self.defaults = defaults
        self.allowNonProduction = allowNonProduction
        self.statusProvider = statusProvider

        if defaults.object(forKey: Self.enabledDefaultsKey) == nil {
            self.enabled = true
        } else {
            self.enabled = defaults.bool(forKey: Self.enabledDefaultsKey)
        }
        self.lastSentDate = defaults.object(forKey: Self.lastSentDefaultsKey) as? Date

        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 4.0
            cfg.timeoutIntervalForResource = 5.0
            cfg.waitsForConnectivity = false
            cfg.httpCookieStorage = nil
            cfg.urlCache = nil
            self.session = URLSession(configuration: cfg)
        }
    }

    func setStatusProvider(_ provider: @escaping () -> (connected: Bool, count: Int)) {
        self.statusProvider = provider
    }

    func start() {
        guard enabled else { return }
        scheduleIfNeeded()
    }

    func stop() {
        cancelTimers()
    }

    func installID() -> String {
        if let existing = defaults.string(forKey: Self.installIDDefaultsKey),
           UUID(uuidString: existing) != nil {
            return existing.lowercased()
        }
        let fresh = UUID().uuidString.lowercased()
        defaults.set(fresh, forKey: Self.installIDDefaultsKey)
        return fresh
    }

    func buildPayload() -> TelemetryPayload {
        let status = statusProvider()
        let clampedCount = status.connected ? max(1, min(4, status.count)) : 0
        return TelemetryPayload(
            installID: installID(),
            appVersion: config.appVersion,
            osVersion: config.osVersion,
            arch: config.arch,
            joyconConnected: status.connected,
            joyconCount: clampedCount,
            locale: config.locale
        )
    }

    func shouldSend(now: Date = Date(), force: Bool = false) -> Bool {
        guard enabled else { return false }
        guard allowNonProduction || config.buildFlavor == "production" else { return false }
        guard config.endpoint != nil else { return false }
        if force { return true }
        guard let last = lastSentDate else { return true }
        return now.timeIntervalSince(last) >= config.minimumIntervalSeconds
    }

    @discardableResult
    func sendIfDue(now: Date = Date(), force: Bool = false) async -> Bool {
        guard !inFlight else { return false }
        guard shouldSend(now: now, force: force), let endpoint = config.endpoint else {
            return false
        }
        guard let body = try? JSONEncoder().encode(buildPayload()) else {
            return false
        }

        inFlight = true
        defer { inFlight = false }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("JoyHarness/\(config.appVersion)", forHTTPHeaderField: "User-Agent")
        request.httpBody = body
        request.timeoutInterval = 4.0

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                return false
            }
            defaults.set(now, forKey: Self.lastSentDefaultsKey)
            lastSentDate = now
            return true
        } catch {
            // Silent failure: never bother the user when offline or blocked.
            return false
        }
    }

    private func scheduleIfNeeded() {
        cancelTimers()
        guard allowNonProduction || config.buildFlavor == "production" else { return }

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                await self.sendIfDue()
            }
        }
        initialWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + config.initialDelaySeconds, execute: work)

        let timer = Timer.scheduledTimer(withTimeInterval: 86400, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                await self.sendIfDue()
            }
        }
        timer.tolerance = 3600
        repeatTimer = timer
    }

    private func cancelTimers() {
        initialWorkItem?.cancel()
        initialWorkItem = nil
        repeatTimer?.invalidate()
        repeatTimer = nil
    }
}
