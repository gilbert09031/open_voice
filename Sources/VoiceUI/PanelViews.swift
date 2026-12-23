import AppKit
import VoiceCore

private let padding: CGFloat = 16
private let headerHeight: CGFloat = 22
private let lineHeight: CGFloat = 22
private let maxLines: CGFloat = 3

final class PanelContentView: NSView {
    var onCopy: (() -> Void)?
    var onDecision: ((Bool) -> Void)?
    var isAgent = false
    let allowButton = FirstClickButton(title: "실행", target: nil, action: nil)
    let refuseButton = FirstClickButton(title: "취소", target: nil, action: nil)
    let copyButton = FirstClickButton(title: "복사", target: nil, action: nil)

    private let status = NSTextField(labelWithString: "")
    private let note = NSTextField(wrappingLabelWithString: "")
    private let transcript = TranscriptView()
    private var dotColor = NSColor.systemRed
    private var panelWidth: CGFloat = 520
    /// The panel never shrinks within a session, so revised text does not make it jump.
    private var bodyHeight = lineHeight

    var shownText: String { transcript.string }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        status.font = .systemFont(ofSize: 12, weight: .semibold)
        status.textColor = .secondaryLabelColor
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor
        note.maximumNumberOfLines = 2
        note.isSelectable = false
        copyButton.controlSize = .small
        copyButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        copyButton.bezelStyle = .push
        copyButton.target = self
        copyButton.action = #selector(copyPressed)
        copyButton.setAccessibilityLabel("결과 복사")
        for (button, action) in [(allowButton, #selector(allowPressed)), (refuseButton, #selector(refusePressed))] {
            button.controlSize = .regular
            button.bezelStyle = .push
            button.target = self
            button.action = action
            button.isHidden = true
        }
        for view in [status, note, transcript, copyButton, allowButton, refuseButton] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError() }

    func reset(width: CGFloat) {
        panelWidth = width
        bodyHeight = lineHeight
        transcript.reset(width: width - padding * 2)
    }

    /// Updates the subviews and returns the size the panel needs.
    func apply(phase: PanelPhase, transcript update: TranscriptUpdate) -> NSSize {
        var noteText: String?
        var showsCopy = false
        var asks = false
        var lines = maxLines
        switch phase {
        case .listening:
            status.stringValue = isAgent ? "컴퓨터 유즈 · 듣는 중" : "듣는 중"
            dotColor = .systemRed
            transcript.set(update.finalized, update.volatile, placeholder: isAgent ? "무엇을 할까요?" : "말씀하세요…")
        case .polishing:
            status.stringValue = "다듬는 중"
            dotColor = .systemBlue
            transcript.set(update.finalized, update.volatile, placeholder: "")
        case .done(let text, let message):
            status.stringValue = "완료"
            dotColor = .systemGreen
            noteText = message
            showsCopy = !text.isEmpty
            transcript.set(text, "", placeholder: "인식된 내용이 없습니다")
        case .failed(let message):
            status.stringValue = "실패"
            dotColor = .systemOrange
            transcript.set(message, "", placeholder: "알 수 없는 오류", showsStart: true)
        case .working(let step):
            status.stringValue = "컴퓨터 유즈 · 진행 중 (esc로 중단)"
            dotColor = .systemBlue
            noteText = step
            transcript.set(update.finalized, update.volatile, placeholder: "")
        case .confirm(let question):
            status.stringValue = "확인이 필요해요"
            dotColor = .systemOrange
            asks = true
            // What is about to happen must be readable in full.
            lines = 8
            transcript.set(question, "", placeholder: "", showsStart: true)
        }

        bodyHeight = max(bodyHeight, min(transcript.contentHeight, lineHeight * lines))
        let width = panelWidth - padding * 2
        status.sizeToFit()
        status.frame = NSRect(x: padding + 14, y: 12 + (headerHeight - status.frame.height) / 2,
                              width: status.frame.width, height: status.frame.height)

        copyButton.isHidden = !showsCopy
        copyButton.title = "복사"
        copyButton.sizeToFit()
        copyButton.frame.origin = NSPoint(x: panelWidth - padding - copyButton.frame.width + 4,
                                          y: 12 + (headerHeight - copyButton.frame.height) / 2)

        transcript.frame = NSRect(x: padding, y: 12 + headerHeight + 6, width: width, height: bodyHeight)
        transcript.needsDisplay = true
        var height = transcript.frame.maxY

        allowButton.isHidden = !asks
        refuseButton.isHidden = !asks
        if asks {
            var right = panelWidth - padding
            for button in [allowButton, refuseButton] {
                button.sizeToFit()
                right -= button.frame.width
                button.frame.origin = NSPoint(x: right, y: height + 8)
                right -= 8
            }
            height = allowButton.frame.maxY
        }

        note.isHidden = noteText?.isEmpty ?? true
        if !note.isHidden {
            note.stringValue = noteText!
            note.preferredMaxLayoutWidth = width
            let size = note.sizeThatFits(NSSize(width: width, height: 100))
            note.frame = NSRect(x: padding - 2, y: height + 6, width: width + 4, height: size.height)
            height = note.frame.maxY
        }
        return NSSize(width: panelWidth, height: (height + 14).rounded(.up))
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 14, yRadius: 14)
        NSColor.windowBackgroundColor.setFill()
        shape.fill()
        NSColor.separatorColor.setStroke()
        shape.stroke()
        dotColor.setFill()
        NSBezierPath(ovalIn: NSRect(x: padding, y: 12 + headerHeight / 2 - 4, width: 8, height: 8)).fill()
    }

    @objc private func allowPressed() { onDecision?(true) }
    @objc private func refusePressed() { onDecision?(false) }

    @objc private func copyPressed() {
        onCopy?()
        copyButton.title = "복사됨"
    }
}

