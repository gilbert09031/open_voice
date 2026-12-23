import SwiftUI
import VoiceCore

struct CommandsSection: View {
    let model: SettingsModel
    @State private var newSpoken = ""
    @State private var newWritten = ""
    @State private var editing: SpokenCommand?
    @State private var spoken = ""
    @State private var written = ""
    @State private var message: String?
    @State private var editingSymbol: String?
    @State private var names = ""
    @State private var symbolMessage: String?
    private static let refusal = "빈칸이 있거나, 이미 있는 말이거나, 명령어에 띄어쓰기가 있습니다."

    var body: some View {
        Form {
            Section {
                HStack {
                    fields($newSpoken, $newWritten, submit: add)
                    Button("추가", action: add)
                        .disabled(isBlank(newSpoken) || isBlank(newWritten))
                }
                if let message { Note(text: message, warning: true) }
                Note(text: "기호 이름 뒤에 할 말을 적습니다. 예: \"슬래시 사이드\"라고 말하면 /side로 입력됩니다.")
            }
            Section("등록된 명령어 \(model.settings.commands.count)개") {
                ForEach(model.settings.commands, id: \.spoken) { command in
                    HStack {
                        if editing == command {
                            fields($spoken, $written) { commit(command) }
                                .onExitCommand(perform: stopEditing)
                            Button("저장") { commit(command) }
                            Button("취소", action: stopEditing)
                        } else {
                            Text("\(command.spoken) → \(command.written)")
                            Spacer()
                            Button("편집") { edit(command) }
                            Button("삭제", role: .destructive) { model.removeCommand(command) }
                        }
                    }
                }
            }
            Section("기호 이름") {
                ForEach(model.settings.symbols, id: \.symbol) { item in
                    HStack {
                        Text(item.symbol).monospaced()
                        if editingSymbol == item.symbol {
                            TextField("기호 이름", text: $names)
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { commitNames(item.symbol) }
                                .onExitCommand(perform: stopNaming)
                            Button("저장") { commitNames(item.symbol) }
                            Button("취소", action: stopNaming)
                        } else {
                            Text(item.names.isEmpty ? "사용 안 함" : item.names.joined(separator: ", "))
                                .foregroundStyle(item.names.isEmpty ? .secondary : .primary)
                            Spacer()
                            Button("편집") {
                                editingSymbol = item.symbol
                                names = item.names.joined(separator: ", ")
                                symbolMessage = nil
                            }
                        }
                    }
                }
                if let symbolMessage { Note(text: symbolMessage, warning: true) }
                Note(text: "여러 이름은 쉼표로 나눕니다.")
            }
        }
        .formStyle(.grouped)
    }

    private func fields(_ spoken: Binding<String>, _ written: Binding<String>, submit: @escaping () -> Void) -> some View {
        HStack {
            TextField("말", text: spoken, prompt: Text("사이드"))
            Text("→")
            TextField("명령어", text: written, prompt: Text("/side"))
        }
        .labelsHidden()
        .textFieldStyle(.roundedBorder)
        .onSubmit(submit)
    }

    private func isBlank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }

    private func add() {
        if model.addCommand(spoken: newSpoken, written: newWritten) {
            newSpoken = ""
            newWritten = ""
            message = nil
        } else {
            message = Self.refusal
        }
    }

    private func edit(_ command: SpokenCommand) {
        editing = command
        spoken = command.spoken
        written = command.written
        message = nil
    }

    private func commit(_ command: SpokenCommand) {
        if model.replaceCommand(command, spoken: spoken, written: written) {
            stopEditing()
        } else {
            message = Self.refusal
        }
    }

    private func stopEditing() {
        editing = nil
        message = nil
    }

    private func commitNames(_ symbol: String) {
        if model.nameSymbol(symbol, names) {
            stopNaming()
        } else {
            symbolMessage = "다른 기호에서 이미 쓰는 이름입니다."
        }
    }

    private func stopNaming() {
        editingSymbol = nil
        symbolMessage = nil
    }
}
