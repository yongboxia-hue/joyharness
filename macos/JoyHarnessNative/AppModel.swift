import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ServiceManagement

enum SidebarPage: String, CaseIterable, Identifiable {
    case connection
    case mapping
    case settings
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .connection: return String(localized: "连接")
        case .mapping: return String(localized: "按键")
        case .settings: return String(localized: "设置")
        case .about: return String(localized: "关于")
        }
    }

    var symbol: String {
        switch self {
        case .connection: return "link"
        case .mapping: return "keyboard"
        case .settings: return "slider.horizontal.3"
        case .about: return "info.circle"
        }
    }
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return String(localized: "跟随系统")
        case .light: return String(localized: "浅色")
        case .dark: return String(localized: "深色")
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// Which language the interface speaks.
///
/// Stored exactly where System Settings' per-app language list stores it --
/// AppleLanguages in this app's own defaults -- so the two are one setting
/// seen from two places, and whichever the user touched last wins. The menu
/// in System Settings is four levels deep; this one is where people look.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case chinese = "zh-Hans"
    case english = "en"

    var id: String { rawValue }

    /// Each language is named in itself, so someone who cannot read the
    /// current interface can still find their own.
    var title: String {
        switch self {
        case .system: return String(localized: "跟随系统")
        case .chinese: return "简体中文"
        case .english: return "English"
        }
    }

    static let defaultsKey = "AppleLanguages"

    /// Read from this app's own domain only. `UserDefaults.standard` would
    /// fall through to the global list and report the system's language as
    /// if the user had chosen it here.
    static var stored: AppLanguage {
        let domain = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") ?? [:]
        guard let first = (domain[defaultsKey] as? [String])?.first else { return .system }
        if first.hasPrefix("zh") { return .chinese }
        if first.hasPrefix("en") { return .english }
        return .system
    }
}

enum AvailabilityState: Equatable {
    case serviceStopped
    case permissionRequired
    case disconnected
    case paused
    case ready

    var title: String {
        switch self {
        case .serviceStopped: return String(localized: "JoyHarness 暂时没有在运行")
        case .permissionRequired: return String(localized: "还需要完成系统授权")
        case .disconnected: return String(localized: "还没有连上手柄")
        case .paused: return String(localized: "按键响应已暂停")
        case .ready: return String(localized: "已就绪")
        }
    }

    var badge: String {
        switch self {
        case .serviceStopped: return String(localized: "服务异常")
        case .permissionRequired: return String(localized: "需要授权")
        case .disconnected: return String(localized: "未连接")
        case .paused: return String(localized: "已暂停")
        case .ready: return String(localized: "已就绪")
        }
    }

    var detail: String {
        switch self {
        case .serviceStopped:
            return String(localized: "手柄按了没反应。你的配置都还在。")
        case .permissionRequired:
            return String(localized: "先在系统里授权，JoyHarness 才能替你按键盘。")
        case .disconnected:
            return String(localized: "在系统蓝牙设置里连上任意一只手柄就能用。")
        case .paused:
            return String(localized: "手柄还连着，只是暂时不动作。")
        case .ready:
            return String(localized: "现在按手柄，Mac 就有反应。")
        }
    }

    var symbol: String {
        switch self {
        case .serviceStopped: return "exclamationmark.triangle.fill"
        case .permissionRequired: return "lock.trianglebadge.exclamationmark"
        case .disconnected: return "antenna.radiowaves.left.and.right.slash"
        case .paused: return "pause.fill"
        case .ready: return "checkmark"
        }
    }

