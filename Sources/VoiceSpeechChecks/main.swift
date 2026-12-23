import AVFoundation
import Darwin
import VoiceCore
@_spi(Checks) import VoiceSpeech

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : ": \(detail)")")
    if !ok { failures += 1 }
}

func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
    return s(usage.ru_utime) + s(usage.ru_stime)
}

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

func bilingualChecks() {
    typealias W = SpokenWord
    let letMe = [W("Let", 0.1, 1.4, 0.64), W(" me", 1.4, 1.6, 0.98), W(" check", 1.6, 1.7, 0.99), W(" the", 1.7, 2.0, 0.97),
                 W(" pool", 2.0, 2.1, 0.56), W(" request.", 2.1, 2.4, 0.99)]
    let around = [W("고객한테는", 0, 0.9, 0.99), W(" 라고", 0.9, 4.4, 0.72), W(" 답장해줘.", 4.4, 4.9, 0.87)]
    let mixed = BilingualMerge.merge(korean: around, english: letMe)
    check("English inside Korean", mixed == "고객한테는 Let me check the pool request. 라고 답장해줘.", mixed)
    let korean = [W("리에트", 0, 0.5, 0.87), W(" 쿼리", 0.5, 0.9, 0.64), W(" 캐시", 0.9, 1.3, 0.8), W(" 문제를", 1.3, 1.7, 0.94)]
    let noise = [W("Lead", 0, 0.4, 0.06), W(" to", 0.4, 0.5, 0.46), W(" kori", 0.5, 1.1, 0.03), W(" keshi", 1.1, 1.4, 0.11)]
    check("Korean untouched by English noise", BilingualMerge.merge(korean: korean, english: noise) == "리에트 쿼리 캐시 문제를")
    let garbled = [W("플로이먼트", 1.5, 1.7, 0.65), W(" 렌", 1.8, 2.2, 0.66)]
    check("garbled Korean replaced", BilingualMerge.merge(korean: garbled, english: letMe) == "Let me check the pool request.")
    let two = [W("cache", 0.9, 1.2, 1), W(" key", 1.2, 1.3, 1)]
    check("two English words are left alone", BilingualMerge.merge(korean: korean, english: two) == "리에트 쿼리 캐시 문제를")
    check("nothing heard", BilingualMerge.merge(korean: [], english: []).isEmpty)
    func live(_ text: String) -> [SpokenWord] { text.split(separator: " ").enumerated().map { W(" " + $1, Double($0), Double($0), 0) } }
    check("live English noise ignored", !BilingualMerge.looksEnglish(live("I was just for you."), korean: live("어제 회의에서 결정한 내용을 정리해서")))
    check("live English recognised", BilingualMerge.looksEnglish(live("Can you check the deployment pipeline"), korean: live("체크 플로이먼트")))
}
bilingualChecks()
if CommandLine.arguments.count > 2, CommandLine.arguments[1] == "--trace" {
    let began = Date()
    let session = try await AppleSpeechService().start(.file(URL(fileURLWithPath: CommandLine.arguments[2]), realtime: true)) {
        print(String(format: "%5.1f", Date().timeIntervalSince(began)), $0.finalized, "|", $0.volatile)
    }
    print("final", try await session.finish())
    exit(0)
}

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(TranscriptUpdate, Date)] = []
    func add(_ update: TranscriptUpdate) { lock.lock(); items.append((update, Date())); lock.unlock() }
    var all: [(TranscriptUpdate, Date)] { lock.lock(); defer { lock.unlock() }; return items }
}

func duration(_ url: URL) -> Double {
    guard let file = try? AVAudioFile(forReading: url) else { return 0 }
    return Double(file.length) / file.processingFormat.sampleRate
}

