import AppKit
import Darwin
import Security
import SwiftUI

@main
enum JoyHarnessMain {
    @MainActor
    static func main() {
        // Fast CLI flags for headless startup & version checks (no AppKit spin-up).
        if CommandLine.arguments.contains("--version") {
            let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.3.0-rc1"
            print("JoyHarness \(ver) (native-swift-iokit)")
            Darwin.exit(0)
        }
        // Never let a peer closing a Unix socket or pipe mid-write terminate
        // the app silently with signal 13 (SIGPIPE). Individual sockets also
        // set SO_NOSIGPIPE in InputGateway.
        Darwin.signal(SIGPIPE, SIG_IGN)
        let application = NSApplication.shared
        let delegate = JoyHarnessAppDelegate()
        application.delegate = delegate
        application.run()
        withExtendedLifetime(delegate) { }
    }
}

@MainActor
final class JoyHarnessAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static weak var current: JoyHarnessAppDelegate?
    private var statusBarController: StatusBarController?
    private var mainWindow: NSWindow?
    private var inputGateway: InputGateway?
    private var runtimeManager: RuntimeManager?
    private var nativeEngine: NativeRuntimeEngine?
    private var gatewayAuthToken: String?
    private var activityToken: NSObjectProtocol?
    // Created once and kept for the app's lifetime: Sparkle's scheduled check
    // only runs while its updater is alive.
    private let updateManager = UpdateManager()
    private let telemetryManager = TelemetryManager()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.current = self
        // JoyHarness is an LSUIElement real-time input gateway: disable macOS
        // App Nap so hours of background operation never throttle socket I/O
        // or CoreGraphics key emission past the runtime timeout.
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Real-time Joy-Con input gateway"
        )
        NSApp.setActivationPolicy(.accessory)
        configureApplicationMenu()
        configureMainWindow()
        AppState.shared.applyAppearance()
        statusBarController = StatusBarController(state: .shared)
        if Self.shouldUseInProcessNativeEngine() {
            configureNativeEngine()
        } else {
            configureInputGateway()
            configureRuntimeManager()
        }
        AppState.shared.refreshStatus()
        AppState.shared.refreshPermissions()
        telemetryManager.setStatusProvider {
            let state = AppState.shared
            let count = (state.leftController.connected ? 1 : 0)
                + (state.rightController.connected ? 1 : 0)
            return (connected: count > 0, count: count)
        }
        telemetryManager.start()
        DispatchQueue.main.async {
            Self.showMainWindow()
        }
        // The screenshot pass drives the app for about ten seconds: every page,
        // both controllers, both appearances, ending with the editor open. That
        // is fine when you asked for screenshots and hostile when you did not --
        // it flips pages under anyone using a Preview build, and it swallowed
        // the first synthetic click of every automated check that ran within
        // ten seconds of a launch. It is an errand now, not a habit:
        //
        //   JOYHARNESS_QA_CAPTURE=1 open -a "JoyHarness Preview.app"
        if AppState.shared.buildFlavor == "preview",
           ProcessInfo.processInfo.environment["JOYHARNESS_QA_CAPTURE"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.capturePreviewPagesForQA(index: 0)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Self.showMainWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        telemetryManager.stop()
        nativeEngine?.stop()
        runtimeManager?.stop()
        inputGateway?.stop()
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }

    static func showMainWindow() {
        current?.showMainWindow()
    }

    static func startRuntime() {
        if let engine = current?.nativeEngine {
            do {
                try engine.start()
                AppState.shared.reloadMappingConfiguration()
            } catch {
                AppState.shared.lastError = String(localized: "JoyHarness 没能启动：\(error.localizedDescription)")
            }
            return
        }
        current?.runtimeManager?.startIfNeeded()
    }

    static func restartRuntime() {
        if let engine = current?.nativeEngine {
            do {
                try engine.restart()
                AppState.shared.reloadMappingConfiguration()
            } catch {
                AppState.shared.lastError = String(localized: "JoyHarness 没能启动：\(error.localizedDescription)")
            }
            return
        }
        current?.runtimeManager?.restart()
    }

    static func releaseAllStuckKeys() {
        current?.nativeEngine?.releaseAllKeys()
        current?.inputGateway?.releaseAllHeldKeysAsync()
    }

    static func silenceVibration() {
        current?.nativeEngine?.silenceVibration()
    }

    private static func shouldUseInProcessNativeEngine() -> Bool {
        let env = ProcessInfo.processInfo.environment
        if env["JOYHARNESS_USE_PYTHON_RUNTIME"] == "1" { return false }
        if env["JOYHARNESS_ENABLE_NATIVE_ENGINE"] == "1" { return true }
        let mode = Bundle.main.object(forInfoDictionaryKey: "JoyHarnessRuntimeMode") as? String
        return AppState.shared.buildFlavor == "production" && mode == "native"
    }

    private func configureNativeEngine() {
        let state = AppState.shared
        let engine = NativeRuntimeEngine(runtimeURL: state.runtimeURL, ipcURL: state.ipcURL)
        nativeEngine = engine
        state.attachNativeEngine(engine)
        do {
            try engine.start()
            state.reloadMappingConfiguration()
        } catch {
            state.lastError = String(localized: "JoyHarness 没能启动：\(error.localizedDescription)")
        }
    }

    private func configureMainWindow() {
        let root = RootView()
            .environmentObject(AppState.shared)
            .environmentObject(updateManager)
            .environmentObject(telemetryManager)
            .frame(minWidth: 980, minHeight: 650)
        let hostingController = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "JoyHarness"
        window.setContentSize(NSSize(width: 1180, height: 780))
        window.minSize = NSSize(width: 980, height: 650)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.center()
        window.delegate = self
        mainWindow = window
    }

    private func configureApplicationMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: String(localized: "关于 JoyHarness"), action: #selector(openAbout), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "隐藏 JoyHarness"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "退出 JoyHarness"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        // ⌘C / ⌘V / ⌘W are not system shortcuts on macOS: each is the key
        // equivalent of a menu item in 编辑 or 窗口, dispatched down the
        // responder chain. An app that builds its own main menu and leaves
        // those menus out has no copy, no paste and no close -- which is why
        // ⌘V could not be pasted into the 按键 page's manual shortcut field,
        // of all places. Every item below leaves its target nil so the chain
        // resolves it against whatever is first responder.
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: String(localized: "编辑"))
        editMenu.addItem(withTitle: String(localized: "撤销"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: String(localized: "重做"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: String(localized: "剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: String(localized: "拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: String(localized: "粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: String(localized: "删除"), action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: String(localized: "全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: String(localized: "窗口"))
        windowMenu.addItem(withTitle: String(localized: "最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: String(localized: "缩放"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: String(localized: "关闭"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    private func configureInputGateway() {
        // Unlike RuntimeManager (which owns spawning a real background
        // daemon and stays production-only so Preview builds don't launch
        // a second one automatically), this only opens a local socket and
        // does nothing until something connects to it -- there's no reason
        // for Preview's manual "启动服务" path to talk to a different,
        // unmaintained keyboard-synthesis implementation than production.
        let token = AppState.shared.buildFlavor == "production" ? Self.generateGatewayToken() : nil
        gatewayAuthToken = token
        let gateway = InputGateway(
            socketURL: AppState.shared.ipcURL.appendingPathComponent("input.sock"),
            authToken: token
        )
        do {
            try gateway.start()
            inputGateway = gateway
        } catch {
            AppState.shared.lastError = String(localized: "JoyHarness 没能启动发送按键的部分：\(error.localizedDescription)")
        }
    }

    private func configureRuntimeManager() {
        let manager = RuntimeManager(
            state: .shared,
            gatewayToken: gatewayAuthToken,
            onUnexpectedExit: { [weak self] in
                self?.inputGateway?.releaseAllHeldKeysAsync()
            }
        )
        runtimeManager = manager
        manager.startIfNeeded()
    }

    private static func generateGatewayToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.lowercased() + UUID().uuidString.lowercased()
    }

    @objc private func openAbout() {
        AppState.shared.selectedPage = .about
        showMainWindow()
    }

    private func showMainWindow() {
        // Two beats, not one. Becoming a regular app is what installs the menu
        // bar, and activating in the same runloop turn raced it: the window
        // looked focused while the menu bar still belonged to the app you came
        // from, so ⌘Q could quit that one instead. Policy first, activation on
        // the next turn -- and only when the policy actually changed, so
        // reopening an already-regular app stays immediate.
        let wasAccessory = NSApp.activationPolicy() != .regular
        NSApp.setActivationPolicy(.regular)

        if wasAccessory {
            DispatchQueue.main.async { [weak self] in self?.bringMainWindowForward() }
        } else {
            bringMainWindowForward()
        }
    }

    private func bringMainWindowForward() {
        NSApp.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)
        mainWindow?.orderFrontRegardless()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        return false
    }

    private func capturePreviewPagesForQA(index: Int) {
        let pages = SidebarPage.allCases
        guard index < pages.count else {
            captureDarkSupportPages(index: 0)
            return
        }
        let page = pages[index]
        AppState.shared.selectedPage = page
        if page == .mapping { AppState.shared.mappingSide = .right }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.capturePreviewWindowForQA(name: page.rawValue)
            if page == .mapping {
                AppState.shared.mappingSide = .left
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                    self?.capturePreviewWindowForQA(name: "mapping-left")
                    AppState.shared.mappingSide = .right
                    self?.mainWindow?.appearance = NSAppearance(named: .darkAqua)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                        self?.capturePreviewWindowForQA(name: "mapping-dark")
                        AppState.shared.mappingSide = .left
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                            self?.capturePreviewWindowForQA(name: "mapping-left-dark")
                            AppState.shared.mappingSide = .right
                            self?.mainWindow?.appearance = nil
                            self?.capturePreviewPagesForQA(index: index + 1)
                        }
                    }
                }
            } else {
                self?.capturePreviewPagesForQA(index: index + 1)
            }
        }
    }

    private func captureDarkSupportPages(index: Int) {
        let pages: [SidebarPage] = [.connection, .mapping, .about]
        guard index < pages.count else {
            mainWindow?.appearance = nil
            AppState.shared.selectedPage = .mapping
            AppState.shared.mappingSide = .right
            AppState.shared.beginEditing(side: .right, button: "ZR")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.capturePreviewWindowForQA(name: "mapping-editor", window: NSApp.keyWindow)
                AppState.shared.mappingDraft = nil
                AppState.shared.selectedPage = .connection
            }
            return
        }
        mainWindow?.appearance = NSAppearance(named: .darkAqua)
        let page = pages[index]
        AppState.shared.selectedPage = page
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.capturePreviewWindowForQA(name: "\(page.rawValue)-dark")
            self?.captureDarkSupportPages(index: index + 1)
        }
    }

    private func capturePreviewWindowForQA(name: String, window: NSWindow? = nil) {
        guard let view = (window ?? mainWindow)?.contentView else { return }
        let bounds = view.bounds
        guard
            bounds.width > 0,
            bounds.height > 0,
            let representation = view.bitmapImageRepForCachingDisplay(in: bounds)
        else { return }
        view.cacheDisplay(in: bounds, to: representation)
        guard let data = representation.representation(using: .png, properties: [:]) else { return }
        let outputURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("joyharness-preview-\(name).png")
        try? data.write(to: outputURL, options: .atomic)
    }
}
