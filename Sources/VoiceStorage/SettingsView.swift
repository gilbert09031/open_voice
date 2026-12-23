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
                case .agent: AgentSection(model: model)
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
                    Button(model.recording == .dictation ? "새 단축키를 누르세요…" : model.hotkeyText) {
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

private struct AgentSection: View {
    let model: SettingsModel

    var body: some View {
        Form {
            Section("모델") {
                Picker("모델", selection: Binding(
                    get: { model.settings.agentModel },
                    set: { model.setAgentModel($0) })) {
                    ForEach(AgentModel.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup)
                Note(text: explanation)
            }
            Section("단축키") {
                LabeledContent("말로 시키기 시작/종료") {
                    Button(model.recording == .agent ? "새 단축키를 누르세요…" : model.agentHotkeyText) {
                        model.isRecording ? model.stopRecording() : model.startRecording(.agent)
                    }
                    .monospacedDigit()
                }
                if let error = model.hotkeyError { Note(text: error, warning: true) }
                Note(text: "실행 중에 esc를 누르면 바로 멈춥니다. 전송, 삭제, 결제처럼 되돌리기 어려운 동작은 먼저 물어봅니다.")
            }
            Section("제외할 앱") {
                ForEach(model.settings.agentBlockedApps.filter { model.appName($0) != nil }, id: \.self) { id in
                    LabeledContent(model.appName(id) ?? id) { Button("제외 풀기") { model.unblock(id) } }
                }
                Button("앱 추가…") { model.chooseAppToBlock() }
                Note(text: "제외한 앱은 화면을 읽지도 조작하지도 않습니다. 암호 관리 앱, 터미널, 시스템 설정은 항상 제외됩니다.")
            }
            Section("최근 실행 \(model.runs.count)개") {
                if model.runs.isEmpty {
                    Note(text: "아직 실행한 작업이 없습니다.")
                } else {
                    ForEach(model.modelRecords) { record in
                        LabeledContent(record.id.title) {
                            Text("\(record.count)번 중 \(record.done)번 완료" + (record.seconds.map { " · 보통 \(seconds($0))" } ?? ""))
                        }
                    }
                    ForEach(model.runs.prefix(10)) { run in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(run.command).lineLimit(2)
                            Text("\(outcome(run.outcome)) · \(run.model.title) · \(run.steps)단계 · \(seconds(run.seconds)) · \(run.message)")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Button("실행 기록 지우기", role: .destructive) { model.clearRuns() }
                    Note(text: "완료는 모델이 끝났다고 답한 횟수입니다. 결과가 맞는지는 확인하지 않습니다.")
                }
            }
        }
        .formStyle(.grouped)
    }

    private var explanation: String {
        let sent = "앞에 있는 앱의 버튼 이름과 글자가 "
        return switch model.settings.agentModel {
        case .claude: sent + "Anthropic으로 전송됩니다. Claude 구독 사용량을 씁니다."
        case .deepseek: sent + "OpenGateway로 전송됩니다. OpenCode에 연결된 키를 쓰고 사용한 만큼 요금이 나갑니다."
        case .codex: sent + "OpenAI로 전송됩니다. ChatGPT 구독 사용량을 씁니다."
        }
    }

    private func seconds(_ value: TimeInterval) -> String { String(format: "%.1f초", value) }

    private func outcome(_ value: AgentRun.Outcome) -> String {
        switch value {
        case .done: "완료"
        case .failed: "실패"
        case .stopped: "중단"
        }
    }
}