/// Writes `source` (or silence) in the given layout, to stand in for other devices.
func writeWav(_ url: URL, source: URL?, seconds: Double, rate: Double, channels: AVAudioChannelCount) throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
    let file = try AVAudioFile(forWriting: url, settings: format.settings.filter { $0.key != AVLinearPCMIsNonInterleaved })
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(seconds * rate) + 4096)!
    if let source {
        let input = try AVAudioFile(forReading: source)
        let read = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(input.length))!
        try input.read(into: read)
        let converter = AVAudioConverter(from: read.format, to: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!)!
        let mono = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: buffer.frameCapacity)!
        var supplied = false
        var error: NSError?
        converter.convert(to: mono, error: &error) { _, status in
            if supplied { status.pointee = .endOfStream; return nil }
            supplied = true
            status.pointee = .haveData
            return read
        }
        buffer.frameLength = mono.frameLength
        for channel in 0..<Int(channels) {
            memcpy(buffer.floatChannelData![channel], mono.floatChannelData![0], Int(mono.frameLength) * 4)
        }
    } else {
        buffer.frameLength = AVAudioFrameCount(seconds * rate)
        for channel in 0..<Int(channels) {
            memset(buffer.floatChannelData![channel], 0, Int(buffer.frameLength) * 4)
        }
    }
    try file.write(from: buffer)
}

/// Reads `text` aloud into a file with the Korean system voice.
func speak(_ text: String, to url: URL) throws -> URL {
    let say = Process()
    say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    say.arguments = ["-v", "Yuna", "-o", url.path, "--data-format=LEI16@16000", text]
    try say.run()
    say.waitUntilExit()
    guard say.terminationStatus == 0 else { throw SpeechError.audioFailed("say exited with \(say.terminationStatus)") }
    return url
}

let service = AppleSpeechService()

func transcribe(_ url: URL, realtime: Bool, recorder: Recorder = Recorder()) async throws -> (text: String, finishSeconds: Double) {
    let session = try await service.start(.file(url, realtime: realtime)) { recorder.add($0) }
    let began = Date()
    let text = try await session.finish()
    return (text, Date().timeIntervalSince(began))
}

