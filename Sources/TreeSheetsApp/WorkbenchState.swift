import AppKit
import Combine
import CryptoKit
import Foundation
import TreeSheetsCore
import TreeSheetsMetal
import UniformTypeIdentifiers

// MARK: - CLI Launch Configuration

struct LaunchConfiguration: Sendable {
    var userDataDirectory: URL
    var isolated: Bool = false
    var minimized: Bool = false
    var headless: Bool = false
    var startAgentServer: Bool = false
    var agentEndpointFile: URL? = nil
    var initialFiles: [URL] = []

    static func parse(arguments: [String] = Array(CommandLine.arguments.dropFirst())) -> LaunchConfiguration {
        let defaultAppSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("TreeSheets Swift", isDirectory: true)
            ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("TreeSheetsSwift", isDirectory: true)

        var config = LaunchConfiguration(userDataDirectory: defaultAppSupport)
        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            if arg == "-i" || arg == "--isolated" {
                config.isolated = true
            } else if arg == "-m" || arg == "--minimized" {
                config.minimized = true
            } else if arg == "--headless" {
                config.headless = true
                config.minimized = true
            } else if arg == "-a" || arg == "--agent" {
                config.startAgentServer = true
            } else if arg.hasPrefix("--user-data-dir=") {
                let raw = String(arg.dropFirst("--user-data-dir=".count))
                if !raw.isEmpty {
                    config.userDataDirectory = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
                }
            } else if arg == "--user-data-dir", i + 1 < arguments.count {
                i += 1
                let raw = arguments[i]
                if !raw.isEmpty {
                    config.userDataDirectory = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
                }
            } else if arg.hasPrefix("--agent-endpoint=") {
                let raw = String(arg.dropFirst("--agent-endpoint=".count))
                if !raw.isEmpty {
                    config.agentEndpointFile = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
                }
            } else if arg == "--agent-endpoint", i + 1 < arguments.count {
                i += 1
                let raw = arguments[i]
                if !raw.isEmpty {
                    config.agentEndpointFile = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
                }
            } else if arg.hasPrefix("-NSDocumentRevisionsDebugMode") || arg == "-ApplePersistenceIgnoreState" {
                // Skip macOS system flag and its value
                i += 1
            } else if arg.hasPrefix("-psn_") || arg.hasPrefix("-") {
                // Ignore other system flags
            } else {
                let expanded = (arg as NSString).expandingTildeInPath
                let fileURL = URL(fileURLWithPath: expanded).standardizedFileURL
                let ext = fileURL.pathExtension.lowercased()
                if ["cts", "xml", "opml", "csv", "tsv", "txt"].contains(ext) {
                    config.initialFiles.append(fileURL)
                }
            }
            i += 1
        }
        return config
    }
}

// MARK: - Persisted Settings & Session Models

struct WorkbenchSettings: Codable, Equatable, Sendable {
    var viewOptions: ViewOptions = ViewOptions()
    var showToolbar: Bool = true
    var showStatusBar: Bool = true
    var bottomTabs: Bool = false
    var languagePreference: String = ""
    var defaultColumnWidth: Int = 80
    var restrictSearchToView: Bool = false
    var backupOnSave: Bool = true
    var autoSaveRecovery: Bool = true
    var autoReloadFiles: Bool = true
    var saveOnDeactivate: Bool = false
    var minimizeOnClose: Bool = false
    var zoomWheel: Bool = false
    var hoverZoom: Bool = false
    var inverted: Bool = false
    var filterShowRows: Bool = false
    var filterShowSubgrids: Bool = false
    var filterUnion: Bool = false
    var defaultJPEG: Bool = false
    var flatCopy: Bool = false
    var cellColor: UInt32 = 0xffffff
    var textColor: UInt32 = 0x000000
    var borderColor: UInt32 = 0xa0a0a0
    var customColor: UInt32 = 0xffffff
    var lastIconName: String = ""
    var lastLobsterScript: String = "import std\nts.goto_root()\nts.set_status_message(\"Hello from Lobster!\")\n"
    var userScripts: [String] = []
    var templates: [String] = []
    var recentFiles: [String] = []
}

struct PersistedWindowFrame: Codable, Equatable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

struct PersistedSession: Codable, Sendable {
    var openFiles: [String] = []
    var activeFile: String? = nil
    var layout: TabLayout? = nil
    var perFileViews: [String: CellPath] = [:]
    var windowFrame: PersistedWindowFrame? = nil
    var inspectorOpen: Bool = false
}

enum FindPanelMode: String, Equatable, Sendable {
    case find
    case replace
}

// MARK: - Modal Sheet Requests

enum WorkbenchDialog: Identifiable {
    case openEncryptedPassword(fileURL: URL, data: Data, isReload: Bool)
    case setPassword
    case editHyperlink(initialTarget: String, initialInternal: Bool)
    case editNote(initialNote: String)
    case resizeImageInView(currentWidth: Int, minWidth: Int, maxWidth: Int)
    case scaleOrResampleImage(mode: ImageSizePromptMode, initialValue: Int)
    case filterDateRange(from: String, to: String)
    case filterByTag(tags: [String])
    case gridSizePrompt(isSubgrid: Bool)
    case pageSetup(settings: PrintSettings)
    case numberPrompt(kind: NumberPromptKind, currentValue: Int)
    case backgroundColorPrompt(currentColor: UInt32)
    case lobsterScriptRunner(initialCode: String)
    case dirtyReloadConflict(documentID: String, fileURL: URL)

    var id: String {
        switch self {
        case .openEncryptedPassword(let url, _, _): return "openEncrypted:\(url.path)"
        case .setPassword: return "setPassword"
        case .editHyperlink: return "editHyperlink"
        case .editNote: return "editNote"
        case .resizeImageInView: return "resizeImageInView"
        case .scaleOrResampleImage(let mode, _): return "imageSize:\(mode.rawValue)"
        case .filterDateRange: return "filterDateRange"
        case .filterByTag: return "filterByTag"
        case .gridSizePrompt(let sub): return "gridSize:\(sub)"
        case .pageSetup: return "pageSetup"
        case .numberPrompt(let kind, _): return "numberPrompt:\(kind.rawValue)"
        case .backgroundColorPrompt: return "backgroundColorPrompt"
        case .lobsterScriptRunner: return "lobsterScriptRunner"
        case .dirtyReloadConflict(let docID, _): return "dirtyReload:\(docID)"
        }
    }
}

enum ImageSizePromptMode: String, Sendable {
    case viewScalePercent
    case resampleWidth
    case resamplePercent
}

enum NumberPromptKind: String, Sendable {
    case defaultColumnWidth
    case printScaleWidth
}

// MARK: - TreeSheets Classic 41-Color Swatch Palette

enum TreeSheetsPalette {
    static let classicColors: [UInt32] = [
        0xffffff, 0x000000, 0x202020, 0x404040, 0x606060, 0x808080, 0xa0a0a0, 0xc0c0c0, 0xd0d0d0, 0xe0e0e0, 0xe8e8e8,
        0x000080, 0x0000ff, 0x8080ff, 0xc0c0ff, 0xc0c0e0, 0x008000, 0x00ff00, 0x80ff80, 0xc0ffc0, 0xc0e0c0,
        0x800000, 0xff0000, 0xff8080, 0xffc0c0, 0xe0c0c0, 0x800080, 0xff00ff, 0xff80ff, 0xffc0ff, 0xe0c0e0,
        0x008080, 0x00ffff, 0x80ffff, 0xc0ffff, 0xc0e0e0, 0x808000, 0xffff00, 0xffff80, 0xffffc0, 0xe0e0c0
    ]
}

// MARK: - WorkbenchState

@MainActor
final class WorkbenchState: ObservableObject {
    static let structuredPasteboardType = NSPasteboard.PasteboardType("org.treesheets.cts-tile")

    let launchConfig: LaunchConfiguration
    let localization: AppLocalization

    @Published var documents: [SheetDocument] = []
    @Published var tabLayout: TabLayout? = nil
    @Published var activeDocumentID: String = ""
    @Published var revisionToken: Int = 1
    @Published var settings: WorkbenchSettings = WorkbenchSettings()
    @Published var findMode: FindPanelMode? = nil
    @Published var replaceText: String = ""
    @Published var inspectorOpen: Bool = true
    @Published var statusMessage: String = ""
    @Published var activeDialog: WorkbenchDialog? = nil
    @Published var agentServerRunning: Bool = false

    lazy var lobsterEngine = LobsterScriptEngine(workbench: self)
    lazy var agentServer = AgentSocketServer(workbench: self)

    private var documentVariables: [String: [String: Cell]] = [:]
    private var internalClipboard: (changeCount: Int, payload: StructuredClipboard)? = nil
    private var periodicTimer: Timer? = nil
    private var pendingConflictPaths = Set<String>()
    private var sharedMetalRenderer: TreeSheetsMetalRenderer? = nil
    private var isReady: Bool = false
    var isTerminating: Bool = false
    weak var mainWindow: NSWindow? = nil

    init(
        launchConfig: LaunchConfiguration = LaunchConfiguration.parse(),
        localization: AppLocalization? = nil
    ) {
        let resolvedLocalization = localization ?? AppLocalization.shared
        self.launchConfig = launchConfig
        self.localization = resolvedLocalization
        ensureDirectories()
        loadPreferences()
        resolvedLocalization.setLanguage(settings.languagePreference)
    }

    // MARK: - Computed Document & Pane Accessors

    var activeDocument: SheetDocument? {
        if let match = documents.first(where: { $0.id == activeDocumentID }) {
            return match
        }
        return documents.first
    }

    var activeGroup: TabGroup? {
        guard let layout = tabLayout else { return nil }
        if let g = layout.group(containing: activeDocumentID) {
            return g
        }
        return layout.groups.first
    }

    var activeGroupID: String {
        activeGroup?.tabs.first ?? activeDocumentID
    }

    var windowTitle: String {
        guard let doc = activeDocument else {
            return localization.windowTitle(documentName: "", modifiedMark: "")
        }
        let displayName = doc.name.isEmpty ? localization.tr("Untitled") : doc.name
        return localization.windowTitle(documentName: displayName, modifiedMark: doc.modifiedMark)
    }

    func variables(for doc: SheetDocument) -> [String: Cell] {
        documentVariables[doc.id] ?? [:]
    }

    func setVariables(_ vars: [String: Cell], for doc: SheetDocument) {
        documentVariables[doc.id] = vars
    }

    func canvasConfiguration(for doc: SheetDocument) -> CanvasHostConfiguration {
        CanvasHostConfiguration(
            viewOptions: settings.viewOptions,
            zoomWheel: settings.zoomWheel,
            hoverZoom: settings.hoverZoom,
            inverted: settings.inverted,
            defaultColumnWidth: settings.defaultColumnWidth,
            isFocusedPane: doc.id == activeDocument?.id,
            revisionToken: revisionToken
        )
    }

    func bumpRevision(persistSession shouldPersistSession: Bool = false) {
        activeDocument?.maintainView()
        revisionToken &+= 1
        updateWindowTitle()
        if shouldPersistSession {
            saveSession()
        }
    }

    func updateWindowTitle() {
        mainWindow?.title = windowTitle
        if let doc = activeDocument {
            mainWindow?.representedURL = doc.fileURL
            mainWindow?.isDocumentEdited = doc.dirty
        } else {
            mainWindow?.representedURL = nil
            mainWindow?.isDocumentEdited = false
        }
    }

    // MARK: - Startup, Session & Directories

    private var preferencesURL: URL {
        launchConfig.userDataDirectory.appendingPathComponent("preferences.json")
    }

    private var sessionURL: URL {
        launchConfig.userDataDirectory.appendingPathComponent("session.json")
    }

