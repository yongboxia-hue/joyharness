import AppKit
import SwiftUI

/// Single place to configure the feedback email recipient before release.
enum FeedbackContact {
    // TODO: Replace with your real feedback email address before running stage-release.sh.
    static let email = "feedback@example.com"
}

/// Which app this is, and what to do when it is not behaving.
///
/// It used to carry the preferences as well, which made it nine hundred points
/// tall in a seven-hundred-and-eighty point window and mixed three unrelated
/// jobs on one page. The choices moved to 设置; what is left is identity and
/// the things you reach for when something is wrong.
struct AboutView: View {
    @EnvironmentObject private var state: AppState
    @State private var isShowingFeedback = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageTitle(String(localized: "关于"), subtitle: String(localized: "版本信息，以及出问题时的排查入口。"))

                JoyCard {
                    HStack(spacing: 20) {
                        if let icon = state.appIcon {
                            Image(nsImage: icon)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 94, height: 94)
                        }
                        VStack(alignment: .leading, spacing: 7) {
                            Text("JoyHarness")
                                .font(.system(size: 25, weight: .bold, design: .rounded))
                            Text(String(localized: "把 Joy-Con 变成快捷键控制器"))
                                .font(.system(size: 15, weight: .semibold))
                            Text(versionLabel)
                                .font(.system(size: 12))
                                .foregroundStyle(JoyTheme.detail)
                        }
                    }
                }

                JoySectionHeader(String(localized: "出问题时"))

                JoyCard {
                    VStack(spacing: 0) {
                        // Names the action, never the process behind it. The
                        // Python runtime is an implementation detail, and putting
                        // it on screen only asks the user to hold a concept they
                        // cannot act on; what they need is one button to press
                        // when the buttons stop responding.
                        InfoRow(
                            symbol: "arrow.clockwise",
                            title: String(localized: "重启服务"),
                            detail: state.serviceRunning
                                ? String(localized: "手柄按了没反应时，重启一次通常就好了。")
                                : String(localized: "现在没在运行，按手柄不会有反应。"),
                            tint: state.serviceRunning ? .secondary : .red,
                            trailing: AnyView(
                                Button {
                                    state.restartService()
                                } label: {
                                    SteadyTitle(state.isPerformingServiceAction ? String(localized: "处理中…") : String(localized: "重启"),
                                                of: [String(localized: "重启"), String(localized: "处理中…")])
                                }
                                .buttonStyle(SecondaryButtonStyle())
                                .disabled(state.isPerformingServiceAction)
                            )
                        )
                        Divider().padding(.leading, 47).padding(.vertical, 12)
                        InfoRow(
                            symbol: "sparkles.rectangle.stack",
                            title: String(localized: "首次使用引导"),
                            detail: String(localized: "从头走一遍：授权、连手柄、试按键。"),
                            trailing: AnyView(
                                Button(String(localized: "重新查看")) { state.showOnboarding() }
                                    .buttonStyle(SecondaryButtonStyle())
                            )
                        )
                        Divider().padding(.leading, 47).padding(.vertical, 12)
                        InfoRow(
                            symbol: "stethoscope",
                            title: String(localized: "运行诊断"),
                            detail: String(localized: "在本机生成一份排查用的文件，不会上传到任何地方。"),
                            trailing: AnyView(
                                Button { state.exportDiagnostics() } label: {
                                    SteadyTitle(state.isExportingDiagnostics ? String(localized: "正在导出…") : String(localized: "导出诊断包"),
                                                of: [String(localized: "导出诊断包"), String(localized: "正在导出…")])
                                }
                                .buttonStyle(SecondaryButtonStyle())
                                .disabled(state.isExportingDiagnostics)
                                .accessibilityIdentifier("export-diagnostics")
                            )
                        )
                        Divider().padding(.leading, 47).padding(.vertical, 12)
                        InfoRow(
                            symbol: "envelope",
                            title: String(localized: "发送反馈"),
                            detail: String(localized: "遇到问题或有功能建议，可以通过邮件发给我。"),
                            trailing: AnyView(
                                Button(String(localized: "邮件反馈")) { isShowingFeedback = true }
                                    .buttonStyle(SecondaryButtonStyle())
                                    .accessibilityIdentifier("send-feedback-button")
                            )
                        )
                    }
                    .animation(JoyMotion.stateChange, value: state.serviceRunning)
                    .animation(JoyMotion.stateChange, value: state.isExportingDiagnostics)
                }

                // The Python runtime started as VaderCheng's JoyHarness, and its
                // MIT license asks for the notice to travel with every copy. The
                // full text ships in Resources/LICENSE; this line is where a
                // person would look for it.
                HStack(spacing: 0) {
                    Text(String(localized: "基于开源项目 ")).foregroundStyle(JoyTheme.detail)
                    Link("VaderCheng/JoyHarness", destination: URL(string: "https://github.com/VaderCheng/JoyHarness")!)
                    Text(String(localized: "，MIT 许可。")).foregroundStyle(JoyTheme.detail)
                }
                .font(.system(size: 12))
                .padding(.horizontal, 4)

                if state.buildFlavor == "preview" {
                    Text(String(localized: "这是 Preview 版。它的设置只属于自己，不会动到你正式装的那个 JoyHarness。"))
                        .font(.system(size: 12))
                        .foregroundStyle(JoyTheme.detail)
                        .padding(.horizontal, 4)
                }
            }
            .padding(30)
            .frame(maxWidth: 980, alignment: .leading)
        }
        .sheet(isPresented: $isShowingFeedback) {
            FeedbackSheet(version: rawVersion)
        }
    }

    private var rawVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    private var versionLabel: String {
        state.buildFlavor == "preview" ? String(localized: "版本 \(rawVersion) Preview") : String(localized: "版本 \(rawVersion)")
    }
}

