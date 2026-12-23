import AppKit
import Carbon
import VoiceCore
@_spi(Checks) import VoiceInsert

if CommandLine.arguments.contains("--helper") {
    runHelper()
} else {
    Task { @MainActor in
        await runChecks()
        if CommandLine.arguments.contains("--live") { await runLive() }
        print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
    RunLoop.main.run()
}