    var tint: NSColor {
        switch self {
        case .serviceStopped, .permissionRequired: return .systemRed
        case .disconnected: return .secondaryLabelColor
        case .paused: return .systemOrange
        case .ready: return .systemGreen
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published var selectedPage: SidebarPage = .connection
    @Published var serviceRunning = false
    @Published var paused = false
    @Published var connectionMode = "none"
    @Published var leftController = ControllerStatus()
    @Published var rightController = ControllerStatus()
    @Published var accessibilityGranted = false
    /// Minutes of no input before a controller is asked to power down.
    /// Zero means never.
    @Published private(set) var idleSleepMinutes: Double = 0
    /// Whether pre-sleep multi-round IMU sensing keeps a held controller awake.
    @Published private(set) var idleSleepImuEnabled: Bool = true
    /// Whether the controller emits a long buzz right before sleeping.
    @Published private(set) var idleSleepBuzzEnabled: Bool = true
    /// How long a press has to last to count as 长按, read from the same config
    /// file the runtime reads so the UI and the behaviour cannot disagree.
    @Published private(set) var longPressThreshold: Double = 0.35
    @Published private(set) var isSavingIdleSleep = false
    @Published var lastError: String?
    @Published var isPerformingServiceAction = false
    @Published var isChangingPauseState = false
    @Published var launchAtLogin = false
    @Published var launchAtLoginStatus = String(localized: "未开启")
    @Published var launchAtLoginDetail = String(localized: "登录 Mac 后自动启动，无需手动打开。")
    @Published var launchAtLoginRequiresApproval = false
    @Published var isUpdatingLaunchAtLogin = false
    @Published var appearance: AppAppearance = .system
    /// What the user picked; takes effect on the next launch, because a
    /// running app has already loaded its strings.
    @Published private(set) var language: AppLanguage = AppLanguage.stored
    /// The language the interface is actually in right now.
    let launchLanguage: AppLanguage = AppLanguage.stored
    @Published var mappingConfiguration = MappingConfiguration.empty
    @Published var customScripts: [CustomScriptDefinition] = []
    @Published var isShowingScriptManager = false
    @Published var isSavingScript = false
    @Published var mappingConfigError: String?
    @Published var mappingDraft: MappingEditDraft?
    @Published var isSavingMapping = false
    @Published var mappingSide: ControllerSide = .right {
        didSet { mappingSideWasChosen = true }
    }
    /// Set once the user picks a side by hand, after which the connection no
    /// longer moves it under them.
    private var mappingSideWasChosen = false
    @Published var isRefreshingStatus = false
    @Published var isShowingOnboarding = false { didSet { onboardingStepChanged() } }
    @Published var onboardingStep = 0 { didSet { onboardingStepChanged() } }
    @Published private(set) var onboardingWorkflowProgress: Set<String> = []
    /// Buttons held down right now, so the walkthrough can light the key up
    /// on the controller drawing while it is pressed.
    @Published private(set) var onboardingPressedButtons: Set<String> = []
    /// Bumped on every release. A tap short enough to arrive as a down and an
    /// up in the same status snapshot never shows in `onboardingPressedButtons`,
    /// so the drawing flashes on this instead.
    @Published private(set) var onboardingPressFlash = OnboardingPressFlash(button: "", count: 0)
    @Published var isExportingDiagnostics = false

    let runtimeURL: URL
    let ipcURL: URL
    let buildFlavor: String

    private var refreshTimer: Timer?
    private let runtimeClient: RuntimeClient
    private let configStore: ConfigStore
    private var nativeEngine: NativeRuntimeEngine?
    private var latestInputSequence = 0
    private var onboardingPressTimes: [String: TimeInterval] = [:]
    /// What the runtime was last told to let through; nil when no hold is on.
    private var onboardingHeldButtons: [String]?
    private var onboardingHoldSent = false
    private var runtimeCommandQueue: Task<Void, Never>?
    private var onboardingBuzzedSides: Set<ControllerSide> = []
    private var lastOnboardingStep: Int?
    private var onboardingFastTimer: Timer?
    private static let appearanceDefaultsKey = "JoyHarnessAppearance"
    private static let onboardingDefaultsKey = "JoyHarnessOnboardingVersion"
    private static let onboardingVersion = 2

    private init() {
        let info = Bundle.main.infoDictionary ?? [:]
        let configuredRuntime = info["JoyHarnessRuntimePath"] as? String
        let runtimePath = configuredRuntime?.expandingTildeInPath
            ?? "~/Applications/JoyHarness".expandingTildeInPath
        let runtimeLocation = URL(fileURLWithPath: runtimePath, isDirectory: true)
        let configuredIPC = info["JoyHarnessIPCPath"] as? String
        let ipcPath = configuredIPC?.expandingTildeInPath
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("joyharness-runtime", isDirectory: true).path
        let ipcLocation = URL(fileURLWithPath: ipcPath, isDirectory: true)
        runtimeURL = runtimeLocation
        ipcURL = ipcLocation
        buildFlavor = info["JoyHarnessBuildFlavor"] as? String ?? "preview"
        let client = RuntimeClient(ipcURL: ipcLocation)
        runtimeClient = client
        configStore = ConfigStore(
            configURL: runtimeLocation.appendingPathComponent("config/user.json"),
            runtimeClient: client
        )
        appearance = AppAppearance(
            rawValue: UserDefaults.standard.string(forKey: Self.appearanceDefaultsKey) ?? "system"
        ) ?? .system
        let forceOnboarding = ProcessInfo.processInfo.environment["JOYHARNESS_FORCE_ONBOARDING"] == "1"
        isShowingOnboarding = forceOnboarding || (
            buildFlavor == "production"
                && UserDefaults.standard.integer(forKey: Self.onboardingDefaultsKey) < Self.onboardingVersion
        )

        refreshStatus()
        refreshPermissions()
        refreshLaunchAtLogin()
        reloadMappingConfiguration()
        // Authorization is polled alongside the runtime status. Granting it
        // happens in System Settings, outside this app, so there is no event
        // to react to -- and making the user come back and press 重新检查 to
        // find out whether their own grant worked is not a check, it is a
        // chore.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.refreshStatus()
                self.refreshPermissions()
            }
        }
    }

    var availability: AvailabilityState {
        if !serviceRunning { return .serviceStopped }
        if !permissionsSatisfied { return .permissionRequired }
        if !leftController.connected && !rightController.connected { return .disconnected }
        if paused { return .paused }
        return .ready
    }

    var permissionsSatisfied: Bool {
        accessibilityGranted
    }

    var controllerSummary: String {
        if leftController.connected && rightController.connected { return String(localized: "左右手柄都连上了") }
        if leftController.connected { return String(localized: "左手柄已连接") }
        if rightController.connected { return String(localized: "右手柄已连接") }
        return String(localized: "没有找到手柄")
    }

    var statusSummary: String {
        "JoyHarness · \(availability.badge)"
    }

    var appIcon: NSImage? {
        imageResource(named: "JoyHarnessAppIcon")
    }

    private var lastStatusFileSignature: (mtime: TimeInterval, size: Int)?
    private static var imageCache: [String: NSImage] = [:]

    func imageResource(named name: String) -> NSImage? {
        if let cached = Self.imageCache[name] { return cached }
        guard let path = Bundle.main.path(forResource: name, ofType: "png"),
              let image = NSImage(contentsOfFile: path) else { return nil }
        Self.imageCache[name] = image
        return image
    }

    /// Polled once a second by `refreshTimer`. Only writes to `@Published`
    /// properties that actually changed, so idling (the common case — no
    /// Joy-Con activity) doesn't trigger a Combine `objectWillChange` and a
    /// SwiftUI re-render of every observing view once a second forever.
    /// How old status.json may be before it stops counting as the truth.
    ///
    /// The runtime rewrites it about twice a second, and writes running=false
    /// on a clean exit -- but a crash or a kill leaves the last healthy file
    /// sitting there saying everything is fine. Trusting it meant the app
    /// went on reporting 已就绪, both controllers connected and 正在响应 long
    /// after nothing was reading the Joy-Cons at all, which is the same
    /// failure as a reader spinning on a dead HID handle: stale state
    /// mistaken for live state.
    private static let statusFreshness: TimeInterval = 4

    /// So the "unreadable status" note is written once per episode rather than
    /// twice a second for as long as it lasts.
    private var hasReportedUnreadableStatus = false

