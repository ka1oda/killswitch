import AppKit

@main
enum SidebarChecks {
    @MainActor static func main() {
        _ = NSApplication.shared
        let panel = ActivitySidebar(frame: NSRect(x: 0, y: 0, width: 620, height: 545))
        let window = NSWindow(contentRect: panel.bounds, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = panel
        for width in [620, 1024] {
            window.setContentSize(NSSize(width: width, height: 560))
            panel.layoutSubtreeIfNeeded()
            precondition(!panel.dashboard.isHidden && panel.settingsScroll.isHidden)
            for button in [panel.home, panel.gear, panel.journal] {
                precondition(button.bounds.width >= 50 && button.symbolConfiguration != nil && button.image != nil)
            }
            precondition(panel.gear.convert(panel.gear.bounds, to: panel).minY >= panel.dashboard.frame.maxY)
            precondition(panel.dashboard.bounds.width >= CGFloat(width - 80))
            panel.gear.performClick(nil)
            precondition(panel.dashboard.isHidden && !panel.settingsScroll.isHidden)
            panel.journal.performClick(nil)
            precondition(panel.dashboard.isHidden && panel.settingsScroll.isHidden)
            panel.home.performClick(nil)
            precondition(!panel.dashboard.isHidden && panel.settingsScroll.isHidden)
        }
        print("PASS: dashboard, settings, journal, back navigation and resizing")
    }
}
