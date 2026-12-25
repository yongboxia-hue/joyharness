import AppKit
import SwiftUI

/// Everything that is a choice, on one screen.
///
/// These rows used to sit under 关于, which made that page nine hundred points
/// tall and mixed three unrelated jobs: which app this is, what you have
/// chosen, and what to do when something is wrong. Preferences are the largest
/// of the three and the only one you come back to, so they get the page.
///
/// 辅助功能授权 is here rather than with the troubleshooting rows because it is
/// a switch the user throws once, and because every place that sends someone
/// to grant it now sends them here.
struct SettingsView: View {
    @EnvironmentObject private var state: AppState
    @EnvironmentObject private var updater: UpdateManager
    @EnvironmentObject private var telemetry: TelemetryManager

    @ViewBuilder
    private var accessibilityAction: some View {
        if state.accessibilityGranted {
            StatusPill(text: String(localized: "已授权"), color: JoyTheme.green)
        } else {
            Button(String(localized: "前往授权")) { state.requestAccessibility() }
                .buttonStyle(SecondaryButtonStyle())
        }
    }

    private var languagePending: Bool { state.language != state.launchLanguage }
    private static let sleepDurationOptions: [Double] = [0, 5, 10, 20, 30, 60]

    private var selectedSleepOption: Double {
        let current = state.idleSleepMinutes
        if Self.sleepDurationOptions.contains(current) { return current }
        return current > 0 ? 10 : 0
    }

