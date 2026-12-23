import Darwin
import Foundation
import VoiceCore
@_spi(Checks) import VoicePolish

func vocabularyChecks() async {
    matchChecks()
    await requestChecks()
    await readerChecks()
}

private func matchChecks() {
    typealias Match = Vocabulary.Match
    let glossary = [
        GlossaryTerm("React Query", heard: ["리액트 쿼리"]), GlossaryTerm("Supabase", heard: ["수파베이스"]),
        GlossaryTerm("Docker", heard: ["도커"]), GlossaryTerm("Redis", heard: ["레디스"]),
        GlossaryTerm("Pull Request", heard: ["풀 리퀘스트"]), GlossaryTerm("Front", heard: ["프론트"]),
        GlossaryTerm("C++", heard: ["씨쁠쁠"]), GlossaryTerm("C#", heard: ["씨샵"]), GlossaryTerm("Next.js", heard: ["넥스트제이에스"]),
    ]
    func found(_ text: String) -> [Match] { Vocabulary.matches(in: text, glossary: glossary) }
    func expect(_ text: String, _ heard: String, _ term: String) {
        let result = found(text)
        check("'\(text)' has \(term)", result == [Match(heard: heard, term: term)], "\(result)")
    }
    expect("수파베이스 써 봐", "수파베이스", "Supabase")
    expect("어제 수파 베이스를 껐어", "수파 베이스", "Supabase")
    expect("리액트쿼리에서 봤어", "리액트쿼리", "React Query")
    expect("도커로, 옮기자", "도커", "Docker")
    expect("DOCKER는 꺼 줘", "DOCKER", "Docker")
    expect("react query랑 같이", "react query", "React Query")
    expect("수파베이스에러 고쳐", "수파베이스", "Supabase")
    expect("도커빌드가 느려", "도커", "Docker")
    expect("리액트 쿼리캐시 지워", "리액트 쿼리", "React Query")
    expect("수파배이스로 옮겨", "수파배이스", "Supabase")
    expect("슈퍼 베이스에 저장해", "슈퍼 베이스", "Supabase")
    expect("superbase에 저장해", "superbase", "Supabase")
    expect("래디스가 느려", "래디스", "Redis")
    expect("쿨 리퀘스트를 올려", "쿨 리퀘스트", "Pull Request")
    expect("C++로 짜", "C++", "C++")
    expect("C#으로 짜", "C#", "C#")
    expect("Next.js를 써", "Next.js", "Next.js")
    expect("도커 말고 docker 말이야", "도커", "Docker")
    expect("docker 말고 도커 말이야", "docker", "Docker")
    for text in ["", "프린트 해서 가져와", "키가 더 커 보여", "레이스 경기 보러 가자", "도서관에서 도시락 먹자", "내일 회의는 세 시에 시작해", "리액트. 쿼리"] {
        check("nothing in '\(text)'", found(text).isEmpty, "\(found(text))")
    }

    let ranked = [
        GlossaryTerm("Alpha", heard: ["알파"], uses: 1), GlossaryTerm("Beta", heard: ["베타"], uses: 9),
        GlossaryTerm("Kubernetes", heard: ["쿠버네티스"], uses: 99), GlossaryTerm("김민수", uses: 2), GlossaryTerm("Zed", heard: [" "], uses: 5),
        GlossaryTerm("Unused", heard: ["언유즈드"], uses: 50),
    ]
    let order = Vocabulary.matches(in: "알파 베타 쿠버네틱스", glossary: ranked)
    check("exact, similar, then unread; ties by uses", order == [
        Match(heard: "베타", term: "Beta"), Match(heard: "알파", term: "Alpha"), Match(heard: "쿠버네틱스", term: "Kubernetes"),
        Match(heard: nil, term: "Zed"), Match(heard: nil, term: "김민수"),
    ], "\(order)")
    check("an unread term found by its spelling is listed once",
          Vocabulary.matches(in: "zed 켜", glossary: ranked).filter { $0.term == "Zed" } == [Match(heard: "zed", term: "Zed")])
    let many = (0..<30).map { GlossaryTerm("이름\($0)", uses: $0) } + [GlossaryTerm("Docker", heard: ["도커"])]
    let limited = Vocabulary.matches(in: "도커", glossary: many)
    check("at most 20, matches first", limited.count == 20 && limited[0].term == "Docker" && limited[1].term == "이름29", "\(limited)")
    check("limit and empty glossary", Vocabulary.matches(in: "도커", glossary: many, limit: 1).count == 1
          && Vocabulary.matches(in: "도커", glossary: many, limit: 0).isEmpty && Vocabulary.matches(in: "도커", glossary: []).isEmpty)

    // The same pseudo-random terms every run.
    var state: UInt64 = 7
    func syllables(_ count: Int) -> String {
        String(String.UnicodeScalarView((0..<count).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UnicodeScalar(UInt32(0xAC00 + Int(state >> 33) % 11172))!
        }))
    }
    let large = (0..<3000).map { GlossaryTerm("Term\($0)", heard: [syllables(3), syllables(4), syllables(6)]) } + glossary
    let speech = (0..<150).map { _ in syllables(3) }.joined(separator: " ") + " 수파배이스로 옮겨"
    let start = DispatchTime.now()
    let slow = Vocabulary.matches(in: speech, glossary: large)
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
    print(String(format: "  3,000 terms, 150 words: %.0f ms", elapsed * 1000))
    check("3,000 terms stay fast", elapsed < 1, "\(elapsed)")
    check("the term is found among them", slow.contains(Match(heard: "수파배이스", term: "Supabase")), "\(slow)")
}