    /// Attach the pure-Swift in-process runtime engine (`v0.3.0`). Once attached,
    /// status & input events arrive directly in-process with zero disk polling.
    func attachNativeEngine(_ engine: NativeRuntimeEngine) {
        nativeEngine = engine
        onboardingFastTimer?.invalidate()
        onboardingFastTimer = nil
        engine.setSnapshotHandler { [weak self] snapshot in
            Task { @MainActor in
                self?.applyNativeSnapshot(snapshot)
            }
        }
        Task {
            await configStore.setReloadHandler { [weak engine] in
                try engine?.reloadConfig()
            }
        }
        applyNativeSnapshot(engine.currentSnapshot())
    }

    private func applyNativeSnapshot(_ snapshot: NativeRuntimeSnapshot) {
        if hasReportedUnreadableStatus { hasReportedUnreadableStatus = false }
        if serviceRunning != snapshot.running {
            serviceRunning = snapshot.running
            if snapshot.running { onboardingHoldSent = false; syncOnboardingOutputHold() }
        }
        if paused != snapshot.paused { paused = snapshot.paused }
        if connectionMode != snapshot.connectionMode { connectionMode = snapshot.connectionMode }
        if leftController != snapshot.left { leftController = snapshot.left }
        if rightController != snapshot.right { rightController = snapshot.right }
        followConnectedControllerIfUnchosen()
        buzzNewlyConnectedControllers()
        processOnboardingInputEvents(snapshot.inputEvents)
    }

    func refreshStatus() {
        if let nativeEngine {
            applyNativeSnapshot(nativeEngine.currentSnapshot())
            return
        }
        let statusURL = ipcURL.appendingPathComponent("status.json")
        let values = try? statusURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let writtenAt = values?.contentModificationDate
        let stale = writtenAt.map { Date().timeIntervalSince($0) > Self.statusFreshness } ?? true

        if stale {
            lastStatusFileSignature = nil
            if hasReportedUnreadableStatus { hasReportedUnreadableStatus = false }
            if serviceRunning { serviceRunning = false }
            if leftController != ControllerStatus() { leftController = ControllerStatus() }
            if rightController != ControllerStatus() { rightController = ControllerStatus() }
            if connectionMode != "none" { connectionMode = "none" }
            return
        }

        // Skip re-reading and re-parsing identical files while idle.
        if let mtime = writtenAt?.timeIntervalSinceReferenceDate,
           let size = values?.fileSize,
           let previous = lastStatusFileSignature,
           previous.mtime == mtime, previous.size == size,
           !hasReportedUnreadableStatus {
            return
        }

        // Single disk read + single JSON parse per changed status snapshot.
        guard let data = try? Data(contentsOf: statusURL) else {
            lastStatusFileSignature = nil
            if hasReportedUnreadableStatus { hasReportedUnreadableStatus = false }
            if serviceRunning { serviceRunning = false }
            if leftController != ControllerStatus() { leftController = ControllerStatus() }
            if rightController != ControllerStatus() { rightController = ControllerStatus() }
            if connectionMode != "none" { connectionMode = "none" }
            return
        }

        guard let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            // A file that exists and is fresh but will not parse is not the same
            // thing as a service that is not running, and reporting it as one sent
            // the user to the restart button for a runtime that was alive. Say so
            // instead, once, so the next diagnostic package carries the reason.
            lastStatusFileSignature = nil
            if !hasReportedUnreadableStatus {
                hasReportedUnreadableStatus = true
                NSLog("JoyHarness: status.json is fresh but unreadable (\(data.count) bytes)")
                lastError = String(localized: "JoyHarness 读不到自己的状态。退出再打开一次，通常就好了。")
            }
            if serviceRunning { serviceRunning = false }
            if leftController != ControllerStatus() { leftController = ControllerStatus() }
            if rightController != ControllerStatus() { rightController = ControllerStatus() }
            if connectionMode != "none" { connectionMode = "none" }
            return
        }

        if hasReportedUnreadableStatus {
            hasReportedUnreadableStatus = false
        }
        if let mtime = writtenAt?.timeIntervalSinceReferenceDate {
            lastStatusFileSignature = (mtime: mtime, size: data.count)
        }