    private func sleepOptionTitle(_ minutes: Double) -> String {
        if minutes <= 0 { return String(localized: "关闭") }
        return String(localized: "\(Int(minutes)) 分钟")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageTitle(String(localized: "设置"), subtitle: String(localized: "授权、启动方式、外观，以及手柄和更新的行为。"))

                JoySectionHeader(String(localized: "权限"))

                JoyCard {
                    InfoRow(
                        symbol: "keyboard.badge.ellipsis",
                        title: String(localized: "辅助功能授权"),
                        // Not "已授权。" -- the pill beside it already
                        // says that word. A row says one thing once.
                        detail: state.accessibilityGranted
                            ? String(localized: "JoyHarness 可以替你按键盘了。")
                            : String(localized: "授权之后，JoyHarness 才能替你按键盘。"),
                        tint: state.accessibilityGranted ? JoyTheme.green : JoyTheme.orange,
                        trailing: AnyView(accessibilityAction)
                    )
                    .animation(JoyMotion.stateChange, value: state.accessibilityGranted)
                }

                JoySectionHeader(String(localized: "偏好"))

                JoyCard {
                    VStack(spacing: 0) {
                        InfoRow(
                            symbol: "arrow.up.right.square",
                            title: String(localized: "登录时启动 JoyHarness"),
                            detail: state.launchAtLoginDetail,
                            trailing: AnyView(
                                // One control, and nothing beside it saying
                                // what the control already says. While macOS
                                // is waiting for the user to approve the login
                                // item, the switch cannot do anything, so the
                                // escape hatch takes its place rather than
                                // sitting next to a dead switch.
                                HStack(spacing: 10) {
                                    if state.launchAtLoginRequiresApproval {
                                        Button(String(localized: "前往确认")) { state.openLoginItemsSettings() }
                                            .buttonStyle(SecondaryButtonStyle())
                                    } else {
                                        Toggle(String(localized: "登录时启动"), isOn: Binding(
                                            get: { state.launchAtLogin },
                                            set: { state.setLaunchAtLogin($0) }
                                        ))
                                        .toggleStyle(.switch)
                                        .labelsHidden()
                                        .disabled(state.isUpdatingLaunchAtLogin)
                                        .accessibilityIdentifier("launch-at-login-toggle")
                                    }
                                }
                            )
                        )
                        Divider().padding(.leading, 47).padding(.vertical, 12)
                        InfoRow(
                            symbol: "circle.lefthalf.filled",
                            title: String(localized: "外观"),
                            detail: String(localized: "修改后立即生效。"),
                            trailing: AnyView(
                                Picker(String(localized: "外观"), selection: Binding(
                                    get: { state.appearance },
                                    set: { state.setAppearance($0) }
                                )) {
                                    ForEach(AppAppearance.allCases) { appearance in
                                        Text(appearance.title).tag(appearance)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(width: 238)
                                .accessibilityIdentifier("appearance-picker")
                            )
                        )
                        Divider().padding(.leading, 47).padding(.vertical, 12)
                        InfoRow(
                            symbol: "globe",
                            title: String(localized: "语言"),
                            detail: languagePending
                                ? String(localized: "重新打开 JoyHarness 后生效。")
                                : String(localized: "默认跟随系统语言。"),
                            trailing: AnyView(
                                HStack(spacing: 10) {
                                    if languagePending {
                                        Button(String(localized: "重新打开")) { state.relaunch() }
                                            .buttonStyle(SecondaryButtonStyle())
                                            .accessibilityIdentifier("language-relaunch")
                                    }
                                    Picker(String(localized: "语言"), selection: Binding(
                                        get: { state.language },
                                        set: { state.setLanguage($0) }
                                    )) {
                                        ForEach(AppLanguage.allCases) { language in
                                            Text(language.title).tag(language)
                                        }
                                    }
                                    .pickerStyle(.segmented)
                                    .labelsHidden()
                                    .frame(width: 238)
                                    .accessibilityIdentifier("language-picker")
                                }
                            )
                        )
                        Divider().padding(.leading, 47).padding(.vertical, 12)
                        InfoRow(
                            symbol: "moon.zzz",
                            title: String(localized: "手柄闲着的时候自动休眠"),
                            detail: state.idleSleepEnabled
                                ? String(localized: "放着不用 \(Self.safeSleepMinutes(state.idleSleepMinutes)) 分钟就自己睡，按一下手柄就醒。")
                                : String(localized: "手柄一直连着会耗电。开启后放着不用它会自己睡，按一下就醒。"),
                            tint: .secondary,
                            trailing: AnyView(
                                Picker(String(localized: "休眠时长"), selection: Binding(
                                    get: { selectedSleepOption },
                                    set: { state.setIdleSleepMinutes($0) }
                                )) {
                                    ForEach(Self.sleepDurationOptions, id: \.self) { minutes in
                                        Text(sleepOptionTitle(minutes)).tag(minutes)
                                    }
                                }
                                .pickerStyle(.menu)
                                .labelsHidden()
                                .frame(width: 112)
                                .disabled(state.isSavingIdleSleep)
                                .accessibilityIdentifier("idle-sleep-picker")
                            )
                        )
                        if state.idleSleepEnabled {
                            Divider().padding(.leading, 47).padding(.vertical, 12)
                            InfoRow(
                                symbol: "gyroscope",
                                title: String(localized: "握在手里时不休眠"),
                                detail: String(localized: "快休眠前连续检测几次体感，握在手里就继续保持唤醒，放桌上静止才睡。"),
                                tint: .secondary,
                                trailing: AnyView(
                                    Toggle("", isOn: Binding(
                                        get: { state.idleSleepImuEnabled },
                                        set: { state.setIdleSleepImuEnabled($0) }
                                    ))
                                    .toggleStyle(.switch)
                                    .labelsHidden()
                                    .disabled(state.isSavingIdleSleep)
                                    .accessibilityIdentifier("idle-sleep-imu-toggle")
                                )
                            )
                            Divider().padding(.leading, 47).padding(.vertical, 12)
                            InfoRow(
                                symbol: "waveform",
                                title: String(localized: "休眠前震动提醒"),
                                detail: state.idleSleepImuEnabled
                                    ? String(localized: "快休眠前先轻震提醒，4–5 秒内握在手里微动一下或按任意键就能取消休眠。")
                                    : String(localized: "进入休眠前长震一下，和长按时的短震区分开。"),
                                tint: .secondary,
                                trailing: AnyView(
                                    Toggle("", isOn: Binding(
                                        get: { state.idleSleepBuzzEnabled },
                                        set: { state.setIdleSleepBuzzEnabled($0) }
                                    ))
                                    .toggleStyle(.switch)
                                    .labelsHidden()
                                    .disabled(state.isSavingIdleSleep)
                                    .accessibilityIdentifier("idle-sleep-buzz-toggle")
                                )
                            )
                        }
                        Divider().padding(.leading, 47).padding(.vertical, 12)
                        InfoRow(
                            symbol: "arrow.down.circle",
                            title: String(localized: "自动检查更新"),
                            detail: updater.automaticallyChecks
                                ? String(localized: "每天检查一次。发现新版本会先问你，不会自己装。")
                                : String(localized: "关闭后不会再检查，需要你自己留意新版本。"),
                            tint: .secondary,
                            trailing: AnyView(
                                HStack(spacing: 10) {
                                    Button(String(localized: "检查")) { updater.checkForUpdates() }
                                        .buttonStyle(SecondaryButtonStyle())
                                        .accessibilityIdentifier("check-updates-now")
                                    Toggle("", isOn: $updater.automaticallyChecks)
                                        .toggleStyle(.switch)
                                        .labelsHidden()
                                        .accessibilityIdentifier("auto-update-toggle")
                                }
                            )
                        )
                        Divider().padding(.leading, 47).padding(.vertical, 12)
                        InfoRow(
                            symbol: "chart.bar",
                            title: String(localized: "发送匿名使用统计"),
                            detail: String(localized: "每天最多一次：随机安装 ID、版本、系统、芯片架构、语言及是否连上手柄。不含按键、语音、文字或个人信息。"),
                            tint: .secondary,
                            trailing: AnyView(
                                Toggle("", isOn: $telemetry.enabled)
                                    .toggleStyle(.switch)
                                    .labelsHidden()
                                    .accessibilityIdentifier("telemetry-toggle")
                            )
                        )
                    }
                    .animation(JoyMotion.stateChange, value: state.launchAtLogin)
                    .animation(JoyMotion.stateChange, value: state.launchAtLoginRequiresApproval)
                    .animation(JoyMotion.stateChange, value: state.appearance)
                    .animation(JoyMotion.stateChange, value: state.language)
                }

                JoySectionHeader(String(localized: "高级"))

                JoyCard {
                    InfoRow(
                        symbol: "terminal",
                        title: String(localized: "自定义脚本"),
                        detail: String(localized: "编写 AppleScript、Shell 或本机脚本，保存后可在「按键」页绑定到任意按键。"),
                        trailing: AnyView(
                            Button(String(localized: "管理脚本")) { state.isShowingScriptManager = true }
                                .buttonStyle(SecondaryButtonStyle())
                                .accessibilityIdentifier("manage-scripts-button")
                        )
                    )
                }
            }
            .padding(30)
            .frame(maxWidth: 980, alignment: .leading)
        }
        .sheet(isPresented: $state.isShowingScriptManager) {
            ScriptManagerSheet()
                .environmentObject(state)
        }
    }

    private static func safeSleepMinutes(_ raw: Double) -> Int {
        guard raw.isFinite, raw > 0 else { return 0 }
        return Int(min(1440.0, raw).rounded())
    }
}
