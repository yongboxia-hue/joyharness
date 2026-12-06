import AppKit
import SwiftUI

/// Single place to configure the feedback email recipient.
enum FeedbackContact {
    static let email = "yongboxia@icloud.com"
}

/// Which app this is, and what to do when it is not behaving.
///
/// It used to carry the preferences as well, which made it nine hundred points
/// tall in a seven-hundred-and-eighty point window and mixed three unrelated
/// jobs on one page. The choices moved to 设置; what is left is identity and
/// the things you reach for when something is wrong.
struct AboutView: View {
    @EnvironmentObject private var state: AppState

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
                                Button(String(localized: "邮件反馈")) { openFeedbackEmail() }
                                    .buttonStyle(SecondaryButtonStyle())
                                    .accessibilityIdentifier("send-feedback-button")
                            )
                        )
                    }
                    .animation(JoyMotion.stateChange, value: state.serviceRunning)
                    .animation(JoyMotion.stateChange, value: state.isExportingDiagnostics)
                }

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
    }

    private var rawVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    private var versionLabel: String {
        state.buildFlavor == "preview" ? String(localized: "版本 \(rawVersion) Preview") : String(localized: "版本 \(rawVersion)")
    }

    private var feedbackBody: String {
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return "\n\n\n\n---\nJoyHarness: \(rawVersion)\nmacOS: \(os)\nArch: \(arch)\n"
    }

    private func openFeedbackEmail() {
        let subject = "[JoyHarness v\(rawVersion)] " + String(localized: "使用反馈")
        let body = feedbackBody
        if let service = NSSharingService(named: .composeEmail), service.canPerform(withItems: [body]) {
            service.recipients = [FeedbackContact.email]
            service.subject = subject
            service.perform(withItems: [body])
            return
        }
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = FeedbackContact.email
        components.queryItems = [
            URLQueryItem(name: "subject", value: subject),
            URLQueryItem(name: "body", value: body)
        ]
        if let url = components.url, NSWorkspace.shared.open(url) {
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(FeedbackContact.email, forType: .string)
        state.lastError = String(localized: "没有找到默认邮件应用，已把反馈邮箱 \(FeedbackContact.email) 复制到剪贴板。")
    }
}
