import ServiceManagement
import SwiftUI
import VoiceCore

struct SettingsView: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.section) {
                ForEach(SettingsSection.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.top, 12)
            .padding(.bottom, 4)

            Group {
                switch model.section {
                case .general: GeneralSection(model: model)
                case .polish: PolishSection(model: model)
                case .glossary: GlossarySection(model: model)
                case .commands: CommandsSection(model: model)
                case .history: HistorySection(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 560, minHeight: 480)
    }
}

struct Note: View {
    let text: String
    var warning = false
    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(warning ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct GeneralSection: View {
    let model: SettingsModel

    var body: some View {
        Form {
            Section("단축키") {
                LabeledContent("받아쓰기 시작/종료") {
                    Button(model.isRecording ? "새 단축키를 누르세요…" : model.hotkeyText) {
                        model.isRecording ? model.stopRecording() : model.startRecording()
                    }
                    .monospacedDigit()
                }
                if let error = model.hotkeyError {
                    Note(text: error, warning: true)
                } else if model.isRecording {
                    Note(text: "⌘, ⌃, ⌥를 포함한 조합이나 오른쪽 ⌃·⌥·⌘·⇧를 하나 또는 여러 개 함께 누르세요. 취소하려면 esc를 누르세요.")
                }
            }
            Section("받아쓰기") {
                Toggle("받아쓰는 동안 미디어 일시정지", isOn: Binding(
                    get: { model.settings.pauseMedia },
                    set: { model.setPauseMedia($0) }))
                Note(text: "재생 중인 음악이나 영상을 멈췄다가 녹음이 끝나면 다시 재생합니다.")
            }
            Section("시작") {
                Toggle("로그인 시 자동 실행", isOn: Binding(
                    get: { model.launchesAtLogin },
                    set: { model.setLaunchAtLogin($0) }))
                if model.loginStatus == .requiresApproval {
                    LabeledContent("시스템 설정에서 허용이 필요합니다.") {
                        Button("로그인 항목 열기") { SMAppService.openSystemSettingsLoginItems() }
                    }
                }
                if let error = model.loginError { Note(text: error, warning: true) }
            }
            Section("권한") {
                LabeledContent("손쉬운 사용") {
                    HStack {
                        Label(model.trusted ? "허용됨" : "허용 안 됨",
                              systemImage: model.trusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(model.trusted ? .green : .orange)
                        if !model.trusted {
                            Button("허용 요청") { model.requestTrust() }
                        }
                    }
                }
                Note(text: "다른 앱의 커서 위치에 붙여넣으려면 필요합니다. 허용하지 않으면 결과는 클립보드에만 복사됩니다.")
            }
        }
        .formStyle(.grouped)
    }
}

private struct PolishSection: View {
    let model: SettingsModel

    var body: some View {
        Form {
            Section("다듬기 엔진") {
                Picker("엔진", selection: Binding(
                    get: { model.settings.engine },
                    set: { model.setEngine($0) })) {
                    Text("Claude").tag(PolishEngine.claude)
                    Text("Codex").tag(PolishEngine.codex)
                    Text("원문 그대로").tag(PolishEngine.raw)
                }
                .pickerStyle(.radioGroup)
                Toggle("Claude를 쓸 수 없으면 Codex로 전환", isOn: Binding(
                    get: { model.settings.codexFallback },
                    set: { model.setCodexFallback($0) }))
                    .disabled(model.settings.engine != .claude)
                Note(text: "텍스트는 Anthropic(Claude)이나 OpenAI(Codex)로 전송되고, 음성은 이 Mac에 남습니다.")
            }
        }
        .formStyle(.grouped)
    }
}
