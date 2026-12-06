import AppKit
import SwiftUI

/// Full library manager for reusable custom scripts, opened from the 按键 page.
struct ScriptManagerSheet: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var selectedID: String?
    @State private var draft = CustomScriptDefinition(name: "", kind: .applescript, content: "")
    @State private var isNewDraft = false
    @State private var saveError: String?
    @State private var isTesting = false
    @State private var testResult: ScriptRunResult?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "自定义脚本"))
                        .font(.system(size: 17, weight: .semibold))
                    Text(String(localized: "保存后可在任意按键的单击、长按或双击里绑定。脚本仅在本机运行。"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    Button(String(localized: "空白脚本")) { startBlankDraft() }
                    Divider()
                    ForEach(CustomScriptTemplate.builtIn) { template in
                        Button(template.title) { startFromTemplate(template) }
                    }
                } label: {
                    Label(String(localized: "新建"), systemImage: "plus")
                        .font(.system(size: 12, weight: .semibold))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityIdentifier("script-manager-new")

                Button(String(localized: "关闭")) { dismiss() }
                    .buttonStyle(SecondaryButtonStyle())
                    .accessibilityIdentifier("script-manager-close")
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)

            Divider()

            HStack(spacing: 0) {
                scriptListPane
                    .frame(width: 215)
                Divider()
                scriptDetailPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 760, height: 520)
        .onAppear {
            if let first = state.customScripts.first {
                select(first)
            } else {
                startFromTemplate(CustomScriptTemplate.builtIn[0])
            }
        }
    }

    private var scriptListPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            if state.customScripts.isEmpty && !isNewDraft {
                VStack(alignment: .leading, spacing: 6) {
                    Text(String(localized: "还没有自定义脚本"))
                        .font(.system(size: 12, weight: .semibold))
                    Text(String(localized: "点右上角「新建」，或从模板开始。"))
                        .font(.system(size: 11))
                        .foregroundStyle(JoyTheme.detail)
                }
                .padding(14)
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if isNewDraft {
                            scriptListRow(
                                title: draft.name.isEmpty ? String(localized: "未命名脚本") : draft.name,
                                subtitle: draft.kind.title,
                                selected: true
                            ) {}
                        }
                        ForEach(state.customScripts) { item in
                            scriptListRow(
                                title: item.name,
                                subtitle: item.kind.title,
                                selected: !isNewDraft && selectedID == item.id
                            ) {
                                select(item)
                            }
                        }
                    }
                    .padding(10)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func scriptListRow(title: String, subtitle: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? .white : .primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(selected ? Color.white.opacity(0.82) : JoyTheme.detail)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? JoyTheme.blue : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var scriptDetailPane: some View {
        ScriptEditorForm(
            draft: $draft,
            isSaving: state.isSavingScript,
            isTesting: isTesting,
            testResult: testResult,
            saveError: saveError,
            canDelete: !isNewDraft && selectedID != nil,
            onTestRun: { runTest() },
            onDelete: { deleteCurrent() },
            onSave: { saveCurrent() }
        )
    }

    private func select(_ script: CustomScriptDefinition) {
        selectedID = script.id
        draft = script
        isNewDraft = false
        saveError = nil
        testResult = nil
    }

    private func startBlankDraft() {
        selectedID = nil
        draft = CustomScriptDefinition(name: "", kind: .shell, content: "")
        isNewDraft = true
        saveError = nil
        testResult = nil
    }

    private func startFromTemplate(_ template: CustomScriptTemplate) {
        selectedID = nil
        draft = CustomScriptDefinition(
            name: template.name,
            kind: template.kind,
            content: template.content,
            timeoutSeconds: template.timeoutSeconds
        )
        isNewDraft = true
        saveError = nil
        testResult = nil
    }

    private func runTest() {
        guard !isTesting else { return }
        isTesting = true
        testResult = nil
        saveError = nil
        state.testRunScript(draft) { result in
            isTesting = false
            testResult = result
        }
    }

    private func saveCurrent() {
        saveError = nil
        let targetID = draft.id
        state.saveScript(draft) { failure in
            saveError = failure
            if failure == nil {
                isNewDraft = false
                selectedID = targetID
                if let saved = state.script(for: targetID) {
                    draft = saved
                }
            }
        }
    }

    private func deleteCurrent() {
        guard let id = selectedID else { return }
        saveError = nil
        state.deleteScript(id: id) { failure in
            saveError = failure
            if failure == nil {
                testResult = nil
                if let next = state.customScripts.first {
                    select(next)
                } else {
                    startBlankDraft()
                }
            }
        }
    }
}

