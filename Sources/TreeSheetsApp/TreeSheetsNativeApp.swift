import AppKit
import Darwin
import SwiftUI
import TreeSheetsCore
import TreeSheetsMetal

@main
@MainActor
final class TreeSheetsApplicationDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var workbench: WorkbenchState!
    private var menuController: AppMenuController?
    private var window: NSWindow?
    private var localKeyMonitor: Any? = nil
    private var singleInstanceIPC: SingleInstanceIPCController? = nil
    private var terminationSignalSources: [DispatchSourceSignal] = []
    /// Buffers macOS `application(_:open:)` URLs delivered before `workbench` finishes launching (`MacOpenFiles`, `upstream/src/tsapp.h:143-152`).
    private(set) var pendingOpenURLs: [URL] = []

    static func main() {
        let cliConfig = LaunchConfiguration.parse()
        if cliConfig.showHelp {
            let output = "\(TreeSheetsAboutInfo.cliHelpText)\n"
            FileHandle.standardOutput.write(Data(output.utf8))
            Darwin.exit(0)
        }
        if cliConfig.showVersion {
            let output = "\(TreeSheetsAboutInfo.cliVersionLine)\n"
            FileHandle.standardOutput.write(Data(output.utf8))
            Darwin.exit(0)
        }
        let app = NSApplication.shared
        let delegate = TreeSheetsApplicationDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let visualSuiteDir = WindowSnapshotRenderer.parseOutputDirectory() {
            NSApp.setActivationPolicy(.accessory)
            do {
                try WindowSnapshotRenderer.renderVisualSuite(to: visualSuiteDir)
                Darwin.exit(0)
            } catch {
                let msg = "error: --render-visual-suite failed: \(error.localizedDescription)\n"
                FileHandle.standardError.write(Data(msg.utf8))
                Darwin.exit(1)
            }
        }

        let config = LaunchConfiguration.parse()
        if !config.preLaunchOpenURLs.isEmpty {
            // Exercise pre-launch buffering path deterministically in automated headless tests.
            handleOpenURLs(config.preLaunchOpenURLs)
        }
        if config.dumpBuiltins {
            // `upstream/src/tsapp.h:56-59, 116-118`: dump Lobster builtin reference HTML and exit 0 cleanly without launching GUI.
            NSApp.setActivationPolicy(.accessory)
            do {
                let dumped = try LobsterScriptEngine.dumpBuiltinDoc(to: config.dumpBuiltinsOutputPath)
                let notice = "Wrote Lobster builtin reference (\(LobsterScriptEngine.treesheetsBuiltinDocs.count) ts.* builtins) to \(dumped.url.path)\n"
                FileHandle.standardOutput.write(Data(notice.utf8))
                Darwin.exit(0)
            } catch {
                let msg = "error: -d/--dump-builtins failed: \(error.localizedDescription)\n"
                FileHandle.standardError.write(Data(msg.utf8))
                Darwin.exit(1)
            }
        }
        let shouldUseSingleInstanceIPC = !config.dumpBuiltins
            && !config.isolated
            && (!config.headless || config.enableSingleInstanceIPC)
        if shouldUseSingleInstanceIPC {
            let forwardFiles = config.initialFiles + config.preLaunchOpenURLs
            if SingleInstanceIPCController.forwardToRunningInstanceIfNeeded(
                files: forwardFiles,
                userDataDirectory: config.userDataDirectory
            ) {
                Darwin.exit(0)
            }
        }
        let hadSavedPreferences = FileManager.default.isReadableFile(
            atPath: config.userDataDirectory.appendingPathComponent("preferences.json").path
        )
        let wb = WorkbenchState(launchConfig: config)
        if !hadSavedPreferences {
            // Match `treesheet/src/ui/workbench.ts` line 66 (`bottomTabs: true`) on fresh profiles while honoring persisted user preferences.
            wb.settings.bottomTabs = true
        }
        self.workbench = wb
        installTerminationSignalHandlers()

        if config.headless {
            // Headless background mode for automated E2E tests: zero Dock bounce, zero window flash, zero focus steal!
            NSApp.setActivationPolicy(.accessory)
            if shouldUseSingleInstanceIPC {
                startSingleInstanceIPC(userDataDirectory: config.userDataDirectory, workbench: wb)
            }
            let preLaunchURLs = drainPendingOpenURLs()
            wb.bootstrapOnLaunch(externalOpenURLs: preLaunchURLs)
            let lateURLs = drainPendingOpenURLs()
            if !lateURLs.isEmpty {
                wb.handleExternalOpenURLs(lateURLs)
            }
            return
        }

        NSApp.setActivationPolicy(.regular)

        let placement = wb.restoredWindowPlacement()
        let defaultRect = placement.frame ?? NSRect(x: 120, y: 120, width: 1280, height: 820)
        let win = NSWindow(
            contentRect: defaultRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 380, height: 360)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = NSHostingView(rootView: MainWindowView(workbench: wb))
        if placement.frame == nil {
            win.center()
        }

        self.window = win
        wb.mainWindow = win

        let menus = wb.ensureMenuController(managesMainMenuBar: true)
        menus.installMainMenu()
        self.menuController = menus

        let preLaunchURLs = drainPendingOpenURLs()
        wb.bootstrapOnLaunch(externalOpenURLs: preLaunchURLs)
        let lateURLs = drainPendingOpenURLs()
        if !lateURLs.isEmpty {
            wb.handleExternalOpenURLs(lateURLs)
        }
        wb.updateWindowTitle()
        installCustomShortcutMonitor()
        if shouldUseSingleInstanceIPC {
            startSingleInstanceIPC(userDataDirectory: config.userDataDirectory, workbench: wb)
        }

        if wb.effectiveStartMinimized {
            wb.restoreZoomedOnDeminiaturize = placement.zoomed
            wb.isWindowMinimized = true
            win.orderFront(nil)
            win.miniaturize(nil)
        } else {
            if placement.zoomed && !win.isZoomed {
                win.zoom(nil)
            }
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            wb.focusActiveCanvas()
        }
    }

    // MARK: - Custom Shortcut, Non-Latin KeyCode & macOS Function-Key Menu Bypass (`R057`, `R058`, `R100`, `macos.mm:43-54`)

    enum MonitoredKeyDownDisposition: Equatable {
        case passToAppKit
        case handledByCustomOrFallbackCommand(String)
        case bypassedMacMenuToCanvas
        case consumedByModalOrInspector
    }

    private func installCustomShortcutMonitor() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let wb = self.workbench, !wb.isTerminating else {
                return event
            }
            return Self.handleMonitoredKeyDown(event, workbench: wb, mainWindow: self.window)
        }
    }

    /// Matches C++ `BypassMacMenuForFunctionKeys` (`upstream/src/macos.mm:43-54`, `tsframe.h:1004-1005`,
    /// `tscanvas.h:48-55`): on macOS, AppKit offers `.function` keys (`F1`–`F12`, `Home`, `End`,
    /// `PageUp`, `PageDown`, `ForwardDelete`, `Insert`, arrows) to `NSMenu.performKeyEquivalent`
    /// before the key window even when `⌘` is not pressed, causing distracting menu-bar flashes.
    /// Returns `true` when `event` should be routed directly to `MetalCanvasView.keyDown(with:)`.
    static func shouldBypassMacMenuForFunctionKey(
        _ event: NSEvent,
        workbench wb: WorkbenchState
    ) -> Bool {
        guard event.type == .keyDown,
              wb.activeDialog == nil,
              !wb.showPrintPreview else {
            return false
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.function), !flags.contains(.command) else {
            return false
        }
        guard let canvas = event.window?.firstResponder as? MetalCanvasView,
              !canvas.hasMarkedText() else {
            return false
        }
        let comboKey = ShortcutManager.shortcut(from: event)
        if !comboKey.isEmpty,
           wb.settings.shortcuts.values.contains(where: { !$0.isEmpty && ShortcutManager.combo($0) == comboKey }) {
            return false
        }
        return true
    }

    static func handleMonitoredKeyDown(
        _ event: NSEvent,
        workbench wb: WorkbenchState,
        mainWindow: NSWindow?
    ) -> NSEvent? {
        processMonitoredKeyDown(event, workbench: wb, mainWindow: mainWindow).event
    }

    @discardableResult
    static func processMonitoredKeyDown(
        _ event: NSEvent,
        workbench wb: WorkbenchState,
        mainWindow: NSWindow?
    ) -> (event: NSEvent?, disposition: MonitoredKeyDownDisposition) {
        // Do not intercept while a modal dialog sheet is active
        if wb.activeDialog != nil {
            return (event, .passToAppKit)
        }

        // Modal in-window Print Preview (`PrintPreview.tsx` `<dialog>` parity):
        // Escape ALWAYS closes Print Preview and restores focus to `MetalCanvasView`, `⌘P` prints,
        // and stray keystrokes NEVER fall through to edit the underlying `MetalCanvasView`!
        if wb.showPrintPreview {
            let previewFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let previewCmd = previewFlags.contains(.command)
            let previewOpt = previewFlags.contains(.option)
            let previewShift = previewFlags.contains(.shift)
            if event.keyCode == 53 && !previewCmd && !previewOpt {
                wb.closePrintPreview()
                return (nil, .consumedByModalOrInspector)
            }
            if previewCmd && !previewOpt && !previewShift {
                let rawKey = (event.charactersIgnoringModifiers ?? "").lowercased()
                if rawKey == "p" {
                    wb.printActiveDocument()
                    return (nil, .consumedByModalOrInspector)
                }
                if ["q", "h", "m", "w"].contains(rawKey) {
                    return (event, .passToAppKit)
                }
            }
            if event.window?.firstResponder is MetalCanvasView {
                return (nil, .consumedByModalOrInspector)
            }
            return (event, .passToAppKit)
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasCmdOrCtrl = flags.contains(.command) || flags.contains(.control)
        let hasOpt = flags.contains(.option)
        let hasShift = flags.contains(.shift)
        let firstResponder = event.window?.firstResponder

        // Never steal keystrokes from active CJK/dead-key IME composition (`main.tsx:57`)
        if let canvas = firstResponder as? MetalCanvasView, canvas.hasMarkedText() {
            return (event, .passToAppKit)
        }

        let inNativeTextField = (firstResponder is NSTextView) && !(firstResponder is MetalCanvasView)

        // Match `FormatInspector.tsx:41-47`: pressing Escape while an inline inspector swatch picker popup is open
        // dismisses that picker popup without altering the document selection.
        if event.keyCode == 53,
           !inNativeTextField,
           !hasCmdOrCtrl,
           !hasOpt,
           wb.inspectorOpen,
           wb.activeInspectorPicker != nil {
            wb.activeInspectorPicker = nil
            wb.bumpRevision()
            return (nil, .consumedByModalOrInspector)
        }

        // Match `main.tsx:55-110`: whenever the main window is active and focus is NOT inside a Find/Formula `NSTextView`,
        // guarantee `MetalCanvasView` is `firstResponder` so arrow keys, typing, and Chinese IME NEVER get eaten by SwiftUI chrome!
        if !inNativeTextField,
           let mainWin = mainWindow,
           event.window === mainWin,
           !(firstResponder is MetalCanvasView) {
            _ = WorkbenchFocusHelper.focusCanvasSynchronously(in: mainWin, activeDocumentID: wb.activeDocument?.id)
        }

        let comboKey = ShortcutManager.shortcut(from: event)

        // Let focused FindBar / FormulaBar `NSTextView` field editors handle standard text editing keys natively (`main.tsx:74-77`)
        if inNativeTextField {
            if !hasCmdOrCtrl {
                return (event, .passToAppKit)
            }
            if ["CTRL+A", "CTRL+C", "CTRL+X", "CTRL+V", "CTRL+Z", "CTRL+SHIFT+Z", "CTRL+Y"].contains(comboKey) {
                return (event, .passToAppKit)
            }
        }

        if !comboKey.isEmpty {
            // Intercept custom user bindings (`R058`, `R100`), non-Latin layout Command/Option shortcuts (`R057`),
            // AND default `ALT+SHIFT` shortcuts not bound on `NSMenuItem` (`LASTCELLCOLOR`, `LASTTEXTCOLOR`, `LASTBORDCOLOR`, `LASTIMAGE`, `SPLITCELL`)
            // so `⌥⇧C/T/B/I` execute their TreeSheets commands instead of typing `"Ç"`, `"ˇ"`, `"ı"`, `"ˆ"`.
            let isCustomBinding = wb.settings.shortcuts.values.contains { !$0.isEmpty && ShortcutManager.combo($0) == comboKey }
            let isNonASCIIPhysicalCmd: Bool = {
                guard hasCmdOrCtrl || hasOpt else { return false }
                guard let raw = event.charactersIgnoringModifiers, let scalar = raw.unicodeScalars.first else { return false }
                // Exclude macOS Private Use Area function/arrow key scalars (`0xF700...0xF8FF`, e.g. Up/Down/Left/Right/PgUp/PgDn/F1-F12)
                // so `⌥+←/→` in inline editing jumps by word and arrow/function keys route cleanly to `MetalCanvasView.handleExplicitShortcut`.
                return scalar.value > 127 && !(0xF700...0xF8FF).contains(scalar.value)
            }()
            let isUnboundAltShiftDefault = !inNativeTextField
                && !hasCmdOrCtrl
                && hasOpt
                && hasShift
                && !ShortcutManager.shouldBindOnMainMenuItem(for: comboKey)
            let isEditingInlineCell = (wb.activeDocument?.editing != nil)
            let isMacBookModernPresetBinding: Bool = {
                guard wb.settings.keymapPreset == .macbookModern,
                      !inNativeTextField else {
                    return false
                }
                // Preserve natural inline text editing for Shift+Backspace (typing uppercase)
                // and Option+[Shift]+Left/Right (word jump & word selection inside a cell).
                if isEditingInlineCell && (
                    comboKey == "SHIFT+BACK"
                    || comboKey == "ALT+LEFT"
                    || comboKey == "ALT+RIGHT"
                    || comboKey == "ALT+SHIFT+LEFT"
                    || comboKey == "ALT+SHIFT+RIGHT"
                ) {
                    return false
                }
                return AppMenuController.macbookModernOverrides.values.contains { ShortcutManager.combo($0) == comboKey }
            }()

            if isCustomBinding || isNonASCIIPhysicalCmd || isUnboundAltShiftDefault || isMacBookModernPresetBinding {
                if let commandID = wb.resolveCommand(forNormalizedShortcut: comboKey) {
                    wb.runCommand(commandID)
                    return (nil, .handledByCustomOrFallbackCommand(commandID))
                }
            }
        }

        // Bypass AppKit's `NSMenu.performKeyEquivalent` flash for unmodified/non-Command function keys
        // (`upstream/src/macos.mm:43-54`, `tscanvas.h:48-55`) when `MetalCanvasView` is the active responder.
        if shouldBypassMacMenuForFunctionKey(event, workbench: wb),
           let activeCanvas = event.window?.firstResponder as? MetalCanvasView {
            activeCanvas.keyDown(with: event)
            return (nil, .bypassedMacMenuToCanvas)
        }

        return (event, .passToAppKit)
    }

    // MARK: - Finder File Opening & Dock Reopen (`application(_:open:)`, `upstream/src/tsapp.h:143-152`)

    func handleOpenURLs(_ urls: [URL]) {
        let fileURLs = urls.filter(\.isFileURL)
        guard !fileURLs.isEmpty else { return }
        guard let wb = workbench, wb.isReady else {
            pendingOpenURLs.append(contentsOf: fileURLs)
            return
        }
        wb.handleExternalOpenURLs(fileURLs)
    }

    private func drainPendingOpenURLs() -> [URL] {
        guard !pendingOpenURLs.isEmpty else { return [] }
        let drained = pendingOpenURLs
        pendingOpenURLs.removeAll()
        return drained
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        handleOpenURLs(urls)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let wb = workbench else { return true }
        return wb.handleDockReopen(hasVisibleWindows: flag)
    }

    // MARK: - Window & Termination Lifecycle (`desktop/window.ts` parity)

    func windowWillMiniaturize(_ notification: Notification) {
        workbench?.isWindowMinimized = true
        workbench?.saveOnDismissIfEnabled()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        workbench?.isWindowMinimized = true
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        guard let wb = workbench else { return }
        wb.isWindowMinimized = false
        if wb.restoreZoomedOnDeminiaturize, let win = window, !win.isZoomed {
            wb.restoreZoomedOnDeminiaturize = false
            win.zoom(nil)
        }
        wb.focusActiveCanvas()
    }

    func windowDidResize(_ notification: Notification) {
        workbench?.saveSession()
    }

    func windowDidMove(_ notification: Notification) {
        workbench?.saveSession()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        workbench?.bumpRevision()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        workbench?.bumpRevision()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let wb = workbench else { return true }
        return wb.handleWindowCloseButton()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let wb = workbench else { return .terminateNow }
        if wb.confirmCloseAllDirtyDocuments() {
            return .terminateNow
        }
        return .terminateCancel
    }

    private func startSingleInstanceIPC(userDataDirectory: URL, workbench wb: WorkbenchState) {
        let ipc = SingleInstanceIPCController(userDataDirectory: userDataDirectory)
        if ipc.startListening(
            onToggleShown: { [weak wb] in
                wb?.toggleWindowVisibility()
            },
            onOpenFiles: { [weak wb] urls in
                _ = wb?.handleExternalOpenURLs(urls)
            }
        ) {
            self.singleInstanceIPC = ipc
        }
    }

    private func installTerminationSignalHandlers() {
        cancelTerminationSignalHandlers()
        for sig in [SIGTERM, SIGINT] {
            Darwin.signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                guard let self else {
                    Darwin.exit(0)
                }
                self.cancelTerminationSignalHandlers()
                self.singleInstanceIPC?.stop()
                self.singleInstanceIPC = nil
                if let mon = self.localKeyMonitor {
                    NSEvent.removeMonitor(mon)
                    self.localKeyMonitor = nil
                }
                self.workbench?.shutdown()
                Darwin.exit(0)
            }
            source.resume()
            terminationSignalSources.append(source)
        }
    }

    private func cancelTerminationSignalHandlers() {
        for source in terminationSignalSources {
            source.cancel()
        }
        terminationSignalSources.removeAll()
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelTerminationSignalHandlers()
        singleInstanceIPC?.stop()
        singleInstanceIPC = nil
        if let mon = localKeyMonitor {
            NSEvent.removeMonitor(mon)
            localKeyMonitor = nil
        }
        workbench?.shutdown()
    }
}