    private var recoveryDirectoryURL: URL {
        launchConfig.userDataDirectory.appendingPathComponent("recovery", isDirectory: true)
    }

    private func ensureDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: launchConfig.userDataDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: recoveryDirectoryURL, withIntermediateDirectories: true)
    }

    private func loadPreferences() {
        guard FileManager.default.isReadableFile(atPath: preferencesURL.path),
              let data = try? Data(contentsOf: preferencesURL),
              let decoded = try? JSONDecoder().decode(WorkbenchSettings.self, from: data) else {
            return
        }
        var sanitized = decoded
        sanitized.viewOptions.search = ""
        self.settings = sanitized
    }

    func savePreferences() {
        var copy = settings
        copy.viewOptions.search = ""
        guard let data = try? JSONEncoder().encode(copy) else { return }
        try? Self.writeDataAtomically(data, to: preferencesURL)
    }

    func bootstrapOnLaunch() {
        guard !isReady else { return }

        var restoredSession: PersistedSession? = nil
        if !launchConfig.isolated,
           FileManager.default.isReadableFile(atPath: sessionURL.path),
           let data = try? Data(contentsOf: sessionURL),
           let decoded = try? JSONDecoder().decode(PersistedSession.self, from: data) {
            restoredSession = decoded
            self.inspectorOpen = decoded.inspectorOpen
        }

        // 1. Restore previous session files (when not isolated)
        if let session = restoredSession {
            for path in session.openFiles {
                let url = URL(fileURLWithPath: path).standardizedFileURL
                guard FileManager.default.isReadableFile(atPath: url.path) else { continue }
                _ = try? openDocument(at: url, password: nil, addToRecent: false)
                if let savedView = session.perFileViews[url.path],
                   let opened = documents.first(where: { $0.fileURL?.standardizedFileURL.path == url.path }),
                   opened.doc.view.isEmpty && !savedView.isEmpty && opened.doc.cell(at: savedView)?.grid != nil {
                    opened.doc.view = savedView
                }
            }
        }

        // 2. Open positional CLI files (taking focus precedence and deduplicating via R093)
        for cliURL in launchConfig.initialFiles {
            do {
                _ = try openDocument(at: cliURL, password: nil, addToRecent: !launchConfig.isolated)
            } catch {
                statusMessage = error.localizedDescription
            }
        }

        // 3. Restore split-pane TabLayout if applicable
        if let savedLayout = restoredSession?.layout, !documents.isEmpty {
            if var mapped = savedLayout.mapped({ filePath in
                self.documents.first(where: { $0.fileURL?.standardizedFileURL.path == filePath })?.id
            }) {
                // Ensure every open document is present in `mapped`
                let finalIncluded = Set(mapped.groups.flatMap(\.tabs))
                let missing = documents.map(\.id).filter { !finalIncluded.contains($0) }
                if !missing.isEmpty, let anchorID = mapped.groups.first?.tabs.first {
                    var updated = mapped
                    for mID in missing {
                        updated = mergeNewTab(mID, intoGroupContaining: anchorID, in: updated)
                    }
                    mapped = updated
                }
                self.tabLayout = mapped
            }
        }

        // 4. Determine active tab
        if let lastCLI = launchConfig.initialFiles.last?.standardizedFileURL.path,
           let cliDoc = documents.first(where: { $0.fileURL?.standardizedFileURL.path == lastCLI }) {
            activateDocument(cliDoc)
        } else if let wantedActive = restoredSession?.activeFile,
                  let restoredDoc = documents.first(where: { $0.fileURL?.standardizedFileURL.path == wantedActive }) {
            activateDocument(restoredDoc)
        } else if let firstDoc = documents.first {
            activateDocument(firstDoc)
        }

        // 5. First launch fallback: open localized interactive tutorial (`tutorial-zh.cts` / `tutorial.cts`)
        if documents.isEmpty {
            let tutorialName = localization.tutorialExampleName(reference: false)
            if (try? openExample(named: tutorialName)) == nil {
                createNewDocument(cols: 10, rows: 10)
            }
        }

        // 6. Start Agent Unix Domain Socket Server if `-a` / `--agent` was passed
        if launchConfig.startAgentServer {
            do {
                try agentServer.start()
                agentServerRunning = true
                if let endpointFile = launchConfig.agentEndpointFile,
                   let sockPath = agentServer.socketPath {
                    try? Self.writeDataAtomically(Data(sockPath.utf8), to: endpointFile)
                }
            } catch {
                statusMessage = "Agent socket error: \(error.localizedDescription)"
            }
        }

        isReady = true
        startPeriodicTimer()
        saveSession()
        bumpRevision()
    }

    func shutdown() {
        isTerminating = true
        periodicTimer?.invalidate()
        periodicTimer = nil
        savePreferences()
        saveSession()
        agentServer.stop()
        agentServerRunning = false
    }

    func saveSession() {
        guard isReady, !launchConfig.isolated else { return }
        var session = PersistedSession()
        session.openFiles = documents.compactMap { $0.fileURL?.standardizedFileURL.path }
        session.activeFile = activeDocument?.fileURL?.standardizedFileURL.path
        session.inspectorOpen = inspectorOpen
        for doc in documents {
            if let path = doc.fileURL?.standardizedFileURL.path {
                session.perFileViews[path] = doc.doc.view
            }
        }
        if let layout = tabLayout {
            session.layout = layout.mapped { docID in
                self.documents.first(where: { $0.id == docID })?.fileURL?.standardizedFileURL.path
            }
        }
        if let win = mainWindow {
            let f = win.frame
            session.windowFrame = PersistedWindowFrame(
                x: Double(f.origin.x),
                y: Double(f.origin.y),
                width: Double(f.size.width),
                height: Double(f.size.height)
            )
        }
        if let data = try? JSONEncoder().encode(session) {
            try? Self.writeDataAtomically(data, to: sessionURL)
        }
    }

    func restoredWindowFrame() -> NSRect? {
        guard !launchConfig.isolated,
              FileManager.default.isReadableFile(atPath: sessionURL.path),
              let data = try? Data(contentsOf: sessionURL),
              let decoded = try? JSONDecoder().decode(PersistedSession.self, from: data),
              let wf = decoded.windowFrame,
              wf.width >= 480, wf.height >= 360 else {
            return nil
        }
        return NSRect(x: wf.x, y: wf.y, width: wf.width, height: wf.height)
    }

    // MARK: - Periodic Auto-Save Recovery & Auto-Reload Timer

    private func startPeriodicTimer() {
        periodicTimer?.invalidate()
        periodicTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handlePeriodicMaintenance()
            }
        }
    }

    func handlePeriodicMaintenance() {
        guard isReady, !isTerminating else { return }
        if settings.autoSaveRecovery {
            performAutoSaveRecoveryCheck(forceInactive: !NSApp.isActive)
        }
        if settings.autoReloadFiles {
            performAutoReloadCheck()
        }
    }

    func recoveryFileURL(for doc: SheetDocument) -> URL {
        let keySource = doc.fileURL?.standardizedFileURL.path ?? doc.id
        let hash = Self.sha256Hex(Data(keySource.utf8)).prefix(32)
        return recoveryDirectoryURL.appendingPathComponent("\(hash).cts")
    }

    func discardRecoveryCopy(for doc: SheetDocument) {
        let url = recoveryFileURL(for: doc)
        try? FileManager.default.removeItem(at: url)
    }

    func performAutoSaveRecoveryCheck(forceInactive: Bool = false) {
        var didUpdateAny = false
        for doc in documents {
            guard doc.recoveryDue(inactive: forceInactive) else { continue }
            do {
                let version = doc.saveVersion
                let bytes = try serializeCTSBytes(for: doc)
                let recURL = recoveryFileURL(for: doc)
                try Self.writeDataAtomically(bytes, to: recURL)
                if let fileURL = doc.fileURL, doc.doc.autoExport != 0 {
                    try? writeAutoExportCompanions(for: doc, alongside: fileURL)
                }
                doc.markWritten(version, recovery: true)
                didUpdateAny = true
            } catch {
                statusMessage = "\(doc.name): \(error.localizedDescription)"
            }
        }
        if didUpdateAny {
            bumpRevision()
        }
    }

    func performAutoReloadCheck() {
        guard activeDialog == nil else { return }
        for doc in documents {
            guard let fileURL = doc.fileURL?.standardizedFileURL,
                  fileURL.pathExtension.lowercased() == "cts",
                  FileManager.default.isReadableFile(atPath: fileURL.path) else {
                continue
            }
            guard let diskData = try? Data(contentsOf: fileURL) else { continue }
            let currentDigest = Self.sha256Hex(diskData)
            guard let knownDigest = doc.diskDigest, currentDigest != knownDigest else {
                continue
            }

            if doc.dirty {
                guard !pendingConflictPaths.contains(fileURL.path) else { continue }
                pendingConflictPaths.insert(fileURL.path)
                if launchConfig.headless {
                    // In headless mode, keep local edits without blocking on modal UI
                    doc.diskDigest = currentDigest
                    pendingConflictPaths.remove(fileURL.path)
                } else {
                    activeDialog = .dirtyReloadConflict(documentID: doc.id, fileURL: fileURL)
                }
                break
            } else {
                reloadDocumentFromDisk(doc, fileURL: fileURL, diskData: diskData, digest: currentDigest)
            }
        }
    }

    func resolveDirtyReloadConflict(documentID: String, fileURL: URL, reloadFromDisk: Bool) {
        pendingConflictPaths.remove(fileURL.standardizedFileURL.path)
        guard let doc = documents.first(where: { $0.id == documentID }),
              let diskData = try? Data(contentsOf: fileURL) else {
            return
        }
        let digest = Self.sha256Hex(diskData)
        if reloadFromDisk {
            reloadDocumentFromDisk(doc, fileURL: fileURL, diskData: diskData, digest: digest)
        } else {
            doc.diskDigest = digest
            bumpRevision()
        }
    }

    private func reloadDocumentFromDisk(_ doc: SheetDocument, fileURL: URL, diskData: Data, digest: String) {
        do {
            let hdr = try TreeSheetsCTS.header(diskData)
            if hdr.encrypted {
                activeDialog = .openEncryptedPassword(fileURL: fileURL, data: diskData, isReload: true)
                return
            }
            let previousView = doc.doc.view
            let reloadedSheet = try TreeSheetsCTS.readCTS(diskData)
            doc.finish(cancel: true)
            doc.doc = reloadedSheet
            if doc.doc.view.isEmpty && !previousView.isEmpty && doc.doc.cell(at: previousView)?.grid != nil {
                doc.doc.view = previousView
            }
            doc.maintainView()
            doc.diskDigest = digest
            doc.saved = doc.saveVersion
            doc.markWritten(doc.saveVersion, recovery: false)
            discardRecoveryCopy(for: doc)
            statusMessage = localization.tr("File has been re-loaded because of modifications of another program / computer")
            bumpRevision()
        } catch {
            statusMessage = "\(doc.name): \(error.localizedDescription)"
            bumpRevision()
        }
    }

    // MARK: - Tab & Split-Pane Management

    private func mergeNewTab(_ newTabID: String, intoGroupContaining anchorID: String, in layout: TabLayout) -> TabLayout {
        switch layout {
        case .group(var g):
            if g.tabs.contains(anchorID) && !g.tabs.contains(newTabID) {
                g.tabs.append(newTabID)
                g.selected = newTabID
            }
            return .group(g)
        case .split(let axis, let frac, let first, let second):
            return .split(
                axis: axis,
                fraction: frac,
                first: mergeNewTab(newTabID, intoGroupContaining: anchorID, in: first),
                second: mergeNewTab(newTabID, intoGroupContaining: anchorID, in: second)
            )
        }
    }

    func addDocument(_ doc: SheetDocument, insertFirst: Bool = false, activate: Bool = true) {
        let prevActiveID = activeDocument?.id
        if insertFirst {
            documents.insert(doc, at: 0)
        } else {
            documents.append(doc)
        }

        if let currentLayout = tabLayout, let anchor = prevActiveID, currentLayout.group(containing: anchor) != nil {
            tabLayout = mergeNewTab(doc.id, intoGroupContaining: anchor, in: currentLayout)
        } else if let currentLayout = tabLayout, let firstAnchor = currentLayout.groups.first?.tabs.first {
            tabLayout = mergeNewTab(doc.id, intoGroupContaining: firstAnchor, in: currentLayout)
        } else {
            tabLayout = .singleGroup(doc.id)
        }

        if activate {
            activateDocument(doc)
        } else {
            bumpRevision(persistSession: true)
        }
    }

    func activateDocument(_ doc: SheetDocument) {
        if let current = activeDocument, current.id != doc.id {
            current.finish()
        }
        activeDocumentID = doc.id
        if let layout = tabLayout {
            tabLayout = layout.selectTab(doc.id)
        } else {
            tabLayout = .singleGroup(doc.id)
        }
        bumpRevision(persistSession: true)
    }

    func activateTab(id: String) {
        guard let doc = documents.first(where: { $0.id == id }) else { return }
        activateDocument(doc)
    }

    func moveTab(_ id: String, to targetID: String, position: TabDropPosition) {
        guard let layout = tabLayout else { return }
        tabLayout = layout.moveTab(id, to: targetID, position: position)
        activateTab(id: id)
    }

    func resizeSplit(at splitPath: [Int], fraction: Double) {
        guard let layout = tabLayout else { return }
        tabLayout = layout.resizeSplit(at: splitPath, fraction: fraction)
        bumpRevision(persistSession: true)
    }

    func splitActivePane(axis: SplitAxis) {
        guard let active = activeDocument, let layout = tabLayout else { return }
        if let group = layout.group(containing: active.id), group.tabs.count >= 2 {
            let remaining = group.tabs.first(where: { $0 != active.id }) ?? group.tabs[0]
            let pos: TabDropPosition = (axis == .x) ? .right : .bottom
            tabLayout = layout.moveTab(active.id, to: remaining, position: pos)
            activateDocument(active)
        } else {
            let newDoc = SheetDocument(
                doc: Sheet.makeEmpty(cols: 10, rows: 10, defaultWidth: settings.defaultColumnWidth),
                name: ""
            )
            documents.append(newDoc)
            tabLayout = layout.split(targetTabId: active.id, newTabId: newDoc.id, axis: axis)
            activateDocument(newDoc)
        }
    }

    func closeActiveSplitPane() {
        guard let layout = tabLayout, layout.groups.count > 1,
              let active = activeDocument,
              let currentGroup = layout.group(containing: active.id) else {
            return
        }
        let otherGroup = layout.groups.first(where: { $0 != currentGroup })
        guard let targetAnchor = otherGroup?.selected, !targetAnchor.isEmpty else { return }
        var updated = layout
        for tabID in currentGroup.tabs {
            updated = updated.moveTab(tabID, to: targetAnchor, position: .end)
        }
        tabLayout = updated.selectTab(active.id)
        bumpRevision(persistSession: true)
    }

    @discardableResult
    func createNewDocument(cols: Int = 10, rows: Int = 10) -> SheetDocument {
        let clampedCols = max(1, min(250, cols))
        let clampedRows = max(1, min(250, rows))
        let doc = SheetDocument(
            doc: Sheet.makeEmpty(cols: clampedCols, rows: clampedRows, defaultWidth: settings.defaultColumnWidth),
            name: ""
        )
        addDocument(doc, insertFirst: false, activate: true)
        return doc
    }

    // MARK: - Open, Save, Recovery & Encryption Operations

    @discardableResult
    func openDocument(
        at rawURL: URL,
        password: String? = nil,
        asTemplate: Bool = false,
        addToRecent: Bool = true
    ) throws -> SheetDocument? {
        let fileURL = rawURL.standardizedFileURL

        // Deduplicate already-open file path (`R093`)
        if !asTemplate,
           let existing = documents.first(where: { $0.fileURL?.standardizedFileURL.path == fileURL.path }) {
            activateDocument(existing)
            return existing
        }

        let ext = fileURL.pathExtension.lowercased()
        let rawData = try Data(contentsOf: fileURL)

        if ["xml", "opml", "csv", "tsv", "txt"].contains(ext) {
            return try importExchangeData(rawData, fileExtension: ext, sourceName: fileURL.lastPathComponent)
        }

        var workingData = rawData
        var usedRecovery = false
        let potentialRecoveryURL: URL = {
            let hash = Self.sha256Hex(Data(fileURL.path.utf8)).prefix(32)
            return recoveryDirectoryURL.appendingPathComponent("\(hash).cts")
        }()

        if !asTemplate && !launchConfig.headless && password == nil && FileManager.default.isReadableFile(atPath: potentialRecoveryURL.path) {
            let alert = NSAlert()
            alert.messageText = localization.tr("Recovery File Found")
            alert.informativeText = localization
                .tr("A newer auto-save recovery copy exists for \"%s\". Load the recovery copy?")
                .replacingOccurrences(of: "%s", with: fileURL.lastPathComponent)
            alert.addButton(withTitle: localization.tr("Load Recovery Copy"))
            alert.addButton(withTitle: localization.tr("Open Disk File"))
            if alert.runModal() == .alertFirstButtonReturn,
               let recBytes = try? Data(contentsOf: potentialRecoveryURL) {
                workingData = recBytes
                usedRecovery = true
            }
        }

        let hdr = try TreeSheetsCTS.header(workingData)
        var derivedProtection: CTSProtection? = nil
        if hdr.encrypted {
            if let password {
                let decrypted = try TreeSheetsEncryption.unprotect(encryptedData: workingData, password: password)
                workingData = decrypted.data
                derivedProtection = decrypted.protection
            } else if launchConfig.headless {
                throw TreeSheetsError.passwordRequired
            } else {
                activeDialog = .openEncryptedPassword(fileURL: fileURL, data: workingData, isReload: false)
                return nil
            }
        }

        let sheet = try TreeSheetsCTS.readCTS(workingData)
        let doc = SheetDocument(
            doc: sheet,
            name: asTemplate ? "" : fileURL.lastPathComponent,
            fileURL: asTemplate ? nil : fileURL
        )
        doc.protection = derivedProtection
        doc.diskDigest = asTemplate ? nil : Self.sha256Hex(rawData)
        if usedRecovery {
            doc.saved = nil
            doc.markWritten(doc.saveVersion, recovery: true)
        }

        addDocument(doc, insertFirst: false, activate: true)
        if addToRecent && !asTemplate {
            recordRecentFile(fileURL)
        }
        statusMessage = "\(localization.tr("Loaded")) \(fileURL.lastPathComponent)"
        bumpRevision(persistSession: true)
        return doc
    }

    func completeEncryptedOpen(fileURL: URL, encryptedData: Data, password: String, isReload: Bool) throws {
        let decrypted = try TreeSheetsEncryption.unprotect(encryptedData: encryptedData, password: password)
        let sheet = try TreeSheetsCTS.readCTS(decrypted.data)
        if isReload, let existing = documents.first(where: { $0.fileURL?.standardizedFileURL.path == fileURL.standardizedFileURL.path }) {
            existing.finish(cancel: true)
            existing.doc = sheet
            existing.protection = decrypted.protection
            existing.diskDigest = Self.sha256Hex(encryptedData)
            existing.saved = existing.saveVersion
            existing.markWritten(existing.saveVersion, recovery: false)
            discardRecoveryCopy(for: existing)
            bumpRevision()
            return
        }
        let doc = SheetDocument(doc: sheet, name: fileURL.lastPathComponent, fileURL: fileURL.standardizedFileURL)
        doc.protection = decrypted.protection
        doc.diskDigest = Self.sha256Hex(encryptedData)
        addDocument(doc, insertFirst: false, activate: true)
        recordRecentFile(fileURL)
        statusMessage = "\(localization.tr("Loaded")) \(fileURL.lastPathComponent)"
        bumpRevision(persistSession: true)
    }

    @discardableResult
    func openExample(named relativeName: String) throws -> SheetDocument {
        if let existing = documents.first(where: { $0.fileURL == nil && $0.name == (relativeName as NSString).lastPathComponent }) {
            activateDocument(existing)
            return existing
        }
        guard let url = AppResources.exampleURL(named: relativeName) else {
            throw TreeSheetsError.corruptedFile("Cannot open example \(relativeName)")
        }
        let data = try Data(contentsOf: url)
        let sheet = try TreeSheetsCTS.readCTS(data)
        let doc = SheetDocument(doc: sheet, name: url.lastPathComponent, fileURL: nil)
        addDocument(doc, insertFirst: false, activate: true)
        statusMessage = "\(localization.tr("Loaded")) \(url.lastPathComponent)"
        bumpRevision()
        return doc
    }

    func serializeCTSBytes(for doc: SheetDocument) throws -> Data {
        let sheetToSave = doc.sheetForSave()
        let rawCTS = try TreeSheetsCTS.writeCTS(sheetToSave)
        if let protection = doc.protection {
            return try TreeSheetsEncryption.protect(ctsData: rawCTS, protection: protection)
        }
        return rawCTS
    }

    @discardableResult
    func saveDocument(_ doc: SheetDocument, saveAs: Bool = false, explicitURL: URL? = nil, keepEditing: Bool = false) -> Bool {
        if !keepEditing {
            doc.finish()
        }
        var targetURL: URL? = explicitURL ?? (saveAs ? nil : doc.fileURL)
        if targetURL == nil {
            guard !launchConfig.headless else { return false }
            let panel = NSSavePanel()
            panel.title = localization.tr("Save As…")
            panel.allowedContentTypes = [UTType(filenameExtension: "cts") ?? .data]
            let fallbackName = doc.name.isEmpty ? "untitled.cts" : (doc.name.lowercased().hasSuffix(".cts") ? doc.name : "\(doc.name).cts")
            panel.nameFieldStringValue = fallbackName
            guard panel.runModal() == .OK, let chosen = panel.url else {
                return false
            }
            targetURL = chosen
        }

        guard var destination = targetURL?.standardizedFileURL else { return false }
        if destination.pathExtension.isEmpty {
            destination = destination.appendingPathExtension("cts")
        }

        do {
            let version = doc.saveVersion
            let bytes = try serializeCTSBytes(for: doc)
            try writeCTSFileAtomically(bytes, to: destination, createBackup: settings.backupOnSave)
            discardRecoveryCopy(for: doc)

            doc.fileURL = destination
            doc.name = destination.lastPathComponent
            doc.diskDigest = Self.sha256Hex(bytes)
            doc.markWritten(version, recovery: false)
            recordRecentFile(destination)

            var companionError: String? = nil
            if doc.doc.autoExport != 0 {
                do {
                    try writeAutoExportCompanions(for: doc, alongside: destination)
                } catch {
                    companionError = error.localizedDescription
                }
            }

            if let companionError {
                statusMessage = "\(localization.tr("Saved")) \(doc.name) · \(localization.tr("Export failed")): \(companionError)"
            } else {
                statusMessage = "\(localization.tr("Saved")) \(doc.name)"
            }
            bumpRevision(persistSession: true)
            return true
        } catch {
            statusMessage = error.localizedDescription
            bumpRevision()
            return false
        }
    }

    private func writeCTSFileAtomically(_ bytes: Data, to destination: URL, createBackup: Bool) throws {
        let fm = FileManager.default
        let dir = destination.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        if fm.fileExists(atPath: destination.path), destination.pathExtension.lowercased() == "cts" {
            let bakURL = destination.deletingPathExtension().appendingPathExtension("bak")
            let newIsEncrypted = (bytes.count >= 6 && bytes[4] >= 30 && bytes[5] == 1)
            var oldIsEncrypted = false
            if let prevHead = try? FileHandle(forReadingFrom: destination).read(upToCount: 6),
               prevHead.count >= 6, prevHead[4] >= 30, prevHead[5] == 1 {
                oldIsEncrypted = true
            }
            // Never leave an unencrypted .bak behind when encrypting a file!
            if newIsEncrypted && !oldIsEncrypted {
                try? fm.removeItem(at: bakURL)
            } else if createBackup {
                try? fm.removeItem(at: bakURL)
                try? fm.copyItem(at: destination, to: bakURL)
            }
        }

        try Self.writeDataAtomically(bytes, to: destination)
    }

    private func writeAutoExportCompanions(for doc: SheetDocument, alongside ctsURL: URL) throws {
        let flags = doc.doc.autoExport
        guard (flags & 7) != 0 else { return }
        let sheet = doc.sheetForSave()
        let evaluated = TreeSheetsFormulas.evaluateAll(in: sheet, variables: variables(for: doc))
        let baseStem = ctsURL.deletingPathExtension()

        if (flags & 3) != 0 {
            let mode: HTMLExportMode = ((flags & 3) == 1) ? .tableWithExternalImages : .table
            let htmlOut = TreeSheetsHTML.exportHTML(
                doc: sheet,
                view: [],
                mode: mode,
                evaluated: evaluated,
                settings: HTMLSettings(
                    font: settings.viewOptions.font,
                    fixedFont: settings.viewOptions.fixedFont,
                    filename: ctsURL.lastPathComponent
                )
            )
            let htmlURL = baseStem.appendingPathExtension("html")
            try writeHTMLExport(htmlOut, to: htmlURL)
        }

        if (flags & 4) != 0 {
            let pdfData = try TreeSheetsVectorPDFRenderer.renderPDF(
                sheet: sheet,
                options: settings.viewOptions,
                settings: nil,
                filter: doc.filtered,
                formulaResults: evaluated
            )
            let pdfURL = baseStem.appendingPathExtension("pdf")
            try Self.writeDataAtomically(pdfData, to: pdfURL)
        }
    }

    func saveOnWindowDeactivateIfEnabled() {
        guard settings.saveOnDeactivate, !isTerminating else { return }
        for doc in documents where doc.dirty && doc.fileURL != nil {
            _ = saveDocument(doc, saveAs: false, explicitURL: doc.fileURL, keepEditing: true)
        }
    }

    @discardableResult
    func closeDocument(_ doc: SheetDocument, allowQuitOrTutorialFallback: Bool = true) -> Bool {
        doc.finish()
        if doc.dirty && !launchConfig.headless {
            activateDocument(doc)
            let alert = NSAlert()
            let displayName = doc.name.isEmpty ? localization.tr("Untitled") : doc.name
            alert.messageText = localization
                .tr("Save changes to \"%s\" before closing?")
                .replacingOccurrences(of: "%s", with: displayName)
            alert.informativeText = localization.tr("Your changes will be lost if you don't save them.")
            alert.addButton(withTitle: localization.tr("Save"))
            alert.addButton(withTitle: localization.tr("Don't Save"))
            alert.addButton(withTitle: localization.tr("Cancel"))
            let response = alert.runModal()
            if response == .alertThirdButtonReturn {
                return false
            }
            if response == .alertFirstButtonReturn {
                if !saveDocument(doc) {
                    return false
                }
            }
        }

        discardRecoveryCopy(for: doc)
        documentVariables.removeValue(forKey: doc.id)

        let wasActive = (activeDocument?.id == doc.id)
        let owningGroupBefore = tabLayout?.group(containing: doc.id)
        if let idx = documents.firstIndex(where: { $0.id == doc.id }) {
            documents.remove(at: idx)
        }
        tabLayout = tabLayout?.closeTab(doc.id)

        if documents.isEmpty {
            if allowQuitOrTutorialFallback {
                let tutorialName = localization.tutorialExampleName(reference: false)
                if (try? openExample(named: tutorialName)) == nil {
                    createNewDocument(cols: 10, rows: 10)
                }
            }
            return true
        }

        if wasActive {
            if let oldGroup = owningGroupBefore,
               let survivingInGroup = tabLayout?.groups.first(where: { g in oldGroup.tabs.contains(where: { g.tabs.contains($0) }) })?.selected,
               let nextDoc = documents.first(where: { $0.id == survivingInGroup }) {
                activateDocument(nextDoc)
            } else if let firstSelected = tabLayout?.groups.first?.selected,
                      let nextDoc = documents.first(where: { $0.id == firstSelected }) {
                activateDocument(nextDoc)
            } else if let fallback = documents.first {
                activateDocument(fallback)
            }
        } else {
            bumpRevision(persistSession: true)
        }
        return true
    }

    func confirmCloseAllDirtyDocuments() -> Bool {
        if launchConfig.headless {
            return true
        }
        saveOnWindowDeactivateIfEnabled()
        for doc in documents {
            doc.finish()
            guard doc.dirty else { continue }
            activateDocument(doc)
            let alert = NSAlert()
            let displayName = doc.name.isEmpty ? localization.tr("Untitled") : doc.name
            alert.messageText = localization
                .tr("Save changes to \"%s\" before closing?")
                .replacingOccurrences(of: "%s", with: displayName)
            alert.informativeText = localization.tr("Your changes will be lost if you don't save them.")
            alert.addButton(withTitle: localization.tr("Save"))
            alert.addButton(withTitle: localization.tr("Don't Save"))
            alert.addButton(withTitle: localization.tr("Cancel"))
            let response = alert.runModal()
            if response == .alertThirdButtonReturn {
                return false
            }
            if response == .alertFirstButtonReturn {
                if !saveDocument(doc) {
                    return false
                }
            } else {
                discardRecoveryCopy(for: doc)
            }
        }
        return true
    }

    private func recordRecentFile(_ url: URL) {
        let path = url.standardizedFileURL.path
        guard path.lowercased().hasSuffix(".cts") else { return }
        settings.recentFiles.removeAll { $0 == path }
        settings.recentFiles.insert(path, at: 0)
        if settings.recentFiles.count > 12 {
            settings.recentFiles = Array(settings.recentFiles.prefix(12))
        }
        savePreferences()
    }

    // MARK: - Import, Export & Native macOS Printing

    @discardableResult
    func importExchangeFile(at url: URL, commandID: String? = nil) throws -> SheetDocument {
        let data = try Data(contentsOf: url)
        return try importExchangeData(
            data,
            fileExtension: url.pathExtension.lowercased(),
            commandID: commandID,
            sourceName: url.deletingPathExtension().lastPathComponent
        )
    }

    @discardableResult
    func importExchangeData(
        _ data: Data,
        fileExtension: String,
        commandID: String? = nil,
        sourceName: String = ""
    ) throws -> SheetDocument {
        let sheet: Sheet
        let cmd = commandID ?? ""
        if cmd == "IMPXML" || cmd == "IMPXMLA" || cmd == "IMPOPML" || fileExtension == "xml" || fileExtension == "opml" {
            sheet = try TreeSheetsExchange.fromXML(data: data, includeAttributes: cmd == "IMPXMLA")
        } else if cmd == "IMPTXTI" || (cmd.isEmpty && fileExtension == "txt") {
            var s = Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: settings.defaultColumnWidth)
            s.root.grid = try TreeSheetsExchange.indented(data: data)
            sheet = s
        } else {
            let sep: Character
            if cmd == "IMPTXTS" {
                sep = ";"
            } else if cmd == "IMPTXTT" || fileExtension == "tsv" {
                sep = "\t"
            } else {
                sep = ","
            }
            var s = Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: settings.defaultColumnWidth)
            s.root.grid = try TreeSheetsExchange.delimited(data: data, separator: sep)
            sheet = s
        }

        let imported = SheetDocument(doc: sheet, name: sourceName.isEmpty ? "" : "\(sourceName).cts", fileURL: nil)
        imported.saved = nil
        addDocument(imported, insertFirst: false, activate: true)
        statusMessage = "\(localization.tr("Loaded")) \(sourceName)"
        bumpRevision()
        return imported
    }

    func exportDocument(_ doc: SheetDocument, commandID: String, destinationURL explicitURL: URL? = nil) throws -> URL? {
        doc.finish()
        let extMap: [String: String] = [
            "EXPHTMLTE": "html",
            "EXPHTMLTI": "html",
            "EXPHTMLT": "html",
            "EXPHTMLB": "html",
            "EXPHTMLO": "html",
            "EXPPDF": "pdf",
            "EXPIMAGE": "png",
            "EXPXML": "xml",
            "EXPCSV": "csv",
            "EXPTSV": "tsv",
            "EXPTEXT": "txt",
            "EXPMD": "md",
            "EXPJSON": "json"
        ]
        let fileExt = extMap[commandID] ?? "html"
        var targetURL = explicitURL
        if targetURL == nil {
            guard !launchConfig.headless else { return nil }
            let panel = NSSavePanel()
            let stem = (doc.name as NSString).deletingPathExtension
            let defaultBase = stem.isEmpty ? "untitled" : stem
            panel.nameFieldStringValue = "\(defaultBase).\(fileExt)"
            if let ut = UTType(filenameExtension: fileExt) {
                panel.allowedContentTypes = [ut]
            }
            guard panel.runModal() == .OK, let chosen = panel.url else {
                return nil
            }
            targetURL = chosen
        }
        guard let dest = targetURL?.standardizedFileURL else { return nil }
        let evaluated = doc.evaluatedFormulas(variables: variables(for: doc))
        let viewPath = doc.doc.view
        let viewCell = doc.doc.cell(at: viewPath) ?? doc.doc.root

        switch commandID {
        case "EXPHTMLTE", "EXPHTMLTI", "EXPHTMLT", "EXPHTMLB", "EXPHTMLO":
            let out = TreeSheetsHTML.exportHTML(
                doc: doc.doc,
                view: viewPath,
                mode: commandID,
                evaluated: evaluated,
                settings: HTMLSettings(
                    font: settings.viewOptions.font,
                    fixedFont: settings.viewOptions.fixedFont,
                    filename: doc.fileURL?.lastPathComponent ?? doc.name
                )
            )
            try writeHTMLExport(out, to: dest)

        case "EXPPDF":
            let pdfData = try renderVectorPDFData(for: doc, usePrintSettings: false)
            try Self.writeDataAtomically(pdfData, to: dest)

        case "EXPIMAGE":
            let pngData = try renderRetinaPNGData(for: doc, scale: 2.0)
            try Self.writeDataAtomically(pngData, to: dest)

        case "EXPXML":
            let xmlText = TreeSheetsExchange.xml(viewCell, depth: 0, includeHeader: true)
            try Self.writeDataAtomically(Data(xmlText.utf8), to: dest)

        case "EXPCSV", "EXPTSV":
            let sep: Character = (commandID == "EXPCSV") ? "," : "\t"
            let outText: String
            if let g = viewCell.grid {
                outText = TreeSheetsExchange.csv(g, separator: sep, gridPath: viewPath, evaluated: evaluated) + "\n"
            } else {
                let val = evaluated[viewPath] ?? viewCell.text
                outText = "\"\(val.replacingOccurrences(of: "\"", with: "\"\""))\"\n"
            }
            try Self.writeDataAtomically(Data(outText.utf8), to: dest)

        case "EXPTEXT":
            let txt = TreeSheetsExchange.plain(viewCell, depth: 0, path: viewPath, evaluated: evaluated)
            try Self.writeDataAtomically(Data(txt.utf8), to: dest)

        case "EXPMD":
            let md = TreeSheetsExchange.exportMarkdown(doc.doc, view: viewPath, evaluated: evaluated)
            try Self.writeDataAtomically(Data(md.utf8), to: dest)

        case "EXPJSON":
            let json = try TreeSheetsExchange.exportJSON(doc.doc, view: viewPath, evaluated: evaluated)
            try Self.writeDataAtomically(Data(json.utf8), to: dest)

        default:
            throw TreeSheetsError.invalidDimensions("Unsupported export format \(commandID)")
        }

        statusMessage = "\(localization.tr("Exported")) \(dest.lastPathComponent)"
        bumpRevision()
        return dest
    }

    private func writeHTMLExport(_ result: HTMLExportResult, to htmlURL: URL) throws {
        let dir = htmlURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for pic in result.images {
            let picName = TreeSheetsPictures.pictureName(pic)
            let picURL = dir.appendingPathComponent(picName)
            if picURL.standardizedFileURL.path != htmlURL.standardizedFileURL.path {
                try Self.writeDataAtomically(pic.bytes, to: picURL)
            }
        }
        try Self.writeDataAtomically(Data(result.page.utf8), to: htmlURL)
    }

    func renderVectorPDFData(for doc: SheetDocument, usePrintSettings: Bool = false) throws -> Data {
        let evaluated = doc.evaluatedFormulas(variables: variables(for: doc))
        return try TreeSheetsVectorPDFRenderer.renderPDF(
            sheet: doc.doc,
            options: settings.viewOptions,
            settings: usePrintSettings ? doc.printing : nil,
            filter: doc.filtered,
            formulaResults: evaluated
        )
    }

    func renderRetinaPNGData(for doc: SheetDocument, scale: CGFloat = 2.0, cropPath: CellPath? = nil) throws -> Data {
        if sharedMetalRenderer == nil {
            sharedMetalRenderer = try TreeSheetsMetalRenderer()
        }
        guard let renderer = sharedMetalRenderer else {
            throw TreeSheetsError.corruptedFile("Metal renderer unavailable.")
        }
        let evaluated = doc.evaluatedFormulas(variables: variables(for: doc))
        var cleanOpts = settings.viewOptions
        let layoutRoot = TreeSheetsLayout.layout(
            sheet: doc.doc,
            options: cleanOpts,
            filter: doc.filtered,
            formulaResults: evaluated
        )
        cleanOpts.search = ""

        let viewportSize: CGSize
        let camera: CanvasCamera
        if let cropPath,
           !cropPath.isEmpty,
           cropPath != doc.doc.view,
           let subBox = TreeSheetsLayout.box(for: cropPath, in: layoutRoot) {
            viewportSize = CGSize(width: max(1.0, ceil(subBox.w)), height: max(1.0, ceil(subBox.h)))
            camera = CanvasCamera(panX: -subBox.x, panY: -subBox.y, zoom: 1.0)
        } else {
            let fullSize = TreeSheetsLayout.documentSize(for: layoutRoot)
            viewportSize = CGSize(width: max(1.0, ceil(fullSize.width)), height: max(1.0, ceil(fullSize.height)))
            camera = CanvasCamera(panX: 0.0, panY: 0.0, zoom: 1.0)
        }

        var exportSheet = doc.doc
        exportSheet.selection = nil

        let scene = CanvasRenderScene(
            sheet: exportSheet,
            layoutRoot: layoutRoot,
            options: cleanOpts,
            viewportSize: viewportSize,
            contentsScale: scale,
            camera: camera
        )
        return try renderer.renderPNGData(scene: scene)
    }

    func printActiveDocument() {
        guard let doc = activeDocument, !launchConfig.headless else { return }
        do {
            let pdfData = try renderVectorPDFData(for: doc, usePrintSettings: true)
            guard let provider = CGDataProvider(data: pdfData as CFData),
                  let cgPDF = CGPDFDocument(provider),
                  let page = cgPDF.page(at: 1) else {
                return
            }
            let box = page.getBoxRect(.mediaBox)
            let printView = VectorPDFPrintView(frame: box, pdfPage: page)
            let printInfo = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
            printInfo.paperSize = box.size
            printInfo.orientation = doc.printing.landscape ? .landscape : .portrait
            printInfo.leftMargin = 0
            printInfo.rightMargin = 0
            printInfo.topMargin = 0
            printInfo.bottomMargin = 0
            printInfo.horizontalPagination = .fit
            printInfo.verticalPagination = .fit

            let op = NSPrintOperation(view: printView, printInfo: printInfo)
            op.showsPrintPanel = true
            op.showsProgressPanel = true
            if let win = mainWindow {
                op.runModal(for: win, delegate: nil, didRun: nil, contextInfo: nil)
            } else {
                op.run()
            }
        } catch {
            statusMessage = error.localizedDescription
            bumpRevision()
        }
    }

    // MARK: - System Clipboard (`NSPasteboard.general`) (`R006`, `R026`, `R027`, `R068`, `R070`)

    func copyOrCutToSystemPasteboard(doc: SheetDocument, mode: CopyMode, isCut: Bool) throws {
        let evaluated = doc.evaluatedFormulas(variables: variables(for: doc))
        var flatClosure: ((Cell, CellPath) -> Bool)? = nil
        if settings.flatCopy {
            let rootBox = TreeSheetsLayout.layout(
                sheet: doc.doc,
                options: settings.viewOptions,
                filter: doc.filtered,
                formulaResults: evaluated
            )
            flatClosure = { _, path in
                guard let b = TreeSheetsLayout.box(for: path, in: rootBox) else { return true }
                return b.tiny || b.filtered
            }
        }

        let clip = isCut
            ? try doc.cutSelection(mode: mode, viewOptions: settings.viewOptions, variables: variables(for: doc), flatHidden: flatClosure)
            : try doc.copySelection(mode: mode, viewOptions: settings.viewOptions, variables: variables(for: doc), flatHidden: flatClosure)

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(clip.text, forType: .string)
        if !clip.htmlFragment.isEmpty {
            pb.setString(clip.htmlFragment, forType: .html)
        }
        if let ctsTile = try? TreeSheetsCTS.writeCTS(clip.sheet) {
            pb.setData(ctsTile, forType: Self.structuredPasteboardType)
        }
        internalClipboard = (changeCount: pb.changeCount, payload: clip)
    }

    func pasteFromSystemPasteboard(doc: SheetDocument, commandID: String) throws {
        let pb = NSPasteboard.general

        if commandID == "PASTESTYLE" {
            if let internalClip = internalClipboard, internalClip.changeCount == pb.changeCount {
                try doc.pasteStyle(from: internalClip.payload.sheet)
                return
            }
            if let tileData = pb.data(forType: Self.structuredPasteboardType),
               let tileSheet = try? TreeSheetsCTS.readCTS(tileData) {
                try doc.pasteStyle(from: tileSheet)
                return
            }
            throw TreeSheetsError.invalidDimensions("No style to paste.")
        }

        let forceTable = (commandID == "PASTETSV")
        let forcePlain = (commandID == "PASTETEXT")

        if !forceTable && !forcePlain {
            if let internalClip = internalClipboard, internalClip.changeCount == pb.changeCount {
                try doc.pasteSheet(internalClip.payload.sheet)
                return
            }
            if let tileData = pb.data(forType: Self.structuredPasteboardType),
               let tileSheet = try? TreeSheetsCTS.readCTS(tileData) {
                try doc.pasteSheet(tileSheet)
                return
            }
            // External image pasteboard support (`R068`: PNG or TIFF)
            if let imageBytes = pb.data(forType: .png) ?? pb.data(forType: .tiff) {
                let pic = try makePicture(fromImageData: imageBytes)
                doc.putPicture(pic)
                return
            }
        }

        if let str = pb.string(forType: .string), !str.isEmpty {
            try doc.paste(text: str, forceTable: forceTable)
        }
    }

    func makePicture(fromImageData imageBytes: Data) throws -> TreeSheetsCore.Picture {
        let bytes = [UInt8](imageBytes)
        let isPNG = bytes.count >= 8 && bytes.prefix(8).elementsEqual([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
        let isJPEG = bytes.count >= 3 && bytes[0] == 0xff && bytes[1] == 0xd8 && bytes[2] == 0xff

        if isPNG && !settings.defaultJPEG {
            let pic = TreeSheetsCore.Picture(format: .png, scale: 1.0, bytes: imageBytes)
            let (w, h) = TreeSheetsPictures.pixels(pic)
            if w > 0 && h > 0 { return pic }
        }
        if isJPEG {
            let rgba = try TreeSheetsImageResampler.decodeRGBA(imageBytes)
            let outFmt: PictureFormat = settings.defaultJPEG ? .jpeg : .jpeg
            let encoded = try TreeSheetsImageResampler.encode(rgba, format: outFmt)
            return TreeSheetsCore.Picture(format: outFmt, scale: 1.0, bytes: encoded)
        }

        let rgba = try TreeSheetsImageResampler.decodeRGBA(imageBytes)
        let targetFmt: PictureFormat = settings.defaultJPEG ? .jpeg : .png
        let encoded = try TreeSheetsImageResampler.encode(rgba, format: targetFmt)
        return TreeSheetsCore.Picture(format: targetFmt, scale: 1.0, bytes: encoded)
    }

    // MARK: - Picture, Symbol Icon, Color & Layout Queries

    func insertSymbolIcon(named iconName: String) {
        guard let doc = activeDocument,
              let iconData = AppResources.nuvolaIconData(named: iconName),
              let pic = try? makePicture(fromImageData: iconData) else {
            return
        }
        let targets = doc.multiSelectedCellPaths(recursive: false)
        guard !targets.isEmpty else { return }
        doc.change {
            let idx = TreeSheetsPictures.pictureIndex(in: &doc.doc, picture: pic)
            for entry in targets {
                doc.doc.root.modifyCell(at: entry.path) { $0.image = idx }
            }
        }
        settings.lastIconName = iconName
        savePreferences()
        bumpRevision()
    }

    func applyColor(_ color: UInt32, target: ColorTarget, recursive: Bool = false) {
        guard let doc = activeDocument else { return }
        switch target {
        case .cell: settings.cellColor = color
        case .text: settings.textColor = color
        case .border: settings.borderColor = color
        }
        doc.setColor(target: target, color: color, recursive: recursive)
        savePreferences()
        bumpRevision()
    }

    /// Computes exact displayed photo dimensions `(shownWidth, shownHeight, pixelWidth, pixelHeight)` in the document's current view.
    func photoMetrics(in doc: SheetDocument, at path: CellPath) -> (shownWidth: Int, shownHeight: Int, pixelWidth: Int, pixelHeight: Int, viewScale: Double)? {
        guard let cell = doc.doc.cell(at: path),
              cell.image >= 0,
              cell.image < doc.doc.images.count else {
            return nil
        }
        let pic = doc.doc.images[cell.image]
        let (pxW, pxH) = TreeSheetsPictures.pixels(pic)
        guard pxW > 0 && pxH > 0 else { return nil }
        let scale = TreeSheetsPictures.pictureViewScale(pic, pathDepth: path.count, viewDepth: doc.doc.view.count)
        guard scale > 0 else { return nil }
        let shownW = max(1, Int((Double(pxW) / scale).rounded()))
        let shownH = max(1, Int((Double(pxH) / scale).rounded()))
        return (shownW, shownH, pxW, pxH, scale)
    }

    func handleDroppedFiles(_ urls: [URL], on doc: SheetDocument) {
        activateDocument(doc)
        let originatingPath = doc.onePath
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if ext == "cts" {
                _ = try? openDocument(at: url)
            } else if ["xml", "opml", "csv", "tsv", "txt"].contains(ext) {
                _ = try? importExchangeFile(at: url)
            } else if ["png", "jpg", "jpeg", "tiff", "tif", "gif", "bmp", "heic", "webp"].contains(ext),
                      let bytes = try? Data(contentsOf: url),
                      let pic = try? makePicture(fromImageData: bytes) {
                doc.putPicture(pic, targetPath: originatingPath)
                bumpRevision()
            }
        }
    }

    // MARK: - Command Checked State (`isCommandChecked`)

    func isCommandChecked(_ id: String) -> Bool {
        let p = settings
        switch id {
        case "SHOWTBAR": return p.showToolbar
        case "SHOWSBAR": return p.showStatusBar
        case "BOTTOMTABS": return p.bottomTabs
        case "CENTERED": return p.viewOptions.centered
        case "THINSELC": return p.viewOptions.thin
        case "SHRINKTEXT": return p.viewOptions.shrink
        case "FASTRENDER": return p.viewOptions.fast
        case "INNERBORDERCOLOR": return p.viewOptions.innerBorder
        case "INVERTRENDER": return p.inverted
        case "SCALED": return p.viewOptions.scaled
        case "CASESENSITIVESEARCH": return p.viewOptions.caseSensitive
        case "RESTRICTVIEW": return p.restrictSearchToView
        case "MAKEBAKS": return p.backupOnSave
        case "AUTOSAVE": return p.autoSaveRecovery
        case "FSWATCH": return p.autoReloadFiles
        case "SAVEDISMISS": return p.saveOnDeactivate
        case "MINIMIZEONCLOSE": return p.minimizeOnClose
        case "HOVERZOOM": return p.hoverZoom
        case "HOVERSHADOW": return p.viewOptions.hoverShadow
        case "ZOOMSCR": return p.zoomWheel
        case "FLATCOPY": return p.flatCopy
        case "FILTERSHOWROWS": return p.filterShowRows
        case "FILTERSHOWSUBGRIDS": return p.filterShowSubgrids
        case "FILTERUNION": return p.filterUnion
        case "DEFAULTIMAGE_PNG": return !p.defaultJPEG
        case "DEFAULTIMAGE_JPEG": return p.defaultJPEG
        case "AGENTSERVER": return agentServerRunning
        case "FORMAT": return inspectorOpen
        case "FIND": return findMode == .find
        case "REPLACE": return findMode == .replace
        default: break
        }

        if id.hasPrefix("ROUND"), let n = Int(id.dropFirst(5)) {
            return Int(p.viewOptions.roundness) == n
        }
        if id.hasPrefix("lang:") {
            let code = String(id.dropFirst(5))
            return p.languagePreference == code
        }

        guard let doc = activeDocument else { return false }
        if id.hasPrefix("AUTOEXPORT_HTML") {
            let names = ["AUTOEXPORT_HTML_NONE", "AUTOEXPORT_HTML_WITH_IMAGES", "AUTOEXPORT_HTML_WITHOUT_IMAGES"]
            let idx = Int(doc.doc.autoExport & 3)
            return idx < names.count && names[idx] == id
        }
        if id == "AUTOEXPORT_PDF" {
            return (doc.doc.autoExport & 4) != 0
        }
        if id == "STYLEGRID" || id == "GS" {
            return doc.one?.draw == 0
        }
        if id == "STYLEBUBBLE" || id == "BS" {
            return doc.one?.draw == 1
        }
        if id == "STYLELINE" || id == "LS" {
            return doc.one?.draw == 2
        }
        if id == "ORIENTATION" || id == "TEXTGRID" {
            return doc.one?.vertical == false
        }
        return doc.isCommandChecked(id)
    }

    // MARK: - Full Command Dispatcher (`runCommand(_:recursive:)`)

    func runCommand(_ rawID: String, recursive: Bool = false) {
        guard !isTerminating else { return }
        do {
            try dispatchCommand(rawID, recursive: recursive)
        } catch {
            statusMessage = localization.tr(error.localizedDescription)
        }
        bumpRevision()
    }

    private func normalizeCommandAlias(_ id: String) -> String {
        switch id {
        case "ORIENTATION": return "TEXTGRID"
        case "STYLEGRID": return "GS"
        case "STYLEBUBBLE": return "BS"
        case "STYLELINE": return "LS"
        case "OPENLINK": return "BROWSE"
        case "GOTOIMAGE": return "LINKIMG"
        case "CONVERTDATA": return "MARKDATA"
        case "HIERARCHIFY": return "HIFY"
        case "SORTASC": return "SORT"
        case "SORTDESC": return "SORTD"
        case "IMGRESET": return "IMAGESCN"
        case "FILTERSEARCH": return "FILTERS"
        case "FILTERTAG": return "FILTERBYTAGS"
        case "FILTERDATE": return "FILTERRANGE"
        case "FILTEREDITED": return "FILTER10"
        case "FILTERCLEAR": return "FILTEROFF"
        default: return id
        }
    }

    private func dispatchCommand(_ rawID: String, recursive: Bool) throws {
        // 1. Dynamic prefixed commands
        if rawID.hasPrefix("tab:") {
            activateTab(id: String(rawID.dropFirst(4)))
            return
        }
        if rawID.hasPrefix("example:") {
            _ = try openExample(named: String(rawID.dropFirst(8)))
            return
        }
        if rawID.hasPrefix("recent:") {
            let path = String(rawID.dropFirst(7))
            _ = try openDocument(at: URL(fileURLWithPath: path))
            return
        }
        if rawID == "CLEARRECENT" {
            settings.recentFiles.removeAll()
            savePreferences()
            return
        }
        if rawID.hasPrefix("lang:") {
            let pref = String(rawID.dropFirst(5))
            settings.languagePreference = pref
            localization.setLanguage(pref)
            savePreferences()
            return
        }
        if rawID.hasPrefix("script:") {
            let scriptName = String(rawID.dropFirst(7))
            guard let url = AppResources.bundledScriptURL(named: scriptName) else {
                throw TreeSheetsError.scriptError("Script not found: \(scriptName)")
            }
            let code = try String(contentsOf: url, encoding: .utf8)
            Task { @MainActor in
                do {
                    _ = try await self.lobsterEngine.runScript(file: url.path, code: code)
                } catch {
                    self.statusMessage = error.localizedDescription
                }
                self.bumpRevision()
            }
            return
        }
        if rawID.hasPrefix("userscript:") {
            let path = String(rawID.dropFirst(11))
            let code = try String(contentsOfFile: path, encoding: .utf8)
            Task { @MainActor in
                do {
                    _ = try await self.lobsterEngine.runScript(file: path, code: code)
                } catch {
                    self.statusMessage = error.localizedDescription
                }
                self.bumpRevision()
            }
            return
        }
        if rawID.hasPrefix("tag:"), let doc = activeDocument, let path = doc.onePath {
            let tagText = String(rawID.dropFirst(4))
            doc.change {
                doc.doc.root.modifyCell(at: path) { cell in
                    TreeSheetsRichText.updateText(&cell, next: tagText)
                }
            }
            return
        }

        let id = normalizeCommandAlias(rawID)

        // 2. App / File commands independent of active selection
        switch id {
        case "NOP":
            return
        case "NEW":
            if launchConfig.headless {
                createNewDocument(cols: 10, rows: 10)
            } else {
                activeDialog = .gridSizePrompt(isSubgrid: false)
            }
            return
        case "NEWQUICK":
            createNewDocument(cols: 10, rows: 10)
            return
        case "OPEN":
            guard !launchConfig.headless else { return }
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = false
            panel.allowedContentTypes = ["cts", "xml", "opml", "csv", "tsv", "txt"].compactMap { UTType(filenameExtension: $0) }
            if panel.runModal() == .OK {
                for url in panel.urls {
                    _ = try? openDocument(at: url)
                }
            }
            return
        case "FORMAT":
            inspectorOpen.toggle()
            saveSession()
            return
        case "AGENTSERVER":
            if agentServerRunning {
                agentServer.stop()
                agentServerRunning = false
                statusMessage = "Agent socket server stopped."
            } else {
                try agentServer.start()
                agentServerRunning = true
                statusMessage = "Agent socket listening at \(agentServer.socketPath ?? "")"
            }
            return
        case "RUNSCRIPTCODE":
            activeDialog = .lobsterScriptRunner(initialCode: settings.lastLobsterScript)
            return
        case "RUNSCRIPT", "ADDSCRIPT":
            guard !launchConfig.headless else { return }
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = (id == "ADDSCRIPT")
            panel.canChooseDirectories = false
            panel.allowedContentTypes = [UTType(filenameExtension: "lobster") ?? .plainText]
            if panel.runModal() == .OK {
                for url in panel.urls {
                    if id == "ADDSCRIPT" {
                        if !settings.userScripts.contains(url.path) {
                            settings.userScripts.append(url.path)
                        }
                        savePreferences()
                    } else if let code = try? String(contentsOf: url, encoding: .utf8) {
                        Task { @MainActor in
                            do {
                                _ = try await self.lobsterEngine.runScript(file: url.path, code: code)
                            } catch {
                                self.statusMessage = error.localizedDescription
                            }
                            self.bumpRevision()
                        }
                    }
                }
            }
            return
        case "DETSCRIPT":
            if !settings.userScripts.isEmpty {
                settings.userScripts.removeLast()
                savePreferences()
            }
            return
        case "HELP", "HELP_OP_REF":
            let name = localization.tutorialExampleName(reference: id == "HELP_OP_REF")
            _ = try openExample(named: name)
            return
        case "TUTORIALWEBPAGE", "SCRIPTREFERENCE":
            let docName = (id == "SCRIPTREFERENCE") ? "script_reference.html" : "tutorial.html"
            if let url = AppResources.docFileURL(named: docName) {
                NSWorkspace.shared.open(url)
            }
            return
        case "ABOUT":
            guard !launchConfig.headless else { return }
            let alert = NSAlert()
            alert.messageText = "TreeSheets 2.24.14 (Swift + Metal)"
            alert.informativeText = "\(localization.tr("The Free Form Hierarchical Information Organizer"))\n\nNative macOS Swift + Apple Metal edition.\nOriginal TreeSheets by Wouter van Oortmerssen & contributors (zlib License)."
            alert.runModal()
            return
        case "FULLSCREEN":
            mainWindow?.toggleFullScreen(nil)
            return
        default:
            break
        }

        // 3. Global view/option toggles
        if toggleSettingIfApplicable(id) {
            return
        }

        guard let doc = activeDocument else { return }

        if !TreeSheetsEditCommands.keepsMultiSelection(id) && !doc.extraSelections.isEmpty {
            doc.extraSelections = []
        }

        // 4. Document-level commands before delegating to `TreeSheetsEditCommands`
        switch id {
        case "SAVE", "SAVEAS":
            _ = saveDocument(doc, saveAs: id == "SAVEAS")
            return
        case "SAVEALL":
            for tab in documents where tab.dirty || tab.fileURL == nil {
                _ = saveDocument(tab, saveAs: false)
            }
            return
        case "CLOSE":
            _ = closeDocument(doc)
            return
        case "EXIT":
            NSApp.terminate(nil)
            return
        case "NEXTFILE", "PREVFILE":
            guard documents.count > 1, let curIdx = documents.firstIndex(where: { $0.id == doc.id }) else { return }
            let delta = (id == "NEXTFILE") ? 1 : -1
            let nextIdx = (curIdx + documents.count + delta) % documents.count
            activateDocument(documents[nextIdx])
            return
        case "SPLITHORIZONTAL":
            splitActivePane(axis: .x)
            return
        case "SPLITVERTICAL":
            splitActivePane(axis: .y)
            return
        case "CLOSESPLIT":
            closeActiveSplitPane()
            return
        case "SETPASSWORD":
            activeDialog = .setPassword
            return
        case "PAGESETUP":
            activeDialog = .pageSetup(settings: doc.printing)
            return
        case "PRINT":
            printActiveDocument()
            return
        case "AUTOEXPORT_HTML_NONE", "AUTOEXPORT_HTML_WITH_IMAGES", "AUTOEXPORT_HTML_WITHOUT_IMAGES":
            let modes = ["AUTOEXPORT_HTML_NONE", "AUTOEXPORT_HTML_WITH_IMAGES", "AUTOEXPORT_HTML_WITHOUT_IMAGES"]
            if let modeBits = modes.firstIndex(of: id) {
                doc.setAutoExport((doc.doc.autoExport & 4) | UInt8(modeBits))
            }
            return
        case "AUTOEXPORT_PDF":
            doc.setAutoExport(doc.doc.autoExport ^ 4)
            return

        // Import & Export
        case "IMPXML", "IMPXMLA", "IMPOPML", "IMPTXTC", "IMPTXTS", "IMPTXTT", "IMPTXTI":
            guard !launchConfig.headless else { return }
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            let exts = (id == "IMPXML" || id == "IMPXMLA" || id == "IMPOPML") ? ["xml", "opml"] : ["csv", "tsv", "txt"]
            panel.allowedContentTypes = exts.compactMap { UTType(filenameExtension: $0) }
            if panel.runModal() == .OK, let url = panel.url {
                _ = try importExchangeFile(at: url, commandID: id)
            }
            return
        case "EXPHTMLTE", "EXPHTMLTI", "EXPHTMLT", "EXPHTMLB", "EXPHTMLO",
             "EXPPDF", "EXPIMAGE", "EXPXML", "EXPCSV", "EXPTSV", "EXPTEXT", "EXPMD", "EXPJSON":
            _ = try exportDocument(doc, commandID: id)
            return

        // Clipboard
        case "COPY", "COPYWI", "COPYCT", "CUT":
            let mode: CopyMode = (id == "COPYWI") ? .withImages : ((id == "COPYCT") ? .continuousText : .normal)
            try copyOrCutToSystemPasteboard(doc: doc, mode: mode, isCut: id == "CUT")
            return
        case "COPYBM":
            let png = try renderRetinaPNGData(for: doc, scale: 2.0)
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setData(png, forType: .png)
            statusMessage = "PNG copied to clipboard."
            return
        case "PASTE", "PASTESTYLE", "PASTETSV", "PASTETEXT":
            try pasteFromSystemPasteboard(doc: doc, commandID: id)
            return

        // Find & Replace
        case "FIND":
            findMode = .find
            return
        case "REPLACE":
            findMode = .replace
            return
        case "FORMULABAR":
            inspectorOpen = true
            return
        case "CLEARSEARCH":
            settings.viewOptions.search = ""
            return
        case "CLEARREPLACE":
            replaceText = ""
            return
        case "SEARCHNEXT", "SEARCHPREV":
            let match = doc.findNext(
                term: settings.viewOptions.search,
                caseSensitive: settings.viewOptions.caseSensitive,
                restrictToView: settings.restrictSearchToView,
                reverse: id == "SEARCHPREV",
                viewOptions: settings.viewOptions,
                variables: variables(for: doc)
            )
            if match == nil {
                statusMessage = localization.tr("No matching cell found.")
            }
            return
        case "REPLACEONCE", "REPLACEONCEJ", "REPLACEALL":
            if let mode = ReplaceMode(rawValue: id) {
                _ = doc.replace(
                    mode: mode,
                    term: settings.viewOptions.search,
                    replacement: replaceText,
                    caseSensitive: settings.viewOptions.caseSensitive,
                    restrictToView: settings.restrictSearchToView,
                    viewOptions: settings.viewOptions,
                    variables: variables(for: doc)
                )
            }
            return

        // Links & Notes
        case "HYPERLINK":
            guard doc.one != nil else { throw TreeSheetsError.invalidDimensions("Single cell required.") }
            let existing = doc.linkAtCaret(forceCellText: false, variables: variables(for: doc))
            let hasExplicitLink = !(doc.one?.links.isEmpty ?? true)
            activeDialog = .editHyperlink(
                initialTarget: hasExplicitLink ? existing.target : "",
                initialInternal: hasExplicitLink ? existing.internalLink : false
            )
            return
        case "BROWSE", "BROWSEF":
            guard doc.one != nil else { return }
            let resolved = doc.linkAtCaret(forceCellText: id == "BROWSEF", variables: variables(for: doc))
            openLinkTarget(resolved.target, internalLink: resolved.internalLink, in: doc)
            return
        case "EDITNOTE":
            guard let c = doc.one else { throw TreeSheetsError.invalidDimensions("Single cell required.") }
            activeDialog = .editNote(initialNote: c.note)
            return

        // Row & Column Direct Insert / Delete
        case "INSROW", "INSROWABOVE", "INSROWBELOW":
            try insertRowOrColumn(in: doc, axis: .row, after: id == "INSROWBELOW")
            return
        case "INSCOL", "INSCOLL", "INSCOLR":
            try insertRowOrColumn(in: doc, axis: .column, after: id == "INSCOLR")
            return
        case "DELROW":
            try deleteRowOrColumn(in: doc, axis: .row)
            return
        case "DELCOL":
            try deleteRowOrColumn(in: doc, axis: .column)
            return

        // Subgrid with size dialog
        case "ENTERGRIDN":
            if doc.one?.grid != nil {
                try doc.enterGrid(width: settings.defaultColumnWidth)
                doc.zoomTiny(options: settings.viewOptions)
            } else {
                activeDialog = .gridSizePrompt(isSubgrid: true)
            }
            return

        // Image commands
        case "IMAGE":
            guard !launchConfig.headless else { return }
            let originatingPath = doc.onePath
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            panel.allowedContentTypes = [.png, .jpeg, .tiff, .gif, .bmp, .heic]
            if panel.runModal() == .OK, let url = panel.url {
                let bytes = try Data(contentsOf: url)
                let pic = try makePicture(fromImageData: bytes)
                doc.putPicture(pic, targetPath: originatingPath)
            }
            return
        case "LASTIMAGE":
            doc.repeatLastPicture()
            return
        case "IMGRESIZE":
            guard let path = doc.onePath, let metrics = photoMetrics(in: doc, at: path),
                  let cell = doc.one, cell.image >= 0 else {
                throw TreeSheetsError.invalidDimensions("Select a cell with an image.")
            }
            let pic = doc.doc.images[cell.image]
            let maxScale = TreeSheetsPictures.maximumPictureScale(pic, pathDepth: path.count, viewDepth: doc.doc.view.count)
            let minW = max(1, Int(ceil(Double(metrics.pixelWidth) / maxScale)))
            let maxW = max(minW, metrics.pixelWidth * 16)
            activeDialog = .resizeImageInView(currentWidth: metrics.shownWidth, minWidth: minW, maxWidth: maxW)
            return
        case "IMAGESCF":
            activeDialog = .scaleOrResampleImage(mode: .viewScalePercent, initialValue: 50)
            return
        case "IMAGESCN":
            doc.scaleSelectedPicturesInView(percent: nil)
            return
        case "IMGRESAMPLE", "IMAGESCW":
            let defaultW: Int = {
                if let path = doc.onePath, let m = photoMetrics(in: doc, at: path) { return max(16, m.pixelWidth / 2) }
                return 400
            }()
            activeDialog = .scaleOrResampleImage(mode: .resampleWidth, initialValue: defaultW)
            return
        case "IMAGESCP":
            activeDialog = .scaleOrResampleImage(mode: .resamplePercent, initialValue: 50)
            return
        case "SAVE_AS_PNG", "SAVE_AS_JPEG":
            try convertSelectedImages(in: doc, to: id == "SAVE_AS_PNG" ? .png : .jpeg)
            return
        case "IMAGECOPY":
            let pics = doc.deduplicatedSelectedPictures()
            guard let first = pics.first else {
                throw TreeSheetsError.invalidDimensions("There are no images in the selection.")
            }
            let pngData: Data
            if first.format == .png {
                pngData = first.bytes
            } else {
                let rgba = try TreeSheetsImageResampler.decodeRGBA(first.bytes)
                pngData = try TreeSheetsImageResampler.encode(rgba, format: .png)
            }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setData(pngData, forType: .png)
            statusMessage = "Bitmap copied to clipboard."
            return
        case "IMAGESVA":
            guard !launchConfig.headless else { return }
            let pics = doc.deduplicatedSelectedPictures()
            guard let first = pics.first else {
                throw TreeSheetsError.invalidDimensions("There are no images in the selection.")
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "image.\(first.format.fileExtension)"
            if panel.runModal() == .OK, let url = panel.url {
                let dir = url.deletingLastPathComponent()
                let stem = url.deletingPathExtension().lastPathComponent
                for (i, pic) in pics.enumerated() {
                    let suffix = (i == 0) ? "" : "\(i)"
                    let outURL = dir.appendingPathComponent("\(stem)\(suffix).\(pic.format.fileExtension)")
                    try Self.writeDataAtomically(pic.bytes, to: outURL)
                }
                statusMessage = "Image(s) saved to disk."
            }
            return

        // Filters
        case "FILTEROFF", "FILTERMATCHNEXT", "FILTERBYCELLBG", "FILTERBYTEXT", "FILTERBYSTYLE",
             "FILTERNOTE", "FILTERS", "FILTERBYTAGS", "FILTERRANGE", "FILTERM", "FILTERL",
             "FILTER5", "FILTER10", "FILTER25", "FILTER50":
            try handleFilterCommand(id, on: doc)
            return

        // Global Font Size & Colors & Dialogs
        case "INCFONTSIZE", "DECFONTSIZE", "RESETFONTSIZE":
            let next: Double = (id == "RESETFONTSIZE") ? 12.0 : (settings.viewOptions.baseSize + (id == "INCFONTSIZE" ? 1.0 : -1.0))
            settings.viewOptions.baseSize = max(10.0, min(20.0, next))
            savePreferences()
            return
        case "DEFAULTMAXCOLWIDTH":
            activeDialog = .numberPrompt(kind: .defaultColumnWidth, currentValue: settings.defaultColumnWidth)
            return
        case "PRINTSCALE":
            activeDialog = .numberPrompt(kind: .printScaleWidth, currentValue: Int(doc.printing.scaleWidthPixels))
            return
        case "DEFBGCOL":
            activeDialog = .backgroundColorPrompt(currentColor: doc.doc.root.background)
            return
        case "LASTCELLCOLOR":
            applyColor(settings.cellColor, target: .cell, recursive: recursive)
            return
        case "LASTTEXTCOLOR":
            applyColor(settings.textColor, target: .text, recursive: recursive)
            return
        case "LASTBORDCOLOR":
            applyColor(settings.borderColor, target: .border, recursive: recursive)
            return

        default:
            break
        }

        // 5. Core TreeSheets edit commands (`TreeSheetsEditCommands`)
        let currentVars = variables(for: doc)
        var editOpts = EditCommandOptions(
            zoomTiny: { [weak self] in
                guard let self else { return }
                doc.zoomTiny(options: self.settings.viewOptions)
            },
            visualLines: { [weak self] in
                guard let self, let path = doc.onePath else { return nil }
                let evaluated = doc.evaluatedFormulas(variables: self.variables(for: doc))
                let rootBox = TreeSheetsLayout.layout(
                    sheet: doc.doc,
                    options: self.settings.viewOptions,
                    filter: doc.filtered,
                    formulaResults: evaluated
                )
                guard let box = TreeSheetsLayout.box(for: path, in: rootBox), box.textWidth != nil else {
                    return nil
                }
                return box.lines.map { WrappedLine(text: $0.text, start: $0.start) }
            },
            shrink: settings.viewOptions.shrink,
            recursive: recursive,
            thin: settings.viewOptions.thin,
            width: settings.defaultColumnWidth,
            variables: currentVars,
            message: { [weak self] msg in
                self?.statusMessage = msg
            }
        )

        let handled = try TreeSheetsEditCommands.execute(id, on: doc, options: &editOpts)
        setVariables(editOpts.variables, for: doc)
        if !handled {
            statusMessage = doc.doc.selection != nil
                ? "Unknown command: \(id)"
                : localization.tr("This operation requires a selection.")
        }
    }

    private func toggleSettingIfApplicable(_ id: String) -> Bool {
        var didToggle = true
        switch id {
        case "SHOWTBAR": settings.showToolbar.toggle()
        case "SHOWSBAR": settings.showStatusBar.toggle()
        case "BOTTOMTABS": settings.bottomTabs.toggle()
        case "CENTERED": settings.viewOptions.centered.toggle()
        case "THINSELC": settings.viewOptions.thin.toggle()
        case "SHRINKTEXT": settings.viewOptions.shrink.toggle()
        case "FASTRENDER": settings.viewOptions.fast.toggle()
        case "INNERBORDERCOLOR": settings.viewOptions.innerBorder.toggle()
        case "INVERTRENDER": settings.inverted.toggle()
        case "SCALED": settings.viewOptions.scaled.toggle()
        case "CASESENSITIVESEARCH": settings.viewOptions.caseSensitive.toggle()
        case "RESTRICTVIEW": settings.restrictSearchToView.toggle()
        case "MAKEBAKS": settings.backupOnSave.toggle()
        case "AUTOSAVE": settings.autoSaveRecovery.toggle()
        case "FSWATCH": settings.autoReloadFiles.toggle()
        case "SAVEDISMISS": settings.saveOnDeactivate.toggle()
        case "MINIMIZEONCLOSE": settings.minimizeOnClose.toggle()
        case "HOVERZOOM": settings.hoverZoom.toggle()
        case "HOVERSHADOW": settings.viewOptions.hoverShadow.toggle()
        case "ZOOMSCR": settings.zoomWheel.toggle()
        case "FLATCOPY": settings.flatCopy.toggle()
        case "FILTERSHOWROWS": settings.filterShowRows.toggle()
        case "FILTERSHOWSUBGRIDS": settings.filterShowSubgrids.toggle()
        case "FILTERUNION": settings.filterUnion.toggle()
        case "DEFAULTIMAGE_PNG": settings.defaultJPEG = false
        case "DEFAULTIMAGE_JPEG": settings.defaultJPEG = true
        default:
            if id.hasPrefix("ROUND"), let r = Int(id.dropFirst(5)), (0...6).contains(r) {
                settings.viewOptions.roundness = Double(r)
            } else {
                didToggle = false
            }
        }
        if didToggle {
            savePreferences()
        }
        return didToggle
    }

    private func insertRowOrColumn(in doc: SheetDocument, axis: GridAxis, after: Bool) throws {
        guard let s = doc.doc.selection, let g = doc.grid else {
            throw TreeSheetsError.missingSelection
        }
        let insertIndex: Int
        if axis == .row {
            insertIndex = after ? min(g.rows, s.y + max(1, s.h)) : max(0, min(g.rows, s.y))
        } else {
            insertIndex = after ? min(g.cols, s.x + max(1, s.w)) : max(0, min(g.cols, s.x))
        }
        try doc.change {
            var updated = g
            try TreeSheetsGrids.insert(
                in: &updated,
                axis: axis,
                index: insertIndex,
                count: 1,
                colWidth: settings.defaultColumnWidth
            )
            doc.doc.root.modifyCell(at: s.grid) { $0.grid = updated }
            let nextX = (axis == .column) ? insertIndex : max(0, min(updated.cols - 1, s.x))
            let nextY = (axis == .row) ? insertIndex : max(0, min(updated.rows - 1, s.y))
            doc.choose(GridSelection(grid: s.grid, x: nextX, y: nextY, w: 1, h: 1))
        }
    }

    private func deleteRowOrColumn(in doc: SheetDocument, axis: GridAxis) throws {
        guard let s = doc.doc.selection, let g = doc.grid else {
            throw TreeSheetsError.missingSelection
        }
        try doc.change {
            let count = (axis == .row) ? max(1, s.h) : max(1, s.w)
            let startX = max(0, min(g.cols - 1, s.x))
            let startY = max(0, min(g.rows - 1, s.y))
            for _ in 0..<count {
                guard let curGrid = doc.doc.cell(at: s.grid)?.grid else { break }
                let clampedX = min(startX, curGrid.cols - 1)
                let clampedY = min(startY, curGrid.rows - 1)
                doc.doc.selection = (axis == .row)
                    ? GridSelection(grid: s.grid, x: clampedX, y: clampedY, w: 1, h: 0)
                    : GridSelection(grid: s.grid, x: clampedX, y: clampedY, w: 0, h: 1)
                try TreeSheetsGrids.removeLine(in: &doc.doc, before: false)
            }
            if let afterSel = doc.doc.selection,
               let afterGrid = doc.doc.cell(at: afterSel.grid)?.grid {
                doc.choose(GridSelection(
                    grid: afterSel.grid,
                    x: max(0, min(afterGrid.cols - 1, afterSel.x)),
                    y: max(0, min(afterGrid.rows - 1, afterSel.y)),
                    w: 1,
                    h: 1
                ))
            }
        }
    }

    private func handleFilterCommand(_ id: String, on doc: SheetDocument) throws {
        let fOpts = FilterOptions(
            union: settings.filterUnion,
            showSubgrids: settings.filterShowSubgrids,
            showRows: settings.filterShowRows
        )
        let vars = variables(for: doc)
        switch id {
        case "FILTEROFF":
            try doc.applyFilter(.off, options: fOpts, variables: vars)
        case "FILTERMATCHNEXT":
            try doc.applyFilter(.nextMatch, options: fOpts, variables: vars)
        case "FILTERBYCELLBG":
            try doc.applyFilter(.byCellBackground, options: fOpts, variables: vars)
        case "FILTERBYTEXT":
            try doc.applyFilter(.byCellText, options: fOpts, variables: vars)
        case "FILTERBYSTYLE":
            try doc.applyFilter(.byCellStyle, options: fOpts, variables: vars)
        case "FILTERNOTE":
            try doc.applyFilter(.hasNote, options: fOpts, variables: vars)
        case "FILTERS":
            try doc.applyFilter(.search(term: settings.viewOptions.search, caseSensitive: settings.viewOptions.caseSensitive), options: fOpts, variables: vars)
        case "FILTERM":
            try doc.applyFilter(.moreRecent, options: fOpts, variables: vars)
        case "FILTERL":
            try doc.applyFilter(.lessRecent, options: fOpts, variables: vars)
        case "FILTERBYTAGS":
            let tagNames = doc.doc.tags.map(\.name)
            guard !tagNames.isEmpty else {
                throw TreeSheetsError.invalidDimensions("No tags.")
            }
            activeDialog = .filterByTag(tags: tagNames)
        case "FILTERRANGE":
            let fmt = DateFormatter()
            fmt.calendar = Calendar(identifier: .gregorian)
            fmt.dateFormat = "yyyy-MM-dd"
            let today = fmt.string(from: Date())
            activeDialog = .filterDateRange(from: today, to: today)
        default:
            if id.hasPrefix("FILTER"), let pct = Int(id.dropFirst(6)) {
                try doc.applyFilter(.recentPercent(pct), options: fOpts, variables: vars)
            }
        }
    }

    func resampleSelectedImages(in doc: SheetDocument, targetWidth: Int? = nil, percent: Double? = nil) throws {
        let targets = doc.multiSelectedCellPaths(recursive: true)
        var updates: [(path: CellPath, picture: TreeSheetsCore.Picture)] = []
        for entry in targets {
            guard let cell = doc.doc.cell(at: entry.path),
                  cell.image >= 0,
                  cell.image < doc.doc.images.count else {
                continue
            }
            let original = doc.doc.images[cell.image]
            let resampled: TreeSheetsCore.Picture
            if let targetWidth {
                resampled = try TreeSheetsImageResampler.resamplePicture(original, targetWidth: targetWidth)
            } else if let percent {
                resampled = try TreeSheetsImageResampler.resamplePicture(original, percent: percent)
            } else {
                continue
            }
            if resampled != original {
                updates.append((entry.path, resampled))
            }
        }
        guard !updates.isEmpty else { return }
        doc.change {
            for item in updates {
                let idx = TreeSheetsPictures.pictureIndex(in: &doc.doc, picture: item.picture)
                doc.doc.root.modifyCell(at: item.path) { $0.image = idx }
            }
        }
    }

    private func convertSelectedImages(in doc: SheetDocument, to format: PictureFormat) throws {
        let targets = doc.multiSelectedCellPaths(recursive: true)
        var updates: [(path: CellPath, picture: TreeSheetsCore.Picture)] = []
        for entry in targets {
            guard let cell = doc.doc.cell(at: entry.path),
                  cell.image >= 0,
                  cell.image < doc.doc.images.count else {
                continue
            }
            let original = doc.doc.images[cell.image]
            guard original.format != format else { continue }
            let converted = try TreeSheetsImageResampler.convertPicture(original, to: format)
            updates.append((entry.path, converted))
        }
        guard !updates.isEmpty else {
            statusMessage = "No image found to convert."
            return
        }
        doc.change {
            for item in updates {
                let idx = TreeSheetsPictures.pictureIndex(in: &doc.doc, picture: item.picture)
                doc.doc.root.modifyCell(at: item.path) { $0.image = idx }
            }
        }
        statusMessage = (format == .jpeg)
            ? "Images in selected cells converted to JPEG."
            : "Images in selected cells converted to PNG."
    }

    func openLinkTarget(_ target: String, internalLink: Bool, in doc: SheetDocument) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if internalLink {
            let found = doc.openInternalLink(
                target: trimmed,
                variables: variables(for: doc),
                viewOptions: settings.viewOptions
            )
            if !found {
                statusMessage = localization.tr("No matching cell found.")
            }
            bumpRevision()
            return
        }

        if trimmed.lowercased().hasPrefix("http://")
            || trimmed.lowercased().hasPrefix("https://")
            || trimmed.lowercased().hasPrefix("mailto:") {
            if let url = URL(string: trimmed) {
                NSWorkspace.shared.open(url)
            }
            return
        }

        if trimmed.hasPrefix("docs/") {
            let base = (trimmed as NSString).lastPathComponent
            if let url = AppResources.docFileURL(named: base) {
                NSWorkspace.shared.open(url)
                return
            }
        }

        let baseDir = doc.fileURL?.deletingLastPathComponent()
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let resolvedURL = URL(fileURLWithPath: trimmed, relativeTo: baseDir).standardizedFileURL
        if resolvedURL.pathExtension.lowercased() == "cts" {
            _ = try? openDocument(at: resolvedURL)
        } else if !launchConfig.headless {
            NSWorkspace.shared.open(resolvedURL)
        }
    }

    // MARK: - Static Utilities

    nonisolated static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func writeDataAtomically(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tempURL = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: tempURL, options: [.withoutOverwriting])
            _ = try fm.replaceItemAt(url, withItemAt: tempURL)
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }
}

// MARK: - Vector PDF Printable NSView

private final class VectorPDFPrintView: NSView {
    private let pdfPage: CGPDFPage

    init(frame frameRect: NSRect, pdfPage: CGPDFPage) {
        self.pdfPage = pdfPage
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.drawPDFPage(pdfPage)
        ctx.restoreGState()
    }
}
