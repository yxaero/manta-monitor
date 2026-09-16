import Cocoa

/// The panel, as a plain borderless window rather than an NSPopover.
///
/// NSPopover draws its own chrome — a translucent "glass" background, a 1 px
/// border and an arrow — around whatever it contains. The panel already draws
/// its own rounded card with its own border and shadow, so the popover put a
/// second frame around the first. The Electron build never had this: it used a
/// frameless transparent window, which is what this restores.
///
/// A borderless NSPanel rather than an NSWindow, because a menu-bar app must
/// not steal focus from whatever the user is working in: `.nonactivatingPanel`
/// lets the panel take key events without activating the application.
final class PanelWindow: NSPanel {
    /// Borderless windows refuse key status by default, which would leave the
    /// theme buttons and the SEND TO MANTA toggle unclickable.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    private var outsideClick: Any?
    var onDismiss: (() -> Void)?

    init(content: NSView) {
        super.init(contentRect: content.bounds,
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        contentView = content
        isOpaque = false
        backgroundColor = .clear
        // The card's shadow is drawn in CSS, inside the window. A window shadow
        // as well would trace the square window bounds, not the rounded card,
        // and show as a rectangle behind it.
        hasShadow = false
        isMovableByWindowBackground = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        hidesOnDeactivate = false
        animationBehavior = .utilityWindow
    }

    /// Show anchored under a status-item button, kept on that button's screen.
    func show(under button: NSStatusBarButton) {
        guard let barWindow = button.window else { return }
        let bar = barWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = NSScreen.screens.first { $0.frame.intersects(bar) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        let size = frame.size

        // Right-align to the status item, then keep it on screen. The panel is
        // wider than the item, so centring would push it off a right-hand edge.
        var x = bar.midX - size.width + 60
        x = max(visible.minX + 8, min(x, visible.maxX - size.width - 8))
        let y = max(visible.minY + 8, bar.minY - size.height - 2)
        setFrameOrigin(NSPoint(x: x, y: y))

        orderFrontRegardless()
        makeKey()
        watchForOutsideClick()
    }

    func hide() {
        stopWatching()
        orderOut(nil)
    }

    /// `.transient` popovers close themselves on an outside click; a window has
    /// to ask. resignKey alone is not enough — clicking the desktop or another
    /// app's window does not always reach it.
    private func watchForOutsideClick() {
        stopWatching()
        outsideClick = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.onDismiss?()
        }
    }

    private func stopWatching() {
        if let m = outsideClick { NSEvent.removeMonitor(m) }
        outsideClick = nil
    }

    override func resignKey() {
        super.resignKey()
        // Deactivating the whole app should also put the panel away.
        if isVisible { onDismiss?() }
    }

    override func cancelOperation(_ sender: Any?) { onDismiss?() }   // Esc

    deinit { stopWatching() }
}
