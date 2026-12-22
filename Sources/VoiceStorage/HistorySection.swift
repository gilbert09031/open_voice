import SwiftUI
import VoiceCore

struct HistorySection: View {
    @Bindable var model: SettingsModel
    @State private var confirmClear = false
    /// The entry whose correction form is open.
    @State private var correcting: UUID?
    @State private var wrong = ""
    @State private var right = ""
    @State private var message: (entry: UUID, text: String, warning: Bool)?

    var body: some View {
        Form {
            Section {
                Toggle("받아쓰기와 컴퓨터 유즈 기록 저장", isOn: Binding(
                    get: { model.settings.keepHistory },
                    set: { model.setKeepHistory($0) }))
                LabeledContent("저장된 기록 \(model.history.count)개") {
                    Button("모두 지우기", role: .destructive) { confirmClear = true }
                        .disabled(model.history.isEmpty)
                }
                Note(text: "기록은 이 Mac에만 저장됩니다.")
            }
            if model.history.isEmpty {
                Section { Note(text: "아직 기록이 없습니다.") }
            }
            ForEach(model.history) { entry in
                Section {
                    row("원문", entry.raw)
                    row("결과", entry.result)
                    correction(entry.id)
                } header: {
                    Text("\(entry.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: Locale(identifier: "ko_KR")))) · \(engineName(entry.engine))")
                }
            }
        }
        .formStyle(.grouped)
        .alert("모든 기록을 지울까요?", isPresented: $confirmClear) {
            Button("모두 지우기", role: .destructive) { model.clearHistory() }
            Button("취소", role: .cancel) {}
        } message: {
            Text("지운 기록은 되돌릴 수 없습니다.")
        }
        .alert("기존 기록을 삭제할까요?", isPresented: $model.askToDeleteHistory) {
            Button("삭제", role: .destructive) { model.clearHistory() }
            Button("남겨두기", role: .cancel) {}
        } message: {
            Text("이제 새 기록은 저장하지 않습니다. 이미 저장된 기록도 지울 수 있습니다.")
        }
    }

    @ViewBuilder private func correction(_ id: UUID) -> some View {
        if correcting == id {
            HStack {
                field("틀린 표기", text: $wrong)
                Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
                field("올바른 표기", text: $right)
                Button("등록", action: register)
                    .disabled(wrong.trimmingCharacters(in: .whitespaces).isEmpty || right.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("취소") { correcting = nil; message = nil }
            }
            .onExitCommand { correcting = nil; message = nil }
            Note(text: "틀린 표기는 원문에 적힌 그대로 적어 주세요.")
        } else {
            Button("틀린 단어 등록") {
                correcting = id
                wrong = ""
                right = ""
                message = nil
            }
        }
        if let message, message.entry == id { Note(text: message.text, warning: message.warning) }
    }

    private func field(_ title: String, text: Binding<String>) -> some View {
        TextField(title, text: text, prompt: Text(title))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .onSubmit(register)
    }

    private func register() {
        guard let id = correcting else { return }
        switch model.correct(wrong, to: right) {
        case .success(let note):
            correcting = nil
            message = (id, note, false)
        case .failure(let refusal):
            message = (id, refusal.message, true)
        }
    }

    private func engineName(_ engine: PolishEngine) -> String {
        switch engine {
        case .claude: "Claude"
        case .codex: "Codex"
        case .raw: "원문 그대로"
        }
    }

    private func row(_ title: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).foregroundStyle(.secondary)
            Text(text)
                .textSelection(.enabled)
                .lineLimit(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                model.copy(text)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help("\(title) 복사")
            .accessibilityLabel("\(title) 복사")
        }
    }
}
