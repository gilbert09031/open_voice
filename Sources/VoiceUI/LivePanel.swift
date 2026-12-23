import AppKit
import VoiceCore

@MainActor
public final class LivePanel: AgentPanelPresenting {
    private static let minimumInterval: TimeInterval = 0.1

    private let onCopy: (String) -> Void
    private let isAgent: Bool
    public var onDecision: ((Bool) -> Void)?
    private var panel: NSPanel?
    private var content: PanelContentView?
    private var phase: PanelPhase = .listening
    private var transcript = TranscriptUpdate()
    private var lastFlush: TimeInterval = 0
    private var pendingFlush: DispatchWorkItem?
    private var pendingHide: DispatchWorkItem?
    private var bottomCentre = NSPoint.zero

    /// Number of layout passes since this object was created.
    @_spi(Checks) public private(set) var layoutCount = 0
    @_spi(Checks) public var window: NSWindow? { panel }
    @_spi(Checks) public var shownText: String { content?.shownText ?? "" }

    /// - Parameter isAgent: the panel asks for a command instead of text to type.
    public init(isAgent: Bool = false, onCopy: @escaping (String) -> Void) {
        self.isAgent = isAgent
        self.onCopy = onCopy
    }

    public func show() {
        cancelPending(&pendingHide)
        cancelPending(&pendingFlush)
        phase = .listening
        transcript = TranscriptUpdate()

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        bottomCentre = NSPoint(x: area.midX, y: area.minY + 72)

        if panel == nil { makePanel() }
        content?.reset(width: min(520, area.width - 32))
        flush()
        panel?.orderFrontRegardless()
    }

    public func update(_ update: TranscriptUpdate) {
        guard panel != nil, update != transcript else { return }
        // Late recognizer callbacks must not overwrite the final text or an error.
        switch phase {
        case .done, .failed, .confirm: return
        case .listening, .polishing, .working: break
        }
        transcript = update
        guard pendingFlush == nil else { return }
        let wait = lastFlush + Self.minimumInterval - ProcessInfo.processInfo.systemUptime
        if wait <= 0 {
            flush()
        } else {
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.flush() }
            }
            pendingFlush = item
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: item)
        }
    }

    public func setPhase(_ phase: PanelPhase) {
        guard panel != nil, phase != self.phase else { return }
        self.phase = phase
        flush()
    }

    public func hide(after delay: TimeInterval) {
        cancelPending(&pendingHide)
        guard panel != nil else { return }
        if delay <= 0 {
            release()
            return
        }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.release() }
        }
        pendingHide = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Draws the panel into a bitmap without touching the screen.
    @_spi(Checks) public func snapshotPNG(appearance: NSAppearance) -> Data? {
        guard let panel, let content else { return nil }
        panel.appearance = appearance
        content.needsDisplay = true
        content.displayIfNeeded()
        guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return nil }
        content.cacheDisplay(in: content.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    @_spi(Checks) public func clickDecision(_ allow: Bool) {
        (allow ? content?.allowButton : content?.refuseButton)?.performClick(nil)
    }

    @_spi(Checks) public func clickCopy() { content?.copyButton.performClick(nil) }

    private func makePanel() {
        let panel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 80),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.setAccessibilityTitle(isAgent ? "컴퓨터 유즈" : "받아쓰기")

        let content = PanelContentView(frame: panel.frame)
        content.isAgent = isAgent
        content.onDecision = { [weak self] allowed in
            guard let self, case .confirm = self.phase else { return }
            self.onDecision?(allowed)
        }
        content.onCopy = { [weak self] in
            guard let self, case .done(let text, _) = self.phase else { return }
            self.onCopy(text)
        }
        panel.contentView = content
        self.panel = panel
        self.content = content
    }

    private func flush() {
        cancelPending(&pendingFlush)
        guard let panel, let content else { return }
        lastFlush = ProcessInfo.processInfo.systemUptime
        layoutCount += 1
        let size = content.apply(phase: phase, transcript: transcript)
        let frame = NSRect(x: (bottomCentre.x - size.width / 2).rounded(), y: bottomCentre.y.rounded(),
                           width: size.width, height: size.height)
        if frame != panel.frame {
            panel.setFrame(frame, display: false)
            panel.invalidateShadow()
        }
        content.needsDisplay = true
    }

    private func release() {
        cancelPending(&pendingHide)
        cancelPending(&pendingFlush)
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
        content = nil
        transcript = TranscriptUpdate()
    }

    private func cancelPending(_ item: inout DispatchWorkItem?) {
        item?.cancel()
        item = nil
    }
}

private final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
