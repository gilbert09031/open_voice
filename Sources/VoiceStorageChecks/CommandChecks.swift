import AppKit
import VoiceCore
@_spi(Checks) import VoiceStorage

@MainActor func commandChecks() {
    let symbols = AppSettings.defaultSymbols
    let list = [SpokenCommand(spoken: "사이드 챗", written: "/side"), SpokenCommand(spoken: "컴팩트", written: "/compact")]
    func added(_ spoken: String, _ written: String) -> SpokenCommand? {
        CommandRules.adding(SpokenCommand(spoken: spoken, written: written), to: list, symbols: symbols)?.last
    }
    check("command is trimmed", added(" 리뷰 ", " /review\n") == SpokenCommand(spoken: "리뷰", written: "/review"))
    check("command without a symbol gets a slash", added("리뷰", "review")?.written == "/review")
    check("other symbols are kept", added("리드미", "@README")?.written == "@README" && added("버그", "#bug")?.written == "#bug")
    check("command refuses empty", added(" ", "/x") == nil && added("리뷰", " ") == nil && added("리뷰", "/") == nil && added("리뷰", "#") == nil)
    check("command refuses spaces", added("리뷰", "/code review") == nil && added("리뷰", "/ review") == nil)
    check("command refuses duplicate ignoring spaces", added("사이드챗", "/x") == nil && added("컴 팩트", "/x") == nil)
    func replaced(_ index: Int, _ spoken: String, _ written: String) -> [SpokenCommand]? {
        CommandRules.replacing(at: index, with: SpokenCommand(spoken: spoken, written: written), in: list, symbols: symbols)
    }
    check("command edit may keep its own name", replaced(0, "사이드챗", "side-chat") == [SpokenCommand(spoken: "사이드챗", written: "/side-chat"), list[1]])
    check("command edit refuses duplicate and bad index", replaced(0, "컴팩트", "/x") == nil && replaced(2, "새것", "/x") == nil)

    let named = CommandRules.naming("#", " 샵, 해시태그 ,, 해시 태그,넘버", in: symbols)
    check("symbol names are split and deduplicated", named?[1].names == ["샵", "해시태그", "넘버"] && named?[0] == symbols[0] && named?[2] == symbols[2])
    check("a name belongs to one symbol", CommandRules.naming("#", "샵, 골 뱅이", in: symbols) == nil)
    check("a symbol may have no names", CommandRules.naming("@", " , ", in: symbols)?[2].names == [])
    check("unknown symbol is refused", CommandRules.naming("$", "달러", in: symbols) == nil)

    let suite = "VoiceStorageChecks.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SettingsStore(defaults: defaults)
    check("default commands load", store.settings.commands == AppSettings.defaultCommands && store.settings.symbols == symbols)
    store.settings.commands = replaced(1, "정리", "/compact") ?? []
    store.settings.symbols = named ?? []
    let loaded = SettingsStore(defaults: defaults).settings
    check("commands and symbols round trip", loaded == store.settings && loaded.commands.last?.spoken == "정리" && loaded.symbols[1].names.count == 3)
    store.settings.commands = []
    check("deleting every command is remembered", SettingsStore(defaults: defaults).settings.commands.isEmpty)
}
