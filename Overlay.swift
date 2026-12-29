import AppKit

/// Marks a row of Apple's candidate window, or adds one that looks attached to it. It never takes focus or clicks.
@MainActor
final class Overlay {
    private static let key = "Tab"
    private let panel: NSPanel
    private let view = OverlayView()

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(Int(CGWindowLevelForKey(.assistiveTechHighWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = view
    }

    func hide() {
        panel.orderOut(nil)
        view.setAccessibilityLabel(nil)
    }

    /// Outlines `row`, with the key shown beside the window so that it never covers a candidate.
    func mark(_ row: CGRect, in list: CGRect, label: String) {
        let badge = OverlayView.badgeWidth(Self.key) + 12
        let screen = Self.screen(containing: list)
        let onLeft = row.maxX + badge > screen.maxX
        var frame = row
        frame.size.width += badge
        if onLeft { frame.origin.x -= badge }
        view.content = .mark(key: Self.key, badge: badge, onLeft: onLeft)
        show(frame, label: label)
    }

    /// Adds a row on the side of the window away from the text being converted.
    func attach(_ text: String, to list: CGRect, clause: CGRect?, showsKey: Bool, label: String) {
        let screen = Self.screen(containing: list)
        let width = min(max(list.width, OverlayView.rowWidth(text, key: showsKey ? Self.key : nil)), screen.width)
        let height: CGFloat = 28
        let textIsBelow = clause.map { $0.midY > list.midY } ?? false
        let above = textIsBelow || list.maxY + 4 + height > screen.maxY
        let frame = CGRect(x: min(list.minX, screen.maxX - width), y: above ? list.minY - 4 - height : list.maxY + 4, width: width, height: height)
        view.content = .row(text: text, key: showsKey ? Self.key : nil)
        show(frame, label: label)
    }

    private func show(_ frame: CGRect, label: String) {
        // Accessibility measures from the top of the primary screen, AppKit from its bottom.
        let flipped = CGRect(x: frame.minX, y: NSScreen.screens[0].frame.maxY - frame.maxY, width: frame.width, height: frame.height)
        panel.setFrame(flipped, display: true)
        panel.orderFrontRegardless()
        guard view.accessibilityLabel() != label else { return }
        view.setAccessibilityLabel(label)
        NSAccessibility.post(element: NSApp!, notification: .announcementRequested, userInfo: [
            .announcement: label, .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
    }

    private static func screen(containing rect: CGRect) -> CGRect {
        let top = NSScreen.screens[0].frame.maxY
        let frames = NSScreen.screens.map { CGRect(x: $0.frame.minX, y: top - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height) }
        return frames.first { $0.contains(CGPoint(x: rect.midX, y: rect.midY)) } ?? frames[0]
    }
}

private final class OverlayView: NSView {
    enum Content {
        case mark(key: String, badge: CGFloat, onLeft: Bool)
        case row(text: String, key: String?)
    }

    var content = Content.row(text: "", key: nil) { didSet { needsDisplay = true } }

    private static let textFont = NSFont.systemFont(ofSize: 14)
    private static let keyFont = NSFont.systemFont(ofSize: 11, weight: .semibold)

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    static func badgeWidth(_ key: String) -> CGFloat { ceil((key as NSString).size(withAttributes: [.font: keyFont]).width) + 12 }

    static func rowWidth(_ text: String, key: String?) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: textFont]).width) + 24 + (key.map { badgeWidth($0) + 12 } ?? 0)
    }

    override func draw(_: NSRect) {
        switch content {
        case .mark(let key, let badge, let onLeft):
            let row = NSRect(x: onLeft ? badge : 0, y: 0, width: bounds.width - badge, height: bounds.height).insetBy(dx: 2, dy: 1)
            let outline = NSBezierPath(roundedRect: row.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6)
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            outline.fill()
            NSColor.controlAccentColor.setStroke()
            outline.lineWidth = 2
            outline.stroke()
            draw(key, x: onLeft ? 6 : bounds.width - badge + 6)
        case .row(let text, let key):
            let background = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
            NSColor.windowBackgroundColor.setFill()
            background.fill()
            NSColor.controlAccentColor.setStroke()
            background.lineWidth = 2
            background.stroke()
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let height = ceil(Self.textFont.boundingRectForFont.height)
            let trailing = key.map { Self.badgeWidth($0) + 18 } ?? 12
            (text as NSString).draw(in: NSRect(x: 12, y: (bounds.height - height) / 2, width: bounds.width - 12 - trailing, height: height),
                                    withAttributes: [.font: Self.textFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: style])
            if let key { draw(key, x: bounds.width - Self.badgeWidth(key) - 6) }
        }
    }

    private func draw(_ key: String, x: CGFloat) {
        let badge = NSRect(x: x, y: (bounds.height - 18) / 2, width: Self.badgeWidth(key), height: 18)
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: badge, xRadius: 5, yRadius: 5).fill()
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.keyFont, .foregroundColor: NSColor.alternateSelectedControlTextColor]
        let size = (key as NSString).size(withAttributes: attributes)
        (key as NSString).draw(at: NSPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2), withAttributes: attributes)
    }
}