        let running = (payload["running"] as? Bool) ?? false
        if serviceRunning != running {
            serviceRunning = running
            // A restarted runtime starts with no hold. Say it again.
            if running { onboardingHoldSent = false; syncOnboardingOutputHold() }
        }
        let isPaused = (payload["paused"] as? Bool) ?? false
        if paused != isPaused { paused = isPaused }
        let mode = (payload["connection_mode"] as? String) ?? "none"
        if connectionMode != mode { connectionMode = mode }
        let battery = payload["battery"] as? [String: Any] ?? [:]
        let left = ControllerStatusParser.parse(battery["L"])
        if leftController != left { leftController = left }
        let right = ControllerStatusParser.parse(battery["R"])
        if rightController != right { rightController = right }
        followConnectedControllerIfUnchosen()
        buzzNewlyConnectedControllers()
        processOnboardingInputEvents(RuntimeInputEvent.parse(payload["input_events"]))
    }

    /// Open the 按键 page on the controller that is actually in the user's
    /// hand. Only while they have not chosen a side themselves -- once they
    /// have, the page stays where they put it.
    private func followConnectedControllerIfUnchosen() {
        guard !mappingSideWasChosen else { return }
        let connected: ControllerSide?
        switch (leftController.connected, rightController.connected) {
        case (true, false): connected = .left
        case (false, true): connected = .right
        default: connected = nil
        }
        guard let connected, connected != mappingSide else { return }
        let chosen = mappingSideWasChosen
        mappingSide = connected
        mappingSideWasChosen = chosen
    }

    /// Which side the 连接 page summarises: the one that is connected, and the
    /// right one when both or neither are. Named here so the page can say so
    /// rather than leaving the reader to guess which hand it means.
    var previewSide: ControllerSide {
        leftController.connected && !rightController.connected ? .left : .right
    }

    func refreshStatusWithFeedback() {
        guard !isRefreshingStatus else { return }
        isRefreshingStatus = true
        refreshStatus()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
            self?.isRefreshingStatus = false
        }
    }

    /// Polled once a second, so it must not write unless the answer changed:
    /// assigning to a @Published property fires objectWillChange whether or
    /// not the value differs, which would re-render every observing view once
    /// a second for as long as the app is open.
    var idleSleepEnabled: Bool { idleSleepMinutes > 0 }

    /// Default when switching it on. Long enough that a pause to read or think
    /// does not drop the controller, short enough to matter over a workday.
    private static let defaultIdleSleepMinutes: Double = 10

    func setIdleSleep(enabled: Bool) {
        setIdleSleepMinutes(enabled ? Self.defaultIdleSleepMinutes : 0)
    }

    func setIdleSleepMinutes(_ minutes: Double) {
        guard !isSavingIdleSleep else { return }
        let clamped = max(0, minutes)
        isSavingIdleSleep = true
        Task {
            do {
                var root = try await configStore.loadJSONObject()
                root["idle_sleep_minutes"] = clamped
                try await configStore.save(root)
                idleSleepMinutes = clamped
            } catch {
                lastError = String(localized: "休眠设置没保存上：\(error.localizedDescription)")
            }
            isSavingIdleSleep = false
        }
    }

    func setIdleSleepImuEnabled(_ enabled: Bool) {
        guard !isSavingIdleSleep else { return }
        isSavingIdleSleep = true
        Task {
            do {
                var root = try await configStore.loadJSONObject()
                root["idle_sleep_imu_enabled"] = enabled
                try await configStore.save(root)
                idleSleepImuEnabled = enabled
            } catch {
                lastError = String(localized: "休眠设置没保存上：\(error.localizedDescription)")
            }
            isSavingIdleSleep = false
        }
    }

    func setIdleSleepBuzzEnabled(_ enabled: Bool) {
        guard !isSavingIdleSleep else { return }
        isSavingIdleSleep = true
        Task {
            do {
                var root = try await configStore.loadJSONObject()
                root["idle_sleep_buzz_enabled"] = enabled
                try await configStore.save(root)
                idleSleepBuzzEnabled = enabled
            } catch {
                lastError = String(localized: "休眠设置没保存上：\(error.localizedDescription)")
            }
            isSavingIdleSleep = false
        }
    }

    func refreshPermissions() {
        let trusted = AXIsProcessTrusted()
        if accessibilityGranted != trusted { accessibilityGranted = trusted }
    }

    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        openPrivacyPane(anchor: "Privacy_Accessibility")
        refreshPermissionsSoon()
    }

    func openBluetoothSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") {
            NSWorkspace.shared.open(url)
        }
    }

    /// The key steps teach one key each, and that key has to really work --
    /// X really focusing the practice field, B really deleting -- or the
    /// lesson is a picture of a lesson. Everything else is held: a stray Y
    /// (⌘Tab) would take the user out of the window mid-step. Detection is
    /// unaffected either way; the reader records every press before handing
    /// it to the mapper.
    private func syncOnboardingOutputHold() {
        let wanted: [String]? = isShowingOnboarding ? currentOnboardingCheck.map { [$0.button] } : nil
        guard wanted != onboardingHeldButtons || (wanted != nil && !onboardingHoldSent) else { return }
        let wasHeld = onboardingHeldButtons != nil || onboardingHoldSent
        guard wanted != nil || wasHeld else { return }
        if let nativeEngine {
            _ = nativeEngine.holdOutput(wanted != nil, allowing: wanted)
            onboardingHeldButtons = wanted
            onboardingHoldSent = wanted != nil
            return
        }
        // Only record confirmed state once the runtime actually accepts hold_output,
        // so a transient timeout never leaves onboarding hold stuck on exit.
        enqueueRuntimeCommand { [weak self] client in
            _ = try await client.holdOutput(wanted != nil, allowing: wanted)
            await MainActor.run {
                self?.onboardingHeldButtons = wanted
                self?.onboardingHoldSent = wanted != nil
            }
        }
    }

    /// Onboarding sends its commands back to back -- one per step, a buzz on
    /// connect -- and the client refuses a second request while one is in
    /// flight. Queued, with a short retry on busy, so none is dropped.
    private func enqueueRuntimeCommand(_ operation: @escaping (RuntimeClient) async throws -> Void) {
        let previous = runtimeCommandQueue
        let client = runtimeClient
        runtimeCommandQueue = Task {
            await previous?.value
            for _ in 0..<6 {
                do {
                    try await operation(client)
                    return
                } catch RuntimeClientError.busy {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                } catch {
                    // Not worth an error banner over the walkthrough; the
                    // worst case is a stray key doing its normal thing.
                    NSLog("JoyHarness: onboarding runtime command failed: %@", error.localizedDescription)
                    return
                }
            }
        }
    }

    private func onboardingStepChanged() {
        let step = isShowingOnboarding ? onboardingStep : nil
        guard step != lastOnboardingStep else { return }
        lastOnboardingStep = step
        if step == Self.onboardingConnectStep {
            // Entering the step with a controller already connected buzzes it
            // too: "this one in your hand is the one that is connected".
            onboardingBuzzedSides = []
            buzzNewlyConnectedControllers()
        }
        onboardingPressedButtons = []
        syncOnboardingOutputHold()

        // The key steps light the key up as it is pressed. At the normal
        // once-a-second poll that arrives late enough to read as "did it
        // register?"; the runtime publishes a press the moment it happens,
        // so reading faster here is all it takes.
        let fast = nativeEngine == nil && (step.map { $0 >= Self.onboardingFirstKeyStep && $0 < onboardingFinishStep } ?? false)
        if fast, onboardingFastTimer == nil {
            onboardingFastTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refreshStatus() }
            }
        } else if !fast {
            onboardingFastTimer?.invalidate()
            onboardingFastTimer = nil
        }
    }

    /// One pulse when a controller connects during the walkthrough. A green
    /// label says *a* controller is connected; a buzz in the hand says it is
    /// this one -- which matters with a second Joy-Con or a Switch nearby.
    /// Only here: everywhere else the result is already on screen.
    private func buzzNewlyConnectedControllers() {
        guard isShowingOnboarding, onboardingStep == Self.onboardingConnectStep else { return }
        var connected = Set<ControllerSide>()
        if leftController.connected { connected.insert(.left) }
        if rightController.connected { connected.insert(.right) }
        let fresh = connected.subtracting(onboardingBuzzedSides)
        // A side that drops and comes back buzzes again.
        onboardingBuzzedSides = connected
        guard !fresh.isEmpty else { return }
        if let nativeEngine {
            nativeEngine.buzz(long: true)
            return
        }
        enqueueRuntimeCommand { client in try await client.buzz(long: true) }
    }

    func togglePaused() {
        guard serviceRunning, !isChangingPauseState else { return }
        let requestedState = !paused
        if let nativeEngine {
            do {
                paused = try nativeEngine.setPaused(requestedState)
            } catch {
                lastError = String(localized: "没能切换：\(error.localizedDescription)")
            }
            return
        }
        isChangingPauseState = true
        Task {
            do {
                let confirmedState = try await runtimeClient.setPaused(requestedState)
                paused = confirmedState
                refreshStatusSoon()
            } catch {
                lastError = String(localized: "没能切换：\(error.localizedDescription)")
            }
            isChangingPauseState = false
        }
    }

    func startService() {
        if buildFlavor == "production" {
            JoyHarnessAppDelegate.startRuntime()
        } else {
            runRuntimeScript(named: "start-joyharness.sh")
        }
    }

    func restartService() {
        if buildFlavor == "production" {
            JoyHarnessAppDelegate.restartRuntime()
        } else {
            runRuntimeScript(named: "restart-joyharness-authorized.sh")
        }
    }

    func revealRuntime() {
        NSWorkspace.shared.activateFileViewerSelecting([runtimeURL])
    }

    func refreshLaunchAtLogin() {
        guard #available(macOS 13.0, *) else {
            launchAtLogin = false
            launchAtLoginStatus = String(localized: "系统不支持")
            launchAtLoginDetail = String(localized: "需要 macOS 13 或更高版本。")
            launchAtLoginRequiresApproval = false
            return
        }
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled
        launchAtLoginRequiresApproval = status == .requiresApproval
        switch status {
        case .enabled:
            launchAtLoginStatus = String(localized: "已开启")
            launchAtLoginDetail = String(localized: "登录 Mac 后自动启动，无需手动打开。")
        case .requiresApproval:
            launchAtLoginStatus = String(localized: "等待确认")
            launchAtLoginDetail = String(localized: "去「系统设置 → 通用 → 登录项」里允许 JoyHarness。")
        // .notFound is what a never-registered app reads as: launchd has no
        // record to look up yet, which is indistinguishable from "off" and is
        // fixed by the very toggle this row carries. Reporting it as 当前不可用
        // and telling the user to move the app into Applications sent every new
        // install chasing something they had already done, about a feature that
        // worked -- flipping the switch registers it first time.
        case .notRegistered, .notFound:
            launchAtLoginStatus = String(localized: "未开启")
            launchAtLoginDetail = String(localized: "开启后，登录 Mac 时会自动启动 JoyHarness。")
        @unknown default:
            launchAtLoginStatus = String(localized: "状态未知")
            launchAtLoginDetail = String(localized: "读不到系统里的设置，稍后再试。")
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard #available(macOS 13.0, *), !isUpdatingLaunchAtLogin else { return }
        isUpdatingLaunchAtLogin = true
        defer { isUpdatingLaunchAtLogin = false }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLogin()
        } catch {
            refreshLaunchAtLogin()
            lastError = String(localized: "没能改成功：\(error.localizedDescription)")
        }
    }

    func openLoginItemsSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    func setAppearance(_ value: AppAppearance) {
        appearance = value
        UserDefaults.standard.set(value.rawValue, forKey: Self.appearanceDefaultsKey)
        applyAppearance()
    }

    func setLanguage(_ value: AppLanguage) {
        language = value
        if value == .system {
            UserDefaults.standard.removeObject(forKey: AppLanguage.defaultsKey)
        } else {
            UserDefaults.standard.set([value.rawValue], forKey: AppLanguage.defaultsKey)
        }
    }

    /// Quit and open again, for the language change. A short detached shell
    /// waits for this process to be gone and opens the bundle; opening it
    /// while this one is still up would hand the launch to the running copy.
    func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundleURL.path]
        try? task.run()
        NSApp.terminate(nil)
    }

    func applyAppearance() {
        NSApp.appearance = appearance.nsAppearance
    }

    func dismissError() {
        lastError = nil
    }

    func showOnboarding() {
        onboardingStep = 0
        isShowingOnboarding = true
        refreshPermissions()
        refreshStatus()
        beginOnboardingWorkflowMonitoring()
    }

    static let onboardingConnectStep = 2
    /// The key steps follow the three setup steps, one per check.
    static let onboardingFirstKeyStep = 3

    /// A page of its own after the keys, so 开始使用 never sits where the
    /// practice's own "send" was a moment ago.
    var onboardingFinishStep: Int { Self.onboardingFirstKeyStep + onboardingChecks.count }
    var onboardingStepCount: Int { onboardingFinishStep + 1 }

    /// The side the key steps are taught on: the connected one, and the right
    /// one when both or neither are. Either controller's presses count.
    var onboardingSide: ControllerSide { previewSide }

    /// The key steps, read from the mappings that are actually installed.
    ///
    /// This used to be a table in OnboardingView saying ZR is fn and + is ⌘V.
    /// It happened to be right, but only because nobody had changed the
    /// defaults yet -- reopen the walkthrough after remapping a button and it
    /// would confidently teach the old shortcut. A button with nothing on it
    /// is simply not taught.
    var onboardingChecks: [OnboardingCheck] {
        let side = onboardingSide
        let cards = mappingCards(for: side)
        // Both sides mirror by position, so the left hand's ZL stands in for
        // the right hand's ZR; X/B/A are the same names on either side.
        let trigger = side == .left ? "ZL" : "ZR"
        let modifier = side == .left ? "Minus" : "Plus"

        func check(
            _ id: String, _ lesson: OnboardingLesson, _ button: String,
            _ gesture: OnboardingGesture, round: Int
        ) -> OnboardingCheck? {
            guard let card = cards.first(where: { $0.id == button }) else { return nil }
            // Matched by slot id, not by the gesture's label, which is display
            // text and gets translated. A hold is the "long" slot of a split
            // button, or simply the key held down on a plain one (⌫ repeats);
            // a split button without a long slot has no hold to teach.
            let splits = card.rows.count > 1
            let row: MappingRow?
            switch gesture {
            case .hold: row = splits ? card.rows.first(where: { $0.id == "long" }) : card.rows.first
            case .tap, .either: row = card.rows.first(where: { $0.id == "single" }) ?? card.rows.first
            }
            guard let row, row.isSet else { return nil }
            return OnboardingCheck(
                id: id, lesson: lesson, gesture: gesture, round: round,
                button: button, key: card.key, hotspotKey: card.hotspotKey,
                shortcut: row.value, splitsOnHold: splits
            )
        }

        // Two exchanges. The first is the three presses the product is for;
        // the second answers the reply with everything you do to a message
        // before it goes: paste, cut the tail off, new line, one more line.
        return [
            check("focus", .focus, "X", .tap, round: 1),
            check("voice", .voice, trigger, .either, round: 1),
            check("send", .send, "A", .tap, round: 1),
            check("paste", .paste, modifier, .tap, round: 2),
            check("trim", .trim, "B", .hold, round: 2),
            check("newline", .newline, "A", .hold, round: 2),
            check("voice-again", .voice, trigger, .either, round: 2),
            check("send-again", .send, "A", .tap, round: 2)
        ].compactMap { $0 }
    }

    /// The check the current step teaches, if this is a key step.
    var currentOnboardingCheck: OnboardingCheck? {
        let checks = onboardingChecks
        let index = onboardingStep - Self.onboardingFirstKeyStep
        return checks.indices.contains(index) ? checks[index] : nil
    }

    func beginOnboardingWorkflowMonitoring() {
        onboardingWorkflowProgress = []
        onboardingPressTimes.removeAll()
        onboardingPressedButtons = []
    }

    func onboardingWorkflowHas(_ item: String) -> Bool {
        onboardingWorkflowProgress.contains(item)
    }

    private func processOnboardingInputEvents(_ events: [RuntimeInputEvent]) {
        // A restarting runtime numbers its events from one again, so a sequence
        // lower than what we have already seen means "new process", not "old
        // event". Without this the high-water mark stayed where the old
        // process left it and no press could ever count again this session.
        if let highest = events.map(\.sequence).max(), highest < latestInputSequence {
            latestInputSequence = 0
            onboardingPressTimes.removeAll()
        }
        let fresh = events.filter { $0.sequence > latestInputSequence }
        latestInputSequence = max(latestInputSequence, fresh.map(\.sequence).max() ?? latestInputSequence)

        guard isShowingOnboarding, let check = currentOnboardingCheck else { return }

        // Either controller can run the steps. The two sides mirror each
        // other by position, so a left-only user presses ZL where the right
        // hand presses ZR, and the same X/B/A names on the d-pad.
        var pressed = onboardingPressedButtons
        for event in fresh {
            if event.phase == "down" {
                onboardingPressTimes[event.button] = event.timestamp
                pressed.insert(event.button)
                continue
            }
            guard event.phase == "up" else { continue }
            pressed.remove(event.button)
            let startedAt = onboardingPressTimes.removeValue(forKey: event.button)
            onboardingPressFlash = OnboardingPressFlash(
                button: event.button, count: onboardingPressFlash.count + 1,
                held: startedAt.map { event.timestamp - $0 >= longPressThreshold } ?? false
            )
            guard let startedAt, event.button == check.button else { continue }
            // A tap on a button that also has a long press must stay short:
            // holding A is a new line, not a send. A hold must get past the
            // threshold. The threshold comes from the config the runtime
            // splits on, so what counts here and what actually fired are one
            // fact.
            let duration = max(0, event.timestamp - startedAt)
            let counts: Bool
            switch check.gesture {
            case .tap: counts = !check.splitsOnHold || duration < longPressThreshold
            case .hold: counts = duration >= longPressThreshold
            case .either: counts = true
            }
            if counts {
                onboardingWorkflowProgress.insert(check.id)
            }
        }
        if pressed != onboardingPressedButtons { onboardingPressedButtons = pressed }
    }

    /// Closing the walkthrough -- by finishing it or by choosing 稍后设置 --
    /// records that this version has been shown, so it stops opening itself.
    ///
    /// It used to record only on the last step, and the last step cannot be
    /// reached without the Accessibility grant *and* a paired controller *and*
    /// four real button presses. Anyone who did not have all three got the
    /// full-window walkthrough again at every launch, which for a login item
    /// means at every login. 关于 → 首次使用引导 → 重新查看 is the way back in.
    func dismissOnboarding(markCompleted: Bool = true) {
        if markCompleted {
            UserDefaults.standard.set(Self.onboardingVersion, forKey: Self.onboardingDefaultsKey)
        }
        isShowingOnboarding = false
        selectedPage = .connection
    }

    func exportDiagnostics() {
        guard !isExportingDiagnostics else { return }
        let panel = NSSavePanel()
        panel.title = String(localized: "导出 JoyHarness 诊断包")
        panel.nameFieldStringValue = "JoyHarness-Diagnostics-\(Self.diagnosticDate()).zip"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        isExportingDiagnostics = true
        let snapshot = DiagnosticSnapshot(
            buildFlavor: buildFlavor,
            runtimeURL: runtimeURL,
            ipcURL: ipcURL,
            serviceRunning: serviceRunning,
            paused: paused,
            connectionMode: connectionMode,
            leftController: leftController,
            rightController: rightController,
            accessibilityGranted: accessibilityGranted,
            launchAtLoginStatus: launchAtLoginStatus,
            appearance: appearance.rawValue
        )
        Task.detached {
            do {
                try DiagnosticsExporter.export(snapshot: snapshot, to: destination)
                await MainActor.run {
                    self.isExportingDiagnostics = false
                    NSWorkspace.shared.activateFileViewerSelecting([destination])
                }
            } catch {
                await MainActor.run {
                    self.isExportingDiagnostics = false
                    self.lastError = String(localized: "排查文件没能导出：\(error.localizedDescription)")
                }
            }
        }
    }

    func mappingCards(for side: ControllerSide) -> [MappingCardModel] {
        mappingConfiguration.cardsBySide[side] ?? []
    }

    func reloadMappingConfiguration() {
        let url = runtimeURL.appendingPathComponent("config/user.json")
        // The toggle reads from the same file the runtime does, so it shows
        // what is actually in effect rather than a separately held copy.
        if let data = try? Data(contentsOf: url),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            idleSleepMinutes = (root["idle_sleep_minutes"] as? NSNumber)?.doubleValue ?? 0
            idleSleepImuEnabled = (root["idle_sleep_imu_enabled"] as? Bool) ?? true
            idleSleepBuzzEnabled = (root["idle_sleep_buzz_enabled"] as? Bool) ?? true
            longPressThreshold = (root["long_press_threshold"] as? NSNumber)?.doubleValue ?? 0.35
            customScripts = Self.parseScripts(from: root)
        }
        do {
            mappingConfiguration = try MappingConfigReader.load(from: url)
            mappingConfigError = nil
        } catch {
            mappingConfiguration = .empty
            mappingConfigError = String(localized: "读不到当前的按键配置：\(error.localizedDescription)")
        }
    }

    func script(for id: String) -> CustomScriptDefinition? {
        customScripts.first { $0.id == id }
    }

    func scriptName(for id: String) -> String {
        script(for: id)?.name ?? ActionCatalog.name(of: "script")
    }

    func saveScript(_ script: CustomScriptDefinition, completion: @escaping (String?) -> Void) {
        guard !isSavingScript else { return }
        let trimmedName = script.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedContent = script.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            completion(String(localized: "请给脚本起一个名字。"))
            return
        }
        guard !trimmedContent.isEmpty else {
            completion(String(localized: "请填写脚本内容或文件路径。"))
            return
        }
        let cleaned = CustomScriptDefinition(
            id: script.id,
            name: trimmedName,
            kind: script.kind,
            content: script.content,
            timeoutSeconds: script.timeoutSeconds
        )
        isSavingScript = true
        Task {
            do {
                var root = try await configStore.loadJSONObject()
                var scripts = root["scripts"] as? [String: Any] ?? [:]
                scripts[cleaned.id] = cleaned.dictionary
                root["scripts"] = scripts
                try await configStore.save(root)
                reloadMappingConfiguration()
                completion(nil)
            } catch {
                completion(String(localized: "脚本没保存上：\(error.localizedDescription)"))
            }
            isSavingScript = false
        }
    }

    func deleteScript(id: String, completion: @escaping (String?) -> Void) {
        guard !isSavingScript else { return }
        isSavingScript = true
        Task {
            do {
                var root = try await configStore.loadJSONObject()
                var scripts = root["scripts"] as? [String: Any] ?? [:]
                scripts.removeValue(forKey: id)
                root["scripts"] = scripts
                Self.clearScriptReferences(id: id, in: &root)
                try await configStore.save(root)
                reloadMappingConfiguration()
                completion(nil)
            } catch {
                completion(String(localized: "没能删掉脚本：\(error.localizedDescription)"))
            }
            isSavingScript = false
        }
    }

    func testRunScript(_ script: CustomScriptDefinition, completion: @escaping (ScriptRunResult) -> Void) {
        let timeoutMs = max(500, Int(script.timeoutSeconds * 1000))
        // Share the exact script.id mutex key with controller triggers so
        // Test Run and a button press cannot run the same script concurrently.
        let mutexKey = script.id
        Task.detached {
            let result = ScriptRunner.shared.runAndWait(
                scriptID: mutexKey,
                kind: script.kind,
                content: script.content,
                timeoutMs: timeoutMs
            )
            await MainActor.run {
                completion(result)
            }
        }
    }

    private static func parseScripts(from root: [String: Any]) -> [CustomScriptDefinition] {
        guard let raw = root["scripts"] as? [String: Any] else { return [] }
        return raw.compactMap { id, value -> CustomScriptDefinition? in
            guard let dict = value as? [String: Any] else { return nil }
            return CustomScriptDefinition.from(id: id, dictionary: dict)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Disables any button or gesture slot referencing a deleted script so
    /// config validation never fails on dangling `script_id` references.
    private static func clearScriptReferences(id: String, in root: inout [String: Any]) {
        guard var profiles = root["profiles"] as? [String: Any] else { return }
        for (profileKey, rawProfile) in profiles {
            guard var profile = rawProfile as? [String: Any],
                  var mappings = profile["mappings"] as? [String: Any],
                  var buttons = mappings["buttons"] as? [String: Any] else { continue }
            for (buttonKey, rawMapping) in buttons {
                guard var mapping = rawMapping as? [String: Any] else { continue }
                if (mapping["action"] as? String) == "script", (mapping["script_id"] as? String) == id {
                    buttons[buttonKey] = ["action": "disabled"]
                    continue
                }
                let slotNames = ["short", "long", "single", "double", "tap", "hold"]
                var changed = false
                for slotName in slotNames {
                    if let slot = mapping[slotName] as? [String: Any],
                       (slot["action"] as? String) == "script",
                       (slot["script_id"] as? String) == id {
                        mapping[slotName] = ["action": "disabled"]
                        changed = true
                    }
                }
                if changed { buttons[buttonKey] = mapping }
            }
            mappings["buttons"] = buttons
            profile["mappings"] = mappings
            profiles[profileKey] = profile
        }
        root["profiles"] = profiles
    }

    func beginEditing(side: ControllerSide, button: String, displayKey: String? = nil) {
        Task {
            do {
                let root = try await configStore.loadJSONObject()
                mappingDraft = draft(from: root, side: side, button: button, displayKey: displayKey)
            } catch {
                lastError = String(localized: "打不开按键配置：\(error.localizedDescription)")
            }
        }
    }

    /// Reports failure back to the editor sheet rather than through
    /// `lastError`.
    ///
    /// The root alert cannot appear over an open sheet, so a save that failed
    /// looked like nothing happening at all: the button went back to 保存, the
    /// sheet stayed open, and the explanation only surfaced once the user gave
    /// up and pressed 取消.
    func saveMapping(_ draft: MappingEditDraft, completion: @escaping (String?) -> Void) {
        guard !isSavingMapping else { return }
        isSavingMapping = true
        Task {
            do {
                var root = try await configStore.loadJSONObject()
                try apply(draft, to: &root)
                try await configStore.save(root)
                reloadMappingConfiguration()
                mappingDraft = nil
                completion(nil)
            } catch {
                completion(String(localized: "没保存上：\(error.localizedDescription)"))
            }
            isSavingMapping = false
        }
    }

    /// "恢复推荐" restores what this build ships as the default for that
    /// button, read from the bundled config itself.
    ///
    /// It used to be a second table written out in Swift, which drifted:
    /// it still held the left controller's pre-correction mappings long
    /// after config/user.json had been fixed, so restoring a left-hand
    /// button handed back a mapping that no config file contained.
    func recommendedDraft(side: ControllerSide, button: String, displayKey: String? = nil) -> MappingEditDraft {
        let shipped = Self.shippedDefaults()
        return draft(
            from: shipped,
            side: side,
            button: button,
            displayKey: displayKey
        )
    }

    private static func shippedDefaults() -> [String: Any] {
        guard let url = Bundle.main.url(forResource: "DefaultConfig", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return root
    }

    private func draft(from root: [String: Any], side: ControllerSide, button: String, displayKey: String?) -> MappingEditDraft {
        let mapping = buttonMapping(root, side: side, button: button)
        let action = mapping?["action"] as? String
        var single: [String: Any]? = mapping
        var double: [String: Any]?
        var long: [String: Any]?
        if action == "double_tap" { single = mapping?["single"] as? [String: Any]; double = mapping?["double"] as? [String: Any] }
        if action == "short_long" { single = mapping?["short"] as? [String: Any]; long = mapping?["long"] as? [String: Any] }
        if action == "multi_trigger" { single = mapping?["tap"] as? [String: Any]; double = mapping?["double"] as? [String: Any]; long = mapping?["hold"] as? [String: Any] }
        return MappingEditDraft(
            side: side,
            button: button,
            displayKey: displayKey ?? displayButton(button),
            single: .from(single),
            double: .from(double),
            long: .from(long)
        )
    }

    private func buttonMapping(_ root: [String: Any], side: ControllerSide, button: String) -> [String: Any]? {
        let profiles = root["profiles"] as? [String: Any]
        let profile = profiles?[side.profileName] as? [String: Any]
        let mappings = profile?["mappings"] as? [String: Any]
        let buttons = mappings?["buttons"] as? [String: Any]
        return buttons?[button] as? [String: Any]
    }

    private func apply(_ draft: MappingEditDraft, to root: inout [String: Any]) throws {
        guard var profiles = root["profiles"] as? [String: Any],
              var profile = profiles[draft.side.profileName] as? [String: Any],
              var mappings = profile["mappings"] as? [String: Any],
              var buttons = mappings["buttons"] as? [String: Any] else {
            throw ConfigStoreError.missingProfile(draft.side.profileName)
        }
        // The shape of what gets written is decided by how many gestures the
        // user actually filled in -- there is no separate "type" to pick.
        // One gesture means the button simply *is* that key (passthrough);
        // adding a second turns it into a split, which is also the moment
        // its first gesture starts firing on release instead of on press.
        let double = draft.double.slotMapping
        let long = draft.long.slotMapping
        let output: [String: Any]
        if double == nil && long == nil {
            output = draft.single.passthroughMapping ?? ["action": "disabled"]
        } else if long == nil {
            output = ["action": "double_tap",
                      "single": draft.single.slotMapping ?? ["action": "disabled"],
                      "double": double!]
        } else if double == nil {
            // No per-button "threshold": leaving it out means the button uses
            // the profile's long_press_threshold, so there is one number in the
            // product rather than a fresh copy stamped into every button the
            // editor touches.
            output = ["action": "short_long",
                      "short": draft.single.slotMapping ?? ["action": "disabled"],
                      "long": long!]
        } else {
            output = ["action": "multi_trigger",
                      "tap": draft.single.slotMapping ?? ["action": "disabled"],
                      "double": double!, "hold": long!]
        }
        buttons[draft.button] = output
        mappings["buttons"] = buttons
        profile["mappings"] = mappings
        profiles[draft.side.profileName] = profile
        root["profiles"] = profiles
    }

    private func displayButton(_ button: String) -> String {
        ["Plus": "+", "Minus": "−", "RStick": String(localized: "摇杆"), "LStick": String(localized: "摇杆"), "Capture": String(localized: "截图")][button] ?? button
    }

    private func openPrivacyPane(anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }

    private func refreshPermissionsSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshPermissions()
        }
    }

    private func refreshStatusSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
            self?.refreshStatus()
        }
    }

    private func runRuntimeScript(named name: String) {
        guard !isPerformingServiceAction else { return }
        let scriptURL = runtimeURL.appendingPathComponent("scripts/\(name)")
        guard FileManager.default.isExecutableFile(atPath: scriptURL.path) else {
            lastError = String(localized: "JoyHarness 少了一个组件，可能是没装全。重新安装一次。")
            return
        }

        isPerformingServiceAction = true
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = [scriptURL.path]
        task.currentDirectoryURL = runtimeURL
        let errorPipe = Pipe()
        task.standardError = errorPipe
        task.terminationHandler = { [weak self] process in
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let message = String(data: errorData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let self else { return }
            Task { @MainActor in
                self.isPerformingServiceAction = false
                if process.terminationStatus != 0 {
                    self.lastError = message?.isEmpty == false
                        ? message
                        : String(localized: "这一步没能完成，稍后再试。")
                }
                self.refreshStatusSoon()
            }
        }

        do {
            try task.run()
        } catch {
            isPerformingServiceAction = false
            lastError = String(localized: "这一步没能开始：\(error.localizedDescription)")
        }
    }

    private static func diagnosticDate() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}

private extension String {
    var expandingTildeInPath: String {
        NSString(string: self).expandingTildeInPath
    }
}
