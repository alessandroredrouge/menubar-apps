// Bar Hider: hides the menu bar icons you choose, and shows them again with one click.
//
// It adds two items to the menu bar: an arrow and, to its left, a thin divider.
// Hold ⌘ and drag any icon to the left of the divider: that icon is hidden while the bar is collapsed.
// Click the arrow to show them; they hide again after 15 seconds, or on the next click.
// Collapsing works by making the divider 10,000 points wide, which pushes the icons to its left off the
// screen. It needs no macOS permission.

import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let hiddenLength: CGFloat = 10_000
    static let shownLength: CGFloat = 8
    static let autoCollapse: TimeInterval = 15

    private var arrow: NSStatusItem!
    private var divider: NSStatusItem!
    private var collapseTimer: Timer?
    private var collapsed = true

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Items created later appear further left: the arrow first, then the divider to its left.
        arrow = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        arrow.autosaveName = "bar-hider-arrow"
        arrow.behavior = []
        if let button = arrow.button {
            button.target = self
            button.action = #selector(arrowClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        divider = NSStatusBar.system.statusItem(withLength: Self.shownLength)
        divider.autosaveName = "bar-hider-divider"
        divider.behavior = []
        divider.button?.image = Self.dividerImage()
        divider.button?.toolTip = "Icons to the left of this line are hidden. Hold ⌘ and drag icons across it."

        setCollapsed(true)
    }

    @objc private func arrowClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showMenu()
        } else {
            setCollapsed(!collapsed)
        }
    }

    private func setCollapsed(_ value: Bool) {
        collapsed = value
        collapseTimer?.invalidate()
        divider.length = value ? Self.hiddenLength : Self.shownLength
        // While collapsed the divider is off screen with the hidden icons; only the arrow remains.
        divider.button?.image = value ? nil : Self.dividerImage()
        let symbol = value ? "chevron.left" : "chevron.right"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: value ? "Show hidden icons" : "Hide icons")!
        image.isTemplate = true
        arrow.button?.image = image
        arrow.button?.toolTip = value ? "Show hidden icons (right-click for options)" : "Hide icons"
        if !value {
            let timer = Timer(timeInterval: Self.autoCollapse, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.setCollapsed(true) }
            }
            RunLoop.main.add(timer, forMode: .common)
            collapseTimer = timer
        }
    }

    private func showMenu() {
        let menu = NSMenu()
        let how = NSMenuItem(title: "Hold ⌘ and drag icons to the left of the line to hide them", action: nil, keyEquivalent: "")
        how.isEnabled = false
        menu.addItem(how)
        menu.addItem(.separator())
        let show = NSMenuItem(title: "Show icons for arranging", action: #selector(showForArranging), keyEquivalent: "")
        show.target = self
        menu.addItem(show)
        menu.addItem(withTitle: "Quit Bar Hider", action: #selector(quit), keyEquivalent: "q").target = self
        arrow.menu = menu
        arrow.button?.performClick(nil)
        arrow.menu = nil
    }

    /// Shows everything without the 15-second timer, so you can drag icons across the line.
    @objc private func showForArranging() {
        setCollapsed(false)
        collapseTimer?.invalidate()
    }

    @objc private func quit() {
        divider.length = Self.shownLength
        NSApp.terminate(nil)
    }

    private static func dividerImage() -> NSImage {
        let image = NSImage(size: NSSize(width: shownLength, height: 16), flipped: false) { rect in
            NSColor.black.withAlphaComponent(0.6).setFill()
            NSBezierPath(roundedRect: NSRect(x: rect.midX - 0.75, y: 1, width: 1.5, height: 14), xRadius: 0.75, yRadius: 0.75).fill()
            return true
        }
        image.isTemplate = true
        return image
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
