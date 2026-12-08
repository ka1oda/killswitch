import AppKit

/// Borderless panel that can take keyboard focus (Esc, buttons).
private final class GlassWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Confirmation as a clear Liquid Glass panel over the main window.
/// A sheet is not used: macOS gives sheets their own opaque background.
/// The window is transparent (clear background, not opaque), so the glass samples what lies behind it.
/// Modal: `present` returns after the user answers. Esc cancels. One at a time.
@MainActor
final class ConfirmSheet: NSObject {
    private let panel: GlassWindow
    private static var current: ConfirmSheet?

    static var isShowing: Bool { current != nil }

    static func present(on parent: NSWindow, title: String, message: String, confirm: String,
                        cancel: String = L("Отмена"), completion: @escaping (Bool) -> Void) {
        guard current == nil else { completion(false); return }
        let sheet = ConfirmSheet(title: title, message: message, confirm: confirm, cancel: cancel)
        ConfirmSheet.current = sheet
        let size = sheet.panel.frame.size
        let frame = parent.frame
        sheet.panel.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2))
        parent.addChildWindow(sheet.panel, ordered: .above)
        sheet.panel.makeKeyAndOrderFront(nil)
        let response = NSApp.runModal(for: sheet.panel)
        parent.removeChildWindow(sheet.panel)
        sheet.panel.orderOut(nil)
        ConfirmSheet.current = nil
        completion(response == .OK)
    }

    private init(title: String, message: String, confirm: String, cancel: String) {
        panel = GlassWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 180),
                            styleMask: [.borderless], backing: .buffered, defer: false)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)

        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 18, weight: .semibold)
        heading.textColor = SwitchFace.mint
        let body = NSTextField(wrappingLabelWithString: message)
        body.font = .systemFont(ofSize: 13)
        body.textColor = NSColor.white.withAlphaComponent(0.78)
        let cancelButton = Self.button(cancel, color: .white, target: self, action: #selector(cancelPressed))
        cancelButton.keyEquivalent = "\u{1b}"
        let confirmButton = Self.button(confirm, color: NSColor(srgbRed: 1, green: 0.43, blue: 0.43, alpha: 1),
                                        target: self, action: #selector(confirmPressed))
        let buttons = NSStackView(views: [NSView(), cancelButton, confirmButton])
        buttons.spacing = 10
        let stack = NSStackView(views: [heading, body, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12

        // Content: a plain container; the glass view hosts it.
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 460),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),
            body.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor)])
        container.layoutSubtreeIfNeeded()
        let size = NSSize(width: 460, height: ceil(container.fittingSize.height))

        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: size))
            glass.cornerRadius = 20
            // .clear is the more see-through public style (.regular is denser).
            glass.style = .clear
            // On macOS 26 the content goes into the glass view's contentView, not addSubview.
            glass.contentView = container
            panel.contentView = glass
        } else {
            let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
            effect.material = .hudWindow
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = 20
            effect.layer?.masksToBounds = true
            effect.addSubview(container)
            NSLayoutConstraint.activate([
                container.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
                container.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
                container.topAnchor.constraint(equalTo: effect.topAnchor),
                container.bottomAnchor.constraint(equalTo: effect.bottomAnchor)])
            panel.contentView = effect
        }
        panel.setContentSize(size)
    }

    private static func button(_ title: String, color: NSColor, target: AnyObject, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.bezelStyle = .rounded
        if #available(macOS 26.0, *) { button.bezelStyle = .glass }
        button.contentTintColor = color
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .foregroundColor: color, .font: NSFont.systemFont(ofSize: 13, weight: .semibold)])
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true
        return button
    }

    @objc private func cancelPressed() { NSApp.stopModal(withCode: .cancel) }
    @objc private func confirmPressed() { NSApp.stopModal(withCode: .OK) }
}
