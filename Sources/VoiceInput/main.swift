import AppKit

MainActor.assumeIsolated {
    let arguments = Array(CommandLine.arguments.dropFirst())
    let delegate: any NSApplicationDelegate
    if arguments.contains("--simulate") {
        guard let simulation = Simulation(arguments: arguments) else {
            FileHandle.standardError.write(Data("usage: VoiceInput --simulate <wav> [--repeat N] [--idle S]\n".utf8))
            exit(2)
        }
        delegate = simulation
    } else {
        // A second copy leaves before it creates a status item or asks for the hotkey.
        guard SingleInstance.acquire() else { exit(0) }
        delegate = AppDelegate()
    }
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    application.delegate = delegate // unowned by AppKit; kept alive by this frame
    withExtendedLifetime(delegate) { application.run() }
}
