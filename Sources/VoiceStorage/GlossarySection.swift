import SwiftUI
import VoiceCore

struct GlossarySection: View {
    let model: SettingsModel
    @State private var newTerm = ""
    @State private var newHeard = ""
    /// The term being edited, as it was when editing began.
    @State private var editing: GlossaryTerm?
    @State private var draft = ""
    @State private var draftHeard = ""
    @State private var message: String?
    private static let refusal = "빈 용어이거나 이미 있는 용어입니다."
    private static let heardPrompt = "틀리게 적히는 표기 (쉼표로 구분)"

    var body: some View {
        Form {
            Section {
                HStack {
                    field("새 용어", text: $newTerm, submit: add)
                    field(Self.heardPrompt, text: $newHeard, submit: add)
                    Button("추가", action: add)
                        .disabled(newTerm.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let message { Note(text: message, warning: true) }
                Note(text: "자주 틀리는 이름이나 기술 용어를 적어 두면 다듬을 때 이 표기를 따릅니다. 틀리게 적히는 표기가 없는 용어는 Claude로 보내 표기를 채웁니다.")
                if model.failedLookups > 0 {
                    HStack {
                        Note(text: "발음을 찾지 못한 용어가 \(model.failedLookups)개 있습니다.")
                        Spacer()
                        Button("다시 시도") { model.lookup.retry() }
                    }
                }
            }
            Section("등록된 용어 \(model.settings.glossary.count)개") {
                ForEach(model.settings.glossary, id: \.text) { term in
                    if editing?.text == term.text { editor } else { row(term) }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.lookup.tabOpened() }
    }

    private func row(_ term: GlossaryTerm) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(term.text)
                Text(heard(term))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            Button("편집") {
                editing = term
                draft = term.text
                draftHeard = term.heard.joined(separator: ", ")
                message = nil
            }
            Button("삭제", role: .destructive) { model.removeTerm(term.text) }
        }
    }

    private var editor: some View {
        HStack {
            VStack {
                field("용어", text: $draft, submit: commit)
                field(Self.heardPrompt, text: $draftHeard, submit: commit)
            }
            .onExitCommand(perform: stopEditing)
            Button("저장", action: commit)
            Button("취소", action: stopEditing)
        }
    }

    private func field(_ title: String, text: Binding<String>, submit: @escaping () -> Void) -> some View {
        TextField(title, text: text, prompt: Text(title))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .onSubmit(submit)
    }

    private func heard(_ term: GlossaryTerm) -> String {
        if !term.heard.isEmpty { return term.heard.joined(separator: ", ") }
        return model.lookup.pending.contains(term.text) ? "발음을 찾는 중…" : "틀리게 적히는 표기 없음"
    }

    private func stopEditing() {
        editing = nil
        message = nil
    }

    private func add() {
        if model.addTerm(newTerm, heard: newHeard) {
            newTerm = ""
            newHeard = ""
            message = nil
        } else {
            message = Self.refusal
        }
    }

    private func commit() {
        guard let term = editing else { return }
        if model.editTerm(term.text, to: draft, heard: draftHeard, shown: term.heard) {
            stopEditing()
        } else {
            message = Self.refusal
        }
    }
}