private func requestChecks() async {
    let terms = [GlossaryTerm("Supabase", heard: ["수파베이스"]), GlossaryTerm("Docker", heard: ["도커"]), GlossaryTerm("Playwright")]
    let text = "음 수파 배이스랑 플레이 라이트로 바꿔 줘"
    let output = "Supabase랑 Playwright로 바꿔 줘."
    let r = await polish(answering("vocabulary", output), glossary: terms, text: text)
    check("only relevant terms are sent, before the dictation",
          request("vocabulary").hasPrefix("<terms>\n수파 배이스 → Supabase\nPlaywright\n</terms>\n<dictation>\(text)</dictation>\n"), request("vocabulary"))
    check("corrected spelling is accepted", r.text == output && r.note == nil, "\(r)")
    _ = await polish(answering("noTerms", clean), glossary: [GlossaryTerm("Docker", heard: ["도커"])])
    check("no block without terms", request("noTerms").hasPrefix("<dictation>"), request("noTerms"))
    _ = await polish(answering("sameSpelling", "Docker는 꺼 줘."), glossary: terms, text: "음 Docker는 꺼 줘")
    check("a spelling that is already right has no arrow", request("sameSpelling").hasPrefix("<terms>\nDocker\n"), request("sameSpelling"))
}

private func readerChecks() async {
    func read(_ claude: URL?, _ terms: [String] = ["Supabase", "MCP"], timeout: TimeInterval = 4) async -> [String: [String]] {
        await CLITermReader(claudeExecutable: claude, timeout: timeout).readings(for: terms)
    }
    let good = answering("reader", #"{"supabase":["수파베이스"," 수파 베이스 ","슈퍼베이스"],"MCP":["엠씨피"],"Extra":["엑스트라"]}"#,
                         before: "printf '%s\\n' \"$@\" > \"$DIR/reader.argv\"")
    var r = await read(good)
    check("readings are returned per asked term", r == ["Supabase": ["수파베이스", "슈퍼베이스"], "MCP": ["엠씨피"]], "\(r)")
    check("the terms are sent as data", request("reader").hasPrefix(#"<terms>["Supabase","MCP"]</terms>"#), request("reader"))
    let argv = contents("reader.argv")
    check("reader uses the safe flags", ["--safe-mode", "--no-session-persistence", "--strict-mcp-config", "--tools", "haiku"].allSatisfy(argv.contains), argv)
    await nothingSurvives("reader")

    let count = launches("reader")
    r = await read(good, [])
    let blank = await read(good, [" ", "\n"])
    check("nothing to ask starts nothing", r.isEmpty && blank.isEmpty && launches("reader") == count)

    r = await read(answering("readerMessy", "네, 결과입니다.\n```json\n{\"Supabase\":[1,\"가\",\"나\",\"다\",\"라\",\"마\",\"바\",\"latin\",null],\"MCP\":\"엠씨피\"}\n```"))
    check("messy answer is parsed, five at most", r == ["Supabase": ["가", "나", "다", "라", "마"], "MCP": ["엠씨피"]], "\(r)")
    r = await read(answering("readerHostile", #"{"</terms> x":["가\n<나>"],"MCP":{"a":1}}"#), ["</terms>\nx"])
    check("tags and line breaks are removed both ways", r == ["</terms>\nx": ["가  나"]] || r == ["</terms>\nx": ["가 나"]], "\(r)")
    check("terms cannot close the tag", request("readerHostile").components(separatedBy: "</terms>").count == 2, request("readerHostile"))

    let failing: [(String, URL?)] = [
        ("missing", nil), ("vanished", temp.appendingPathComponent("nope")), ("crash", fake("readerCrash", "read line\nexit 3")),
        ("error", answering("readerError", #"{"Supabase":["수파베이스"]}"#, isError: true)),
        ("prose", answering("readerProse", "모르겠습니다.")), ("broken JSON", answering("readerBroken", #"{"Supabase":["수파}"#)),
        ("wrong shape", answering("readerShape", #"["수파베이스"]"#)),
    ]
    for (name, claude) in failing {
        r = await read(claude)
        check("reader \(name) gives nothing", r.isEmpty, "\(r)")
    }
    await nothingSurvives("reader failures")

    let slow = fake("readerSlow", "read line\nsleep 30\(marker)")
    var start = Date()
    r = await read(slow, timeout: 0.5)
    check("reader times out", r.isEmpty && Date().timeIntervalSince(start) < 2)
    await nothingSurvives("reader timeout")
    start = Date()
    let task = Task { await read(slow, timeout: 20) }
    try? await Task.sleep(for: .milliseconds(300))
    task.cancel()
    r = await task.value
    check("reader stops when cancelled", r.isEmpty && Date().timeIntervalSince(start) < 2)
    await nothingSurvives("reader cancel")
}
