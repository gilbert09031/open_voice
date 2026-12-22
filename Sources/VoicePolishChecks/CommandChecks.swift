import Foundation
import VoiceCore
@_spi(Checks) import VoicePolish

func commandChecks() async {
    let settings = AppSettings()
    func apply(_ text: String, extra: [SpokenCommand] = []) -> SpokenCommands.Applied {
        SpokenCommands.apply(text, commands: settings.commands + extra, symbols: settings.symbols)
    }

    /// Decided without the model: exactly this text, these pieces and no hint.
    func matches(_ result: SpokenCommands.Applied, _ text: String, _ protected: [String] = []) -> Bool {
        result.text == text && result.protected == protected && result.hint == nil
    }

    // (said, written, protected)
    let decided: [(String, String, [String])] = [
        ("슬래시 사이드", "/side", ["/side"]),
        ("해시태그 123", "#123", ["#123"]),
        ("슬래시 사이드로 보내 줘", "/side로 보내 줘", ["/side"]),
        ("슬래시 사이드에서는 안 돼", "/side에서는 안 돼", ["/side"]),
        ("슬래시 사이드 챗으로 물어봐", "/side으로 물어봐", ["/side"]),
        ("슬래시 사이드챗", "/side", ["/side"]),
        ("슬래시 사이드 챗봇 얘기", "/side 챗봇 얘기", ["/side"]),
        ("슬래쉬 코드리뷰 해 줘", "/code-review 해 줘", ["/code-review"]),
        ("슬래시, 사이드.", "/side", ["/side"]),
        ("슬래시. 사이드.", "/side", ["/side"]),
        ("해시태그. 123.", "#123", ["#123"]),
        ("먼저 슬래시 사이드.", "먼저 /side.", ["/side"]),
        ("슬래시 컴팩트 하고 슬래시 사이드로 가서 샵 45 확인하고 슬래시 사이드 닫아", "/compact 하고 /side로 가서 #45 확인하고 /side 닫아", ["/compact", "/side", "#45", "/side"]),
        ("해시 태그 123번 이슈", "#123번 이슈", ["#123"]),
        ("골뱅이 README.md를 열어", "@README.md를 열어", ["@README.md"]),
        ("골뱅이 README. 열어", "@README. 열어", ["@README"]),
        ("# 123 이슈 봐", "#123 이슈 봐", ["#123"]),
        ("/ 사이드", "/side", ["/side"]),
        ("슬래시 side로", "/side로", ["/side"]),
    ]
    for (said, written, protected) in decided {
        let result = apply(said)
        check("command '\(said)'", matches(result, written, protected), "\(result)")
    }

    for text in ["", "/side", "/side로 보내 줘", "네일샵 예약해 줘", "해시맵 123", "사이드 메뉴 추가해 줘", "저녁은 골뱅이", "A / B 테스트", "24 / 7 운영", "C# 배워", "저녁은 골뱅이.", "샵에서 만나"] {
        let result = apply(text)
        check("unchanged '\(text)'", matches(result, text), "\(result)")
    }
    for (text, name) in [("골뱅이 리드미 파일", "골뱅이(@)"), ("골뱅이 무침 먹자", "골뱅이(@)"), ("해시태그 백이십삼", "해시태그(#)"),
                         ("슬래시 사이드바 열어", "슬래시(/)"), ("해시태그 사이드", "해시태그(#)"), ("네일 샵. PR 올려", "샵(#)")] {
        let result = apply(text)
        check("left to the model '\(text)'", result.text == text && result.protected.isEmpty && result.hint?.contains(name) == true, "\(result)")
    }
    let both = apply("슬래시 사이드로 골뱅이 리드미 봐 줘")
    check("one decided, one left", both.text == "/side로 골뱅이 리드미 봐 줘" && both.protected == ["/side"]
          && both.hint?.contains("골뱅이(@)") == true && both.hint?.contains("슬래시(/)") == false, "\(both)")

    let english = SpokenCommands.apply("Slash SIDE please", commands: [SpokenCommand(spoken: "side", written: "/side-chat")],
                                       symbols: [SpokenSymbol(symbol: "/", names: ["slash"])])
    check("Latin names ignore case", matches(english, "/side-chat please", ["/side-chat"]), "\(english)")
    let longest = apply("슬래시 코드 리뷰 전체", extra: [SpokenCommand(spoken: "코드", written: "/code"), SpokenCommand(spoken: "코드 리뷰 전체", written: "/review-all")])
    check("longest command wins", longest.text == "/review-all", "\(longest)")
    check("no names, no change", matches(SpokenCommands.apply("슬래시 사이드", commands: settings.commands, symbols: []), "슬래시 사이드"))

    check("survived", SpokenCommands.survived([], in: "") && SpokenCommands.survived(["/side", "#12"], in: "#12를 /side로 보내."))
    check("survived counts repeats", !SpokenCommands.survived(["/side", "/side"], in: "/side로 가자.")
          && SpokenCommands.survived(["/side", "/side"], in: "/side, /side"))
    check("a longer name does not count", !SpokenCommands.survived(["/side"], in: "/side-chat") && !SpokenCommands.survived(["#12"], in: "#123")
          && !SpokenCommands.survived(["/side"], in: "/Side"))

    func run(_ claude: URL, _ text: String, engine: PolishEngine = .claude) async -> PolishResult {
        await CLIPolishService(claudeExecutable: claude, codexExecutable: nil)
            .makeSession(PolishOptions(engine: engine, commands: settings.commands, symbols: settings.symbols, timeout: 4)).polish(text)
    }
    let keeps = answering("commandKeeps", "/side로 이 함수를 봐 줘.")
    var r = await run(keeps, "슬래시 사이드")
    check("a lone command starts no process", r.text == "/side" && r.engine == .raw && r.note == nil && launches("commandKeeps") == 0, "\(r)")
    let request = "음 슬래시 사이드로 이 함수를 봐 줘"
    r = await run(keeps, request, engine: .raw)
    check("commands work without a model", r.text == "음 /side로 이 함수를 봐 줘" && launches("commandKeeps") == 0, "\(r)")
    r = await run(keeps, request)
    check("kept command is accepted", r.text == "/side로 이 함수를 봐 줘." && r.engine == .claude && r.note == nil, "\(r)")
    r = await run(answering("commandLoses", "사이드로 이 함수를 봐 줘."), request)
    check("lost command falls back", r.text == "음 /side로 이 함수를 봐 줘" && r.engine == .raw && r.note?.contains("명령어") == true, "\(r)")
    r = await run(answering("commandHint", "@README 파일"), "골뱅이 리드미 파일")
    check("a hint forces a model call", r.text == "@README 파일" && r.engine == .claude && launches("commandHint") == 1, "\(r)")
    check("the hint is sent", contents("commandHint.input").contains("골뱅이(@)"), contents("commandHint.input"))
    await nothingSurvives("commands")
}
