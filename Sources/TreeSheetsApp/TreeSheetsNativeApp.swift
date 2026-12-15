import AppKit
import SwiftUI
import TreeSheetsCore
import TreeSheetsMetal

@main
@MainActor
final class TreeSheetsApplicationDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var workbench: WorkbenchState!
    private var menuController: AppMenuController?
    private var window: NSWindow?

    static func main() {
        let app = NSApplication.shared
        let delegate = TreeSheetsApplicationDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let config = LaunchConfiguration.parse()
        let wb = WorkbenchState(launchConfig: config)
        self.workbench = wb

        if config.headless {
            // Headless background mode for automated E2E tests: zero Dock bounce, zero window flash, zero focus steal!
            NSApp.setActivationPolicy(.accessory)
            wb.bootstrapOnLaunch()
            return
        }

        NSApp.setActivationPolicy(.regular)

        let defaultRect = wb.restoredWindowFrame() ?? NSRect(x: 120, y: 120, width: 1280, height: 820)
        let win = NSWindow(
            contentRect: defaultRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 680, height: 460)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = NSHostingView(rootView: MainWindowView(workbench: wb))
        if wb.restoredWindowFrame() == nil {
            win.center()
        }

        self.window = win
        wb.mainWindow = win

        let menus = AppMenuController(workbench: wb)
        menus.installMainMenu()
        self.menuController = menus

        wb.bootstrapOnLaunch()
        wb.updateWindowTitle()

        if config.minimized {
            win.orderFront(nil)
            win.miniaturize(nil)
        } else {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // MARK: - Finder File Opening (`application(_:open:)`)

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let wb = workbench else { return }
        for url in urls {
            do {
                _ = try wb.openDocument(at: url)
            } catch {
                wb.statusMessage = error.localizedDescription
                wb.bumpRevision()
            }
        }
        if !wb.launchConfig.headless, let win = window {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag, let win = window {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            win.makeKeyAndOrderFront(nil)
        }
        return true
    }

    // MARK: - Window & Termination Lifecycle

    func applicationDidResignActive(_ notification: Notification) {
        workbench?.saveOnWindowDeactivateIfEnabled()
    }

    func windowDidResize(_ notification: Notification) {
        workbench?.saveSession()
    }

    func windowDidMove(_ notification: Notification) {
        workbench?.saveSession()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let wb = workbench else { return true }
        if wb.settings.minimizeOnClose {
            sender.miniaturize(nil)
            return false
        }
        if !wb.confirmCloseAllDirtyDocuments() {
            return false
        }
        NSApp.terminate(nil)
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let wb = workbench else { return .terminateNow }
        if wb.confirmCloseAllDirtyDocuments() {
            return .terminateNow
        }
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        workbench?.shutdown()
    }
}