private struct FeedbackSheet: View {
    let version: String
    @Environment(\.dismiss) private var dismiss
    @State private var copiedEmail = false
    @State private var copiedInfo = false
    @State private var mailNotice: String?

    private var environmentSummary: String {
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return "JoyHarness \(version) / macOS \(os) / \(arch)"
    }

    private var emailSubject: String {
        "[JoyHarness v\(version)] " + String(localized: "使用反馈")
    }

    private var emailBody: String {
        String(localized: "请在这里写下你遇到的问题或建议：") + "\n\n\n---\n" + environmentSummary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "邮件反馈"))
                    .font(.system(size: 17, weight: .semibold))
                Text(String(localized: "点击下方按钮可直接用系统邮件撰写；如果平时用网页邮箱，也可以一键复制邮箱地址。"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "收件邮箱"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(JoyTheme.detail)
                        Text(FeedbackContact.email)
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button(copiedEmail ? String(localized: "已复制") : String(localized: "复制邮箱")) {
                        copyToPasteboard(FeedbackContact.email)
                        copiedEmail = true
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .accessibilityIdentifier("feedback-copy-email")
                }

                Divider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "环境信息"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(JoyTheme.detail)
                        Text(environmentSummary)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button(copiedInfo ? String(localized: "已复制") : String(localized: "复制信息")) {
                        copyToPasteboard(environmentSummary)
                        copiedInfo = true
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .accessibilityIdentifier("feedback-copy-info")
                }
            }
            .padding(14)
            .background(JoyTheme.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(JoyTheme.cardBorder, lineWidth: 1)
            }

            Text(String(localized: "如果是排查异常，可以先在「关于」页点「导出诊断包」，再作为附件一起发来。"))
                .font(.system(size: 11))
                .foregroundStyle(JoyTheme.detail)
                .fixedSize(horizontal: false, vertical: true)

            if let mailNotice {
                Text(mailNotice)
                    .font(.system(size: 11))
                    .foregroundStyle(JoyTheme.orange)
            }

            Divider()

            HStack {
                Spacer()
                Button(String(localized: "关闭")) { dismiss() }
                    .buttonStyle(SecondaryButtonStyle())
                    .accessibilityIdentifier("feedback-close")
                Button(String(localized: "打开邮件应用")) { openEmailComposer() }
                    .buttonStyle(PrimaryButtonStyle())
                    .accessibilityIdentifier("feedback-open-mail")
            }
        }
        .padding(22)
        .frame(width: 460)
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func openEmailComposer() {
        mailNotice = nil
        if let service = NSSharingService(named: .composeEmail), service.canPerform(withItems: [emailBody]) {
            service.recipients = [FeedbackContact.email]
            service.subject = emailSubject
            service.perform(withItems: [emailBody])
            return
        }
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = FeedbackContact.email
        components.queryItems = [
            URLQueryItem(name: "subject", value: emailSubject),
            URLQueryItem(name: "body", value: emailBody)
        ]
        if let url = components.url, NSWorkspace.shared.open(url) {
            return
        }
        mailNotice = String(localized: "没有找到可用的系统邮件应用，请点上方「复制邮箱」用你常用的邮箱发送。")
    }
}