/// The app is never active, so the first click has to act.
final class FirstClickButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Draws one paragraph and keeps its last lines visible.
final class TranscriptView: NSView {
    private let storage = NSTextStorage()
    private let layout = NSLayoutManager()
    private let container = NSTextContainer()
    private var finalizedLength = 0
    private var placeholder = ""
    private var showsStart = false

    var string: String { storage.string }
    var contentHeight: CGFloat {
        guard storage.length > 0 else { return lineHeight }
        layout.ensureLayout(for: container)
        return layout.usedRect(for: container).height.rounded(.up)
    }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
    }

    required init?(coder: NSCoder) { fatalError() }

    func reset(width: CGFloat) {
        container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        storage.setAttributedString(NSAttributedString())
        finalizedLength = 0
    }

    func set(_ finalized: String, _ volatile: String, placeholder: String, showsStart: Bool = false) {
        self.placeholder = placeholder
        self.showsStart = showsStart
        let new = (finalized + volatile) as NSString
        let old = storage.string as NSString
        let newFinalized = (finalized as NSString).length
        // Replace only what changed, so TextKit relays out the tail and not the whole paragraph.
        var common = 0
        let limit = min(new.length, old.length)
        while common < limit, new.character(at: common) == old.character(at: common) { common += 1 }
        storage.beginEditing()
        if common != old.length || common != new.length {
            storage.replaceCharacters(in: NSRange(location: common, length: old.length - common),
                                      with: new.substring(from: common))
        }
        let start = min(common, finalizedLength, newFinalized)
        if start < newFinalized {
            storage.setAttributes(Self.attributes(.labelColor),
                                  range: NSRange(location: start, length: newFinalized - start))
        }
        if newFinalized < new.length {
            storage.setAttributes(Self.attributes(.secondaryLabelColor),
                                  range: NSRange(location: newFinalized, length: new.length - newFinalized))
        }
        storage.endEditing()
        finalizedLength = newFinalized
    }

    override func draw(_ dirtyRect: NSRect) {
        guard storage.length > 0 else {
            (placeholder as NSString).draw(at: .zero, withAttributes: Self.attributes(.tertiaryLabelColor))
            return
        }
        layout.ensureLayout(for: container)
        let overflow = max(0, layout.usedRect(for: container).height - bounds.height)
        let origin = NSPoint(x: 0, y: showsStart ? 0 : -overflow)
        NSBezierPath(rect: bounds).addClip()
        let visible = NSRect(x: 0, y: -origin.y, width: bounds.width, height: bounds.height)
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        layout.drawGlyphs(forGlyphRange: glyphs, at: origin)
    }

    private static func attributes(_ color: NSColor) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakStrategy = .hangulWordPriority
        return [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: color,
                .paragraphStyle: paragraph, .baselineOffset: 2]
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { "받아쓴 내용" }
    override func accessibilityValue() -> Any? { storage.length > 0 ? storage.string : placeholder }
}