/// Compact modal for creating or editing a single script directly from MappingEditorSheet.
struct ScriptInlineEditorSheet: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var draft: CustomScriptDefinition
    @State private var saveError: String?
    @State private var isTesting = false
    @State private var testResult: ScriptRunResult?
    let onSaved: (CustomScriptDefinition) -> Void

    init(initial: CustomScriptDefinition? = nil, onSaved: @escaping (CustomScriptDefinition) -> Void) {
        _draft = State(initialValue: initial ?? CustomScriptDefinition(name: "", kind: .applescript, content: ""))
        self.onSaved = onSaved
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "编辑自定义脚本"))
                        .font(.system(size: 16, weight: .semibold))
                    Text(String(localized: "保存后会自动绑定到当前按键，也可以点试运行先测一下。"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    ForEach(CustomScriptTemplate.builtIn) { template in
                        Button(template.title) {
                            draft.name = template.name
                            draft.kind = template.kind
                            draft.content = template.content
                            draft.timeoutSeconds = template.timeoutSeconds
                            testResult = nil
                            saveError = nil
                        }
                    }
                } label: {
                    Text(String(localized: "套用模板"))
                        .font(.system(size: 12, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Button(String(localized: "取消")) { dismiss() }
                    .buttonStyle(SecondaryButtonStyle())
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScriptEditorForm(
                draft: $draft,
                isSaving: state.isSavingScript,
                isTesting: isTesting,
                testResult: testResult,
                saveError: saveError,
                canDelete: false,
                onTestRun: {
                    guard !isTesting else { return }
                    isTesting = true
                    testResult = nil
                    state.testRunScript(draft) { result in
                        isTesting = false
                        testResult = result
                    }
                },
                onDelete: {},
                onSave: {
                    saveError = nil
                    let savedCopy = draft
                    state.saveScript(savedCopy) { failure in
                        saveError = failure
                        if failure == nil {
                            onSaved(state.script(for: savedCopy.id) ?? savedCopy)
                            dismiss()
                        }
                    }
                }
            )
        }
        .frame(width: 560, height: 470)
    }
}

private struct ScriptEditorForm: View {
    @Binding var draft: CustomScriptDefinition
    let isSaving: Bool
    let isTesting: Bool
    let testResult: ScriptRunResult?
    let saveError: String?
    let canDelete: Bool
    let onTestRun: () -> Void
    let onDelete: () -> Void
    let onSave: () -> Void

    private static let timeoutOptions: [Double] = [3, 5, 10, 20, 30]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(String(localized: "名称"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(JoyTheme.detail)
                    TextField(String(localized: "如：选元素（显示在按键卡片上）"), text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("script-name-field")
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(String(localized: "类型"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(JoyTheme.detail)
                    Picker(String(localized: "类型"), selection: $draft.kind) {
                        ForEach(CustomScriptKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 130)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(String(localized: "超时"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(JoyTheme.detail)
                    Picker(String(localized: "超时"), selection: Binding(
                        get: {
                            Self.timeoutOptions.contains(draft.timeoutSeconds) ? draft.timeoutSeconds : 5
                        },
                        set: { draft.timeoutSeconds = $0 }
                    )) {
                        ForEach(Self.timeoutOptions, id: \.self) { seconds in
                            Text(String(localized: "\(Int(seconds)) 秒")).tag(seconds)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 78)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(draft.kind == .file ? String(localized: "脚本文件路径") : String(localized: "脚本内容"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(JoyTheme.detail)
                    Spacer()
                    if draft.kind == .file {
                        Button(String(localized: "选择文件…")) { pickScriptFile() }
                            .buttonStyle(JoyLinkButtonStyle())
                    }
                }

                if draft.kind == .file {
                    TextField(draft.kind.placeholder, text: $draft.content)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .accessibilityIdentifier("script-content-field")
                    Text(String(localized: "支持 .sh、.scpt、.applescript 或任意可执行文件，支持 ~ 路径。"))
                        .font(.system(size: 11))
                        .foregroundStyle(JoyTheme.detail)
                    Spacer(minLength: 0)
                } else {
                    TextEditor(text: $draft.content)
                        .font(.system(size: 12, design: .monospaced))
                        .padding(6)
                        .background(JoyTheme.cardSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(JoyTheme.cardBorder, lineWidth: 1)
                        }
                        .accessibilityIdentifier("script-content-editor")
                }
            }
            .frame(maxHeight: .infinity)

            if let testResult {
                HStack(spacing: 8) {
                    Image(systemName: testResult.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(testResult.ok ? JoyTheme.green : JoyTheme.orange)
                    Text(testResult.summary)
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(3)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background((testResult.ok ? JoyTheme.green : JoyTheme.orange).opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if let saveError {
                Label(saveError, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(JoyTheme.orange)
            }

            Divider()

            HStack {
                if canDelete {
                    Button(String(localized: "删除")) { onDelete() }
                        .buttonStyle(SecondaryButtonStyle())
                        .disabled(isSaving)
                        .accessibilityIdentifier("script-delete-button")
                }
                Button {
                    onTestRun()
                } label: {
                    SteadyTitle(
                        isTesting ? String(localized: "运行中…") : String(localized: "试运行"),
                        of: [String(localized: "试运行"), String(localized: "运行中…")]
                    )
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(isTesting || draft.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("script-test-button")

                Spacer()

                Button {
                    onSave()
                } label: {
                    SteadyTitle(
                        isSaving ? String(localized: "保存中…") : String(localized: "保存脚本"),
                        of: [String(localized: "保存脚本"), String(localized: "保存中…")]
                    )
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(isSaving)
                .accessibilityIdentifier("script-save-button")
            }
        }
        .padding(18)
    }

    private func pickScriptFile() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "选择脚本文件")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let path = url.path
            draft.content = path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
            if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                draft.name = url.deletingPathExtension().lastPathComponent
            }
        }
    }
}
