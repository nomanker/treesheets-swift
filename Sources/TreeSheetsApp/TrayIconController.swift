import AppKit
import Foundation

/// Headless-safe native macOS status-bar (`NSStatusItem`) tray controller implementing
/// `TOTRAY` ("Minimize to Tray") and `SINGLETRAY` ("Single-Click Restore from Tray")
/// (`upstream/src/tsframe.h:773-782, 2085-2112, 2286-2294`).
///
/// In `--headless` / test launches, `NSStatusBar.system` is NEVER touched; all state transitions
/// and single- vs double-click restore rules remain 100% deterministic and unit-testable.
@MainActor
final class TrayIconController: NSObject {
    private(set) var isVisible: Bool = false
    var singleClickRestore: Bool = false
    var headless: Bool = false
    var onRestore: (() -> Void)?
    var onQuit: (() -> Void)?

    private var statusItem: NSStatusItem? = nil

    func show(singleClickRestore: Bool) {
        self.singleClickRestore = singleClickRestore
        guard !isVisible else {
            return
        }
        isVisible = true
        guard !headless else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            if let sym = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: "TreeSheets") {
                sym.isTemplate = true
                button.image = sym
            } else {
                button.title = "TS"
            }
            button.toolTip = "TreeSheets"
            button.target = self
            button.action = #selector(handleStatusButtonAction(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
    }

    func hide() {
        isVisible = false
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    func updateSingleClick(_ enabled: Bool) {
        self.singleClickRestore = enabled
    }

    /// Processes a primary tray-icon click matching `upstream/src/tsframe.h:2286-2294`:
    /// - When `singleClickRestore == true`, a single click (`clickCount >= 1`) restores the window.
    /// - When `singleClickRestore == false`, a double-click (`clickCount >= 2`) restores the window.
    @discardableResult
    func handleTrayClick(clickCount: Int) -> Bool {
        guard isVisible else { return false }
        if singleClickRestore {
            if clickCount >= 1 {
                onRestore?()
                return true
            }
        } else if clickCount >= 2 {
            onRestore?()
            return true
        }
        return false
    }

    @objc private func handleStatusButtonAction(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showContextMenu(from: sender)
            return
        }
        let clicks = max(1, event?.clickCount ?? 1)
        _ = handleTrayClick(clickCount: clicks)
    }

    private func showContextMenu(from button: NSStatusBarButton) {
        guard let item = statusItem else { return }
        let menu = NSMenu(title: "TreeSheets")
        let restore = NSMenuItem(title: "Restore TreeSheets", action: #selector(handleMenuRestore(_:)), keyEquivalent: "")
        restore.target = self
        menu.addItem(restore)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit TreeSheets", action: #selector(handleMenuQuit(_:)), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)
        item.menu = menu
        button.performClick(nil)
        item.menu = nil
    }

    @objc private func handleMenuRestore(_ sender: Any?) {
        onRestore?()
    }

    @objc private func handleMenuQuit(_ sender: Any?) {
        onQuit?()
    }
}