func run() async throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceSpeechChecks-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    let first = try speak("이번 배포는 금요일로 미루는 게 좋을 것 같아. 아직 풀 리퀘스트 리뷰가 안 끝났거든. 팀에는 내가 미리 말해 둘게.",
                          to: temp.appendingPathComponent("terms-1.wav"))
    let second = try speak("타입스크립트로 바꾼 다음에 도커 이미지를 다시 빌드하고, 의존성 버전이 맞는지도 한번 확인해 줘.",
                           to: temp.appendingPathComponent("terms-2.wav"))

    // Realtime sessions
    for (url, words) in [(first, ["금요일", "풀 리퀘스트", "미루는"]), (second, ["타입스크립트", "도커", "의존성"])] {
        let name = url.deletingPathExtension().lastPathComponent
        let audio = duration(url)
        let recorder = Recorder()
        let cpu = cpuSeconds()
        let began = Date()
        let session = try await service.start(.file(url, realtime: true)) { recorder.add($0) }
        let startSeconds = Date().timeIntervalSince(began)
        let text = try await session.finish()
        let total = Date().timeIntervalSince(began)
        let used = cpuSeconds() - cpu
        let updates = recorder.all
        // Capture begins inside start(), so audio ends about `audio` seconds after the call.
        let latency = total - audio
        let early = updates.filter { !$0.0.volatile.isEmpty && $0.1.timeIntervalSince(began) < audio }
        print("     \(name): \(text)")
        check("\(name) volatile updates before end of audio", early.count >= 3, "\(early.count) of \(updates.count) updates")
        check("\(name) expected words", words.allSatisfy(text.contains), words.joined(separator: ", "))
        check("\(name) no identical consecutive updates", zip(updates, updates.dropFirst()).allSatisfy { $0.0 != $1.0 })
        check("\(name) finalized text only grows", zip(updates, updates.dropFirst()).allSatisfy { $1.0.finalized.hasPrefix($0.0.finalized) })
        check("\(name) last update equals result", updates.last?.0.text.trimmingCharacters(in: .whitespacesAndNewlines) == text)
        check("\(name) finish latency", latency < 1.5, String(format: "%.2fs after end of audio (start() took %.2fs)", latency, startSeconds))
        print(String(format: "     %@: CPU %.3fs for %.2fs audio (%.1f%%), footprint %.1f MB", name, used, audio, used / audio * 100, footprintMB()))
        let again = try await session.finish()
        await session.cancel()
        await session.cancel()
        check("\(name) finish/cancel after finish", again == text)
    }

    // Fast file input and resampling
    let fast = try await transcribe(first, realtime: false)
    check("non-realtime file fed completely", fast.text.contains("금요일") && fast.text.contains("미루는"),
          String(format: "%.2fs", fast.finishSeconds))
    let stereo = temp.appendingPathComponent("stereo48k.wav")
    try writeWav(stereo, source: second, seconds: duration(second), rate: 48000, channels: 2)
    let resampled = try await transcribe(stereo, realtime: false)
    check("48 kHz stereo input is converted", resampled.text.replacingOccurrences(of: " ", with: "").contains("타입스크립트") && resampled.text.contains("확인"), resampled.text)

    // Silence and near-empty input
    let silence = temp.appendingPathComponent("silence.wav")
    try writeWav(silence, source: nil, seconds: 3, rate: 16000, channels: 1)
    let quiet = Recorder()
    let silent = try await transcribe(silence, realtime: true, recorder: quiet)
    check("silence gives empty string", silent.text.isEmpty, "\"\(silent.text)\", \(quiet.all.count) updates")
    let empty = temp.appendingPathComponent("empty.wav")
    try writeWav(empty, source: nil, seconds: 0, rate: 16000, channels: 1)
    let began = Date()
    let nothing = try await transcribe(empty, realtime: false)
    check("zero-length input ends", nothing.text.isEmpty && Date().timeIntervalSince(began) < 1,
          String(format: "%.2fs", Date().timeIntervalSince(began)))

    do {
        _ = try await service.start(.file(temp.appendingPathComponent("missing.wav"), realtime: false)) { _ in }
        check("missing file throws audioFailed", false)
    } catch SpeechError.audioFailed {
        check("missing file throws audioFailed", true)
    }

    // Cancel midway, then start again at once
    let cancelled = Recorder()
    let session = try await service.start(.file(first, realtime: true)) { cancelled.add($0) }
    try await Task.sleep(for: .seconds(3))
    let cancelBegan = Date()
    await session.cancel()
    let cancelSeconds = Date().timeIntervalSince(cancelBegan)
    let countAtCancel = cancelled.all.count
    let restarted = try await transcribe(second, realtime: true)
    check("cancel is immediate", cancelSeconds < 0.5, String(format: "%.3fs", cancelSeconds))
    check("no updates after cancel", countAtCancel > 0 && cancelled.all.count == countAtCancel, "\(countAtCancel) before")
    check("finish after cancel is empty", try await session.finish().isEmpty)
    check("restart after cancel works", restarted.text.contains("타입스크립트") && !restarted.text.contains("금요일"))

    // cancel while finish is waiting
    let busy = try await service.start(.file(first, realtime: true)) { _ in }
    let pending = Task { try await busy.finish() }
    try await Task.sleep(for: .seconds(1))
    let abortBegan = Date()
    await busy.cancel()
    let aborted = try await pending.value
    check("cancel releases a waiting finish", aborted.isEmpty && Date().timeIntervalSince(abortBegan) < 1)

    // Repeated sessions
    var footprints: [Double] = []
    var good = 0
    for index in 0..<10 {
        let url = index % 2 == 0 ? first : second
        let result = try await transcribe(url, realtime: false)
        if result.text.contains(index % 2 == 0 ? "금요일" : "타입스크립트") { good += 1 }
        footprints.append(footprintMB())
    }
    check("ten sessions in a row", good == 10, "\(good)/10")
    let growth = footprints.last! - footprints[1]
    check("footprint does not grow", growth < 10,
          String(format: "%+.1f MB from 2nd to 10th; %@", growth, footprints.map { String(format: "%.1f", $0) }.joined(separator: " ")))
}

do {
    try await run()
} catch {
    check("unexpected error", false, "\(error)")
}
print(failures == 0 ? "All checks passed" : "\(failures) check(s) failed")
exit(failures == 0 ? 0 : 1)
