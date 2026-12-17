import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation
import TreeSheetsCore
import TreeSheetsMetal
import UniformTypeIdentifiers

// MARK: - CLI Launch Configuration

struct LaunchConfiguration: Sendable {
    var userDataDirectory: URL
    var portable: Bool = false
    var showVersion: Bool = false
    var showHelp: Bool = false
    var dumpBuiltins: Bool = false
    var dumpBuiltinsOutputPath: URL? = nil
    var isolated: Bool = false
    /// `-m` / `--minimized` applies ONLY to the current launch without overwriting `settings.startMinimized` (`desktop/main.ts` line 250).
    var minimized: Bool = false
    var headless: Bool = false
    /// Opt-in flag enabling `SingleInstanceIPCController` in `--headless` automated IPC tests without affecting other headless tests.
    var enableSingleInstanceIPC: Bool = false
    var startAgentServer: Bool = false
    var agentEndpointFile: URL? = nil
    var initialFiles: [URL] = []
    /// Test-only hook simulating macOS `application(_:open:)` URLs delivered before `applicationDidFinishLaunching` finishes.
    var preLaunchOpenURLs: [URL] = []

    /// Computes the portable data directory relative to the executable or `.app` bundle (`upstream/src/tsapp.h:52, 99, 108`, `system.h:116-118`).
    /// When `executableURL` is `nil`, falls back deterministically to `currentDirectoryURL` (or `FileManager.default.currentDirectoryPath`).
    static func defaultPortableDirectory(
        executableURL: URL?,
        currentDirectoryURL: URL? = nil
    ) -> URL {
        let fallbackCWD = (currentDirectoryURL ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true))
            .standardizedFileURL
        guard let execURL = executableURL?.standardizedFileURL,
              !execURL.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return fallbackCWD
                .appendingPathComponent("TreeSheetsPortable", isDirectory: true)
                .standardizedFileURL
        }
        let execDir = execURL.deletingLastPathComponent().standardizedFileURL
        let contentsDir = execDir.deletingLastPathComponent().standardizedFileURL
        let bundleDir = contentsDir.deletingLastPathComponent().standardizedFileURL
        if execDir.lastPathComponent == "MacOS",
           contentsDir.lastPathComponent == "Contents",
           bundleDir.pathExtension.lowercased() == "app" {
            // Keep portable data alongside the signed `.app` bundle rather than inside it.
            return bundleDir.deletingLastPathComponent()
                .appendingPathComponent("TreeSheetsPortable", isDirectory: true)
                .standardizedFileURL
        }
        return execDir
            .appendingPathComponent("TreeSheetsPortable", isDirectory: true)
            .standardizedFileURL
    }

    static func parse(
        arguments: [String] = Array(CommandLine.arguments.dropFirst()),
        executableURL: URL? = Bundle.main.executableURL ?? CommandLine.arguments.first.map { URL(fileURLWithPath: $0) },
        currentDirectoryURL: URL? = nil
    ) -> LaunchConfiguration {
        let defaultAppSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("TreeSheets Swift", isDirectory: true)
            ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("TreeSheetsSwift", isDirectory: true)

        var config = LaunchConfiguration(userDataDirectory: defaultAppSupport)
        var explicitUserDataDir = false
        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            if arg == "-p" || arg == "--portable" {
                config.portable = true
            } else if arg == "-v" || arg == "--version" {
                config.showVersion = true
                config.isolated = true
            } else if arg == "-h" || arg == "--help" {
                config.showHelp = true
                config.isolated = true
            } else if arg == "-d" || arg == "--dump-builtins" {
                config.dumpBuiltins = true
                config.isolated = true
            } else if arg.hasPrefix("--dump-builtins=") {
                config.dumpBuiltins = true
                config.isolated = true
                let raw = String(arg.dropFirst("--dump-builtins=".count))
                if !raw.isEmpty {
                    config.dumpBuiltinsOutputPath = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL
                }
            } else if arg == "-i" || arg == "--isolated" {
                config.isolated = true
            } else if arg == "-m" || arg == "--minimized" {
                config.minimized = true
            } else if arg == "--headless" {
                config.headless = true
            } else if arg == "--single-instance-ipc" {
                config.enableSingleInstanceIPC = true
            } else if arg == "-a" || arg == "--agent" {
                config.startAgentServer = true
            } else if arg.hasPrefix("--user-data-dir=") {
                let raw = String(arg.dropFirst("--user-data-dir=".count))
                if !raw.isEmpty {
                    config.userDataDirectory = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
                    explicitUserDataDir = true
                }
            } else if arg == "--user-data-dir", i + 1 < arguments.count {
                i += 1
                let raw = arguments[i]
                if !raw.isEmpty {
                    config.userDataDirectory = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
                    explicitUserDataDir = true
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
            } else if arg.hasPrefix("--prelaunch-open-url=") {
                let raw = String(arg.dropFirst("--prelaunch-open-url=".count))
                if !raw.isEmpty {
                    config.preLaunchOpenURLs.append(URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL)
                }
            } else if arg == "--prelaunch-open-url", i + 1 < arguments.count {
                i += 1
                let raw = arguments[i]
                if !raw.isEmpty {
                    config.preLaunchOpenURLs.append(URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL)
                }
            } else if arg.hasPrefix("-NSDocumentRevisionsDebugMode") || arg == "-ApplePersistenceIgnoreState" {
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
        if config.portable && !explicitUserDataDir {
            config.userDataDirectory = defaultPortableDirectory(
                executableURL: executableURL,
                currentDirectoryURL: currentDirectoryURL
            )
        }
        return config
    }
}

// MARK: - Persisted Settings & Resilient Loader (`R059`)

struct WorkbenchSettings: Codable, Equatable, Sendable {
    var viewOptions: ViewOptions = ViewOptions()
    /// Configured default base font size (`g_deftextsize_default` in `upstream/src/main.cpp:48`,
    /// `system.h:157-158`, `document.h:2717-2749`), updated by Font dialog and restored by `RESETFONTSIZE`.
    var defaultBaseSize: Double = Double(TreeSheetsConstants.defaultTextSize)
    var showToolbar: Bool = true
    var showStatusBar: Bool = true
    var bottomTabs: Bool = false
    var languagePreference: String = ""
    var defaultColumnWidth: Int = 80
    var restrictSearchToView: Bool = false
    var backupOnSave: Bool = true
    var autoSaveRecovery: Bool = true
    var autoReloadFiles: Bool = true
    /// `SAVEDISMISS`: Save changed named `.cts` documents on minimize and exit.
    var saveOnDeactivate: Bool = false
    /// `MINCLOSE`: Minimize window instead of closing when clicking the window close button.
    var minimizeOnClose: Bool = false
    /// `STARTMINIMIZED`: Start the application minimized on launch.
    var startMinimized: Bool = false
    /// `GLOBALKEY`: Register system-wide `Ctrl+Alt+Shift+Space` show/minimize shortcut.
    var globalHotKey: Bool = false
    /// `TOTRAY` & `SINGLETRAY`: Cross-platform tray compatibility options (`window-options.ts` / `tsframe.h`).
    var minimizeToTray: Bool = false
    var singleClickTray: Bool = false
    var zoomWheel: Bool = false
    var hoverZoom: Bool = false
    var inverted: Bool = false
    var filterShowRows: Bool = false
    var filterShowSubgrids: Bool = false
    var filterUnion: Bool = false
    var defaultJPEG: Bool = false
    var flatCopy: Bool = false
    /// Active `HierarchyTransitionPlugin` ID (`"smoothCameraZoom"`, `"spatialGather"`, `"heroZoom"`, `"spatialDepth"`, `"radialIris"`, `"crossfade"`, `"none"`, or custom plugin ID).
    var hierarchyTransitionPluginID: String = SmoothCameraZoomTransitionPlugin.pluginID
    /// Duration scale multiplier for hierarchy transitions (clamped to `0.4...2.5`;
    /// `0.65` = Fast, `1.0` = Smooth default, `1.45` = Cinematic).
    var hierarchyTransitionDurationScale: Double = HierarchyTransitionSpeedPreset.defaultDurationScale
    /// Controls visibility of the interactive Spatial Depth HUD (`HierarchyOrientationHUD`) over the canvas (`SHOWDEPTHHUD`).
    var showSpatialDepthHUD: Bool = true
    /// Controls visibility of the interactive Spatial Context Minimap card over zoomed canvas panes (`SHOWMINIMAP`).
    var showSpatialMinimap: Bool = true
    /// Disabled drop-in `"kind": "script"` plugin IDs persisted across sessions without deleting files.
    var disabledScriptPluginIDs: Set<String> = []
    var cellColor: UInt32 = 0xffffff
    var textColor: UInt32 = 0x000000
    var borderColor: UInt32 = 0xa0a0a0
    var customColor: UInt32 = 0xffffff
    var lastIconName: String = ""
    var lastLobsterScript: String = "import std\nts.goto_root()\nts.set_status_message(\"Hello from Lobster!\")\n"
    var lastLobsterScriptFile: String = ""
    var userScripts: [String] = []
    var templates: [String] = []
    var recentFiles: [String] = []
    /// Last directory used when opening/saving TreeSheets files (`upstream/src/document.h:2583-2587`).
    var lastOpenDirectory: String = ""
    /// Custom user keybindings (`commandID -> normalizedCombo`, `R058`, `R100`).
    var shortcuts: [String: String] = [:]
    /// Active base keymap preset (`"classic"` or `"macbookModern"`).
    var keymapPreset: KeymapPreset = .classic
    /// Most recently executed Command Palette (`>`) command IDs, most-recent-first (bounded to 12).
    var recentCommandIDs: [String] = []

    /// Field-by-field resilient JSON loader (`R059` parity with `workbench.ts` lines 165–179):
    /// Partially incompatible or corrupted fields (e.g. `shortcuts: null`, `scripts: "obsolete"`) fall back cleanly
    /// to their individual defaults while preserving every valid sibling setting!
    static func loadResilient(from data: Data) -> WorkbenchSettings {
        var result = WorkbenchSettings()
        guard let rawObj = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = rawObj as? [String: Any] else {
            return result
        }

        func boolVal(_ keys: String...) -> Bool? {
            for k in keys {
                if let b = dict[k] as? Bool {
                    return b
                }
            }
            return nil
        }

        func intVal(_ keys: String...) -> Int? {
            for k in keys {
                if let n = dict[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite {
                    return n.intValue
                }
            }
            return nil
        }

        func uint32Val(_ keys: String...) -> UInt32? {
            for k in keys {
                if let n = dict[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite {
                    return n.uint32Value & 0xffffff
                }
            }
            return nil
        }

        func strVal(_ keys: String...) -> String? {
            for k in keys {
                if let s = dict[k] as? String {
                    return s
                }
            }
            return nil
        }

        func strArrayVal(_ keys: String...) -> [String]? {
            for k in keys {
                if let arr = dict[k] as? [Any] {
                    return arr.compactMap { $0 as? String }
                }
            }
            return nil
        }

        if let v = boolVal("showToolbar", "showtoolbar", "toolbar") { result.showToolbar = v }
        if let v = boolVal("showStatusBar", "showstatusbar", "statusbar") { result.showStatusBar = v }
        if let v = boolVal("showSpatialDepthHUD", "SHOWDEPTHHUD") { result.showSpatialDepthHUD = v }
        if let v = boolVal("showSpatialMinimap", "SHOWMINIMAP") { result.showSpatialMinimap = v }
        if let v = boolVal("bottomTabs") { result.bottomTabs = v }
        if let v = strVal("languagePreference", "lang") { result.languagePreference = v }
        if let v = intVal("defaultColumnWidth", "defaultWidth") { result.defaultColumnWidth = max(1, min(1000, v)) }
        if let v = boolVal("restrictSearchToView", "restrict") { result.restrictSearchToView = v }
        if let v = boolVal("backupOnSave", "backup") { result.backupOnSave = v }
        if let v = boolVal("autoSaveRecovery", "autosave") { result.autoSaveRecovery = v }
        if let v = boolVal("autoReloadFiles", "autoreload") { result.autoReloadFiles = v }
        if let v = boolVal("saveOnDeactivate", "saveDismiss", "SAVEDISMISS") { result.saveOnDeactivate = v }
        if let v = boolVal("minimizeOnClose", "MINCLOSE") { result.minimizeOnClose = v }
        if let v = boolVal("startMinimized", "STARTMINIMIZED") { result.startMinimized = v }
        if let v = boolVal("globalHotKey", "GLOBALKEY") { result.globalHotKey = v }
        if let v = boolVal("minimizeToTray", "TOTRAY") { result.minimizeToTray = v }
        if let v = boolVal("singleClickTray", "SINGLETRAY") { result.singleClickTray = v }
        if let v = boolVal("zoomWheel") { result.zoomWheel = v }
        if let v = boolVal("hoverZoom") { result.hoverZoom = v }
        if let v = boolVal("inverted", "followdarkmode") { result.inverted = v }
        if let v = boolVal("filterShowRows", "showRows") { result.filterShowRows = v }
        if let v = boolVal("filterShowSubgrids", "showSubgrids") { result.filterShowSubgrids = v }
        if let v = boolVal("filterUnion", "union") { result.filterUnion = v }
        if let v = boolVal("defaultJPEG") { result.defaultJPEG = v }
        if let v = boolVal("flatCopy") { result.flatCopy = v }
        if let v = uint32Val("cellColor", "lastcellcolor") { result.cellColor = v }
        if let v = uint32Val("textColor", "lasttextcolor") { result.textColor = v }
        if let v = uint32Val("borderColor", "lastbordcolor") { result.borderColor = v }
        if let v = uint32Val("customColor", "customcolor") { result.customColor = v }
        if let v = strVal("lastIconName", "lastImage") { result.lastIconName = v }
        if let v = strVal("lastLobsterScript", "lastScript") { result.lastLobsterScript = v }
        if let v = strVal("lastLobsterScriptFile", "lastScriptFile") { result.lastLobsterScriptFile = v }
        if let v = strArrayVal("userScripts", "scripts") {
            // `upstream/src/system.h:622`, `tsframe.h:2475-2477`: ignore empty paths and deduplicate canonical paths.
            var seenCanonical = Set<String>()
            var cleanedScripts: [String] = []
            for raw in v {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let canonical = WorkbenchState.canonicalFileURL(URL(fileURLWithPath: trimmed)).path
                if seenCanonical.insert(canonical).inserted {
                    cleanedScripts.append(canonical)
                }
            }
            result.userScripts = cleanedScripts
        }
        if let v = strArrayVal("templates") { result.templates = v }
        if let v = strArrayVal("recentFiles") { result.recentFiles = v }
        if let v = strVal("lastOpenDirectory", "lastOpenDir") { result.lastOpenDirectory = v }

        if let rawShortcuts = dict["shortcuts"] as? [String: Any] {
            var cleanShortcuts: [String: String] = [:]
            for (cmd, val) in rawShortcuts {
                if let str = val as? String {
                    cleanShortcuts[cmd] = str.isEmpty ? "" : ShortcutManager.combo(str)
                }
            }
            result.shortcuts = cleanShortcuts
        }

        let minBase = Double(TreeSheetsConstants.minDefaultTextSize)
        let maxBase = Double(TreeSheetsConstants.maxDefaultTextSize)
        if let n = dict["defaultBaseSize"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite {
            result.defaultBaseSize = max(minBase, min(maxBase, n.doubleValue))
            result.viewOptions.baseSize = result.defaultBaseSize
        } else if let n = dict["defaultfontsize"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite {
            result.defaultBaseSize = max(minBase, min(maxBase, n.doubleValue))
            result.viewOptions.baseSize = result.defaultBaseSize
        }
        if let s = strVal("defaultfont"), !s.isEmpty { result.viewOptions.font = s }
        if let s = strVal("defaultfixedfont"), !s.isEmpty { result.viewOptions.fixedFont = s }

        // Accept flat C++ color keys (`upstream/src/system.h:104-114`) as fallback defaults before nested `viewOptions`.
        if let v = uint32Val("cursorColor", "cursorcolor") { result.viewOptions.cursorColor = v }
        if let v = uint32Val("hoverShadowColor", "hovershadowcolor") { result.viewOptions.hoverShadowColor = v }
        if let v = uint32Val("searchColor", "searchcolor") { result.viewOptions.searchColor = v }
        if let v = uint32Val("linkColor", "linkcolor") { result.viewOptions.linkColor = v }
        if let v = uint32Val("operationColor", "operationcolor") { result.viewOptions.operationColor = v }
        if let v = uint32Val("varAssignColor", "varassigncolor") { result.viewOptions.varAssignColor = v }
        if let v = uint32Val("varReadColor", "varreadcolor") { result.viewOptions.varReadColor = v }
        if let v = uint32Val("viewColor", "viewcolor") { result.viewOptions.viewColor = v }

        if let voDict = dict["viewOptions"] as? [String: Any] {
            func voColor(_ keys: String...) -> UInt32? {
                for k in keys {
                    if let n = voDict[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite {
                        return n.uint32Value & 0xffffff
                    }
                }
                return nil
            }
            if let s = voDict["font"] as? String, !s.isEmpty { result.viewOptions.font = s }
            if let s = voDict["fixedFont"] as? String, !s.isEmpty { result.viewOptions.fixedFont = s }
            if let n = voDict["baseSize"] as? NSNumber, n.doubleValue.isFinite {
                result.viewOptions.baseSize = max(minBase, min(maxBase, n.doubleValue))
            }
            if let b = voDict["shrink"] as? Bool { result.viewOptions.shrink = b }
            if let n = voDict["roundness"] as? NSNumber, n.doubleValue.isFinite {
                result.viewOptions.roundness = max(0.0, min(6.0, n.doubleValue))
            }
            if let b = voDict["centered"] as? Bool { result.viewOptions.centered = b }
            if let b = voDict["thin"] as? Bool { result.viewOptions.thin = b }
            if let b = voDict["fast"] as? Bool { result.viewOptions.fast = b }
            if let b = voDict["innerBorder"] as? Bool { result.viewOptions.innerBorder = b }
            if let b = voDict["scaled"] as? Bool { result.viewOptions.scaled = b }
            if let b = voDict["hoverShadow"] as? Bool { result.viewOptions.hoverShadow = b }
            if let b = voDict["caseSensitive"] as? Bool { result.viewOptions.caseSensitive = b }
            if let v = voColor("cursorColor", "cursorcolor") { result.viewOptions.cursorColor = v }
            if let v = voColor("hoverShadowColor", "hovershadowcolor") { result.viewOptions.hoverShadowColor = v }
            if let v = voColor("searchColor", "searchcolor") { result.viewOptions.searchColor = v }
            if let v = voColor("linkColor", "linkcolor") { result.viewOptions.linkColor = v }
            if let v = voColor("operationColor", "operationcolor") { result.viewOptions.operationColor = v }
            if let v = voColor("varAssignColor", "varassigncolor") { result.viewOptions.varAssignColor = v }
            if let v = voColor("varReadColor", "varreadcolor") { result.viewOptions.varReadColor = v }
            if let v = voColor("viewColor", "viewcolor") { result.viewOptions.viewColor = v }
        } else {
            // Also accept flat `treesheet` view keys if present
            if let s = strVal("font"), !s.isEmpty { result.viewOptions.font = s }
            if let s = strVal("fixedFont"), !s.isEmpty { result.viewOptions.fixedFont = s }
            if let n = dict["baseSize"] as? NSNumber, n.doubleValue.isFinite {
                result.viewOptions.baseSize = max(minBase, min(maxBase, n.doubleValue))
            }
            if let n = dict["roundness"] as? NSNumber, n.doubleValue.isFinite {
                result.viewOptions.roundness = max(0.0, min(6.0, n.doubleValue))
            }
        }
        if let s = strVal("hierarchyTransitionPluginID"), !s.isEmpty {
            result.hierarchyTransitionPluginID = s
        }
        if let n = dict["hierarchyTransitionDurationScale"] as? NSNumber,
           CFGetTypeID(n) != CFBooleanGetTypeID(),
           n.doubleValue.isFinite {
            result.hierarchyTransitionDurationScale = HierarchyTransitionSpeedPreset.clampDurationScale(n.doubleValue)
        } else if let n = dict["transitionDurationScale"] as? NSNumber,
                  CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue.isFinite {
            result.hierarchyTransitionDurationScale = HierarchyTransitionSpeedPreset.clampDurationScale(n.doubleValue)
        }
        if let disabledArr = strArrayVal("disabledScriptPluginIDs") {
            result.disabledScriptPluginIDs = Set(
                disabledArr
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
        }
        if let recentCmdArr = strArrayVal("recentCommandIDs") {
            var seen = Set<String>()
            var cleaned: [String] = []
            for raw in recentCmdArr {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
                cleaned.append(trimmed)
                if cleaned.count >= WorkbenchState.maxRecentCommandIDs {
                    break
                }
            }
            result.recentCommandIDs = cleaned
        }
        if let rawPreset = strVal("keymapPreset"), let parsedPreset = KeymapPreset(rawValue: rawPreset) {
            result.keymapPreset = parsedPreset
        }
        result.viewOptions.search = ""
        result.viewOptions.darken = false
        return result
    }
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
    var windowZoomed: Bool = false
    var inspectorOpen: Bool = false
}

enum FindPanelMode: String, Equatable, Sendable {
    case find
    case replace
}

enum RemoveListItemKind: String, Sendable {
    case template
    case userScript
}

// MARK: - Synchronized `New Sheet` / `New subgrid` Draft (`Dialog.tsx` lines 54–62)

struct GridSizePromptState: Equatable, Sendable {
    static let minDimension = 1
    static let maxDimension = 256

    var rowsText: String = "10"
    var columnsText: String = "10"
    /// While `true` (until `columns` is edited independently), editing `rows` automatically syncs `columns` to the same value (`Dialog.tsx` lines 58–60).
    var syncColumnsWithRows: Bool = true

    mutating func reset(rows: Int = 10, columns: Int = 10) {
        rowsText = "\(rows)"
        columnsText = "\(columns)"
        syncColumnsWithRows = (rows == columns)
    }

    mutating func updateRows(_ nextRows: String) {
        rowsText = nextRows
        // `upstream/src/wxtools.h:313-319`: only mirror valid integers in `1...256` into `columnsText`
        // until the user edits `columns` independently.
        if syncColumnsWithRows,
           let parsed = Int(nextRows.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsed >= Self.minDimension, parsed <= Self.maxDimension {
            columnsText = "\(parsed)"
        }
    }

    mutating func updateColumns(_ nextColumns: String) {
        columnsText = nextColumns
        syncColumnsWithRows = false
    }

    var parsedDimensions: (cols: Int, rows: Int)? {
        guard let r = Int(rowsText.trimmingCharacters(in: .whitespacesAndNewlines)),
              let c = Int(columnsText.trimmingCharacters(in: .whitespacesAndNewlines)),
              r >= Self.minDimension, r <= Self.maxDimension,
              c >= Self.minDimension, c <= Self.maxDimension else {
            return nil
        }
        return (cols: c, rows: r)
    }
}

/// Full 9-color `Options > Colors…` payload matching `System::ColorSettings()` (`upstream/src/system.h:104-114`).
struct ColorPreferencesDraft: Equatable, Sendable {
    var cursorColor: UInt32
    var hoverShadowColor: UInt32
    var searchColor: UInt32
    var linkColor: UInt32
    var operationColor: UInt32
    var varAssignColor: UInt32
    var varReadColor: UInt32
    var viewColor: UInt32
    var customColor: UInt32

    static let defaults = ColorPreferencesDraft(
        cursorColor: TreeSheetsConstants.defaultCursorColor,
        hoverShadowColor: TreeSheetsConstants.defaultHoverShadowColor,
        searchColor: TreeSheetsConstants.defaultSearchColor,
        linkColor: TreeSheetsConstants.defaultLinkColor,
        operationColor: TreeSheetsConstants.defaultOperationColor,
        varAssignColor: TreeSheetsConstants.defaultVarAssignColor,
        varReadColor: TreeSheetsConstants.defaultVarReadColor,
        viewColor: TreeSheetsConstants.defaultViewColor,
        customColor: TreeSheetsConstants.defaultCustomColor
    )

    init(
        cursorColor: UInt32,
        hoverShadowColor: UInt32,
        searchColor: UInt32,
        linkColor: UInt32,
        operationColor: UInt32,
        varAssignColor: UInt32,
        varReadColor: UInt32,
        viewColor: UInt32,
        customColor: UInt32
    ) {
        self.cursorColor = cursorColor & 0xffffff
        self.hoverShadowColor = hoverShadowColor & 0xffffff
        self.searchColor = searchColor & 0xffffff
        self.linkColor = linkColor & 0xffffff
        self.operationColor = operationColor & 0xffffff
        self.varAssignColor = varAssignColor & 0xffffff
        self.varReadColor = varReadColor & 0xffffff
        self.viewColor = viewColor & 0xffffff
        self.customColor = customColor & 0xffffff
    }

    init(from settings: WorkbenchSettings) {
        self.init(
            cursorColor: settings.viewOptions.cursorColor,
            hoverShadowColor: settings.viewOptions.hoverShadowColor,
            searchColor: settings.viewOptions.searchColor,
            linkColor: settings.viewOptions.linkColor,
            operationColor: settings.viewOptions.operationColor,
            varAssignColor: settings.viewOptions.varAssignColor,
            varReadColor: settings.viewOptions.varReadColor,
            viewColor: settings.viewOptions.viewColor,
            customColor: settings.customColor
        )
    }
}

// MARK: - Modal Sheet Requests

enum WorkbenchDialog: Identifiable {
    case openEncryptedPassword(
        fileURL: URL,
        data: Data,
        diskDigest: String?,
        isReload: Bool,
        isRecoveredCopy: Bool = false,
        asTemplate: Bool = false,
        addToRecent: Bool = true
    )
    case setPassword
    case editHyperlink(initialTarget: String, initialInternal: Bool)
    case editNote(initialNote: String)
    case resizeImageInView(currentWidth: Int, minWidth: Int, maxWidth: Int)
    case scaleOrResampleImage(mode: ImageSizePromptMode, initialValue: Int)
    case filterDateRange(from: String, to: String)
    case filterByTag(tags: [String], preselected: [String] = [])
    case applyTagPrompt(tags: [String])
    case gridSizePrompt(isSubgrid: Bool)
    case pageSetup(settings: PrintSettings)
    case numberPrompt(kind: NumberPromptKind, currentValue: Int)
    case backgroundColorPrompt(currentColor: UInt32)
    case colorsPreferences
    case customColorPrompt(currentColor: UInt32, applyTarget: ColorTarget? = nil, recursive: Bool = false)
    case fontPrompt(isFixedFont: Bool)
    case languagePrompt(currentPreference: String)
    case customizeShortcuts(initialCommandID: String? = nil)
    case removeFromList(kind: RemoveListItemKind, items: [String])
    case saveTemplateNamePrompt(suggestedName: String)
    case openExamplePicker
    case lobsterScriptRunner(initialCode: String, initialFile: String = "")
    case dirtyReloadConflict(documentID: String, fileURL: URL)
    case pluginManager
    case quickJump(initialQuery: String = "")
    case about
    case checkUpdates

    var id: String {
        switch self {
        case .openEncryptedPassword(let url, _, _, _, _, _, _): return "openEncrypted:\(url.path)"
        case .setPassword: return "setPassword"
        case .editHyperlink: return "editHyperlink"
        case .editNote: return "editNote"
        case .resizeImageInView: return "resizeImageInView"
        case .scaleOrResampleImage(let mode, _): return "imageSize:\(mode.rawValue)"
        case .filterDateRange: return "filterDateRange"
        case .filterByTag: return "filterByTag"
        case .applyTagPrompt: return "applyTagPrompt"
        case .gridSizePrompt(let sub): return "gridSize:\(sub)"
        case .pageSetup: return "pageSetup"
        case .numberPrompt(let kind, _): return "numberPrompt:\(kind.rawValue)"
        case .backgroundColorPrompt: return "backgroundColorPrompt"
        case .colorsPreferences: return "colorsPreferences"
        case .customColorPrompt: return "customColorPrompt"
        case .fontPrompt(let fixed): return "fontPrompt:\(fixed)"
        case .languagePrompt: return "languagePrompt"
        case .customizeShortcuts(let initialCommandID):
            if let cmd = initialCommandID?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty {
                return "customizeShortcuts:\(cmd)"
            }
            return "customizeShortcuts"
        case .removeFromList(let kind, _): return "removeFromList:\(kind.rawValue)"
        case .saveTemplateNamePrompt: return "saveTemplateNamePrompt"
        case .openExamplePicker: return "openExamplePicker"
        case .lobsterScriptRunner: return "lobsterScriptRunner"
        case .dirtyReloadConflict(let docID, _): return "dirtyReload:\(docID)"
        case .pluginManager: return "pluginManager"
        case .quickJump(let initialQuery):
            return initialQuery.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(">") ? "commandPalette" : "quickJump"
        case .about: return "about"
        case .checkUpdates: return "checkUpdates"
        }
    }

    var kindName: String {
        switch self {
        case .openEncryptedPassword(_, _, _, let isReload, _, _, _): return isReload ? "encryptedReloadPassword" : "openEncryptedPassword"
        case .setPassword: return "setPassword"
        case .editHyperlink: return "editHyperlink"
        case .editNote: return "editNote"
        case .resizeImageInView: return "resizeImageInView"
        case .scaleOrResampleImage(let mode, _): return "scaleOrResampleImage:\(mode.rawValue)"
        case .filterDateRange: return "filterDateRange"
        case .filterByTag: return "filterByTag"
        case .applyTagPrompt: return "applyTagPrompt"
        case .gridSizePrompt(let sub): return sub ? "newSubgrid" : "newSheet"
        case .pageSetup: return "pageSetup"
        case .numberPrompt(let kind, _): return "numberPrompt:\(kind.rawValue)"
        case .backgroundColorPrompt: return "backgroundColorPrompt"
        case .colorsPreferences: return "colorsPreferences"
        case .customColorPrompt: return "customColorPrompt"
        case .fontPrompt(let fixed): return fixed ? "fixedFontPrompt" : "fontPrompt"
        case .languagePrompt: return "setLanguage"
        case .customizeShortcuts: return "customizeShortcuts"
        case .removeFromList(let kind, _): return "removeFromList:\(kind.rawValue)"
        case .saveTemplateNamePrompt: return "saveTemplateNamePrompt"
        case .openExamplePicker: return "openExamplePicker"
        case .lobsterScriptRunner: return "lobsterScriptRunner"
        case .dirtyReloadConflict: return "dirtyReloadConflict"
        case .pluginManager: return "pluginManager"
        case .quickJump(let initialQuery):
            return initialQuery.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(">") ? "commandPalette" : "quickJump"
        case .about: return "about"
        case .checkUpdates: return "checkUpdates"
        }
    }

    @MainActor
    func accessibilityTitle(using localization: AppLocalization) -> String {
        switch self {
        case .openEncryptedPassword: return localization.tr("Password")
        case .setPassword: return localization.tr("Set Password…")
        case .editHyperlink: return localization.tr("Edit Hyperlink…")
        case .editNote: return localization.tr("Edit Note…")
        case .resizeImageInView: return localization.tr("Resize in this view…")
        case .scaleOrResampleImage(let mode, _):
            return localization.tr(mode.titleKey)
        case .filterDateRange: return localization.tr("Filter by Date Range…")
        case .filterByTag: return localization.tr("Filter by Tag…")
        case .applyTagPrompt: return localization.tr("Apply Tag…")
        case .gridSizePrompt(let isSubgrid): return isSubgrid ? localization.tr("New subgrid") : localization.tr("New Sheet")
        case .pageSetup: return localization.tr("Page setup")
        case .numberPrompt(let kind, _):
            return kind == .defaultColumnWidth ? localization.tr("Default Column Width…") : localization.tr("Set Print Scale")
        case .backgroundColorPrompt: return localization.tr("Document Background Color…")
        case .colorsPreferences: return localization.tr("Colors")
        case .customColorPrompt: return localization.tr("Colors…")
        case .fontPrompt(let isFixed): return isFixed ? localization.tr("Typewriter Font…") : localization.tr("Font…")
        case .languagePrompt: return localization.tr("Change language...")
        case .customizeShortcuts: return localization.tr("Customize Shortcuts…")
        case .removeFromList(let kind, _): return kind == .template ? localization.tr("Remove Template…") : localization.tr("Remove Script from Menu…")
        case .saveTemplateNamePrompt: return localization.tr("Save Current Document as Template…")
        case .openExamplePicker: return localization.tr("Open example...")
        case .lobsterScriptRunner(_, let initialFile):
            let base = localization.tr("Run Lobster code")
            let trimmed = initialFile.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? base : "\(base) - \(trimmed)"
        case .dirtyReloadConflict: return localization.tr("File modification conflict!")
        case .pluginManager: return localization.tr("Plugins")
        case .quickJump(let initialQuery):
            return initialQuery.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(">")
                ? localization.tr("Command Palette…")
                : localization.tr("Quick Jump to Subgrid…")
        case .about: return localization.tr("About TreeSheets")
        case .checkUpdates: return localization.tr("Check for Updates…")
        }
    }
}

/// Structured outline, `#tag`, or `>` Command & Plugin item displayed in the Spotlight Quick-Jump / Command Palette (`QUICKJUMP` / `⌘⇧O`, `COMMANDPALETTE` / `⌘⌥⇧P`).
struct QuickJumpOutlineEntry: Identifiable, Equatable, Sendable {
    let path: CellPath
    let targetViewPath: CellPath
    let targetCellPath: CellPath
    let depth: Int
    let title: String
    let breadcrumbTrail: String
    let childCount: Int
    let isFolded: Bool
    let isCurrentView: Bool
    let isRecentView: Bool
    let isTagMatch: Bool
    let tagName: String?
    let tagBg: UInt32?
    let tagFg: UInt32?
    let isCommand: Bool
    let commandID: String?
    let categoryLabel: String?
    let shortcutDisplay: String?
    let isEnabled: Bool

    init(
        path: CellPath,
        targetViewPath: CellPath? = nil,
        targetCellPath: CellPath? = nil,
        depth: Int,
        title: String,
        breadcrumbTrail: String,
        childCount: Int,
        isFolded: Bool,
        isCurrentView: Bool,
        isRecentView: Bool = false,
        isTagMatch: Bool = false,
        tagName: String? = nil,
        tagBg: UInt32? = nil,
        tagFg: UInt32? = nil,
        isCommand: Bool = false,
        commandID: String? = nil,
        categoryLabel: String? = nil,
        shortcutDisplay: String? = nil,
        isEnabled: Bool = true
    ) {
        self.path = path
        self.targetViewPath = targetViewPath ?? path
        self.targetCellPath = targetCellPath ?? path
        self.depth = depth
        self.title = title
        self.breadcrumbTrail = breadcrumbTrail
        self.childCount = childCount
        self.isFolded = isFolded
        self.isCurrentView = isCurrentView
        self.isRecentView = isRecentView
        self.isTagMatch = isTagMatch
        self.tagName = tagName
        self.tagBg = tagBg
        self.tagFg = tagFg
        self.isCommand = isCommand
        self.commandID = commandID
        self.categoryLabel = categoryLabel
        self.shortcutDisplay = shortcutDisplay
        self.isEnabled = isEnabled
    }

    var id: String {
        if isCommand, let commandID {
            return "cmd:\(commandID)"
        }
        let base = targetCellPath.isEmpty ? "root" : targetCellPath.map(String.init).joined(separator: ".")
        return isTagMatch ? "tag:\(base)" : base
    }
}

/// Structured About metadata matching `upstream/src/document.h:2619-2642`.
struct TreeSheetsAboutInfo: Equatable {
    static let fallbackVersion: String = "2.24.14"

    static var appVersion: String {
        if let bundleVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            let trimmed = bundleVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return fallbackVersion
    }

    static var cliVersionLine: String {
        "TreeSheets \(appVersion) (macOS Native Swift + Metal)"
    }

    static var cliHelpText: String {
        """
        \(cliVersionLine)
        Usage: TreeSheetsApp [options] [files...]

        Options:
          -p, --portable           Store settings and plugins alongside the app (portable mode)
          -i, --isolated           Run an isolated instance without single-instance IPC
          -m, --minimized          Start minimized to the Dock or menu bar tray
          -a, --agent              Start local Unix-domain JSON-RPC automation server
          -d, --dump-builtins      Write Lobster ts.* builtin reference HTML and exit
          -v, --version            Print version information and exit
          -h, --help               Show this usage summary and exit
          --user-data-dir=<dir>    Override the user data and plugins directory
        """
    }

    let name: String
    let version: String
    let copyright: String
    let tagline: String
    let usesLabel: String
    let libraries: [String]
    let iconsAttributionHeader: String
    let iconsSourceURL: String
    let iconsLicenseURL: String

    var iconsAttribution: String {
        "\(iconsAttributionHeader)\n\(iconsSourceURL)\n\(iconsLicenseURL)"
    }

    var description: String {
        "\(tagline)\n\n\(usesLabel):\n\(libraries.joined(separator: "\n"))\n\n\(iconsAttribution)"
    }
}

// MARK: - System Pasteboard Adapter (`R027`, `R028`, `R068`)

@MainActor
protocol SystemPasteboardControlling: AnyObject {
    var changeCount: Int { get }
    func writeRich(text: String, html: String?, ctsData: Data?) throws
    func writePlainText(_ text: String) throws
    func writePNG(_ pngData: Data) throws
    func writeSVG(_ svgString: String) throws
    func readString() -> String?
    func readCTSData() -> Data?
    func readImageData() -> Data?
    func readImageWithScale() -> (data: Data, scale: Double)?
    func readSVGData() -> Data?
    func readFileURLs() -> [URL]
}

extension SystemPasteboardControlling {
    func readImageWithScale() -> (data: Data, scale: Double)? {
        readImageData().map { ($0, 1.0) }
    }

    func readFileURLs() -> [URL] { [] }
}

@MainActor
final class LiveNSPasteboardAdapter: SystemPasteboardControlling {
    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int {
        pasteboard.changeCount
    }

    func writeRich(text: String, html: String?, ctsData: Data?) throws {
        let item = NSPasteboardItem()
        var ok = item.setString(text, forType: .string)
        if let html, !html.isEmpty {
            ok = item.setString(html, forType: .html) && ok
        }
        if let ctsData {
            ok = item.setData(ctsData, forType: WorkbenchState.structuredPasteboardType) && ok
        }
        pasteboard.clearContents()
        guard ok, pasteboard.writeObjects([item]) else {
            throw TreeSheetsError.corruptedFile("Rich clipboard write unavailable.")
        }
    }

    func writePlainText(_ text: String) throws {
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            throw TreeSheetsError.corruptedFile("Clipboard write rejected.")
        }
    }

    func writePNG(_ pngData: Data) throws {
        pasteboard.clearContents()
        guard pasteboard.setData(pngData, forType: .png) else {
            throw TreeSheetsError.corruptedFile("Clipboard image write rejected.")
        }
    }

    func writeSVG(_ svgString: String) throws {
        let svgData = Data(svgString.utf8)
        let item = NSPasteboardItem()
        let okSVG = item.setData(svgData, forType: WorkbenchState.svgPasteboardType)
        let okStr = item.setString(svgString, forType: .string)
        pasteboard.clearContents()
        guard okSVG && okStr, pasteboard.writeObjects([item]) else {
            throw TreeSheetsError.corruptedFile("Clipboard SVG write rejected.")
        }
    }

    func readString() -> String? {
        pasteboard.string(forType: .string)
    }

    func readCTSData() -> Data? {
        pasteboard.data(forType: WorkbenchState.structuredPasteboardType)
    }

    func readImageData() -> Data? {
        readImageWithScale()?.data
    }

    /// Mirrors `GetImageFromMacClipboard()` in `upstream/src/macos.mm:4-41`:
    /// checks PNG, `public.jpeg`, and TIFF in order and extracts Retina `pixelWidth / pointSize.width`.
    func readImageWithScale() -> (data: Data, scale: Double)? {
        MetalCanvasView.readImageWithScale(from: pasteboard)
    }

    func readSVGData() -> Data? {
        pasteboard.data(forType: WorkbenchState.svgPasteboardType)
    }

    func readFileURLs() -> [URL] {
        (pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]) ?? []
    }
}

/// Isolated in-process pasteboard supporting rich, plain-text-only (`R027`), rejected-write (`R028`), PNG (`R068`), and SVG (`COPYSVG`) simulation.
@MainActor
final class SimulatedPasteboardAdapter: SystemPasteboardControlling {
    enum WriteBehavior: String, Sendable {
        case normal
        case plainTextOnly
        case rejectAllWrites
    }

    var behavior: WriteBehavior = .normal
    private(set) var changeCount: Int = 1
    private(set) var storedString: String? = nil
    private(set) var storedHTML: String? = nil
    private(set) var storedCTSData: Data? = nil
    private(set) var storedImageData: Data? = nil
    private(set) var storedImageScale: Double = 1.0
    private(set) var storedSVGData: Data? = nil
    private(set) var storedFileURLs: [URL] = []

    func writeRich(text: String, html: String?, ctsData: Data?) throws {
        switch behavior {
        case .rejectAllWrites:
            throw TreeSheetsError.corruptedFile("Copy cancelled")
        case .plainTextOnly:
            throw TreeSheetsError.corruptedFile("Rich clipboard unavailable")
        case .normal:
            changeCount += 1
            storedString = text
            storedHTML = html
            storedCTSData = ctsData
            storedImageData = nil
            storedSVGData = nil
            storedFileURLs = []
        }
    }

    func writePlainText(_ text: String) throws {
        if behavior == .rejectAllWrites {
            throw TreeSheetsError.corruptedFile("Copy cancelled")
        }
        changeCount += 1
        storedString = text
        storedHTML = nil
        storedCTSData = nil
        storedImageData = nil
        storedSVGData = nil
        storedFileURLs = []
    }

    func writePNG(_ pngData: Data) throws {
        if behavior == .rejectAllWrites {
            throw TreeSheetsError.corruptedFile("Copy cancelled")
        }
        changeCount += 1
        storedString = nil
        storedHTML = nil
        storedCTSData = nil
        storedImageData = pngData
        storedSVGData = nil
        storedFileURLs = []
    }

    func writeSVG(_ svgString: String) throws {
        if behavior == .rejectAllWrites {
            throw TreeSheetsError.corruptedFile("Copy cancelled")
        }
        changeCount += 1
        storedString = svgString
        storedHTML = nil
        storedCTSData = nil
        storedImageData = nil
        storedSVGData = (behavior == .plainTextOnly) ? nil : Data(svgString.utf8)
        storedFileURLs = []
    }

    func setExternalContent(
        string: String? = nil,
        html: String? = nil,
        ctsData: Data? = nil,
        imageData: Data? = nil,
        imageScale: Double = 1.0,
        svgData: Data? = nil,
        fileURLs: [URL] = []
    ) {
        changeCount += 1
        storedString = string
        storedHTML = html
        storedCTSData = ctsData
        storedImageData = imageData
        storedImageScale = imageScale
        storedSVGData = svgData
        storedFileURLs = fileURLs
    }

    func readString() -> String? { storedString }
    func readCTSData() -> Data? { storedCTSData }
    func readImageData() -> Data? { storedImageData }
    func readImageWithScale() -> (data: Data, scale: Double)? {
        storedImageData.map { ($0, storedImageScale) }
    }
    func readSVGData() -> Data? { storedSVGData }
    func readFileURLs() -> [URL] { storedFileURLs }
}

/// Isolated hover-status observable so live pointer hover updates (`upstream/src/tscanvas.h:102-104`,
/// `tsframe.h:2431-2462`) ONLY invalidate `StatusBarView` without triggering full-window SwiftUI or Metal redraws.
@MainActor
final class HoverStatusStore: ObservableObject {
    @Published var documentID: String? = nil
    @Published var selection: GridSelection? = nil

    func update(documentID nextDocID: String?, selection nextSelection: GridSelection?) {
        if let nextSelection, !nextSelection.isThin, let nextDocID {
            if documentID != nextDocID || selection != nextSelection {
                documentID = nextDocID
                selection = nextSelection
            }
        } else if selection != nil || documentID != nil {
            documentID = nil
            selection = nil
        }
    }

    func clearIfActive(for targetDocID: String? = nil) {
        if let targetDocID, self.documentID != targetDocID {
            return
        }
        if selection != nil || documentID != nil {
            documentID = nil
            selection = nil
        }
    }
}

enum ImageSizePromptMode: String, Sendable {
    case viewScalePercent
    case resampleWidth
    case resamplePercent

    /// Exact C++ `wxGetNumberFromUser` default (`upstream/src/document.h:3639-3646`).
    var defaultValue: Int {
        switch self {
        case .resampleWidth: return 500
        case .resamplePercent, .viewScalePercent: return 50
        }
    }

    /// Exact C++ `wxGetNumberFromUser` `[min, max]` bounds (`upstream/src/document.h:3639-3646`).
    var bounds: ClosedRange<Int> {
        switch self {
        case .resampleWidth: return 10...4000
        case .resamplePercent, .viewScalePercent: return 5...400
        }
    }

    /// Exact C++ dialog title (`upstream/src/document.h:3641, 3645`).
    var titleKey: String {
        "Image Resize"
    }

    /// Exact C++ prompt text (`upstream/src/document.h:3640, 3644`).
    var promptKey: String {
        switch self {
        case .resampleWidth: return "Please enter the new image width:"
        case .resamplePercent, .viewScalePercent: return "Please enter the percentage you want the image scaled by:"
        }
    }

    /// Exact C++ field caption (`upstream/src/document.h:3640, 3644`).
    var fieldLabelKey: String {
        switch self {
        case .resampleWidth: return "Width"
        case .resamplePercent, .viewScalePercent: return "%"
        }
    }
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
    static let svgPasteboardType = NSPasteboard.PasteboardType("public.svg-image")

    let launchConfig: LaunchConfiguration
    let localization: AppLocalization

    @Published var documents: [SheetDocument] = []
    @Published var tabLayout: TabLayout? = nil
    @Published var activeDocumentID: String = ""
    @Published var revisionToken: Int = 1
    @Published var settings: WorkbenchSettings = WorkbenchSettings()
    @Published var findMode: FindPanelMode? = nil
    @Published var findFocusToken: Int = 0
    @Published var formulaFocusToken: Int = 0
    @Published var activeInspectorPicker: InspectorAppearancePickerKind? = nil
    @Published var replaceText: String = ""
    @Published var inspectorOpen: Bool = false
    @Published var showPrintPreview: Bool = false
    @Published var statusMessage: String = ""
    @Published var activeDialog: WorkbenchDialog? = nil
    @Published var updateState: UpdateCheckState = .idle
    @Published var dismissedUpdateVersion: String? = nil
    private var updateTask: Task<Void, Never>? = nil
    @Published var encryptedDialogErrorMessage: String = ""
    /// Live editable draft for the `HYPERLINK` dialog (`upstream/src/document.h:3897-3908`).
    /// Auto-switches `internalLink = false` whenever a pasted/typed value satisfies `Text::IsURL`.
    struct HyperlinkDialogDraft: Equatable, Sendable {
        var targetText: String = ""
        var internalLink: Bool = false

        mutating func reset(target: String, internalLink: Bool) {
            self.targetText = target
            self.internalLink = internalLink
        }

        mutating func updateTarget(_ next: String) {
            self.targetText = next
            if TreeSheetsRichText.isURL(next.trimmingCharacters(in: .whitespacesAndNewlines)) {
                self.internalLink = false
            }
        }
    }

    /// Live editable draft for the `RUNSCRIPTCODE` ("Run Lobster code") dialog (`upstream/src/tsframe.h:1642-1735`).
    struct LobsterScriptEditorDraft: Equatable, Sendable {
        var code: String = ""
        var scriptFile: String = ""
        var errorMessage: String = ""
    }

    struct MenuScriptItem: Equatable, Hashable, Sendable {
        let label: String
        let path: String
        let isBundled: Bool
    }

    @Published var gridSizePromptDraft: GridSizePromptState = GridSizePromptState()
    @Published var hyperlinkDialogDraft: HyperlinkDialogDraft = HyperlinkDialogDraft()
    @Published var lobsterScriptEditorDraft: LobsterScriptEditorDraft = LobsterScriptEditorDraft()
    /// Optional bundled script list override for deterministic empty-menu testing.
    var bundledScriptsOverride: [String]? = nil
    /// Records the `file` argument passed to the most recent `lobsterEngine.runScript(file:code:)` invocation.
    var lastExecutedLobsterScriptFile: String? = nil
    @Published var agentServerRunning: Bool = false
    /// 3-choice prompt action for single-file `"TSFF"` paste/drop (`upstream/src/document.h:4253-4265`).
    enum FileDropCTSChoice: String, Sendable {
        case openFile
        case pastePath
        case cancel
    }

    /// Scripted `Autosave load` dialog choices (`"yes"`, `"no"`, `"cancel"`) dequeued in `openDocument` for deterministic E2E testing.
    var queuedRecoveryChoices: [String] = []
    /// Scripted 3-choice `"TSFF"` file paste/drop choices dequeued in `handleDroppedFiles` for deterministic headless testing.
    var queuedFileDropCTSChoices: [FileDropCTSChoice] = []
    /// Scripted Yes/No external file modification conflict choices (`true` = discard & reload, `false` = keep local edits)
    /// dequeued in `performAutoReloadCheck()` / `RELOAD` for deterministic headless testing (`upstream/src/tsframe.h:2188-2206`).
    var queuedExternalConflictChoices: [Bool] = []
    /// Re-entrancy guard matching C++ `watcherwaitingforuser` (`upstream/src/tsframe.h:2173, 2201-2204`).
    private(set) var isWaitingForExternalReloadConflictChoice: Bool = false
    /// Records the most recent localized conflict prompt title & body for diagnostics and headless tests.
    private(set) var lastExternalConflictPrompt: (title: String, message: String)? = nil
    /// Optional plugins directory override for isolated testing (defaults to `<userDataDirectory>/plugins/`).
    var pluginsDirectoryOverride: URL? = nil
    /// Most recent `HierarchyTransitionPluginLoader.reload` report.
    private(set) var lastPluginLoadReport: PluginLoadReport = PluginLoadReport()
    /// Loaded drop-in `"kind": "script"` Lobster command plugins.
    @Published private(set) var loadedScriptPlugins: [ScriptPlugin] = []
    /// Most recent `ScriptPluginLoader.reload` report.
    private(set) var lastScriptPluginLoadReport: ScriptPluginLoadReport = ScriptPluginLoadReport()
    /// Loaded drop-in `"kind": "theme"` color-palette plugins.
    @Published private(set) var loadedThemePlugins: [ThemePlugin] = []
    /// Most recent `ThemePluginLoader.reload` report.
    private(set) var lastThemePluginLoadReport: ThemePluginLoadReport = ThemePluginLoadReport()
    /// Unified deduplicated load errors across transition, script, and theme drop-in plugins.
    @Published private(set) var lastPluginLoadErrors: [String] = []
    /// Per-plugin live Metal shader compilation diagnostics keyed by transition plugin ID.
    @Published private(set) var pluginShaderErrorsByID: [String: String] = [:]
    /// Most recent `StarterPluginInstaller.install` report (for headless tests & diagnostics).
    private(set) var lastStarterPluginsInstallReport: StarterPluginsInstallReport? = nil
    /// Most recent `PluginBundleImporter.installPlugin` result (for headless tests & diagnostics).
    private(set) var lastInstalledPluginResult: InstalledPluginResult? = nil
    /// Live `plugins/` directory auto-reload watcher (enabled in GUI mode; opt-in in headless tests).
    private var pluginDirectoryWatcher: PluginDirectoryWatcher? = nil
    /// Count of debounced live hot-reloads triggered by `PluginDirectoryWatcher`.
    private(set) var pluginWatcherReloadCount: Int = 0
    /// Count of custom Metal transition pipeline cache invalidations across renderers.
    private(set) var pluginPipelineCacheInvalidationCount: Int = 0
    /// Count of `GlyphAtlas` font configuration synchronizations triggered by font preference changes.
    private(set) var fontAtlasSyncCount: Int = 0
    /// Records the last plugins folder opened by `OPENPLUGINSFOLDER` (for headless test verification).
    private(set) var lastOpenedPluginsFolderURL: URL? = nil
    /// Records the last user plugin manifest URL revealed in Finder (for headless test verification).
    private(set) var lastRevealedPluginManifestURL: URL? = nil
    /// Records the last user plugin source file URL opened for editing (for headless test verification).
    private(set) var lastEditedPluginSourceFileURL: URL? = nil
    /// Records the last user plugin archive URL exported via `exportUserPlugin` (for headless test verification).
    private(set) var lastExportedPluginArchiveURL: URL? = nil
    /// Records the last full user-plugin pack backup archive URL exported via `exportAllUserPlugins` (for headless test verification).
    private(set) var lastPluginBackupArchiveURL: URL? = nil
    /// Records the most recent multi-plugin backup pack restore report (for headless test verification).
    private(set) var lastPluginPackRestoreReport: PluginPackRestoreReport? = nil
    /// Maximum number of recently executed Command Palette (`>`) command IDs tracked in `recentCommandIDs`.
    nonisolated static let maxRecentCommandIDs: Int = 12

    /// Most recently executed Command Palette (`>`) command IDs, most-recent-first (bounded to `maxRecentCommandIDs`).
    var recentCommandIDs: [String] {
        get { settings.recentCommandIDs }
        set {
            var seen = Set<String>()
            var cleaned: [String] = []
            for raw in newValue {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
                cleaned.append(trimmed)
                if cleaned.count >= Self.maxRecentCommandIDs {
                    break
                }
            }
            settings.recentCommandIDs = cleaned
        }
    }

    /// Total count of installed user plugins across transitions, scripts, and themes.
    var userPluginCount: Int {
        let userTransitionCount = HierarchyTransitionRegistry.shared.allPlugins.filter {
            !HierarchyTransitionRegistry.builtInPluginIDs.contains($0.id)
        }.count
        return userTransitionCount + loadedScriptPlugins.count + loadedThemePlugins.count
    }
    /// Records the last transition plugin ID previewed via `previewTransitionPlugin(id:)`.
    private(set) var lastPreviewedTransitionPluginID: String? = nil
    /// Tracks the in-flight async task spawned when a `pluginscript:<id>` command is triggered via menu or keyboard shortcut.
    private(set) var activeScriptPluginTask: Task<Void, Never>? = nil

    var isPluginDirectoryWatcherRunning: Bool {
        pluginDirectoryWatcher?.isRunning ?? false
    }

    var pluginWatcherDescriptorCount: Int {
        pluginDirectoryWatcher?.watchedDescriptorCount ?? 0
    }
    /// Optional docs directory override for deterministic `TUTORIALWEBPAGE` / `SCRIPTREFERENCE` testing.
    var docsDirectoryOverride: URL? = nil
    /// Last help document URL resolved by `TUTORIALWEBPAGE` or `SCRIPTREFERENCE`.
    private(set) var lastOpenedHelpURL: URL? = nil

    var isPortableMode: Bool {
        launchConfig.portable
    }

    // Tab drag-and-drop & window lifecycle state
    @Published var draggingTabID: String? = nil
    @Published var activeTabDropPreview: TabDropPreview? = nil
    @Published var isWindowMinimized: Bool = false
    /// Headless/testable fullscreen state override for `FULLSCREEN` & `CANCELEDIT` (`upstream/src/document.h:3301-3304`).
    var simulatedFullScreen: Bool? = nil
    /// Headless/testable macOS Dark Mode override for `INVERTRENDER` (`followdarkmode` / `colormask`, `upstream/src/system.h:174`).
    var simulatedDarkMode: Bool? = nil
    private var appearanceObservation: NSKeyValueObservation? = nil
    private(set) var fullScreenToggleCount: Int = 0
    private(set) var pendingExternalOpenURLs: [URL] = []
    private(set) var dockReopenCount: Int = 0
    private(set) var canvasFocusRequestCount: Int = 0

    lazy var lobsterEngine = LobsterScriptEngine(workbench: self)
    lazy var agentServer = AgentSocketServer(workbench: self)
    let globalHotKeyController = GlobalHotKeyController()
    let trayIconController = TrayIconController()
    let hoverStatusStore = HoverStatusStore()

    /// Callback set by `AppMenuController` to rebuild native macOS `NSMenu`s when shortcuts, templates, or scripts change.
    var rebuildMenus: (() -> Void)? = nil
    /// Persistent `AppMenuController` retained so `NSMenuItem.target` weak references remain valid for canvas popup context menus.
    var menuController: AppMenuController? = nil

    /// Tracks companion split-pane views viewing the SAME underlying document (`doc.id -> clusterID`).
    private var linkedDocumentClusters: [String: String] = [:]
    private var documentVariables: [String: [String: Cell]] = [:]
    /// Remembers the active password per document cluster so external re-encryptions with a fresh Argon2id salt auto-reload seamlessly.
    private var documentPasswords: [String: String] = [:]
    private var openingPaths = Set<String>()
    var pasteboard: SystemPasteboardControlling = LiveNSPasteboardAdapter()
    /// Workbench-wide last inserted image or Nuvola symbol icon (`treesheet/src/ui/io.ts:171-185` & `workbench.ts:890, 1353`).
    var lastPicture: TreeSheetsCore.Picture? = nil
    /// Records URLs/file paths launched by `BROWSE`, `BROWSEF`, and `openLinkTarget` (for status diagnostics & headless tests).
    private(set) var lastOpenedLinks: [String] = []
    private var internalClipboard: (changeCount: Int, payload: StructuredClipboard, matchesClipboard: Bool)? = nil
    private var periodicTimer: Timer? = nil
    private var lastAutoSaveCheckTime: Date = .distantPast
    private var pendingConflictPaths = Set<String>()
    private var pendingSaveAsSnapshot: PendingSaveAsSnapshot? = nil
    private var sharedMetalRenderer: TreeSheetsMetalRenderer? = nil
    private var lastNormalWindowFrame: PersistedWindowFrame? = nil
    var restoreZoomedOnDeminiaturize: Bool = false
    private(set) var isReady: Bool = false
    var isTerminating: Bool = false
    weak var mainWindow: NSWindow? = nil

    private struct PendingSaveAsSnapshot {
        let documentID: String
        let version: String
        let sheet: Sheet
        let protection: CTSProtection?
        let password: String?
        let filtered: Set<CellPath>?
        let variables: [String: Cell]
    }

    var hasPendingSaveAs: Bool {
        pendingSaveAsSnapshot != nil
    }

    func queueRecoveryChoice(_ choice: String) {
        let normalized = choice.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !normalized.isEmpty {
            queuedRecoveryChoices.append(normalized)
        }
    }

    func clearQueuedRecoveryChoices() {
        queuedRecoveryChoices.removeAll()
    }

    func queueFileDropCTSChoice(_ choice: FileDropCTSChoice) {
        queuedFileDropCTSChoices.append(choice)
    }

    func clearQueuedFileDropCTSChoices() {
        queuedFileDropCTSChoices.removeAll()
    }

    func queueExternalConflictChoice(reload: Bool) {
        queuedExternalConflictChoices.append(reload)
    }

    func clearQueuedExternalConflictChoices() {
        queuedExternalConflictChoices.removeAll()
    }

    /// Formats the exact C++ `OnFileSystemEvent` conflict prompt title & body (`upstream/src/tsframe.h:2198-2203`).
    func externalReloadConflictPrompt(for fileURL: URL) -> (title: String, message: String) {
        let title = localization.tr("File modification conflict!")
        let message = localization.tr(
            "%s\nhas been modified on disk by another program / computer:\nWould you like to discard your changes and re-load from disk?"
        ).replacingOccurrences(of: "%s", with: fileURL.path)
        return (title, message)
    }

    /// Returns `true` if the file at `url` begins with the 4-byte TreeSheets binary magic `"TSFF"` (`upstream/src/document.h:4251-4253`).
    nonisolated static func hasTSFFMagic(at url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 4), head.count == 4 else { return false }
        return head.elementsEqual([0x54, 0x53, 0x46, 0x46])
    }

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
        _ = reloadUserTransitionPlugins(emitStatus: false)
        globalHotKeyController.onTrigger = { [weak self] in
            self?.toggleWindowViaGlobalHotKey()
        }
        trayIconController.headless = launchConfig.headless
        trayIconController.onRestore = { [weak self] in
            self?.restoreWindowFromMinimized()
        }
        trayIconController.onQuit = { [weak self] in
            guard let self, !self.launchConfig.headless else { return }
            NSApp.terminate(nil)
        }
        if let app = NSApp {
            appearanceObservation = app.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.handleSystemAppearanceDidChange()
                }
            }
        }
    }

    // MARK: - Computed Document, Pane & Focus Accessors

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

    var effectiveStartMinimized: Bool {
        launchConfig.minimized || settings.startMinimized
    }

    var windowTitle: String {
        guard let doc = activeDocument else {
            return localization.windowTitle(documentName: "", modifiedMark: "")
        }
        let displayName = doc.name.isEmpty ? localization.tr("Untitled") : doc.name
        return localization.windowTitle(documentName: displayName, modifiedMark: doc.modificationIndicator)
    }

    func ensureMenuController(managesMainMenuBar: Bool) -> AppMenuController {
        if let existing = menuController {
            if managesMainMenuBar {
                existing.enableMainMenuManagement()
            }
            return existing
        }
        let created = AppMenuController(workbench: self, managesMainMenuBar: managesMainMenuBar)
        menuController = created
        return created
    }

    func makeCanvasContextMenu(tagPopup: Bool) -> NSMenu {
        ensureMenuController(managesMainMenuBar: false).buildCanvasContextMenu(tagPopup: tagPopup)
    }

    func focusActiveCanvas() {
        canvasFocusRequestCount += 1
        guard !launchConfig.headless || mainWindow != nil else { return }
        WorkbenchFocusHelper.restoreCanvasFocus(in: mainWindow, activeDocumentID: activeDocument?.id)
    }

    /// Synchronizes live search text and `sys->darkennonmatchingcells` (`upstream/src/tsframe.h:2006-2011`).
    func updateSearch(_ query: String) {
        settings.viewOptions.search = query
        settings.viewOptions.darken = !query.isEmpty
    }

    func clearSearch() {
        updateSearch("")
    }

    func closeFindBar() {
        findMode = nil
        settings.viewOptions.darken = false
        bumpRevision()
        focusActiveCanvas()
    }

    func closeInspector() {
        inspectorOpen = false
        activeInspectorPicker = nil
        bumpRevision(persistSession: true)
        focusActiveCanvas()
    }

    func closePrintPreview() {
        showPrintPreview = false
        bumpRevision()
        focusActiveCanvas()
    }

    func variables(for doc: SheetDocument) -> [String: Cell] {
        let key = linkedClusterID(for: doc.id)
        return documentVariables[key] ?? [:]
    }

    func setVariables(_ vars: [String: Cell], for doc: SheetDocument) {
        let key = linkedClusterID(for: doc.id)
        documentVariables[key] = vars
    }

    /// Resolves whether a macOS `NSAppearance` is dark (`wxSystemSettings::GetAppearance().IsDark()`, `upstream/src/system.h:174`).
    static func isDarkAppearance(_ appearance: NSAppearance?) -> Bool {
        appearance?.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    var isSystemDarkMode: Bool {
        if let simulatedDarkMode {
            return simulatedDarkMode
        }
        let appearance = mainWindow?.effectiveAppearance ?? NSApp?.effectiveAppearance
        return Self.isDarkAppearance(appearance)
    }

    /// Mirrors `sys->colormask = (followdarkmode && wxSystemSettings::GetAppearance().IsDark()) ? 0x00FFFFFF : 0` (`upstream/src/system.h:174`).
    var effectiveInvertRender: Bool {
        settings.inverted && isSystemDarkMode
    }

    var colorMask: UInt32 {
        effectiveInvertRender ? 0x00FFFFFF : 0
    }

    func effectiveInvertRender(isDarkAppearance: Bool?) -> Bool {
        let isDark = simulatedDarkMode ?? isDarkAppearance ?? isSystemDarkMode
        return settings.inverted && isDark
    }

    /// Mirrors `TSFrame::OnSysColourChanged` (`upstream/src/tsframe.h:2236-2240`): recomputes `colormask` and refreshes live canvases.
    func handleSystemAppearanceDidChange() {
        guard !isTerminating else { return }
        bumpRevision()
    }

    func canvasConfiguration(for doc: SheetDocument, isDarkAppearance: Bool? = nil) -> CanvasHostConfiguration {
        CanvasHostConfiguration(
            viewOptions: settings.viewOptions,
            zoomWheel: settings.zoomWheel,
            hoverZoom: settings.hoverZoom,
            inverted: effectiveInvertRender(isDarkAppearance: isDarkAppearance),
            flatCopy: settings.flatCopy,
            defaultJPEG: settings.defaultJPEG,
            defaultColumnWidth: settings.defaultColumnWidth,
            isFocusedPane: doc.id == activeDocument?.id,
            revisionToken: revisionToken,
            hierarchyTransitionPluginID: settings.hierarchyTransitionPluginID,
            hierarchyTransitionDurationScale: settings.hierarchyTransitionDurationScale,
            animationsEnabled: !launchConfig.headless
        )
    }

    func updateHoverStatus(for doc: SheetDocument, selection: GridSelection?) {
        guard doc.id == activeDocument?.id else {
            if selection == nil {
                hoverStatusStore.clearIfActive(for: doc.id)
            }
            return
        }
        if let selection, !selection.isThin {
            hoverStatusStore.update(documentID: doc.id, selection: selection)
        } else {
            hoverStatusStore.clearIfActive(for: doc.id)
        }
    }

    func bumpRevision(persistSession shouldPersistSession: Bool = false) {
        hoverStatusStore.clearIfActive()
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

    // MARK: - Status Bar 5-Field Calculator (`upstream/src/tsframe.h:2431-2473`, `tscanvas.h:102-104`)

    /// Computes `[statusMessage, editedTimestamp, columnWidthRange, relativeSizeRange, charsOrCellsCount]`.
    /// When hovering a non-thin cell (`hoverStatusStore`), Fields 1–3 reflect the hovered cell while Field 0
    /// (`statusMessage`) and Field 4 (`cells`/`chars`) remain bound to the active selection (`UpdateStatus(doc->hover, false)`).
    func statusBarFields(for doc: SheetDocument?) -> [String] {
        guard let doc else {
            return [statusMessage, "", "", "", ""]
        }

        let sel = doc.doc.selection
        let hoveredSel: GridSelection? = (hoverStatusStore.documentID == doc.id)
            ? hoverStatusStore.selection.flatMap { $0.isThin ? nil : $0 }
            : nil

        let metricRegions: [GridSelection]
        if let hoveredSel {
            metricRegions = [hoveredSel]
        } else if let sel, !sel.isThin {
            metricRegions = (doc.extraSelections + [sel]).filter { !$0.isThin }
        } else {
            metricRegions = []
        }

        var metricCells: [Cell] = []
        var metricWidths: [Int] = []
        for region in metricRegions {
            guard let regionGrid = doc.doc.cell(at: region.grid)?.grid else { continue }
            let minY = max(0, region.y)
            let maxY = min(regionGrid.rows, region.y + region.h)
            let minX = max(0, region.x)
            let maxX = min(regionGrid.cols, region.x + region.w)
            guard minY < maxY, minX < maxX else { continue }
            let widthHi = min(regionGrid.widths.count, maxX)
            if minX < widthHi {
                metricWidths.append(contentsOf: regionGrid.widths[minX..<widthHi])
            }
            for r in minY..<maxY {
                for c in minX..<maxX {
                    metricCells.append(regionGrid.cells[r * regionGrid.cols + c])
                }
            }
        }

        func formatRange(_ values: [Int]) -> String {
            guard let lo = values.min(), let hi = values.max() else { return "" }
            return (lo == hi) ? "\(lo)" : "\(lo)-\(hi)"
        }

        // Field 1: `Edited <LocaleDate> <LocaleTime>`
        var editedField = ""
        if !metricCells.isEmpty {
            let maxEdited = metricCells.map(\.edited).max() ?? 0
            if maxEdited > 0 {
                let date = Date(timeIntervalSince1970: Double(maxEdited) / 1000.0)
                let dateStr = DateFormatter.localizedString(from: date, dateStyle: .short, timeStyle: .none)
                let timeStr = DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .medium)
                editedField = Self.replaceSequentialPercentS(
                    in: localization.tr("Edited %s %s"),
                    with: [dateStr, timeStr]
                )
            }
        }

        // Field 2: `Width <min>` or `Width <min>-<max>`
        var widthField = ""
        if !metricWidths.isEmpty {
            let rangeStr = formatRange(metricWidths)
            widthField = localization.tr("Width %s").replacingOccurrences(of: "%s", with: rangeStr)
        }

        // Field 3: `Size <min>` or `Size <min>-<max>` (`-cell.size`)
        var sizeField = ""
        if !metricCells.isEmpty {
            let rangeStr = formatRange(metricCells.map { Int(-$0.size) })
            sizeField = localization.tr("Size %s").replacingOccurrences(of: "%s", with: rangeStr)
        }

        // Field 4: `<N> characters` when inline-editing with non-empty text selection, else `<w * h> cells`
        // Always computed from `doc.doc.selection` (`UpdateStatus(doc->hover, false)` keeps `updateamount == false`).
        var countField = ""
        var selectedChars = 0
        if let editState = doc.editing, let one = doc.one {
            let utf16 = one.text.utf16
            let lo = max(0, min(utf16.count, min(editState.caret.start, editState.caret.end)))
            let hi = max(lo, min(utf16.count, max(editState.caret.start, editState.caret.end)))
            if hi > lo {
                let startIdx = utf16.index(utf16.startIndex, offsetBy: lo)
                let endIdx = utf16.index(utf16.startIndex, offsetBy: hi)
                selectedChars = String(utf16[startIdx..<endIdx])?.unicodeScalars.count ?? (hi - lo)
            }
        }
        if selectedChars > 0 {
            countField = localization.tr("%d characters").replacingOccurrences(of: "%d", with: "\(selectedChars)")
        } else if let sel {
            countField = localization.tr("%d cells").replacingOccurrences(of: "%d", with: "\(sel.w * sel.h)")
        }

        return [statusMessage, editedField, widthField, sizeField, countField]
    }

    private static func replaceSequentialPercentS(in template: String, with values: [String]) -> String {
        var result = template
        for val in values {
            if let range = result.range(of: "%s") {
                result.replaceSubrange(range, with: val)
            }
        }
        return result
    }

    // MARK: - Custom Shortcuts & Keymap Presets (`R057`, `R058`, `R100`)

    var activePresetShortcuts: [String: String] {
        AppMenuController.defaultShortcuts(for: settings.keymapPreset)
    }

    func setKeymapPreset(_ preset: KeymapPreset) {
        settings.keymapPreset = preset
        savePreferences()
        rebuildMenus?()
        let label = localization.tr(preset.localizationKey)
        statusMessage = localization.tr("Keymap Preset: %s").replacingOccurrences(of: "%s", with: label)
        bumpRevision()
    }

    /// Returns the active normalized shortcut combo for `commandID` (or `""` if unbound or reassigned to another command).
    func effectiveShortcut(for commandID: String) -> String {
        if let custom = settings.shortcuts[commandID] {
            return custom.isEmpty ? "" : ShortcutManager.combo(custom)
        }
        guard let def = activePresetShortcuts[commandID] else {
            return ""
        }
        let normDef = ShortcutManager.combo(def)
        // R100: If another command explicitly claimed `normDef`, `commandID` loses its default binding!
        let stolen = settings.shortcuts.contains { otherID, bound in
            otherID != commandID && !bound.isEmpty && ShortcutManager.combo(bound) == normDef
        }
        return stolen ? "" : normDef
    }

    /// Assigns (or clears when `rawShortcut` is empty) a custom shortcut for `commandID`, removing any previous owner (`R100`).
    func setCustomShortcut(commandID: String, shortcut rawShortcut: String) {
        let presetDefaults = activePresetShortcuts
        let trimmed = rawShortcut.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if presetDefaults[commandID] != nil {
                settings.shortcuts[commandID] = ""
            } else {
                settings.shortcuts.removeValue(forKey: commandID)
            }
        } else {
            let binding = ShortcutManager.combo(trimmed)
            guard !binding.isEmpty else { return }
            // R100: Ensure `commandID` becomes the SOLE owner of `binding`!
            for (existingID, existingCombo) in Array(settings.shortcuts) {
                if !existingCombo.isEmpty && ShortcutManager.combo(existingCombo) == binding {
                    if presetDefaults[existingID] != nil {
                        settings.shortcuts[existingID] = ""
                    } else {
                        settings.shortcuts.removeValue(forKey: existingID)
                    }
                }
            }
            settings.shortcuts[commandID] = binding
        }
        savePreferences()
        rebuildMenus?()
        bumpRevision()
    }

    func resetAllCustomShortcuts() {
        settings.shortcuts.removeAll()
        savePreferences()
        rebuildMenus?()
        bumpRevision()
    }

    /// Opens the interactive 5-minute MacBook Modern (Zero-Fn) tutorial `.cts` tab.
    @discardableResult
    func openMacBookModernTutorial() -> SheetDocument {
        let docName = KeymapTutorialBuilder.tutorialDocumentName(for: localization)
        if let existing = documents.first(where: { $0.fileURL == nil && $0.name == docName }) {
            activateDocument(existing)
            return existing
        }
        let sheet = KeymapTutorialBuilder.buildMacBookTutorialSheet(localization: localization)
        let doc = SheetDocument(doc: sheet, name: docName, fileURL: nil)
        addDocument(doc, insertFirst: false, activate: true)
        statusMessage = localization.tr("Opened MacBook Modern interactive tutorial.")
        bumpRevision()
        return doc
    }

    /// Opens (or refreshes) the live Shortcut Cheat Sheet `.cts` tab reflecting the active keymap preset + custom overrides.
    @discardableResult
    func openShortcutCheatSheet() -> SheetDocument {
        let docName = KeymapTutorialBuilder.cheatSheetDocumentName(for: localization)
        let sheet = KeymapTutorialBuilder.buildShortcutCheatSheet(workbench: self)
        if let existing = documents.first(where: { $0.fileURL == nil && $0.name == docName && !$0.dirty }) {
            let refreshed = SheetDocument(doc: sheet, name: docName, fileURL: nil)
            existing.syncDocumentState(from: refreshed)
            activateDocument(existing)
            statusMessage = localization.tr("Updated Shortcut Cheat Sheet.")
            bumpRevision()
            return existing
        }
        let doc = SheetDocument(doc: sheet, name: docName, fileURL: nil)
        addDocument(doc, insertFirst: false, activate: true)
        statusMessage = localization.tr("Opened Shortcut Cheat Sheet.")
        bumpRevision()
        return doc
    }

    /// Opens the shortcut customization dialog (`CUSTKEY`), optionally pre-selected to a specific
    /// command or plugin command ID (e.g., `"transition:<id>"`, `"pluginscript:<id>"`, `"theme:<id>"`).
    func openCustomizeShortcuts(forCommandID commandID: String? = nil) {
        let normalized = commandID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved: String? = (normalized?.isEmpty == false) ? normalized : nil
        activeDialog = .customizeShortcuts(initialCommandID: resolved)
        bumpRevision()
    }

    /// Cancels the shortcut customization dialog (`upstream/src/document.h:3005`):
    /// closes the modal and emits localized `"Keybinding cancelled."`.
    func cancelCustomizeShortcuts() {
        activeDialog = nil
        statusMessage = localization.tr("Keybinding cancelled.")
        bumpRevision()
    }

    /// Sets the default column width in full C++ range `1...1000` (`upstream/src/tsframe.h:1806-1812`).
    func setDefaultColumnWidth(_ width: Int) {
        settings.defaultColumnWidth = max(1, min(1000, width))
        savePreferences()
        bumpRevision()
    }

    /// Resolves a normalized keystroke combo (`ShortcutManager.shortcut(from: event)`) to a workbench command ID (`main.tsx` lines 90–95).
    func resolveCommand(forNormalizedShortcut keyCombo: String) -> String? {
        guard !keyCombo.isEmpty else { return nil }
        if let customHit = settings.shortcuts.first(where: { cmdID, bound in
            guard !bound.isEmpty && ShortcutManager.combo(bound) == keyCombo else { return false }
            if cmdID.hasPrefix("pluginscript:") {
                let pluginID = String(cmdID.dropFirst("pluginscript:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return loadedScriptPlugins.contains(where: { $0.id == pluginID }) && isScriptPluginEnabled(pluginID)
            }
            if cmdID.hasPrefix("transition:") {
                let pluginID = String(cmdID.dropFirst("transition:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return HierarchyTransitionRegistry.shared.contains(id: pluginID)
            }
            if cmdID.hasPrefix("theme:") {
                let themeID = String(cmdID.dropFirst("theme:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return allThemePlugins.contains(where: { $0.id == themeID })
            }
            return true
        })?.key {
            return customHit
        }
        var extraDefaults: [String: String] = [
            "INSERT": "ENTERGRID",
            "CTRL+SHIFT+ENTER": "ENTERGRIDN",
            "CTRL+SHIFT+Z": "REDO",
            "CTRL+Y": "REDO"
        ]
        if settings.keymapPreset == .classic {
            extraDefaults["CTRL+G"] = "ENTERGRID"
            extraDefaults["F10"] = "FOLD"
            extraDefaults["CTRL+F10"] = "FOLD"
        }
        let presetDefaults = activePresetShortcuts
        for (id, def) in presetDefaults {
            if settings.shortcuts[id] == nil && ShortcutManager.combo(def) == keyCombo {
                return id
            }
        }
        if let extraID = extraDefaults[keyCombo], settings.shortcuts[extraID] == nil {
            return extraID
        }
        return nil
    }

    // MARK: - Spatial Context Minimap Navigation

    /// Jumps from the currently zoomed subgrid (`doc.doc.view.count > 0`) to a sibling cell `childIndex`
    /// in the enclosing parent grid (`parentPath = Array(doc.doc.view.dropLast())`):
    /// - If the target sibling owns a subgrid (`grid != nil` with cells), switches `doc.doc.view` directly
    ///   to `parentPath + [childIndex]` (triggering our 120Hz Metal lateral transition) and selects its first cell.
    /// - If the target sibling has no subgrid (leaf cell), zooms out to `parentPath` and selects that sibling cell cleanly.
    /// - Returns `false` (safe no-op) on root Overview (`doc.doc.view.isEmpty`) or out-of-bounds `childIndex`.
    @discardableResult
    func jumpToSiblingCellInParentGrid(childIndex: Int, in document: SheetDocument? = nil) -> Bool {
        guard let doc = document ?? activeDocument else { return false }
        guard !doc.doc.view.isEmpty else { return false }
        let parentPath = Array(doc.doc.view.dropLast())
        guard let parentGrid = doc.doc.cell(at: parentPath)?.grid,
              parentGrid.cols > 0,
              childIndex >= 0,
              childIndex < parentGrid.cells.count else {
            return false
        }

        if activeDocument?.id != doc.id {
            activateDocument(doc, focusCanvas: false)
        }

        doc.finish()
        let previousView = doc.doc.view
        let targetPath = parentPath + [childIndex]
        let targetCell = parentGrid.cells[childIndex]

        if let subgrid = targetCell.grid, subgrid.cols > 0, subgrid.rows > 0, !subgrid.cells.isEmpty {
            if doc.doc.view != targetPath {
                doc.doc.view = targetPath
                doc.recordViewHistoryTransition(from: previousView)
                doc.anchor = nil
                doc.choose(GridSelection(grid: targetPath, x: 0, y: 0, w: 1, h: 1))
            }
        } else {
            doc.doc.view = parentPath
            doc.recordViewHistoryTransition(from: previousView)
            doc.anchor = nil
            let x = childIndex % parentGrid.cols
            let y = childIndex / parentGrid.cols
            doc.choose(GridSelection(grid: parentPath, x: x, y: y, w: 1, h: 1))
        }

        syncLinkedViews(from: doc)
        bumpRevision(persistSession: true)
        focusActiveCanvas()
        return true
    }

    /// Returns all sibling cell indices (row-major order) in the enclosing parent grid
    /// that own a non-empty subgrid when zoomed (`doc.doc.view.count > 0`).
    /// Returns an empty array at root Overview (`doc.doc.view.isEmpty`).
    func siblingSubgridIndices(in doc: SheetDocument? = nil) -> [Int] {
        guard let targetDoc = doc ?? activeDocument,
              !targetDoc.doc.view.isEmpty else {
            return []
        }
        let parentPath = Array(targetDoc.doc.view.dropLast())
        guard let parentGrid = targetDoc.doc.cell(at: parentPath)?.grid,
              parentGrid.cols > 0,
              parentGrid.rows > 0 else {
            return []
        }
        return parentGrid.cells.indices.filter { idx in
            guard let sub = parentGrid.cells[idx].grid else { return false }
            return sub.cols > 0 && sub.rows > 0 && !sub.cells.isEmpty
        }
    }

    /// Steps cyclically by `delta` (`-1` = `PREVSIBLING`, `+1` = `NEXTSIBLING`) across sibling cells
    /// in the enclosing parent grid that own a non-empty subgrid, triggering the 120Hz directional
    /// Metal lateral slide-morph via `jumpToSiblingCellInParentGrid(childIndex:in:)`.
    /// Returns `false` as a zero-mutation no-op at root Overview or when `< 2` sibling subgrids exist.
    @discardableResult
    func stepSiblingSubgrid(delta: Int, in doc: SheetDocument? = nil) -> Bool {
        guard delta != 0,
              let targetDoc = doc ?? activeDocument,
              !targetDoc.doc.view.isEmpty,
              let currentIndex = targetDoc.doc.view.last else {
            return false
        }
        let siblings = siblingSubgridIndices(in: targetDoc)
        guard siblings.count >= 2,
              let pos = siblings.firstIndex(of: currentIndex) else {
            return false
        }
        let count = siblings.count
        let nextPos = ((pos + delta) % count + count) % count
        let targetIndex = siblings[nextPos]
        guard targetIndex != currentIndex else {
            return false
        }
        return jumpToSiblingCellInParentGrid(childIndex: targetIndex, in: targetDoc)
    }

    // MARK: - Spotlight Outline Quick-Jump Palette (`QUICKJUMP` / `⌘⇧O`)

    /// Safe cap on returned Spotlight Quick-Jump outline entries so opening stays instant (`< 5ms`) on 50k-cell sheets.
    nonisolated static let quickJumpMaxEntries: Int = 500
    /// Hard pre-order subgrid traversal cap when filtering very large sheets.
    private static let quickJumpSearchScanCap: Int = 2_000

    /// Collects `L0 · Overview` (`path: []`) plus every cell in `doc` that owns a subgrid (`cell.grid != nil`)
    /// via pre-order traversal, then filters and ranks matches against `query`:
    /// - When `query` starts with `">"`, enters **Command & Plugin Palette** mode (works even when `doc == nil`),
    ///   indexing all actionable TreeSheets commands from `AppMenuController.customizableBaseCommandPairs`
    ///   (searchable by BOTH localized title and English title + command ID), enabled `.lobster` Script plugins,
    ///   Hierarchy Transition plugins (marking active), and Theme plugins (marking active), with active shortcut
    ///   badges (respecting `CUSTKEY` overrides) and live enablement state matching menu validation.
    /// - When `query` starts with `"#"`, enters `#tag` mode and indexes cells whose text matches any document tag
    ///   in `doc.doc.tags` (case-insensitive, capped at `maxEntries`), carrying `{tagBg, tagFg}` color metadata and
    ///   resolving leaf vs. subgrid target paths cleanly.
    /// - Otherwise uses case-insensitive multi-token substring matching across `title` and `breadcrumbTrail`
    ///   (preferring prefix / title matches first, preserving pre-order document order on ties).
    /// - Marks views appearing in `doc.viewHistoryBack` / `doc.viewHistoryForward` with `isRecentView = true`
    ///   and gently boosts recent subgrid views right beneath `L0 · Overview` on empty queries.
    func quickJumpEntries(
        for doc: SheetDocument?,
        query: String = "",
        maxEntries: Int = WorkbenchState.quickJumpMaxEntries
    ) -> [QuickJumpOutlineEntry] {
        let limit = max(1, maxEntries)
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)

        // `>` Command & Plugin Palette Mode (accessible even with 0 open documents!)
        if trimmedQuery.hasPrefix(">") {
            let rawCmdQuery = String(trimmedQuery.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            return quickJumpCommandEntries(query: rawCmdQuery, maxEntries: limit)
        }

        guard let doc else { return [] }
        let overviewTitle = localization.tr("Overview")
        let cellFallbackTemplate = localization.tr("Cell (%c, %r)")
        let currentView = doc.doc.view

        // Build recency rank map (0 = most recent) from view history stacks (back then forward, most-recent-first).
        var recentRankByPath: [CellPath: Int] = [:]
        var nextRecentRank = 0
        for historyPath in doc.viewHistoryBack.reversed() where recentRankByPath[historyPath] == nil {
            recentRankByPath[historyPath] = nextRecentRank
            nextRecentRank += 1
        }
        for historyPath in doc.viewHistoryForward.reversed() where recentRankByPath[historyPath] == nil {
            recentRankByPath[historyPath] = nextRecentRank
            nextRecentRank += 1
        }

        var evaluatedCache: [CellPath: String]? = nil
        func resolveDisplayText(for cell: Cell, at path: CellPath) -> String {
            if cell.type == 6 {
                if evaluatedCache == nil {
                    evaluatedCache = doc.evaluatedFormulas(variables: variables(for: doc))
                }
                return evaluatedCache?[path] ?? cell.text
            }
            return cell.text
        }

        func formatSectionTitle(for cell: Cell, at path: CellPath, idx: Int, cols: Int) -> String {
            let rawText = resolveDisplayText(for: cell, at: path)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let firstLine = rawText.components(separatedBy: .newlines).first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !firstLine.isEmpty {
                return firstLine
            }
            let col = (idx % cols) + 1
            let row = (idx / cols) + 1
            return cellFallbackTemplate
                .replacingOccurrences(of: "%c", with: "\(col)")
                .replacingOccurrences(of: "%r", with: "\(row)")
        }

        // `#tag` Mode: list or filter cells matching document tags (`doc.doc.tags`).
        if trimmedQuery.hasPrefix("#") {
            guard !doc.doc.tags.isEmpty, let rootGrid = doc.doc.root.grid, !rootGrid.cells.isEmpty else {
                return []
            }
            var tagByLowerName: [String: TagEntry] = [:]
            tagByLowerName.reserveCapacity(doc.doc.tags.count)
            for tag in doc.doc.tags {
                let lower = tag.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !lower.isEmpty, tagByLowerName[lower] == nil else { continue }
                tagByLowerName[lower] = tag
            }
            guard !tagByLowerName.isEmpty else { return [] }

            let rawTagQuery = String(trimmedQuery.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            let tagQueryLower = rawTagQuery.lowercased()
            let tagTokens = tagQueryLower
                .split(whereSeparator: { $0.isWhitespace })
                .map(String.init)
            let isFilteringTags = !tagTokens.isEmpty
            let tagScanLimit = isFilteringTags ? max(limit, Self.quickJumpSearchScanCap) : limit

            var matchedTagEntries: [QuickJumpOutlineEntry] = []
            matchedTagEntries.reserveCapacity(min(limit, 64))
            var currentPath: CellPath = []
            var trailComponents: [String] = [overviewTitle]

            func walkTaggedCells(in grid: Grid, depth: Int, ancestorFolded: Bool) {
                guard matchedTagEntries.count < tagScanLimit else { return }
                let cols = max(1, grid.cols)
                let gridIsFolded = ancestorFolded || grid.folded
                for idx in 0..<grid.cells.count {
                    guard matchedTagEntries.count < tagScanLimit else { return }
                    let cell = grid.cells[idx]
                    currentPath.append(idx)

                    let rawText = (cell.type == 6) ? resolveDisplayText(for: cell, at: currentPath) : cell.text
                    let trimmedCellText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let matchedTag: TagEntry? = trimmedCellText.isEmpty ? nil : tagByLowerName[trimmedCellText.lowercased()]

                    let subgrid = cell.grid
                    let hasNonEmptySubgrid = subgrid.map { $0.cols > 0 && $0.rows > 0 && !$0.cells.isEmpty } ?? false

                    if let matchedTag {
                        let targetViewPath: CellPath = hasNonEmptySubgrid ? currentPath : Array(currentPath.dropLast())
                        let cellTitle = trimmedCellText
                        let trail = (trailComponents + [cellTitle]).joined(separator: " › ")
                        let childCount = hasNonEmptySubgrid ? (subgrid!.cols * subgrid!.rows) : 0
                        let entryFolded = gridIsFolded || (subgrid?.folded ?? false)
                        let isRecent = (recentRankByPath[targetViewPath] != nil) && (targetViewPath != currentView)
                        matchedTagEntries.append(
                            QuickJumpOutlineEntry(
                                path: targetViewPath,
                                targetViewPath: targetViewPath,
                                targetCellPath: currentPath,
                                depth: depth,
                                title: cellTitle,
                                breadcrumbTrail: trail,
                                childCount: childCount,
                                isFolded: entryFolded,
                                isCurrentView: targetViewPath == currentView,
                                isRecentView: isRecent,
                                isTagMatch: true,
                                tagName: matchedTag.name,
                                tagBg: matchedTag.background,
                                tagFg: matchedTag.foreground
                            )
                        )
                    }

                    if let subgrid, !subgrid.cells.isEmpty, matchedTagEntries.count < tagScanLimit {
                        let sectionTitle = formatSectionTitle(for: cell, at: currentPath, idx: idx, cols: cols)
                        trailComponents.append(sectionTitle)
                        walkTaggedCells(in: subgrid, depth: depth + 1, ancestorFolded: gridIsFolded)
                        trailComponents.removeLast()
                    }

                    currentPath.removeLast()
                }
            }

            walkTaggedCells(in: rootGrid, depth: 1, ancestorFolded: false)

            guard isFilteringTags else {
                return matchedTagEntries.count > limit ? Array(matchedTagEntries.prefix(limit)) : matchedTagEntries
            }

            struct RankedTagEntry {
                let entry: QuickJumpOutlineEntry
                let rank: Int
                let order: Int
            }
            var rankedTags: [RankedTagEntry] = []
            rankedTags.reserveCapacity(min(matchedTagEntries.count, 64))
            let primaryToken = tagTokens[0]
            let extraTokens = tagTokens.dropFirst()

            for (order, entry) in matchedTagEntries.enumerated() {
                let tagLower = (entry.tagName ?? entry.title).lowercased()
                guard tagLower.contains(primaryToken) else { continue }
                if !extraTokens.isEmpty {
                    let trailLower = entry.breadcrumbTrail.lowercased()
                    if !extraTokens.allSatisfy({ tagLower.contains($0) || trailLower.contains($0) }) {
                        continue
                    }
                }
                let rank: Int
                if tagLower == tagQueryLower {
                    rank = 0
                } else if tagLower.hasPrefix(tagQueryLower) {
                    rank = 1
                } else if tagLower.hasPrefix(primaryToken) {
                    rank = 2
                } else {
                    rank = 3
                }
                rankedTags.append(RankedTagEntry(entry: entry, rank: rank, order: order))
            }

            rankedTags.sort { lhs, rhs in
                if lhs.rank != rhs.rank {
                    return lhs.rank < rhs.rank
                }
                return lhs.order < rhs.order
            }

            if rankedTags.count > limit {
                return rankedTags.prefix(limit).map(\.entry)
            }
            return rankedTags.map(\.entry)
        }

        let queryLower = trimmedQuery.lowercased()
        let tokens = queryLower
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        let isFiltering = !tokens.isEmpty
        let scanLimit = isFiltering ? max(limit, Self.quickJumpSearchScanCap) : limit

        let rootGrid = doc.doc.root.grid
        let rootChildCount = rootGrid.map { $0.cols * $0.rows } ?? 0
        var collected: [QuickJumpOutlineEntry] = [
            QuickJumpOutlineEntry(
                path: [],
                targetViewPath: [],
                targetCellPath: [],
                depth: 0,
                title: overviewTitle,
                breadcrumbTrail: overviewTitle,
                childCount: rootChildCount,
                isFolded: rootGrid?.folded ?? false,
                isCurrentView: currentView.isEmpty,
                isRecentView: (recentRankByPath[[]] != nil) && !currentView.isEmpty
            )
        ]
        collected.reserveCapacity(min(scanLimit, 128))

        var currentPath: CellPath = []
        var trailComponents: [String] = [overviewTitle]

        func walkSubgrids(in grid: Grid, depth: Int) {
            guard collected.count < scanLimit else { return }
            let cols = max(1, grid.cols)
            for idx in 0..<grid.cells.count {
                guard collected.count < scanLimit else { return }
                let cell = grid.cells[idx]
                guard let subgrid = cell.grid else { continue }

                currentPath.append(idx)
                let title = formatSectionTitle(for: cell, at: currentPath, idx: idx, cols: cols)

                trailComponents.append(title)
                let trail = trailComponents.joined(separator: " › ")
                collected.append(
                    QuickJumpOutlineEntry(
                        path: currentPath,
                        targetViewPath: currentPath,
                        targetCellPath: currentPath,
                        depth: depth,
                        title: title,
                        breadcrumbTrail: trail,
                        childCount: subgrid.cols * subgrid.rows,
                        isFolded: subgrid.folded,
                        isCurrentView: currentPath == currentView,
                        isRecentView: (recentRankByPath[currentPath] != nil) && (currentPath != currentView)
                    )
                )

                if collected.count < scanLimit && !subgrid.cells.isEmpty {
                    walkSubgrids(in: subgrid, depth: depth + 1)
                }

                trailComponents.removeLast()
                currentPath.removeLast()
            }
        }

        if let rootGrid, !rootGrid.cells.isEmpty {
            walkSubgrids(in: rootGrid, depth: 1)
        }

        guard isFiltering else {
            // Gently boost recent subgrid views (most-recent-first) directly beneath `L0 · Overview`.
            if !recentRankByPath.isEmpty && collected.count > 1 {
                let overview = collected[0]
                let rest = collected.dropFirst()
                var recentSubgrids: [(entry: QuickJumpOutlineEntry, rank: Int)] = []
                var regularSubgrids: [QuickJumpOutlineEntry] = []
                regularSubgrids.reserveCapacity(rest.count)
                for entry in rest {
                    if entry.isRecentView, let rank = recentRankByPath[entry.path] {
                        recentSubgrids.append((entry, rank))
                    } else {
                        regularSubgrids.append(entry)
                    }
                }
                if !recentSubgrids.isEmpty {
                    recentSubgrids.sort { $0.rank < $1.rank }
                    var ordered: [QuickJumpOutlineEntry] = [overview]
                    ordered.reserveCapacity(collected.count)
                    ordered.append(contentsOf: recentSubgrids.map(\.entry))
                    ordered.append(contentsOf: regularSubgrids)
                    return ordered.count > limit ? Array(ordered.prefix(limit)) : ordered
                }
            }
            return collected.count > limit ? Array(collected.prefix(limit)) : collected
        }

        struct RankedEntry {
            let entry: QuickJumpOutlineEntry
            let rank: Int
            let order: Int
        }

        var ranked: [RankedEntry] = []
        ranked.reserveCapacity(min(collected.count, 64))

        for (order, entry) in collected.enumerated() {
            let titleLower = entry.title.lowercased()
            let trailLower = entry.breadcrumbTrail.lowercased()

            var matchesAll = true
            var allInTitle = true
            var anyInTitle = false
            for token in tokens {
                let inTitle = titleLower.contains(token)
                if inTitle {
                    anyInTitle = true
                } else {
                    allInTitle = false
                    if !trailLower.contains(token) {
                        matchesAll = false
                        break
                    }
                }
            }
            guard matchesAll else { continue }

            let rank: Int
            if titleLower.hasPrefix(queryLower) {
                rank = 0
            } else if allInTitle && titleLower.hasPrefix(tokens[0]) {
                rank = 1
            } else if allInTitle {
                rank = 2
            } else if anyInTitle {
                rank = 3
            } else {
                rank = 4
            }
            ranked.append(RankedEntry(entry: entry, rank: rank, order: order))
        }

        ranked.sort { lhs, rhs in
            if lhs.rank != rhs.rank {
                return lhs.rank < rhs.rank
            }
            return lhs.order < rhs.order
        }

        if ranked.count > limit {
            return ranked.prefix(limit).map(\.entry)
        }
        return ranked.map(\.entry)
    }

    /// Indexes and multi-token prefix-ranks actionable TreeSheets commands, enabled `.lobster` Script plugins,
    /// Hierarchy Transition plugins, and Theme plugins for Spotlight `>` Command & Plugin Palette mode.
    private func quickJumpCommandEntries(
        query rawQuery: String,
        maxEntries: Int
    ) -> [QuickJumpOutlineEntry] {
        let limit = max(1, maxEntries)
        let queryLower = rawQuery.lowercased()
        let tokens = queryLower
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        let isFiltering = !tokens.isEmpty

        let commandCategory = localization.tr("Command")
        let scriptCategory = localization.tr("Script")
        let transitionCategory = localization.tr("Transition")
        let themeCategory = localization.tr("Theme")
        let activeTransitionID = settings.hierarchyTransitionPluginID
        let activeThemeID = activeMatchingThemePluginID
        var recentRankByCommandID: [String: Int] = [:]
        recentRankByCommandID.reserveCapacity(settings.recentCommandIDs.count)
        for (idx, recentID) in settings.recentCommandIDs.enumerated() where recentRankByCommandID[recentID] == nil {
            recentRankByCommandID[recentID] = idx
        }

        struct CommandCandidate {
            let entry: QuickJumpOutlineEntry
            let localizedTitleLower: String
            let englishTitleLower: String
            let idLower: String
            let bareIDLower: String
            let extraLower: String
            let recentRank: Int?
            let order: Int
        }

        var candidates: [CommandCandidate] = []
        candidates.reserveCapacity(128)
        var order = 0

        // 1. Core TreeSheets commands (`AppMenuController.customizableBaseCommandPairs`)
        for (cmdID, englishTitle) in AppMenuController.customizableBaseCommandPairs {
            let localizedTitle = localization.tr(englishTitle)
            let shortcut = effectiveShortcut(for: cmdID)
            let shortcutDisp = ShortcutManager.displayString(for: shortcut)
            let enabled = AppMenuController.isCommandEnabled(cmdID, workbench: self, respectNativeTextField: false)
            let subtitle = (localizedTitle != englishTitle)
                ? "\(commandCategory) · \(englishTitle) · \(cmdID)"
                : "\(commandCategory) · \(cmdID)"
            let recentRank = recentRankByCommandID[cmdID]
            let entry = QuickJumpOutlineEntry(
                path: [],
                depth: 0,
                title: localizedTitle,
                breadcrumbTrail: subtitle,
                childCount: 0,
                isFolded: false,
                isCurrentView: false,
                isRecentView: (recentRank != nil),
                isCommand: true,
                commandID: cmdID,
                categoryLabel: commandCategory,
                shortcutDisplay: shortcutDisp.isEmpty ? nil : shortcutDisp,
                isEnabled: enabled
            )
            candidates.append(CommandCandidate(
                entry: entry,
                localizedTitleLower: localizedTitle.lowercased(),
                englishTitleLower: englishTitle.lowercased(),
                idLower: cmdID.lowercased(),
                bareIDLower: cmdID.lowercased(),
                extraLower: "\(commandCategory.lowercased()) command",
                recentRank: recentRank,
                order: order
            ))
            order += 1
        }

        // 2. Enabled drop-in `.lobster` Script plugins (`pluginscript:<id>`)
        for plugin in enabledScriptPlugins {
            let cmdID = "pluginscript:\(plugin.id)"
            let shortcut = effectiveShortcut(for: cmdID)
            let shortcutDisp = ShortcutManager.displayString(for: shortcut)
            let enabled = AppMenuController.isCommandEnabled(cmdID, workbench: self, respectNativeTextField: false)
            let desc = plugin.descriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
            let subtitle = desc.isEmpty ? "\(scriptCategory) · \(plugin.id)" : "\(scriptCategory) · \(desc)"
            let recentRank = recentRankByCommandID[cmdID]
            let entry = QuickJumpOutlineEntry(
                path: [],
                depth: 0,
                title: plugin.displayName,
                breadcrumbTrail: subtitle,
                childCount: 0,
                isFolded: false,
                isCurrentView: false,
                isRecentView: (recentRank != nil),
                isCommand: true,
                commandID: cmdID,
                categoryLabel: scriptCategory,
                shortcutDisplay: shortcutDisp.isEmpty ? nil : shortcutDisp,
                isEnabled: enabled
            )
            candidates.append(CommandCandidate(
                entry: entry,
                localizedTitleLower: plugin.displayName.lowercased(),
                englishTitleLower: plugin.displayName.lowercased(),
                idLower: cmdID.lowercased(),
                bareIDLower: plugin.id.lowercased(),
                extraLower: "\(scriptCategory.lowercased()) script plugin \(desc.lowercased())",
                recentRank: recentRank,
                order: order
            ))
            order += 1
        }

        // 3. Hierarchy Transition plugins (`transition:<id>`)
        for plugin in HierarchyTransitionRegistry.shared.allPlugins {
            let cmdID = "transition:\(plugin.id)"
            let isBuiltIn = HierarchyTransitionRegistry.builtInPluginIDs.contains(plugin.id)
            let localizedName = isBuiltIn ? localization.tr(plugin.displayName) : plugin.displayName
            let shortcut = effectiveShortcut(for: cmdID)
            let shortcutDisp = ShortcutManager.displayString(for: shortcut)
            let enabled = AppMenuController.isCommandEnabled(cmdID, workbench: self, respectNativeTextField: false)
            let desc = isBuiltIn ? localization.tr(plugin.descriptionText) : plugin.descriptionText
            let subtitle = (localizedName != plugin.displayName)
                ? "\(transitionCategory) · \(plugin.displayName)"
                : (desc.isEmpty ? "\(transitionCategory) · \(plugin.id)" : "\(transitionCategory) · \(desc)")
            let recentRank = recentRankByCommandID[cmdID]
            let entry = QuickJumpOutlineEntry(
                path: [],
                depth: 0,
                title: localizedName,
                breadcrumbTrail: subtitle,
                childCount: 0,
                isFolded: false,
                isCurrentView: (plugin.id == activeTransitionID),
                isRecentView: (recentRank != nil),
                isCommand: true,
                commandID: cmdID,
                categoryLabel: transitionCategory,
                shortcutDisplay: shortcutDisp.isEmpty ? nil : shortcutDisp,
                isEnabled: enabled
            )
            candidates.append(CommandCandidate(
                entry: entry,
                localizedTitleLower: localizedName.lowercased(),
                englishTitleLower: plugin.displayName.lowercased(),
                idLower: cmdID.lowercased(),
                bareIDLower: plugin.id.lowercased(),
                extraLower: "\(transitionCategory.lowercased()) transition \(desc.lowercased()) \(plugin.descriptionText.lowercased())",
                recentRank: recentRank,
                order: order
            ))
            order += 1
        }

        // 4. Theme plugins (`theme:<id>`)
        for theme in allThemePlugins {
            let cmdID = "theme:\(theme.id)"
            let localizedName = theme.isBuiltIn ? localization.tr(theme.displayName) : theme.displayName
            let shortcut = effectiveShortcut(for: cmdID)
            let shortcutDisp = ShortcutManager.displayString(for: shortcut)
            let enabled = AppMenuController.isCommandEnabled(cmdID, workbench: self, respectNativeTextField: false)
            let desc = theme.isBuiltIn ? localization.tr(theme.descriptionText) : theme.descriptionText
            let subtitle = (localizedName != theme.displayName)
                ? "\(themeCategory) · \(theme.displayName)"
                : (desc.isEmpty ? "\(themeCategory) · \(theme.id)" : "\(themeCategory) · \(desc)")
            let recentRank = recentRankByCommandID[cmdID]
            let entry = QuickJumpOutlineEntry(
                path: [],
                depth: 0,
                title: localizedName,
                breadcrumbTrail: subtitle,
                childCount: 0,
                isFolded: false,
                isCurrentView: (theme.id == activeThemeID),
                isRecentView: (recentRank != nil),
                isCommand: true,
                commandID: cmdID,
                categoryLabel: themeCategory,
                shortcutDisplay: shortcutDisp.isEmpty ? nil : shortcutDisp,
                isEnabled: enabled
            )
            candidates.append(CommandCandidate(
                entry: entry,
                localizedTitleLower: localizedName.lowercased(),
                englishTitleLower: theme.displayName.lowercased(),
                idLower: cmdID.lowercased(),
                bareIDLower: theme.id.lowercased(),
                extraLower: "\(themeCategory.lowercased()) theme \(desc.lowercased()) \(theme.descriptionText.lowercased())",
                recentRank: recentRank,
                order: order
            ))
            order += 1
        }

        guard isFiltering else {
            let ordered = candidates.sorted { lhs, rhs in
                if lhs.entry.isEnabled != rhs.entry.isEnabled {
                    return lhs.entry.isEnabled && !rhs.entry.isEnabled
                }
                if lhs.entry.isEnabled {
                    switch (lhs.recentRank, rhs.recentRank) {
                    case let (l?, r?):
                        if l != r { return l < r }
                    case (_?, nil):
                        return true
                    case (nil, _?):
                        return false
                    case (nil, nil):
                        break
                    }
                }
                return lhs.order < rhs.order
            }
            return ordered.count > limit ? ordered.prefix(limit).map(\.entry) : ordered.map(\.entry)
        }

        struct RankedCommand {
            let entry: QuickJumpOutlineEntry
            let rank: Int
            let order: Int
        }
        var ranked: [RankedCommand] = []
        ranked.reserveCapacity(min(candidates.count, 64))

        for c in candidates {
            var matchesAll = true
            var allInTitle = true
            var anyInTitle = false
            for token in tokens {
                let inTitle = c.localizedTitleLower.contains(token) || c.englishTitleLower.contains(token)
                if inTitle {
                    anyInTitle = true
                } else {
                    allInTitle = false
                    if !c.idLower.contains(token) && !c.bareIDLower.contains(token) && !c.extraLower.contains(token) {
                        matchesAll = false
                        break
                    }
                }
            }
            guard matchesAll else { continue }

            let rank: Int
            if c.localizedTitleLower == queryLower || c.englishTitleLower == queryLower
                || c.idLower == queryLower || c.bareIDLower == queryLower {
                rank = 0
            } else if c.localizedTitleLower.hasPrefix(queryLower) || c.englishTitleLower.hasPrefix(queryLower)
                || c.bareIDLower.hasPrefix(queryLower) {
                rank = 1
            } else if allInTitle && (c.localizedTitleLower.hasPrefix(tokens[0]) || c.englishTitleLower.hasPrefix(tokens[0])) {
                rank = 2
            } else if allInTitle {
                rank = 3
            } else if anyInTitle {
                rank = 4
            } else {
                rank = 5
            }
            ranked.append(RankedCommand(entry: c.entry, rank: rank, order: c.order))
        }

        ranked.sort { lhs, rhs in
            if lhs.rank != rhs.rank {
                return lhs.rank < rhs.rank
            }
            if lhs.entry.isEnabled != rhs.entry.isEnabled {
                return lhs.entry.isEnabled && !rhs.entry.isEnabled
            }
            return lhs.order < rhs.order
        }

        if ranked.count > limit {
            return ranked.prefix(limit).map(\.entry)
        }
        return ranked.map(\.entry)
    }

    /// Executes a Quick-Jump or Command Palette entry cleanly:
    /// - Command/Plugin entries (`entry.isCommand == true`): skips disabled entries cleanly (returning `false`),
    ///   dismisses the Quick-Jump sheet BEFORE invoking `runCommand(commandID)` so commands that open another modal
    ///   sheet (`MANAGEPLUGINS`, `CUSTKEY`, `NEW`, etc.) remain cleanly presented, while non-dialog commands
    ///   automatically restore `MetalCanvasView` focus.
    /// - Outline & `#tag` entries: delegates to `jumpToOutlinePath(...)`.
    /// Records a successfully executed Command Palette (`>`) command ID at the front of `recentCommandIDs`
    /// (deduplicated, bounded to `maxRecentCommandIDs`) and persists preferences cleanly.
    func recordRecentCommandID(_ commandID: String) {
        let trimmed = commandID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var updated = settings.recentCommandIDs.filter { $0 != trimmed }
        updated.insert(trimmed, at: 0)
        if updated.count > Self.maxRecentCommandIDs {
            updated = Array(updated.prefix(Self.maxRecentCommandIDs))
        }
        settings.recentCommandIDs = updated
        savePreferences()
    }

    @discardableResult
    func executeQuickJumpEntry(_ entry: QuickJumpOutlineEntry, in doc: SheetDocument? = nil) -> Bool {
        if entry.isCommand {
            guard entry.isEnabled, let commandID = entry.commandID, !commandID.isEmpty else {
                return false
            }
            if case .quickJump = activeDialog {
                activeDialog = nil
            }
            recordRecentCommandID(commandID)
            runCommand(commandID)
            return true
        }
        if entry.isTagMatch {
            return jumpToOutlinePath(entry.targetViewPath, selectingCell: entry.targetCellPath, in: doc)
        }
        return jumpToOutlinePath(entry.path, in: doc)
    }

    /// Jumps to or executes a Quick-Jump entry (outline subgrid, `#tag` match, or `>` command/plugin).
    @discardableResult
    func jumpToQuickJumpEntry(_ entry: QuickJumpOutlineEntry, in doc: SheetDocument? = nil) -> Bool {
        executeQuickJumpEntry(entry, in: doc)
    }

    /// Jumps directly to any outline `targetPath` (`[]` = `L0 · Overview` or any subgrid path), optionally
    /// selecting a specific `targetCellPath` (e.g. a `#tag` leaf cell inside `targetPath`):
    /// - Unfolds any folded ancestor grids along `targetPath` (and `targetCellPath`'s enclosing chain) without
    ///   dirtying the document so jumping into a folded branch works seamlessly.
    /// - Sets `doc.doc.view = targetPath` and records view history transitions.
    /// - Selects `targetCellPath` when it is a leaf inside `targetPath`, or `(0, 0)` of `targetPath`'s grid
    ///   (preserving existing selection when already inside `targetPath`).
    /// - Commits any inline edit, closes the Quick Jump dialog, syncs linked views, bumps revision (triggering our
    ///   120Hz Metal GPU Spatial Gather & Disperse / Directional Lateral Slide-Morph), and restores focus to `MetalCanvasView`.
    @discardableResult
    func jumpToOutlinePath(
        _ targetPath: CellPath,
        selectingCell targetCellPath: CellPath? = nil,
        in doc: SheetDocument? = nil
    ) -> Bool {
        guard let targetDoc = doc ?? activeDocument else { return false }

        let effectiveViewPath: CellPath
        if let targetCellPath {
            guard let matchedCell = targetDoc.doc.cell(at: targetCellPath) else {
                return false
            }
            if let explicitGrid = targetDoc.doc.cell(at: targetPath)?.grid,
               explicitGrid.cols > 0,
               explicitGrid.rows > 0,
               !explicitGrid.cells.isEmpty {
                effectiveViewPath = targetPath
            } else if let cellGrid = matchedCell.grid,
                      cellGrid.cols > 0,
                      cellGrid.rows > 0,
                      !cellGrid.cells.isEmpty {
                effectiveViewPath = targetCellPath
            } else {
                effectiveViewPath = Array(targetCellPath.dropLast())
            }
        } else {
            effectiveViewPath = targetPath
        }

        guard let targetCell = targetDoc.doc.cell(at: effectiveViewPath),
              let targetGrid = targetCell.grid,
              targetGrid.cols > 0,
              targetGrid.rows > 0,
              !targetGrid.cells.isEmpty else {
            return false
        }

        if activeDocument?.id != targetDoc.id {
            activateDocument(targetDoc, focusCanvas: false)
        }

        targetDoc.finish()

        // Auto-unfold any folded ancestor grids along the view/cell path without dirtying the document.
        if targetDoc.doc.root.grid?.folded == true {
            targetDoc.doc.root.grid?.folded = false
        }
        func unfoldAncestors(along path: CellPath) {
            var curPath: CellPath = []
            for idx in path {
                curPath.append(idx)
                if targetDoc.doc.cell(at: curPath)?.grid?.folded == true {
                    targetDoc.doc.root.modifyCell(at: curPath) { cell in
                        cell.grid?.folded = false
                    }
                }
            }
        }
        unfoldAncestors(along: effectiveViewPath)
        if let targetCellPath, targetCellPath != effectiveViewPath {
            unfoldAncestors(along: Array(targetCellPath.dropLast()))
        }

        let previousView = targetDoc.doc.view
        targetDoc.doc.view = effectiveViewPath
        if effectiveViewPath != previousView {
            targetDoc.recordViewHistoryTransition(from: previousView)
        }

        if let targetCellPath,
           targetCellPath != effectiveViewPath,
           let cellIdx = targetCellPath.last {
            let parentGridPath = Array(targetCellPath.dropLast())
            if let parentGrid = targetDoc.doc.cell(at: parentGridPath)?.grid,
               parentGrid.cols > 0,
               cellIdx >= 0,
               cellIdx < parentGrid.cells.count {
                let col = cellIdx % parentGrid.cols
                let row = cellIdx / parentGrid.cols
                targetDoc.anchor = nil
                targetDoc.choose(GridSelection(grid: parentGridPath, x: col, y: row, w: 1, h: 1))
            }
        } else {
            let preserveSelection: Bool = {
                guard let sel = targetDoc.doc.selection,
                      sel.grid.starts(with: effectiveViewPath),
                      let selGrid = targetDoc.doc.cell(at: sel.grid)?.grid,
                      selGrid.cols > 0,
                      selGrid.rows > 0 else {
                    return false
                }
                if sel.isThin {
                    return sel.x >= 0 && sel.x <= selGrid.cols && sel.y >= 0 && sel.y <= selGrid.rows
                }
                return sel.x >= 0 && sel.y >= 0 && sel.x + sel.w <= selGrid.cols && sel.y + sel.h <= selGrid.rows
            }()

            if !preserveSelection {
                targetDoc.anchor = nil
                targetDoc.choose(GridSelection(grid: effectiveViewPath, x: 0, y: 0, w: 1, h: 1))
            }
        }

        if case .quickJump = activeDialog {
            activeDialog = nil
        }

        syncLinkedViews(from: targetDoc)
        bumpRevision(persistSession: true)
        focusActiveCanvas()
        return true
    }

    // MARK: - Browser-Style Hierarchy View History (`VIEWBACK` / `VIEWFORWARD`)

    /// Navigates backward through the active (or specified) document's view-history stack (`VIEWBACK` / `⌘[`),
    /// triggering the 120Hz Metal GPU hierarchy transition and preserving focus on `MetalCanvasView`.
    @discardableResult
    func navigateViewBack(in doc: SheetDocument? = nil) -> Bool {
        guard let targetDoc = doc ?? activeDocument else { return false }
        guard targetDoc.navigateViewBack() else { return false }
        if activeDocument?.id != targetDoc.id {
            activateDocument(targetDoc, focusCanvas: false)
        }
        syncLinkedViews(from: targetDoc)
        bumpRevision(persistSession: true)
        focusActiveCanvas()
        return true
    }

    /// Navigates forward through the active (or specified) document's view-history stack (`VIEWFORWARD` / `⌘]`),
    /// triggering the 120Hz Metal GPU hierarchy transition and preserving focus on `MetalCanvasView`.
    @discardableResult
    func navigateViewForward(in doc: SheetDocument? = nil) -> Bool {
        guard let targetDoc = doc ?? activeDocument else { return false }
        guard targetDoc.navigateViewForward() else { return false }
        if activeDocument?.id != targetDoc.id {
            activateDocument(targetDoc, focusCanvas: false)
        }
        syncLinkedViews(from: targetDoc)
        bumpRevision(persistSession: true)
        focusActiveCanvas()
        return true
    }

    // MARK: - Startup, Session & Directories

    var preferencesURL: URL {
        launchConfig.userDataDirectory.appendingPathComponent("preferences.json")
    }

    var sessionURL: URL {
        launchConfig.userDataDirectory.appendingPathComponent("session.json")
    }

    private var recoveryDirectoryURL: URL {
        launchConfig.userDataDirectory.appendingPathComponent("recovery", isDirectory: true)
    }

    private var templatesDirectoryURL: URL {
        launchConfig.userDataDirectory.appendingPathComponent("templates", isDirectory: true)
    }

    func pluginsDirectoryURL() -> URL {
        (pluginsDirectoryOverride ?? launchConfig.userDataDirectory.appendingPathComponent("plugins", isDirectory: true))
            .standardizedFileURL
    }

    /// All currently enabled drop-in `"kind": "script"` plugins in deterministic discovery order.
    var enabledScriptPlugins: [ScriptPlugin] {
        loadedScriptPlugins.filter { !settings.disabledScriptPluginIDs.contains($0.id) }
    }

    func isScriptPluginEnabled(_ id: String) -> Bool {
        !settings.disabledScriptPluginIDs.contains(id)
    }

    func setScriptPluginEnabled(_ id: String, enabled: Bool) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if enabled {
            settings.disabledScriptPluginIDs.remove(trimmed)
        } else {
            settings.disabledScriptPluginIDs.insert(trimmed)
        }
        savePreferences()
        rebuildMenus?()
        bumpRevision()
    }

    @discardableResult
    func toggleScriptPlugin(id: String) -> Bool {
        let nextEnabled = !isScriptPluginEnabled(id)
        setScriptPluginEnabled(id, enabled: nextEnabled)
        return nextEnabled
    }

    /// Executes an enabled drop-in `"kind": "script"` Lobster command plugin cleanly against the active sheet.
    @discardableResult
    func runScriptPlugin(id: String) async throws -> String {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let plugin = loadedScriptPlugins.first(where: { $0.id == trimmed }) else {
            throw TreeSheetsError.scriptError(
                localization.tr("Script plugin not found: %s").replacingOccurrences(of: "%s", with: trimmed)
            )
        }
        guard isScriptPluginEnabled(plugin.id) else {
            throw TreeSheetsError.scriptError(
                localization.tr("Script plugin '%s' is disabled.").replacingOccurrences(of: "%s", with: plugin.displayName)
            )
        }
        guard activeDocument != nil else {
            throw TreeSheetsError.scriptError(localization.tr("No document open."))
        }
        guard FileManager.default.isReadableFile(atPath: plugin.scriptURL.path) else {
            throw TreeSheetsError.scriptError(
                localization.tr("Script file not found: %s").replacingOccurrences(of: "%s", with: plugin.scriptFile)
            )
        }
        let code = try String(contentsOf: plugin.scriptURL, encoding: .utf8)
        return try await lobsterEngine.runScript(file: plugin.scriptURL.path, code: code)
    }

    /// Updates and persists the hierarchy transition duration multiplier (clamped to `0.4...2.5`).
    @discardableResult
    func setHierarchyTransitionDurationScale(_ rawScale: Double) -> Double {
        let clamped = HierarchyTransitionSpeedPreset.clampDurationScale(rawScale)
        settings.hierarchyTransitionDurationScale = clamped
        savePreferences()
        let preset = HierarchyTransitionSpeedPreset.nearest(to: clamped)
        if abs(clamped - preset.durationScale) < 0.01 {
            statusMessage = "\(localization.tr("Transition Speed")): \(localization.tr(preset.labelKey))"
        } else {
            statusMessage = String(format: "%@: %.2f×", localization.tr("Transition Speed"), clamped)
        }
        bumpRevision()
        return clamped
    }

    /// All available color-palette themes (3 curated built-ins followed by loaded drop-in user themes).
    var allThemePlugins: [ThemePlugin] {
        ThemePlugin.builtInThemes + loadedThemePlugins
    }

    /// Returns the ID of the theme matching the current 9 color preferences, if any.
    var activeMatchingThemePluginID: String? {
        let current = ColorPreferencesDraft(from: settings)
        return allThemePlugins.first(where: { $0.colors == current })?.id
    }

    /// Applies a built-in or drop-in `"kind": "theme"` color palette cleanly across all open canvases and persists it.
    @discardableResult
    func applyThemePlugin(id: String) -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let theme = allThemePlugins.first(where: { $0.id == trimmed }) else {
            statusMessage = localization.tr("Theme plugin not found: %s").replacingOccurrences(of: "%s", with: trimmed)
            bumpRevision()
            return false
        }
        applyColorPreferences(theme.colors)
        let title = theme.isBuiltIn ? localization.tr(theme.displayName) : theme.displayName
        statusMessage = localization.tr("Theme applied: %s").replacingOccurrences(of: "%s", with: title)
        bumpRevision()
        return true
    }

    /// Atomically updates all 9 colors of a drop-in user theme plugin manifest inside
    /// `<userDataDirectory>/plugins/`, hot-reloads plugins cleanly (updating the watcher baseline),
    /// optionally applies the updated theme live across all canvases, and emits localized status.
    @discardableResult
    func updateUserThemePluginColors(
        pluginID: String,
        colors: ColorPreferencesDraft,
        applyImmediately: Bool = true
    ) throws -> ThemePlugin {
        let trimmed = pluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        if ThemePlugin.builtInThemeIDs.contains(trimmed) {
            let localizedErr = localization.tr("Built-in themes cannot be edited directly. Duplicate the theme first.")
            throw ThemePluginEditError.builtInThemeProtected(localizedErr)
        }
        let updated = try ThemePluginEditor.updateUserThemeColors(
            pluginID: trimmed,
            colors: colors,
            pluginsDirectory: pluginsDirectoryURL(),
            themePlugins: allThemePlugins
        )
        _ = reloadPlugins(emitStatus: false)
        pluginDirectoryWatcher?.refreshBaseline()
        if applyImmediately {
            _ = applyThemePlugin(id: updated.id)
        }
        let reloaded = loadedThemePlugins.first(where: { $0.id == updated.id }) ?? updated
        statusMessage = localization
            .tr("Updated theme colors for %s.")
            .replacingOccurrences(of: "%s", with: reloaded.displayName)
        bumpRevision()
        return reloaded
    }

    /// Atomically updates `displayName`, `duration`, `basePreset`, and `respectsReduceMotion` of a user
    /// transition plugin manifest inside `<userDataDirectory>/plugins/`, hot-reloads plugins (running Metal
    /// shader validation & refreshing `pluginDirectoryWatcher` baseline), preserves `spatialGather` as #1
    /// default unless that plugin is already active, and emits localized status.
    @discardableResult
    func updateUserTransitionPluginSettings(
        pluginID: String,
        displayName: String,
        duration: TimeInterval,
        basePreset: String,
        respectsReduceMotion: Bool
    ) throws -> UpdatedTransitionPluginSummary {
        let trimmed = pluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        if HierarchyTransitionRegistry.builtInIDs.contains(trimmed) {
            let localizedErr = localization.tr("Built-in transitions cannot be edited directly. Duplicate the transition first.")
            throw TransitionPluginEditError.builtInTransitionProtected(localizedErr)
        }
        let updated = try TransitionPluginEditor.updateUserTransitionSettings(
            pluginID: trimmed,
            displayName: displayName,
            duration: duration,
            basePreset: basePreset,
            respectsReduceMotion: respectsReduceMotion,
            pluginsDirectory: pluginsDirectoryURL(),
            registry: .shared
        )
        _ = reloadPlugins(emitStatus: false)
        pluginDirectoryWatcher?.refreshBaseline()
        statusMessage = localization
            .tr("Updated transition settings for %s.")
            .replacingOccurrences(of: "%s", with: updated.displayName)
        bumpRevision()
        return updated
    }

    /// Atomically updates `displayName`, `description`, `author`, and `version` of a user script plugin
    /// manifest inside `<userDataDirectory>/plugins/`, hot-reloads plugins (refreshing `Script` menu,
    /// `CUSTKEY` title, Command Palette title, and `pluginDirectoryWatcher` baseline), and emits localized status.
    @discardableResult
    func updateUserScriptPluginMetadata(
        pluginID: String,
        displayName: String,
        description: String,
        author: String,
        version: String
    ) throws -> UpdatedScriptPluginSummary {
        let trimmed = pluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = try ScriptPluginEditor.updateUserScriptMetadata(
            pluginID: trimmed,
            displayName: displayName,
            description: description,
            author: author,
            version: version,
            pluginsDirectory: pluginsDirectoryURL(),
            scriptPlugins: loadedScriptPlugins
        )
        _ = reloadPlugins(emitStatus: false)
        pluginDirectoryWatcher?.refreshBaseline()
        statusMessage = localization
            .tr("Updated script metadata for %s.")
            .replacingOccurrences(of: "%s", with: updated.displayName)
        bumpRevision()
        return updated
    }

    /// Reads the `.metal` fragment shader source of a user transition plugin inside `<userDataDirectory>/plugins/`.
    func readUserTransitionShaderSource(
        pluginID: String
    ) throws -> (url: URL, entryPoint: String, source: String) {
        let trimmed = pluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        if HierarchyTransitionRegistry.builtInIDs.contains(trimmed) {
            let localizedErr = localization.tr("Built-in transitions cannot be edited directly. Duplicate the transition first.")
            throw TransitionPluginEditError.builtInTransitionProtected(localizedErr)
        }
        return try TransitionPluginEditor.readUserShaderSource(
            pluginID: trimmed,
            pluginsDirectory: pluginsDirectoryURL(),
            registry: .shared
        )
    }

    /// Atomically updates a user transition plugin's `.metal` fragment shader, reloads all plugins (evicting
    /// Metal custom pipeline caches across all canvases, re-validating MSL, and refreshing the directory watcher
    /// baseline), keeps `spatialGather` as #1 default, emits localized status, and returns any compiler error.
    @discardableResult
    func updateUserTransitionShaderSource(
        pluginID: String,
        source: String
    ) throws -> String? {
        let trimmed = pluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        if HierarchyTransitionRegistry.builtInIDs.contains(trimmed) {
            let localizedErr = localization.tr("Built-in transitions cannot be edited directly. Duplicate the transition first.")
            throw TransitionPluginEditError.builtInTransitionProtected(localizedErr)
        }
        let priorDisplayName = HierarchyTransitionRegistry.shared.allPlugins
            .first(where: { $0.id == trimmed })?.displayName ?? trimmed
        let result = try TransitionPluginEditor.updateUserShaderSource(
            pluginID: trimmed,
            source: source,
            pluginsDirectory: pluginsDirectoryURL(),
            registry: .shared
        )
        _ = reloadPlugins(emitStatus: false)
        pluginDirectoryWatcher?.refreshBaseline()
        let displayName = HierarchyTransitionRegistry.shared.allPlugins
            .first(where: { $0.id == trimmed })?.displayName ?? priorDisplayName
        let templateKey = result.compileError == nil
            ? "Saved and compiled shader for %s."
            : "Saved shader for %s (compile error detected)."
        statusMessage = localization
            .tr(templateKey)
            .replacingOccurrences(of: "%s", with: displayName)
        bumpRevision()
        return result.compileError
    }

    /// Reads the `.lobster` source file of a user script plugin inside `<userDataDirectory>/plugins/`.
    func readUserScriptSource(pluginID: String) throws -> (url: URL, source: String) {
        let trimmed = pluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        return try ScriptPluginEditor.readUserScriptSource(
            pluginID: trimmed,
            pluginsDirectory: pluginsDirectoryURL(),
            scriptPlugins: loadedScriptPlugins
        )
    }

    /// Atomically updates a user script plugin's `.lobster` source file, reloads plugins & refreshes
    /// `pluginDirectoryWatcher` baseline, emits localized status, and optionally executes the script immediately.
    @discardableResult
    func updateUserScriptSource(
        pluginID: String,
        source: String,
        runImmediately: Bool = false
    ) throws -> URL {
        let trimmed = pluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        let priorDisplayName = loadedScriptPlugins.first(where: { $0.id == trimmed })?.displayName ?? trimmed
        let url = try ScriptPluginEditor.updateUserScriptSource(
            pluginID: trimmed,
            source: source,
            pluginsDirectory: pluginsDirectoryURL(),
            scriptPlugins: loadedScriptPlugins
        )
        _ = reloadPlugins(emitStatus: false)
        pluginDirectoryWatcher?.refreshBaseline()
        let displayName = loadedScriptPlugins.first(where: { $0.id == trimmed })?.displayName ?? priorDisplayName
        statusMessage = localization
            .tr("Saved script source for %s.")
            .replacingOccurrences(of: "%s", with: displayName)
        bumpRevision()
        if runImmediately {
            runCommand("pluginscript:\(trimmed)")
        }
        return url
    }

    /// Resets all 9 color preferences to Classic TreeSheets (`upstream/src/system.h:104-114`) defaults and refreshes canvases.
    func resetThemeColorsToClassic() {
        resetColorPreferencesToDefaults()
        statusMessage = localization.tr("Theme reset to Classic TreeSheets.")
        bumpRevision()
    }

    /// Non-destructively creates ready-to-edit starter sample plugins (`.metal`, `.lobster`, `"kind": "theme"`)
    /// inside `<userDataDirectory>/plugins/starter-examples/`, reloads all plugins live, and emits localized status.
    @discardableResult
    func installStarterSamplePlugins() -> StarterPluginsInstallReport {
        let report = StarterPluginInstaller.install(into: pluginsDirectoryURL())
        lastStarterPluginsInstallReport = report
        _ = reloadAllPlugins(emitStatus: false)
        pluginDirectoryWatcher?.refreshBaseline()
        statusMessage = localization.tr("Starter sample plugins installed.")
        bumpRevision()
        return report
    }

    /// Validates and atomically installs a standalone `.tsplugin.json` manifest (+ referenced `.metal` / `.lobster`),
    /// plugin bundle folder, or single-plugin `.tsplugin.zip` archive into `<userDataDirectory>/plugins/<sanitized-id>/`,
    /// hot-reloads all plugins, clears custom Metal transition pipeline caches, and emits localized status.
    @discardableResult
    func installPlugin(from sourceURL: URL, emitStatus: Bool = true) throws -> InstalledPluginResult {
        let result = try PluginBundleImporter.installPlugin(from: sourceURL, into: pluginsDirectoryURL())
        lastInstalledPluginResult = result
        lastPluginPackRestoreReport = PluginPackRestoreReport(
            restoredPlugins: [result],
            upgradedCount: result.didOverwriteExisting ? 1 : 0,
            installedCount: result.didOverwriteExisting ? 0 : 1
        )
        _ = reloadPlugins(emitStatus: false)
        pluginDirectoryWatcher?.refreshBaseline()
        if emitStatus {
            let key = result.didOverwriteExisting ? "Plugin updated: %s" : "Plugin installed: %s"
            statusMessage = localization.tr(key).replacingOccurrences(of: "%s", with: result.displayName)
            bumpRevision()
        }
        return result
    }

    /// Unified installer supporting BOTH single-plugin bundles (`.tsplugin.zip`, `.tsplugin.json`, folder,
    /// single-plugin `.zip`) AND multi-plugin backup packs (`treesheets-plugins-backup.zip` or multi-plugin `.zip`).
    /// Used seamlessly by `INSTALLPLUGIN`, canvas drag-and-drop, and `installPlugin` RPC.
    @discardableResult
    func installPluginBundle(from sourceURL: URL, emitStatus: Bool = true) throws -> PluginPackRestoreReport {
        if PluginBundleImporter.shouldRestoreAsBackupPack(at: sourceURL) {
            guard let report = try restoreUserPluginsBackup(from: sourceURL, emitStatus: emitStatus) else {
                throw PluginBundleImportError.invalidArchive("Plugin backup restore cancelled.")
            }
            return report
        }
        let single = try installPlugin(from: sourceURL, emitStatus: emitStatus)
        return PluginPackRestoreReport(
            restoredPlugins: [single],
            upgradedCount: single.didOverwriteExisting ? 1 : 0,
            installedCount: single.didOverwriteExisting ? 0 : 1
        )
    }

    /// Atomically restores all user plugins from a `.zip` backup pack into `<userDataDirectory>/plugins/`,
    /// running `reloadPlugins(emitStatus: false)` (including Wave 52's Metal shader validator) and emitting
    /// localized status (`"Restored %d plugin(s) from backup."` for multi-plugin packs, or the existing
    /// single-plugin status message for single-plugin archives).
    @discardableResult
    func restoreUserPluginsBackup(
        from archiveURL: URL? = nil,
        emitStatus: Bool = true
    ) throws -> PluginPackRestoreReport? {
        let resolvedURL: URL
        if let explicitURL = archiveURL {
            resolvedURL = explicitURL.standardizedFileURL
        } else {
            guard !launchConfig.headless else { return nil }
            let panel = NSOpenPanel()
            panel.title = localization.tr("Restore Backup…")
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.allowedContentTypes = [.zip]
            guard panel.runModal() == .OK, let chosen = panel.url else { return nil }
            resolvedURL = chosen.standardizedFileURL
        }

        let report = try PluginBundleImporter.restorePluginBackupArchive(
            from: resolvedURL,
            into: pluginsDirectoryURL()
        )
        lastPluginPackRestoreReport = report
        if report.restoredPlugins.count == 1 {
            lastInstalledPluginResult = report.restoredPlugins[0]
        }
        _ = reloadPlugins(emitStatus: false)
        pluginDirectoryWatcher?.refreshBaseline()
        if emitStatus {
            if report.restoredPlugins.count == 1, let single = report.restoredPlugins.first {
                let key = single.didOverwriteExisting ? "Plugin updated: %s" : "Plugin installed: %s"
                statusMessage = localization.tr(key).replacingOccurrences(of: "%s", with: single.displayName)
            } else {
                let template = localization.tr("Restored %d plugin(s) from backup.")
                statusMessage = Self.replaceFormatInts(template, [report.restoredPlugins.count])
            }
            bumpRevision()
        }
        return report
    }

    /// Scaffolds a new drop-in plugin (`.transition`, `.script`, or `.theme`) atomically inside
    /// `<userDataDirectory>/plugins/<id>/`, immediately reloads & validates all plugins (including live Metal
    /// shader compilation diagnostics), optionally activates the new plugin when `activateImmediately == true`
    /// (preserving `spatialGather` as the #1 default otherwise), updates `statusMessage`, and bumps revision.
    @discardableResult
    func createUserPlugin(
        kind: UserPluginKind,
        displayName: String,
        pluginID: String? = nil,
        description: String = "",
        author: String = "",
        activateImmediately: Bool = false
    ) throws -> PluginScaffoldResult {
        var existingUserIDs = Set<String>()
        existingUserIDs.formUnion(HierarchyTransitionRegistry.shared.loadedUserPluginIDs)
        existingUserIDs.formUnion(loadedScriptPlugins.map(\.id))
        existingUserIDs.formUnion(loadedThemePlugins.map(\.id))

        let result = try PluginScaffolder.create(
            kind: kind,
            displayName: displayName,
            pluginID: pluginID,
            description: description,
            author: author,
            in: pluginsDirectoryURL(),
            existingUserPluginIDs: existingUserIDs
        )

        _ = reloadPlugins(emitStatus: false)
        pluginDirectoryWatcher?.refreshBaseline()

        if activateImmediately {
            switch kind {
            case .transition:
                if HierarchyTransitionRegistry.shared.contains(id: result.id) {
                    settings.hierarchyTransitionPluginID = result.id
                    savePreferences()
                    rebuildMenus?()
                }
            case .theme:
                _ = applyThemePlugin(id: result.id)
            case .script:
                break
            }
        }

        statusMessage = localization.tr("Plugin created: %s")
            .replacingOccurrences(of: "%s", with: result.displayName)
        bumpRevision()
        return result
    }

    /// Resolves the primary editable source file strictly inside `<userDataDirectory>/plugins/` for a user plugin:
    /// `.metal` shader for transitions (falling back to manifest), `.lobster` for scripts, manifest for themes,
    /// and `nil` for built-in plugins or invalid paths.
    func primaryEditableFileURL(for pluginID: String, kind: UserPluginKind) -> URL? {
        PluginManager.primaryEditableFileURL(
            for: pluginID,
            kind: kind,
            pluginsDirectory: pluginsDirectoryURL(),
            transitionRegistry: HierarchyTransitionRegistry.shared,
            scriptPlugins: loadedScriptPlugins,
            themePlugins: loadedThemePlugins
        )
    }

    /// Resolves and opens the primary editable file for a user plugin via `NSWorkspace.shared.open(_:)`
    /// (only when `!launchConfig.headless`), records `lastEditedPluginSourceFileURL` and localized status,
    /// and returns the verified URL.
    @discardableResult
    func openPluginSourceFileInEditor(pluginID: String, kind: UserPluginKind) -> URL? {
        guard let url = primaryEditableFileURL(for: pluginID, kind: kind) else {
            return nil
        }
        lastEditedPluginSourceFileURL = url
        if !launchConfig.headless {
            NSWorkspace.shared.open(url)
        }
        statusMessage = localization.tr("Editing plugin file: %s")
            .replacingOccurrences(of: "%s", with: url.lastPathComponent)
        bumpRevision()
        return url
    }

    /// Duplicates a built-in theme (`classic`, `warmPaper`, `nordicSlate`) or built-in transition
    /// (such as `radialIris`, `spatialGather`, `heroZoom`, `spatialDepth`, `crossfade`) into a unique
    /// editable user bundle inside `<userDataDirectory>/plugins/`, immediately reloads all plugins,
    /// preserves the active `spatialGather` default unless the user activates the copy, and emits localized status.
    @discardableResult
    func duplicateBuiltInPlugin(kind: UserPluginKind, sourceID: String) throws -> PluginScaffoldResult {
        var existingUserIDs = Set<String>()
        existingUserIDs.formUnion(HierarchyTransitionRegistry.shared.loadedUserPluginIDs)
        existingUserIDs.formUnion(loadedScriptPlugins.map(\.id))
        existingUserIDs.formUnion(loadedThemePlugins.map(\.id))

        let result: PluginScaffoldResult
        switch kind {
        case .theme:
            result = try PluginScaffolder.duplicateBuiltInTheme(
                themeID: sourceID,
                pluginsDirectory: pluginsDirectoryURL(),
                existingUserIDs: existingUserIDs
            )
        case .transition:
            result = try PluginScaffolder.duplicateBuiltInTransition(
                pluginID: sourceID,
                pluginsDirectory: pluginsDirectoryURL(),
                existingUserIDs: existingUserIDs
            )
        case .script:
            throw PluginScaffoldError.invalidPluginID("Built-in script plugins are not available for duplication.")
        }

        _ = reloadPlugins(emitStatus: false)
        pluginDirectoryWatcher?.refreshBaseline()
        statusMessage = localization.tr("Duplicated plugin: %s")
            .replacingOccurrences(of: "%s", with: result.displayName)
        bumpRevision()
        return result
    }

    /// Atomically clones any user drop-in plugin (`.transition`, `.script`, or `.theme`) into a unique
    /// editable copy (`<baseID>-copy`, `<baseID>-copy-2`, ...) inside `<userDataDirectory>/plugins/`,
    /// reloads all plugins (running Metal shader validation & refreshing `pluginDirectoryWatcher`),
    /// preserves the `spatialGather` #1 default, emits localized `"Duplicated plugin as %s."`, and bumps revision.
    @discardableResult
    func duplicateUserPlugin(kind: UserPluginKind, sourceID: String) throws -> PluginScaffoldResult {
        let result = try PluginScaffolder.duplicateUserPlugin(
            pluginID: sourceID,
            kind: kind,
            pluginsDirectory: pluginsDirectoryURL(),
            transitionRegistry: HierarchyTransitionRegistry.shared,
            scriptPlugins: loadedScriptPlugins,
            themePlugins: allThemePlugins
        )
        _ = reloadPlugins(emitStatus: false)
        pluginDirectoryWatcher?.refreshBaseline()
        statusMessage = localization.tr("Duplicated plugin as %s.")
            .replacingOccurrences(of: "%s", with: result.displayName)
        bumpRevision()
        return result
    }

    /// Opens an `NSOpenPanel` accepting `.tsplugin.zip` / `.zip` archives, `.tsplugin.json` / `plugin.json` manifests,
    /// and plugin directories (`INSTALLPLUGIN`).
    func promptInstallPlugin() {
        guard !launchConfig.headless else { return }
        let panel = NSOpenPanel()
        panel.title = localization.tr("Install Plugin…")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.zip, .json, .folder]
        guard panel.runModal() == .OK, let selectedURL = panel.url else { return }
        do {
            _ = try installPluginBundle(from: selectedURL, emitStatus: true)
        } catch {
            statusMessage = localization.tr("Plugin install failed: %s")
                .replacingOccurrences(of: "%s", with: error.localizedDescription)
            bumpRevision()
        }
    }

    /// Exports a user-loaded plugin (`"transition"`, `"script"`, or `"theme"`) as a portable `.tsplugin.zip` archive,
    /// staging ONLY the clean plugin bundle strictly inside `<userDataDirectory>/plugins/`, emitting localized status.
    @discardableResult
    func exportUserPlugin(kind: String, id: String, to destinationURL: URL) throws -> ExportedPluginArchiveResult {
        let normalizedKind = kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw PluginBundleArchiveError.pluginNotFound("Plugin ID must not be empty.")
        }

        let pluginKind: PluginKind
        let manifestURL: URL?

        switch normalizedKind {
        case "transition":
            pluginKind = .transition
            if HierarchyTransitionRegistry.builtInPluginIDs.contains(trimmedID) {
                throw PluginBundleArchiveError.builtInPluginProtected(
                    "Built-in transition plugin '\(trimmedID)' cannot be exported."
                )
            }
            guard HierarchyTransitionRegistry.shared.contains(id: trimmedID) else {
                throw PluginBundleArchiveError.pluginNotFound("Transition plugin not found: \(trimmedID)")
            }
            manifestURL = HierarchyTransitionRegistry.shared.userPluginManifestURL(for: trimmedID)
        case "script":
            pluginKind = .script
            guard let script = loadedScriptPlugins.first(where: { $0.id == trimmedID }) else {
                throw PluginBundleArchiveError.pluginNotFound("Script plugin not found: \(trimmedID)")
            }
            manifestURL = script.manifestURL
        case "theme":
            pluginKind = .theme
            if ThemePlugin.builtInThemeIDs.contains(trimmedID) {
                throw PluginBundleArchiveError.builtInPluginProtected(
                    "Built-in theme plugin '\(trimmedID)' cannot be exported."
                )
            }
            guard let theme = loadedThemePlugins.first(where: { $0.id == trimmedID && !$0.isBuiltIn }) else {
                throw PluginBundleArchiveError.pluginNotFound("Theme plugin not found: \(trimmedID)")
            }
            manifestURL = theme.manifestURL
        default:
            throw PluginBundleArchiveError.pluginNotFound(
                "Unsupported plugin kind '\(kind)' (expected 'transition', 'script', or 'theme')."
            )
        }

        guard let resolvedManifestURL = manifestURL else {
            throw PluginBundleArchiveError.pluginNotFound(
                "Manifest URL not found for user plugin '\(trimmedID)'."
            )
        }

        let result = try PluginBundleArchiver.exportPluginArchive(
            manifestURL: resolvedManifestURL,
            pluginsDirectory: pluginsDirectoryURL(),
            to: destinationURL,
            kind: pluginKind,
            pluginID: trimmedID
        )
        lastExportedPluginArchiveURL = result.archiveURL
        statusMessage = localization.tr("Plugin exported: %s").replacingOccurrences(of: "%s", with: result.displayName)
        bumpRevision()
        return result
    }

    /// Presents an `NSSavePanel` defaulting to `<id>.tsplugin.zip` to export a user plugin bundle archive.
    @discardableResult
    func promptExportUserPlugin(kind: String, id: String) throws -> ExportedPluginArchiveResult? {
        guard !launchConfig.headless else { return nil }
        let safeID = PluginBundleImporter.sanitizeDirectoryName(id)
        let defaultName = "\(safeID.isEmpty ? "plugin" : safeID).tsplugin.zip"
        let panel = NSSavePanel()
        panel.title = localization.tr("Export Plugin")
        panel.nameFieldStringValue = defaultName
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destURL = panel.url else { return nil }
        do {
            return try exportUserPlugin(kind: kind, id: id, to: destURL)
        } catch {
            statusMessage = localization.tr("Plugin export failed: %s")
                .replacingOccurrences(of: "%s", with: error.localizedDescription)
            bumpRevision()
            throw error
        }
    }

    /// Evaluates Plugins Manager kind filter tabs + search query consistently across UI and headless RPC.
    func pluginManagerFilterEvaluation(
        category: PluginManagerFilterCategory = .all,
        query: String = ""
    ) -> PluginManagerFilterEvaluation {
        PluginManagerSearchFilter.evaluate(
            selectedCategory: category,
            query: query,
            transitions: HierarchyTransitionRegistry.shared.allPlugins,
            scripts: loadedScriptPlugins,
            themes: allThemePlugins,
            diagnostics: lastPluginLoadErrors,
            shaderErrorsByID: pluginShaderErrorsByID,
            localize: { [localization] key in localization.tr(key) }
        )
    }

    /// Backs up all installed user plugins inside `<userDataDirectory>/plugins/` to a single `.zip` archive
    /// (presenting an `NSSavePanel` when `destinationURL == nil` and not headless).
    @discardableResult
    func exportAllUserPlugins(to destinationURL: URL? = nil) throws -> PluginPackExportReport? {
        let resolvedURL: URL
        if let explicitURL = destinationURL {
            resolvedURL = explicitURL.standardizedFileURL
        } else {
            guard !launchConfig.headless else { return nil }
            let panel = NSSavePanel()
            panel.title = localization.tr("Backup Plugins…")
            panel.nameFieldStringValue = "treesheets-plugins-backup.zip"
            panel.allowedContentTypes = [.zip]
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let chosen = panel.url else { return nil }
            resolvedURL = chosen.standardizedFileURL
        }

        do {
            let report = try PluginBundleArchiver.exportAllUserPlugins(
                from: pluginsDirectoryURL(),
                to: resolvedURL
            )
            lastPluginBackupArchiveURL = report.archiveURL
            let template = localization.tr("Backed up %d user plugin(s).")
            statusMessage = Self.replaceFormatInts(template, [report.pluginCount])
            bumpRevision()
            return report
        } catch {
            statusMessage = localization.tr(error.localizedDescription)
            bumpRevision()
            throw error
        }
    }

    /// Returns the source manifest URL for a user-loaded plugin (`"transition"`, `"script"`, or `"theme"`),
    /// or `nil` for built-in or unknown plugin IDs.
    func userPluginManifestURL(kind: String, id: String) -> URL? {
        let normalizedKind = kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return nil }
        switch normalizedKind {
        case "transition":
            guard !HierarchyTransitionRegistry.builtInPluginIDs.contains(trimmedID) else { return nil }
            return HierarchyTransitionRegistry.shared.userPluginManifestURL(for: trimmedID)
        case "script":
            return loadedScriptPlugins.first(where: { $0.id == trimmedID })?.manifestURL
        case "theme":
            guard !ThemePlugin.builtInThemeIDs.contains(trimmedID) else { return nil }
            return loadedThemePlugins.first(where: { $0.id == trimmedID && !$0.isBuiltIn })?.manifestURL
        default:
            return nil
        }
    }

    /// Safely uninstalls a user-loaded plugin (`"transition"`, `"script"`, or `"theme"`) strictly inside
    /// `<userDataDirectory>/plugins/`, cleans up persisted settings/fallbacks, refreshes the directory watcher
    /// baseline, reloads all plugins, saves preferences, and emits localized status.
    @discardableResult
    func uninstallUserPlugin(kind: String, id: String) throws -> UninstalledPluginResult {
        let normalizedKind = kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw PluginBundleUninstallError.pluginNotFound("Plugin ID must not be empty.")
        }

        let pluginKind: PluginKind
        let displayName: String
        let manifestURL: URL?

        switch normalizedKind {
        case "transition":
            pluginKind = .transition
            if HierarchyTransitionRegistry.builtInPluginIDs.contains(trimmedID) {
                throw PluginBundleUninstallError.builtInPluginProtected(
                    "Built-in transition plugin '\(trimmedID)' cannot be uninstalled."
                )
            }
            guard HierarchyTransitionRegistry.shared.contains(id: trimmedID) else {
                throw PluginBundleUninstallError.pluginNotFound("Transition plugin not found: \(trimmedID)")
            }
            displayName = HierarchyTransitionRegistry.shared.plugin(for: trimmedID).displayName
            manifestURL = HierarchyTransitionRegistry.shared.userPluginManifestURL(for: trimmedID)
        case "script":
            pluginKind = .script
            guard let script = loadedScriptPlugins.first(where: { $0.id == trimmedID }) else {
                throw PluginBundleUninstallError.pluginNotFound("Script plugin not found: \(trimmedID)")
            }
            displayName = script.displayName
            manifestURL = script.manifestURL
        case "theme":
            pluginKind = .theme
            if ThemePlugin.builtInThemeIDs.contains(trimmedID) {
                throw PluginBundleUninstallError.builtInPluginProtected(
                    "Built-in theme plugin '\(trimmedID)' cannot be uninstalled."
                )
            }
            guard let theme = loadedThemePlugins.first(where: { $0.id == trimmedID && !$0.isBuiltIn }) else {
                throw PluginBundleUninstallError.pluginNotFound("Theme plugin not found: \(trimmedID)")
            }
            displayName = theme.displayName
            manifestURL = theme.manifestURL
        default:
            throw PluginBundleUninstallError.pluginNotFound(
                "Unsupported plugin kind '\(kind)' (expected 'transition', 'script', or 'theme')."
            )
        }

        guard let resolvedManifestURL = manifestURL else {
            throw PluginBundleUninstallError.pluginNotFound(
                "Manifest URL not found for user plugin '\(trimmedID)'."
            )
        }

        let result = try PluginBundleUninstaller.uninstallUserPlugin(
            manifestURL: resolvedManifestURL,
            pluginsDirectory: pluginsDirectoryURL(),
            kind: pluginKind,
            pluginID: trimmedID
        )

        if pluginKind == .script {
            settings.disabledScriptPluginIDs.remove(trimmedID)
        }
        if pluginKind == .transition && settings.hierarchyTransitionPluginID == trimmedID {
            settings.hierarchyTransitionPluginID = SmoothCameraZoomTransitionPlugin.pluginID
        }

        pluginDirectoryWatcher?.refreshBaseline()
        _ = reloadAllPlugins(emitStatus: false)
        savePreferences()
        statusMessage = localization.tr("Plugin uninstalled: %s").replacingOccurrences(of: "%s", with: displayName)
        bumpRevision()
        return result
    }

    /// Direct sandboxed uninstall by manifest URL (used by E2E security tests verifying path containment).
    @discardableResult
    func uninstallUserPlugin(manifestURL: URL, kind: PluginKind? = nil, pluginID: String? = nil) throws -> UninstalledPluginResult {
        let result = try PluginBundleUninstaller.uninstallUserPlugin(
            manifestURL: manifestURL,
            pluginsDirectory: pluginsDirectoryURL(),
            kind: kind,
            pluginID: pluginID
        )
        pluginDirectoryWatcher?.refreshBaseline()
        _ = reloadAllPlugins(emitStatus: false)
        savePreferences()
        return result
    }

    /// Reveals a user-loaded plugin's manifest file in Finder (`!launchConfig.headless`).
    @discardableResult
    func revealUserPluginInFinder(kind: String, id: String) -> URL? {
        guard let manifestURL = userPluginManifestURL(kind: kind, id: id),
              FileManager.default.fileExists(atPath: manifestURL.path) else {
            return nil
        }
        lastRevealedPluginManifestURL = manifestURL
        if !launchConfig.headless {
            NSWorkspace.shared.activateFileViewerSelecting([manifestURL])
        }
        return manifestURL
    }

    /// Triggers a non-destructive 120Hz Metal GPU transition preview for `id` right on the active canvas
    /// without mutating `document.doc.view`, `document.doc.selection`, dirty state, or undo history.
    @discardableResult
    func previewTransitionPlugin(id: String) -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              HierarchyTransitionRegistry.shared.contains(id: trimmed) else {
            return false
        }
        let plugin = HierarchyTransitionRegistry.shared.plugin(for: trimmed)
        guard plugin.defaultDuration > 0.001,
              let doc = activeDocument else {
            return false
        }

        var started = false
        if let canvas = WorkbenchFocusHelper.activeMetalCanvas(in: mainWindow, activeDocumentID: doc.id) {
            started = canvas.triggerTransitionPreview(pluginID: plugin.id)
        } else if let firstCanvas = WorkbenchFocusHelper.allMetalCanvases(in: mainWindow).first {
            started = firstCanvas.triggerTransitionPreview(pluginID: plugin.id)
        } else if launchConfig.headless {
            let cfg = CanvasHostConfiguration(
                viewOptions: settings.viewOptions,
                hierarchyTransitionPluginID: plugin.id,
                hierarchyTransitionDurationScale: settings.hierarchyTransitionDurationScale,
                animationsEnabled: true
            )
            let previewController = CanvasInteractionController(
                document: doc,
                configuration: cfg,
                viewportSize: CGSize(width: 800, height: 600),
                contentsScale: 2.0
            )
            started = previewController.triggerTransitionPreview(pluginID: plugin.id)
        }

        if started {
            lastPreviewedTransitionPluginID = plugin.id
            let isBuiltIn = HierarchyTransitionRegistry.builtInPluginIDs.contains(plugin.id)
            let title = isBuiltIn ? localization.tr(plugin.displayName) : plugin.displayName
            statusMessage = "\(localization.tr("Preview")): \(title)"
            bumpRevision()
        }
        return started
    }

    /// Clears runtime-compiled custom Metal transition shader pipelines across `sharedMetalRenderer` and
    /// every open `MetalCanvasView` so edited `.metal` shaders take effect on the very next zoom.
    @discardableResult
    func clearAllCustomTransitionPipelineCaches() -> Int {
        var evicted = 0
        if let renderer = sharedMetalRenderer {
            evicted += renderer.clearCustomTransitionPipelineCache()
        }
        for canvas in WorkbenchFocusHelper.allMetalCanvases(in: mainWindow) {
            if let renderer = canvas.renderer, renderer !== sharedMetalRenderer {
                evicted += renderer.clearCustomTransitionPipelineCache()
            }
        }
        pluginPipelineCacheInvalidationCount += 1
        return evicted
    }

    /// Starts live watching of `pluginsDirectoryURL()` with debounced hot-reload on `.metal`, `.lobster`,
    /// or `.tsplugin.json` changes. Automatically invoked in GUI mode; opt-in in headless tests.
    func startPluginDirectoryWatcher(debounceInterval: TimeInterval = 0.15) {
        stopPluginDirectoryWatcher()
        let dir = pluginsDirectoryURL()
        let watcher = PluginDirectoryWatcher(
            directoryURL: dir,
            debounceInterval: debounceInterval,
            callbackQueue: .main
        ) { [weak self] in
            Task { @MainActor [weak self] in
                self?.handlePluginDirectoryDidChange()
            }
        }
        watcher.start()
        pluginDirectoryWatcher = watcher
    }

    /// Cleanly stops the `plugins/` directory watcher, releasing all `DispatchSource` descriptors.
    func stopPluginDirectoryWatcher() {
        pluginDirectoryWatcher?.stop()
        pluginDirectoryWatcher = nil
    }

    /// Explicitly triggers a synchronous directory fingerprint scan on the active plugin watcher (if running).
    @discardableResult
    func triggerPluginWatcherScanNow() -> Bool {
        guard let watcher = pluginDirectoryWatcher else { return false }
        return watcher.scanNow(fireOnChange: true)
    }

    private func handlePluginDirectoryDidChange() {
        guard !isTerminating else { return }
        let report = reloadAllPlugins(emitStatus: false)
        pluginWatcherReloadCount += 1
        if !report.errors.isEmpty {
            let template = localization.tr("Plugins reloaded (%d error(s)).")
            statusMessage = Self.replaceFormatInts(template, [report.errors.count])
        } else {
            statusMessage = localization.tr("Plugins reloaded.")
        }
        bumpRevision()
    }

    /// Scans `<userDataDirectory>/plugins/` (or override), unloads removed user plugins,
    /// registers valid drop-in `.tsplugin.json` transition (`.metal`), script (`.lobster`), & theme palette plugins,
    /// clears cached custom Metal transition pipelines, and refreshes macOS menus.
    @discardableResult
    func reloadAllPlugins(emitStatus: Bool = true) -> UnifiedPluginLoadReport {
        let unified = UnifiedPluginManager.reloadAll(
            from: pluginsDirectoryURL(),
            transitionRegistry: HierarchyTransitionRegistry.shared
        )
        lastPluginLoadReport = unified.transitionReport
        lastScriptPluginLoadReport = unified.scriptReport
        loadedScriptPlugins = unified.scriptReport.plugins
        lastThemePluginLoadReport = unified.themeReport
        loadedThemePlugins = unified.themeReport.plugins
        lastPluginLoadErrors = unified.errors
        pluginShaderErrorsByID = unified.shaderErrorsByPluginID
        if !HierarchyTransitionRegistry.shared.contains(id: settings.hierarchyTransitionPluginID) {
            settings.hierarchyTransitionPluginID = SmoothCameraZoomTransitionPlugin.pluginID
        }
        _ = clearAllCustomTransitionPipelineCaches()
        rebuildMenus?()
        if emitStatus {
            if !unified.errors.isEmpty {
                let template = localization.tr("Loaded %d plugin(s) (%d error(s)).")
                let formatted = Self.replaceFormatInts(template, [unified.totalLoadedCount, unified.errors.count])
                statusMessage = "\(formatted) \(unified.errors.first ?? "")"
            } else if unified.totalLoadedCount == 0 {
                statusMessage = localization.tr("No user plugins found.")
            } else {
                let template = localization.tr("Loaded %d plugin(s).")
                statusMessage = Self.replaceFormatInts(template, [unified.totalLoadedCount])
            }
            bumpRevision()
        }
        return unified
    }

    /// Convenience alias for `reloadAllPlugins(emitStatus:)`.
    @discardableResult
    func reloadPlugins(emitStatus: Bool = true) -> UnifiedPluginLoadReport {
        reloadAllPlugins(emitStatus: emitStatus)
    }

    /// Backwards-compatible wrapper reloading all drop-in plugins and returning the transition load report.
    @discardableResult
    func reloadUserTransitionPlugins(emitStatus: Bool = true) -> PluginLoadReport {
        reloadAllPlugins(emitStatus: emitStatus).transitionReport
    }

    /// Formats all current plugin load and Metal shader diagnostics into a newline-separated report,
    /// writes it to the pasteboard, sets the localized status message, and returns the copied text.
    @discardableResult
    func copyPluginDiagnosticsToClipboard() -> String {
        let diagnostics = lastPluginLoadErrors
        guard !diagnostics.isEmpty else {
            statusMessage = localization.tr("No plugin diagnostics to copy.")
            bumpRevision()
            return ""
        }
        let formatted = diagnostics.joined(separator: "\n")
        do {
            try pasteboard.writePlainText(formatted)
            statusMessage = localization.tr("Plugin diagnostics copied to clipboard.")
        } catch {
            statusMessage = localization.tr(error.localizedDescription)
        }
        bumpRevision()
        return formatted
    }

    /// Ensures `<userDataDirectory>/plugins/` exists with a concise `README.txt` template and opens it in Finder.
    func openPluginsFolder() {
        let dir = pluginsDirectoryURL()
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let readmeURL = dir.appendingPathComponent("README.txt")
        if !fm.fileExists(atPath: readmeURL.path) {
            try? Data(HierarchyTransitionPluginLoader.readmeTemplate.utf8).write(to: readmeURL, options: .atomic)
        }
        pluginDirectoryWatcher?.refreshBaseline()
        lastOpenedPluginsFolderURL = dir
        if !launchConfig.headless {
            NSWorkspace.shared.open(dir)
        }
        statusMessage = localization.tr("Plugins folder: %s").replacingOccurrences(of: "%s", with: dir.path)
        bumpRevision()
    }

    private static func replaceFormatInts(_ template: String, _ values: [Int]) -> String {
        var result = template
        for val in values {
            if let range = result.range(of: "%d") {
                result.replaceSubrange(range, with: String(val))
            }
        }
        return result
    }

    private func ensureDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: launchConfig.userDataDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: recoveryDirectoryURL, withIntermediateDirectories: true)
        try? fm.createDirectory(at: templatesDirectoryURL, withIntermediateDirectories: true)
    }

    func loadPreferences() {
        guard FileManager.default.isReadableFile(atPath: preferencesURL.path),
              let data = try? Data(contentsOf: preferencesURL) else {
            return
        }
        self.settings = WorkbenchSettings.loadResilient(from: data)
    }

    func savePreferences() {
        var copy = settings
        copy.viewOptions.search = ""
        copy.viewOptions.darken = false
        guard let data = try? JSONEncoder().encode(copy) else { return }
        do {
            try Self.writeDataAtomically(data, to: preferencesURL)
        } catch {
            // R060: Session changes remain active in memory even when persistent preference storage is full or unwritable.
            statusMessage = localization.tr("Preferences could not be saved for the next session.")
        }
    }

    func bootstrapOnLaunch(externalOpenURLs: [URL] = []) {
        guard !isReady else { return }

        var restoredSession: PersistedSession? = nil
        if !launchConfig.isolated,
           FileManager.default.isReadableFile(atPath: sessionURL.path),
           let data = try? Data(contentsOf: sessionURL),
           let decoded = try? JSONDecoder().decode(PersistedSession.self, from: data) {
            restoredSession = decoded
            self.inspectorOpen = decoded.inspectorOpen
            self.lastNormalWindowFrame = decoded.windowFrame
        }

        if effectiveStartMinimized {
            isWindowMinimized = true
            restoreZoomedOnDeminiaturize = restoredSession?.windowZoomed ?? false
        }

        // 1. Restore previous session files (when not isolated)
        if let session = restoredSession {
            for path in session.openFiles {
                let url = URL(fileURLWithPath: path).standardizedFileURL
                guard FileManager.default.isReadableFile(atPath: url.path) else { continue }
                _ = try? openDocument(
                    at: url,
                    password: nil,
                    addToRecent: false,
                    allowPasswordPrompt: !launchConfig.headless,
                    updateLastOpenDirectory: false
                )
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
                statusMessage = localization.tr(error.localizedDescription)
            }
        }

        // 2b. Open pre-launch macOS Finder / Dock URLs (`MacOpenFiles`, `upstream/src/tsapp.h:143-152`)
        let bufferedExternalURLs = externalOpenURLs + pendingExternalOpenURLs
        pendingExternalOpenURLs.removeAll()
        var lastOpenedExternalDoc: SheetDocument? = nil
        for extURL in bufferedExternalURLs where extURL.isFileURL {
            do {
                if let opened = try openDocument(at: extURL, password: nil, addToRecent: !launchConfig.isolated) {
                    lastOpenedExternalDoc = opened
                }
            } catch {
                statusMessage = localization.tr(error.localizedDescription)
            }
        }

        // 3. Restore split-pane TabLayout if applicable
        if let savedLayout = restoredSession?.layout, !documents.isEmpty {
            if var mapped = savedLayout.mapped({ filePath in
                self.documents.first(where: { $0.fileURL?.standardizedFileURL.path == filePath })?.id
            }) {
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
        if let lastOpenedExternalDoc,
           documents.contains(where: { $0.id == lastOpenedExternalDoc.id }) {
            activateDocument(lastOpenedExternalDoc, focusCanvas: false)
        } else if let lastCLI = launchConfig.initialFiles.last?.standardizedFileURL.path,
                  let cliDoc = documents.first(where: { $0.fileURL?.standardizedFileURL.path == lastCLI }) {
            activateDocument(cliDoc, focusCanvas: false)
        } else if let wantedActive = restoredSession?.activeFile,
                  let restoredDoc = documents.first(where: { $0.fileURL?.standardizedFileURL.path == wantedActive }) {
            activateDocument(restoredDoc, focusCanvas: false)
        } else if let firstSelected = tabLayout?.groups.first?.selected,
                  let selDoc = documents.first(where: { $0.id == firstSelected }) {
            activateDocument(selDoc, focusCanvas: false)
        } else if let firstDoc = documents.first {
            activateDocument(firstDoc, focusCanvas: false)
        }

        // 5. First launch fallback: open localized interactive tutorial (`tutorial-zh.cts` / `tutorial.cts`)
        if documents.isEmpty {
            let tutorialName = localization.tutorialExampleName(reference: false)
            if (try? openExample(named: tutorialName)) == nil {
                createNewDocument(cols: 10, rows: 10)
            }
        }

        // 6. Register system-wide `GLOBALKEY` (`Ctrl+Alt+Shift+Space`) if enabled in preferences
        if settings.globalHotKey {
            applyGlobalHotKeySetting(true)
        }

        // 7. Start Agent Unix Domain Socket Server if `-a` / `--agent` was passed
        if launchConfig.startAgentServer {
            do {
                try agentServer.start(endpointMarker: launchConfig.agentEndpointFile)
                agentServerRunning = true
            } catch {
                statusMessage = "Agent socket error: \(error.localizedDescription)"
            }
        }

        isReady = true
        if !launchConfig.headless {
            startPluginDirectoryWatcher()
            scheduleSilentStartupUpdateCheck()
        }
        startPeriodicTimer()
        saveSession()
        bumpRevision()
    }

    func shutdown() {
        isTerminating = true
        stopPluginDirectoryWatcher()
        appearanceObservation?.invalidate()
        appearanceObservation = nil
        periodicTimer?.invalidate()
        periodicTimer = nil
        globalHotKeyController.unregister()
        trayIconController.hide()
        savePreferences()
        saveSession()
        agentServer.stop()
        agentServerRunning = false
        menuController = nil
    }

    func saveSession() {
        guard isReady, !launchConfig.isolated else { return }
        var session = PersistedSession()
        var seenPaths = Set<String>()
        for doc in documents {
            if let path = doc.fileURL?.standardizedFileURL.path, seenPaths.insert(path).inserted {
                session.openFiles.append(path)
                session.perFileViews[path] = doc.doc.view
            }
        }
        session.activeFile = activeDocument?.fileURL?.standardizedFileURL.path
        session.inspectorOpen = inspectorOpen
        if let layout = tabLayout {
            session.layout = layout.mapped { docID in
                self.documents.first(where: { $0.id == docID })?.fileURL?.standardizedFileURL.path
            }
        }
        if let win = mainWindow {
            if !win.isMiniaturized && !win.styleMask.contains(.fullScreen) {
                session.windowZoomed = win.isZoomed
                if !win.isZoomed {
                    let f = win.frame
                    let captured = PersistedWindowFrame(
                        x: Double(f.origin.x),
                        y: Double(f.origin.y),
                        width: Double(f.size.width),
                        height: Double(f.size.height)
                    )
                    lastNormalWindowFrame = captured
                    session.windowFrame = captured
                } else {
                    session.windowFrame = lastNormalWindowFrame
                }
            } else {
                session.windowZoomed = restoreZoomedOnDeminiaturize
                session.windowFrame = lastNormalWindowFrame
            }
        } else {
            session.windowFrame = lastNormalWindowFrame
        }
        if let data = try? JSONEncoder().encode(session) {
            try? Self.writeDataAtomically(data, to: sessionURL)
        }
    }

    func restoredWindowPlacement() -> (frame: NSRect?, zoomed: Bool) {
        guard !launchConfig.isolated,
              FileManager.default.isReadableFile(atPath: sessionURL.path),
              let data = try? Data(contentsOf: sessionURL),
              let decoded = try? JSONDecoder().decode(PersistedSession.self, from: data) else {
            return (nil, false)
        }
        if let wf = decoded.windowFrame, wf.width >= 380, wf.height >= 320 {
            return (NSRect(x: wf.x, y: wf.y, width: wf.width, height: wf.height), decoded.windowZoomed)
        }
        return (nil, decoded.windowZoomed)
    }

    func restoredWindowFrame() -> NSRect? {
        restoredWindowPlacement().frame
    }

    // MARK: - Window Lifecycle, `MINCLOSE`, `SAVEDISMISS` & `GLOBALKEY` (`desktop/window.ts`)

    func applyGlobalHotKeySetting(_ enabled: Bool) {
        let ok = globalHotKeyController.setEnabled(enabled)
        if enabled && !ok {
            statusMessage = localization
                .tr("Could not register the shortcut %s.")
                .replacingOccurrences(of: "%s", with: "Ctrl+Alt+Shift+Space")
        }
    }

    /// Saves all named dirty `.cts` files (`fileURL != nil`) on minimize or exit when `SAVEDISMISS` is enabled,
    /// using `doc.sheetForSave()` so in-progress inline formula edits (`=1+2` -> `type = 6`) are persisted to disk
    /// while leaving active inline editors & carets untouched on screen and leaving untitled tabs unprompted!
    func saveOnDismissIfEnabled() {
        guard settings.saveOnDeactivate, !isTerminating else { return }
        var savedClusters = Set<String>()
        for doc in documents where doc.dirty && doc.fileURL != nil {
            let cluster = linkedClusterID(for: doc.id)
            guard savedClusters.insert(cluster).inserted else { continue }
            _ = saveDocument(doc, saveAs: false, explicitURL: doc.fileURL, keepEditing: true)
        }
    }

    func saveOnWindowDeactivateIfEnabled() {
        saveOnDismissIfEnabled()
    }

    func minimizeWindow() {
        saveOnDismissIfEnabled()
        isWindowMinimized = true
        if settings.minimizeToTray {
            // `upstream/src/tsframe.h:2085-2112`: hide to system tray when `TOTRAY` is enabled.
            trayIconController.show(singleClickRestore: settings.singleClickTray)
            if let win = mainWindow {
                restoreZoomedOnDeminiaturize = win.isZoomed
                win.orderOut(nil)
            }
        } else if let win = mainWindow, !win.isMiniaturized {
            restoreZoomedOnDeminiaturize = win.isZoomed
            win.miniaturize(nil)
        }
        bumpRevision()
    }

    var isFullScreen: Bool {
        if let simulatedFullScreen {
            return simulatedFullScreen
        }
        return mainWindow?.styleMask.contains(.fullScreen) == true
    }

    func toggleFullScreen() {
        fullScreenToggleCount += 1
        if let current = simulatedFullScreen {
            let entering = !current
            simulatedFullScreen = entering
            if entering {
                // `upstream/src/tsframe.h:1888-1891`
                statusMessage = localization.tr("Press F11 to exit fullscreen mode.")
            }
            bumpRevision()
            return
        }
        if launchConfig.headless && mainWindow == nil {
            simulatedFullScreen = true
            statusMessage = localization.tr("Press F11 to exit fullscreen mode.")
            bumpRevision()
            return
        }
        let entering = !isFullScreen
        mainWindow?.toggleFullScreen(nil)
        if entering {
            // `upstream/src/tsframe.h:1888-1891`
            statusMessage = localization.tr("Press F11 to exit fullscreen mode.")
        }
        bumpRevision()
    }

    func exitFullScreenIfNeeded() {
        guard isFullScreen else { return }
        fullScreenToggleCount += 1
        if simulatedFullScreen != nil {
            simulatedFullScreen = false
            bumpRevision()
            return
        }
        if let win = mainWindow, win.styleMask.contains(.fullScreen) {
            win.toggleFullScreen(nil)
        }
    }

    private func requestActiveCanvasFocus() {
        focusActiveCanvas()
    }

    /// Handles macOS Finder / Dock file opens (`application(_:open:)`, `upstream/src/tsapp.h:143-152`):
    /// buffers URLs received before `bootstrapOnLaunch` completes, and post-launch opens/imports each URL
    /// while deduplicating already-open tabs, restoring minimized/tray windows, and focusing the active canvas.
    @discardableResult
    func handleExternalOpenURLs(_ urls: [URL]) -> [SheetDocument] {
        let fileURLs = urls.filter(\.isFileURL)
        guard !fileURLs.isEmpty else { return [] }
        guard isReady else {
            pendingExternalOpenURLs.append(contentsOf: fileURLs)
            return []
        }
        var opened: [SheetDocument] = []
        for url in fileURLs {
            do {
                if let doc = try openDocument(at: url, addToRecent: !launchConfig.isolated) {
                    opened.append(doc)
                }
            } catch {
                statusMessage = localization.tr(error.localizedDescription)
            }
        }
        if isWindowMinimized || trayIconController.isVisible || mainWindow?.isMiniaturized == true || mainWindow?.isVisible == false {
            restoreWindowFromMinimized()
        } else if !launchConfig.headless {
            mainWindow?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        requestActiveCanvasFocus()
        saveSession()
        bumpRevision()
        return opened
    }

    /// Handles macOS Dock icon clicks (`applicationShouldHandleReopen(_:hasVisibleWindows:)`):
    /// restores & activates `mainWindow` when minimized or hidden to tray (`TOTRAY`) and focuses the active canvas.
    @discardableResult
    func handleDockReopen(hasVisibleWindows: Bool) -> Bool {
        dockReopenCount += 1
        let needsRestore = !hasVisibleWindows
            || isWindowMinimized
            || trayIconController.isVisible
            || mainWindow?.isMiniaturized == true
            || mainWindow?.isVisible == false
        if needsRestore {
            restoreWindowFromMinimized()
        } else if !launchConfig.headless {
            mainWindow?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        requestActiveCanvasFocus()
        return true
    }

    func restoreWindowFromMinimized() {
        isWindowMinimized = false
        trayIconController.hide()
        if let win = mainWindow {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            if restoreZoomedOnDeminiaturize && !win.isZoomed {
                restoreZoomedOnDeminiaturize = false
                win.zoom(nil)
            }
            win.makeKeyAndOrderFront(nil)
            if !launchConfig.headless {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        bumpRevision()
    }

    /// Matches C++ `TSFrame::ToggleShown()` (`upstream/src/tsframe.h:2251-2263`, `tsapp.h:8`):
    /// minimizes/hides when active & visible, otherwise deminiaturizes and brings to front.
    func toggleWindowVisibility() {
        toggleWindowViaGlobalHotKey()
    }

    func toggleWindowViaGlobalHotKey() {
        let windowIsFocused: Bool
        if let win = mainWindow {
            windowIsFocused = NSApp.isActive && win.isKeyWindow && !win.isMiniaturized
        } else {
            windowIsFocused = !isWindowMinimized
        }
        if windowIsFocused && !isWindowMinimized {
            minimizeWindow()
        } else {
            restoreWindowFromMinimized()
        }
    }

    /// Invoked when the user clicks the red window close button (`windowShouldClose`) or the `×` button on the last open tab.
    /// Returns `false` because window closing is either redirected to `minimizeWindow()` (`MINCLOSE`) or `NSApp.terminate(nil)`.
    @discardableResult
    func handleWindowCloseButton(scriptedQuitResponses: [String]? = nil) -> Bool {
        if settings.minimizeOnClose {
            minimizeWindow()
            return false
        }
        if launchConfig.headless, let scriptedQuitResponses {
            let confirmed = confirmCloseAllDirtyDocuments(scriptedResponses: scriptedQuitResponses)
            if confirmed {
                NSApp.terminate(nil)
            }
            return confirmed
        }
        NSApp.terminate(nil)
        return false
    }

    // MARK: - Templates Management (`ADDCURTEMPLATE`, `ADDTEMPLATE`, `OPENTEMPLATE`, `DETTEMPLATE`)

    /// Initial folder for template file pickers (`upstream/src/tsframe.h:2488-2491` `TemplateDir`):
    /// returns the parent directory of the most recently added readable template if present,
    /// falling back to `openPanelInitialDirectoryURL()`.
    func templatePickerInitialDirectoryURL() -> URL? {
        let fm = FileManager.default
        for rawPath in settings.templates.reversed() {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parent = URL(fileURLWithPath: trimmed).deletingLastPathComponent()
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: parent.path, isDirectory: &isDir),
               isDir.boolValue,
               fm.isReadableFile(atPath: parent.path) {
                return parent
            }
        }
        return openPanelInitialDirectoryURL()
    }

    /// Adds template files to `settings.templates` with canonical symlink deduplication (`upstream/src/tsframe.h:1782, 2475-2477`).
    @discardableResult
    func addTemplateFiles(at urls: [URL]) -> Int {
        var existingCanonical = Set(settings.templates.map { Self.canonicalFileURL(URL(fileURLWithPath: $0)).path })
        var added = 0
        for url in urls {
            let canonical = Self.canonicalFileURL(url).path
            guard !canonical.isEmpty, FileManager.default.isReadableFile(atPath: canonical) else { continue }
            if existingCanonical.insert(canonical).inserted {
                settings.templates.append(canonical)
                added += 1
            }
        }
        if added > 0 {
            savePreferences()
            rebuildMenus?()
            bumpRevision()
        }
        return added
    }

    @discardableResult
    func addTemplateFile(at url: URL) -> Bool {
        addTemplateFiles(at: [url]) > 0
    }

    /// Removes a template from `settings.templates` matching exact or canonical path (`upstream/src/tsframe.h:1797-1804, 2480-2485`).
    @discardableResult
    func removeTemplate(path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let targetCanonical = Self.canonicalFileURL(URL(fileURLWithPath: trimmed)).path
        let before = settings.templates.count
        settings.templates.removeAll { existing in
            existing == trimmed || Self.canonicalFileURL(URL(fileURLWithPath: existing)).path == targetCanonical
        }
        if settings.templates.count != before {
            savePreferences()
            rebuildMenus?()
            bumpRevision()
            return true
        }
        return false
    }

    /// Prunes non-existent / unreadable entries from `settings.templates` while preserving
    /// canonical symlink deduplication, persisting preferences and rebuilding menus if anything changed.
    @discardableResult
    func pruneMissingTemplates() -> [String] {
        let fm = FileManager.default
        var seenCanonical = Set<String>()
        var pruned: [String] = []
        pruned.reserveCapacity(settings.templates.count)
        for path in settings.templates {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: trimmed, isDirectory: &isDir),
                  !isDir.boolValue,
                  fm.isReadableFile(atPath: trimmed) else {
                continue
            }
            let canonical = Self.canonicalFileURL(URL(fileURLWithPath: trimmed)).path
            if seenCanonical.insert(canonical).inserted {
                pruned.append(trimmed)
            }
        }
        if pruned != settings.templates {
            settings.templates = pruned
            savePreferences()
            rebuildMenus?()
            bumpRevision()
        }
        return pruned
    }

    /// Opens a single `.cts` file as an untitled template copy (`upstream/src/tsframe.h:1766-1774`, `system.h:709`):
    /// - If the template file is missing or unreadable on disk, does NOT add an empty/corrupt tab,
    ///   prunes the stale path from `settings.templates` (persisting preferences & refreshing menus),
    ///   emits exact localized `"File load error."`, and throws.
    /// - Valid readable templates open untitled & clean and never touch `recentFiles`.
    @discardableResult
    func openTemplate(at rawURL: URL) throws -> SheetDocument? {
        let fileURL = rawURL.standardizedFileURL
        var isDir: ObjCBool = false
        let readable = FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir)
            && !isDir.boolValue
            && FileManager.default.isReadableFile(atPath: fileURL.path)
        guard readable else {
            _ = removeTemplate(path: fileURL.path)
            _ = pruneMissingTemplates()
            let errMsg = localization.tr("File load error.")
            statusMessage = errMsg
            bumpRevision()
            throw TreeSheetsError.corruptedFile(errMsg)
        }
        do {
            return try openDocument(at: fileURL, asTemplate: true)
        } catch {
            if case TreeSheetsError.passwordRequired = error {
                throw error
            }
            let errMsg = localization.tr("File load error.")
            statusMessage = errMsg
            bumpRevision()
            throw TreeSheetsError.corruptedFile(errMsg)
        }
    }

    /// Opens one or more `.cts` files as untitled template copies (`upstream/src/tsframe.h:1766-1774`).
    @discardableResult
    func openTemplates(at urls: [URL]) throws -> [SheetDocument] {
        var opened: [SheetDocument] = []
        for url in urls {
            if let doc = try openTemplate(at: url) {
                opened.append(doc)
            }
        }
        return opened
    }

    @discardableResult
    func saveCurrentDocumentAsTemplate(named rawName: String? = nil) throws -> URL {
        guard let doc = activeDocument else {
            throw TreeSheetsError.scriptError("No document open.")
        }
        if let existingURL = doc.fileURL, (rawName == nil || rawName?.isEmpty == true) {
            if doc.dirty {
                _ = saveDocument(doc)
            }
            let canonicalURL = Self.canonicalFileURL(existingURL)
            addTemplateFile(at: canonicalURL)
            statusMessage = "\(localization.tr("Saved")) \(canonicalURL.lastPathComponent)"
            return canonicalURL
        }

        let base = (rawName ?? doc.name).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanStem = ((base.isEmpty ? "template" : base) as NSString).deletingPathExtension
        let rawDest = templatesDirectoryURL.appendingPathComponent("\(cleanStem).cts").standardizedFileURL
        let bytes = try serializeCTSBytes(for: doc)
        try Self.writeDataAtomically(bytes, to: rawDest)
        let dest = Self.canonicalFileURL(rawDest)
        addTemplateFile(at: dest)
        statusMessage = "\(localization.tr("Saved")) \(dest.lastPathComponent)"
        bumpRevision()
        return dest
    }

    // MARK: - Periodic Auto-Save Recovery & Auto-Reload Timer

    private func startPeriodicTimer() {
        periodicTimer?.invalidate()
        periodicTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handlePeriodicTimerTick()
            }
        }
    }

    private func handlePeriodicTimerTick() {
        guard isReady, !isTerminating else { return }
        let now = Date()
        if settings.autoSaveRecovery && now.timeIntervalSince(lastAutoSaveCheckTime) >= 1.5 {
            lastAutoSaveCheckTime = now
            performAutoSaveRecoveryCheck(forceInactive: !NSApp.isActive || isWindowMinimized)
        }
        if settings.autoReloadFiles {
            performAutoReloadCheck()
        }
    }

    func handlePeriodicMaintenance(forceInactive: Bool? = nil) {
        guard isReady, !isTerminating else { return }
        if settings.autoSaveRecovery {
            lastAutoSaveCheckTime = Date()
            performAutoSaveRecoveryCheck(forceInactive: forceInactive ?? (!NSApp.isActive || isWindowMinimized))
        }
        if settings.autoReloadFiles {
            performAutoReloadCheck()
        }
    }

    nonisolated static func canonicalFileURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    func siblingRecoveryFileURL(for ctsURL: URL) -> URL {
        ctsURL.deletingPathExtension().appendingPathExtension("tmp")
    }

    func recoveryFileURL(for doc: SheetDocument) -> URL {
        let keySource = doc.fileURL.map { Self.canonicalFileURL($0).path } ?? linkedClusterID(for: doc.id)
        let hash = Self.sha256Hex(Data(keySource.utf8)).prefix(32)
        return recoveryDirectoryURL.appendingPathComponent("\(hash).cts")
    }

    func hasRecoveryCopy(for doc: SheetDocument) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: recoveryFileURL(for: doc).path) {
            return true
        }
        if let fileURL = doc.fileURL, fm.fileExists(atPath: siblingRecoveryFileURL(for: fileURL).path) {
            return true
        }
        return false
    }

    func discardRecoveryCopy(for doc: SheetDocument) {
        let fm = FileManager.default
        try? fm.removeItem(at: recoveryFileURL(for: doc))
        if let fileURL = doc.fileURL {
            try? fm.removeItem(at: siblingRecoveryFileURL(for: fileURL))
            try? fm.removeItem(at: siblingRecoveryFileURL(for: Self.canonicalFileURL(fileURL)))
        }
    }

    func performAutoSaveRecoveryCheck(forceInactive: Bool = false, ignoreAutoSaveSetting: Bool = false) {
        if !ignoreAutoSaveSetting && !settings.autoSaveRecovery {
            return
        }
        var didUpdateAny = false
        var processedClusters = Set<String>()
        var errors: [String] = []
        for doc in documents {
            let cluster = linkedClusterID(for: doc.id)
            guard processedClusters.insert(cluster).inserted else { continue }
            // `upstream/src/document.h:2291-2297`: skip untitled documents (`filename.empty()`) and clean documents.
            guard let fileURL = doc.fileURL else { continue }
            guard doc.recoveryDue(inactive: forceInactive) else { continue }
            do {
                let version = doc.saveVersion
                let bytes = try serializeCTSBytes(for: doc)
                let recURL = recoveryFileURL(for: doc)
                try Self.writeDataAtomically(bytes, to: recURL)
                try Self.writeDataAtomically(bytes, to: siblingRecoveryFileURL(for: fileURL))
                if (doc.doc.autoExport & 7) != 0 {
                    // Do NOT swallow companion export errors (`desktop-export.ts` lines 176–205):
                    // if companion write fails (e.g. `north.html` is a directory), leave `doc` unmarked so autosave retries cleanly!
                    try writeAutoExportCompanions(for: doc, alongside: fileURL)
                }
                doc.markWritten(version, recovery: true)
                syncLinkedViews(from: doc)
                didUpdateAny = true
            } catch {
                errors.append("\(doc.name) · \(error.localizedDescription)")
            }
        }
        if !errors.isEmpty {
            statusMessage = errors.joined(separator: "\n")
            didUpdateAny = true
        }
        if didUpdateAny {
            bumpRevision()
        }
    }

    func performAutoReloadCheck() {
        guard settings.autoReloadFiles,
              !isWaitingForExternalReloadConflictChoice,
              activeDialog == nil else {
            return
        }
        var checkedClusters = Set<String>()
        for doc in documents {
            let cluster = linkedClusterID(for: doc.id)
            guard checkedClusters.insert(cluster).inserted else { continue }
            guard let rawFileURL = doc.fileURL,
                  rawFileURL.pathExtension.lowercased() == "cts" else {
                continue
            }
            let fileURL = rawFileURL.standardizedFileURL
            let canonicalPath = Self.canonicalFileURL(fileURL).path
            guard FileManager.default.isReadableFile(atPath: fileURL.path) else {
                continue
            }
            guard let diskData = try? Data(contentsOf: fileURL) else { continue }
            let currentDigest = Self.sha256Hex(diskData)
            guard let knownDigest = doc.diskDigest, currentDigest != knownDigest else {
                continue
            }

            if doc.dirty {
                guard !pendingConflictPaths.contains(canonicalPath) else { continue }
                pendingConflictPaths.insert(canonicalPath)
                isWaitingForExternalReloadConflictChoice = true
                lastExternalConflictPrompt = externalReloadConflictPrompt(for: fileURL)
                if !queuedExternalConflictChoices.isEmpty {
                    let shouldReload = queuedExternalConflictChoices.removeFirst()
                    resolveDirtyReloadConflict(
                        documentID: doc.id,
                        fileURL: fileURL,
                        reloadFromDisk: shouldReload
                    )
                    continue
                }
                activeDialog = .dirtyReloadConflict(documentID: doc.id, fileURL: fileURL)
                bumpRevision()
                break
            } else {
                reloadDocumentFromDisk(doc, fileURL: fileURL, diskData: diskData, digest: currentDigest)
            }
        }
    }

    func resolveActiveReloadConflict(reloadFromDisk: Bool) {
        guard case .dirtyReloadConflict(let documentID, let fileURL) = activeDialog else { return }
        activeDialog = nil
        resolveDirtyReloadConflict(documentID: documentID, fileURL: fileURL, reloadFromDisk: reloadFromDisk)
    }

    func resolveDirtyReloadConflict(documentID: String, fileURL: URL, reloadFromDisk: Bool) {
        let canonicalPath = Self.canonicalFileURL(fileURL).path
        pendingConflictPaths.remove(canonicalPath)
        pendingConflictPaths.remove(fileURL.standardizedFileURL.path)
        isWaitingForExternalReloadConflictChoice = false
        if case .dirtyReloadConflict(let activeID, _) = activeDialog, activeID == documentID {
            activeDialog = nil
        }
        guard let doc = documents.first(where: { $0.id == documentID }),
              let diskData = try? Data(contentsOf: fileURL) else {
            bumpRevision()
            return
        }
        let digest = Self.sha256Hex(diskData)
        if reloadFromDisk {
            reloadDocumentFromDisk(doc, fileURL: fileURL, diskData: diskData, digest: digest)
        } else {
            doc.diskDigest = digest
            syncLinkedViews(from: doc)
            bumpRevision()
        }
    }

    func cancelEncryptedReload(fileURL: URL, encryptedData: Data) {
        let canonicalPath = Self.canonicalFileURL(fileURL).path
        if let doc = documents.first(where: { $0.fileURL.map { Self.canonicalFileURL($0).path } == canonicalPath }) {
            doc.diskDigest = Self.sha256Hex(encryptedData)
            syncLinkedViews(from: doc)
        }
        activeDialog = nil
        bumpRevision()
    }

    private func reloadDocumentFromDisk(_ doc: SheetDocument, fileURL: URL, diskData: Data, digest: String) {
        do {
            let hdr = try TreeSheetsCTS.header(diskData)
            var reloadedData = diskData
            var updatedProtection = doc.protection

            if hdr.encrypted {
                let cluster = linkedClusterID(for: doc.id)
                if let activeProt = doc.protection,
                   let decryptedBytes = try? TreeSheetsEncryption.unprotect(encryptedData: diskData, protection: activeProt) {
                    reloadedData = decryptedBytes
                    updatedProtection = activeProt
                } else if let knownPassword = documentPasswords[cluster],
                          !knownPassword.isEmpty,
                          let decrypted = try? TreeSheetsEncryption.unprotect(encryptedData: diskData, password: knownPassword) {
                    reloadedData = decrypted.data
                    updatedProtection = decrypted.protection
                } else {
                    encryptedDialogErrorMessage = ""
                    activeDialog = .openEncryptedPassword(
                        fileURL: fileURL,
                        data: diskData,
                        diskDigest: digest,
                        isReload: true,
                        isRecoveredCopy: false,
                        asTemplate: false,
                        addToRecent: false
                    )
                    bumpRevision()
                    return
                }
            } else {
                updatedProtection = nil
            }

            let previousView = doc.doc.view
            let reloadedSheet = try TreeSheetsCTS.readCTS(reloadedData)
            doc.finish(cancel: true)
            doc.doc = reloadedSheet
            doc.clearUndoRedoHistory()
            doc.protection = updatedProtection
            if doc.doc.view.isEmpty && !previousView.isEmpty && doc.doc.cell(at: previousView)?.grid != nil {
                doc.doc.view = previousView
            }
            doc.maintainView()
            doc.diskDigest = digest
            doc.saved = doc.saveVersion
            doc.markWritten(doc.saveVersion, recovery: false)
            syncLinkedViews(from: doc)
            for sib in siblingsInCluster(of: doc.id) where sib.id != doc.id {
                sib.clearUndoRedoHistory()
            }
            discardRecoveryCopy(for: doc)
            statusMessage = localization.tr("File has been re-loaded because of modifications of another program / computer")
            bumpRevision()
        } catch {
            // Record the seen corrupt digest so periodic watcher doesn't loop forever on the same corrupt bytes (`desktop-reload.ts` line 107).
            doc.diskDigest = digest
            syncLinkedViews(from: doc)
            statusMessage = "\(doc.name) · \(error.localizedDescription)"
            bumpRevision()
        }
    }

    // MARK: - Tab, Linked Multi-Pane Views & Split-Pane Management

    private func linkedClusterID(for docID: String) -> String {
        linkedDocumentClusters[docID] ?? docID
    }

    private func siblingsInCluster(of docID: String) -> [SheetDocument] {
        let cluster = linkedClusterID(for: docID)
        return documents.filter { linkedClusterID(for: $0.id) == cluster }
    }

    /// Synchronizes shared sheet contents, undo/redo stacks, filters, revision, and dirty/autosave metadata
    /// across companion panes viewing the SAME document while preserving each pane's independent `view` zoom depth
    /// and validating/clamping each pane's `selection` safely!
    func syncLinkedViews(from source: SheetDocument) {
        let siblings = siblingsInCluster(of: source.id)
        guard siblings.count > 1 else { return }
        for sib in siblings where sib.id != source.id {
            sib.syncDocumentState(from: source)
            sib.name = source.name
            sib.fileURL = source.fileURL
            sib.diskDigest = source.diskDigest
            sib.protection = source.protection
            sib.printing = source.printing
            sib.filterTags = source.filterTags
        }
    }

    @discardableResult
    func cloneDocumentInSplitPane(_ sourceDoc: SheetDocument, axis: SplitAxis) -> SheetDocument {
        sourceDoc.finish()
        let cluster = linkedClusterID(for: sourceDoc.id)
        linkedDocumentClusters[sourceDoc.id] = cluster

        let companion = SheetDocument(
            doc: sourceDoc.doc,
            name: sourceDoc.name,
            fileURL: sourceDoc.fileURL,
            printing: sourceDoc.printing
        )
        companion.syncDocumentState(from: sourceDoc)
        companion.diskDigest = sourceDoc.diskDigest
        companion.protection = sourceDoc.protection
        companion.filterTags = sourceDoc.filterTags
        linkedDocumentClusters[companion.id] = cluster
        documents.append(companion)

        if let layout = tabLayout {
            tabLayout = layout.split(targetTabId: sourceDoc.id, newTabId: companion.id, axis: axis)
        } else {
            tabLayout = TabLayout.singleGroup(sourceDoc.id).split(targetTabId: sourceDoc.id, newTabId: companion.id, axis: axis)
        }
        activateDocument(companion)
        return companion
    }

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

    func activateDocument(_ doc: SheetDocument, focusCanvas: Bool = true) {
        if let current = activeDocument, current.id != doc.id {
            current.finish()
            syncLinkedViews(from: current)
        }
        activeDocumentID = doc.id
        if let layout = tabLayout {
            tabLayout = layout.selectTab(doc.id)
        } else {
            tabLayout = .singleGroup(doc.id)
        }
        bumpRevision(persistSession: true)
        if focusCanvas {
            focusActiveCanvas()
        }
    }

    func activateTab(id: String, focusCanvas: Bool = true) {
        guard let doc = documents.first(where: { $0.id == id }) else { return }
        activateDocument(doc, focusCanvas: focusCanvas)
    }

    /// Switches tabs inside the active tab group using `←` (`-1`), `→` (`+1`), `Home` (`Int.min`), or `End` (`Int.max`) (`R085`).
    func selectNeighborTabInActiveGroup(delta: Int) {
        let tabs: [SheetDocument]
        if let group = activeGroup {
            tabs = group.tabs.compactMap { tid in documents.first(where: { $0.id == tid }) }
        } else {
            tabs = documents
        }
        guard !tabs.isEmpty else { return }
        let curIndex = tabs.firstIndex(where: { $0.id == activeDocument?.id }) ?? 0
        let nextIndex: Int
        if delta == Int.min {
            nextIndex = 0
        } else if delta == Int.max {
            nextIndex = tabs.count - 1
        } else {
            nextIndex = (curIndex + tabs.count + delta) % tabs.count
        }
        activateDocument(tabs[nextIndex], focusCanvas: false)
    }

    func moveTab(_ id: String, to targetID: String, position: TabDropPosition) {
        guard let layout = tabLayout else { return }
        tabLayout = layout.moveTab(id, to: targetID, position: position)
        activateTab(id: id)
    }

    func splitFraction(at splitPath: [Int]) -> Double? {
        func lookup(_ node: TabLayout, path: [Int]) -> Double? {
            switch node {
            case .group:
                return nil
            case .split(_, let fraction, let first, let second):
                if path.isEmpty {
                    return fraction
                }
                let head = path[0]
                let tail = Array(path.dropFirst())
                if head == 0 { return lookup(first, path: tail) }
                if head == 1 { return lookup(second, path: tail) }
                return nil
            }
        }
        guard let layout = tabLayout else { return nil }
        return lookup(layout, path: splitPath)
    }

    func resizeSplit(at splitPath: [Int], fraction: Double, persist: Bool = true) {
        guard let layout = tabLayout else { return }
        tabLayout = layout.resizeSplit(at: splitPath, fraction: fraction)
        bumpRevision(persistSession: persist)
    }

    func nudgeSplit(at splitPath: [Int] = [], delta: Double) {
        guard let current = splitFraction(at: splitPath) else { return }
        let next = TabLayout.clampFraction(current + delta)
        resizeSplit(at: splitPath, fraction: next, persist: true)
    }

    func splitActivePane(axis: SplitAxis) {
        guard let active = activeDocument, let layout = tabLayout else { return }
        if let group = layout.group(containing: active.id), group.tabs.count >= 2 {
            let remaining = group.tabs.first(where: { $0 != active.id }) ?? group.tabs[0]
            let pos: TabDropPosition = (axis == .x) ? .right : .bottom
            tabLayout = layout.moveTab(active.id, to: remaining, position: pos)
            activateDocument(active)
        } else {
            // View the SAME document side-by-side / top-and-bottom with independent zoom path & synchronized edits!
            _ = cloneDocumentInSplitPane(active, axis: axis)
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

        var updatedLayout = layout
        var survivingActiveID = active.id

        for tabID in currentGroup.tabs {
            let otherSiblings = siblingsInCluster(of: tabID).filter { !currentGroup.tabs.contains($0.id) }
            if let survivingSibling = otherSiblings.first {
                // Drop redundant companion clone when collapsing split back into a pane that already holds the same document!
                updatedLayout = updatedLayout.closeTab(tabID) ?? updatedLayout
                documents.removeAll { $0.id == tabID }
                linkedDocumentClusters.removeValue(forKey: tabID)
                if survivingActiveID == tabID {
                    survivingActiveID = survivingSibling.id
                }
            } else {
                updatedLayout = updatedLayout.moveTab(tabID, to: targetAnchor, position: .end)
            }
        }

        tabLayout = updatedLayout.selectTab(survivingActiveID)
        activeDocumentID = survivingActiveID
        bumpRevision(persistSession: true)
    }

    /// Invoked by clicking the `×` close button on a tab (`Notebook.tsx` line 83 -> `wb.closeTab(doc)`).
    /// When closing the last remaining tab, follows window close preference (`MINCLOSE` -> minimize window!).
    func closeTabFromTabBar(_ doc: SheetDocument, scriptedQuitResponses: [String]? = nil) {
        if documents.count == 1 {
            _ = handleWindowCloseButton(scriptedQuitResponses: scriptedQuitResponses)
            return
        }
        _ = closeDocument(doc, scriptedResponse: scriptedQuitResponses?.first)
    }

    @discardableResult
    func createNewDocument(cols: Int = 10, rows: Int = 10) -> SheetDocument {
        let clampedCols = max(GridSizePromptState.minDimension, min(GridSizePromptState.maxDimension, cols))
        let clampedRows = max(GridSizePromptState.minDimension, min(GridSizePromptState.maxDimension, rows))
        let doc = SheetDocument(
            doc: Sheet.makeEmpty(cols: clampedCols, rows: clampedRows, defaultWidth: settings.defaultColumnWidth),
            name: ""
        )
        addDocument(doc, insertFirst: false, activate: true)
        return doc
    }

    // MARK: - Open, Save, Recovery & Encryption Operations

    /// Records the parent directory of an opened or saved document (`upstream/src/document.h:2583-2587`, `system.h:556`).
    func rememberLastOpenDirectory(for fileURL: URL) {
        let dirPath = fileURL.standardizedFileURL.deletingLastPathComponent().path
        guard !dirPath.isEmpty else { return }
        if settings.lastOpenDirectory != dirPath {
            settings.lastOpenDirectory = dirPath
            savePreferences()
        }
    }

    /// Resolves the initial `NSOpenPanel.directoryURL` for `A_OPEN`, returning `nil` if unset or missing (`upstream/src/document.h:2583-2584`).
    func openPanelInitialDirectoryURL() -> URL? {
        let raw = settings.lastOpenDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: raw, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return URL(fileURLWithPath: raw, isDirectory: true)
    }

    /// Counts total cells and total text characters across `sheet.root` matching Original C++
    /// `Cell::LoadWhich` (`upstream/src/cell.h:550-585`, `system.h:458-460`).
    static func documentCellAndCharacterCounts(for sheet: Sheet) -> (cellCount: Int, characterCount: Int) {
        var cells = 0
        var chars = 0
        func walk(_ cell: Cell) {
            cells += 1
            chars += cell.text.count
            if let grid = cell.grid {
                for child in grid.cells {
                    walk(child)
                }
            }
        }
        walk(sheet.root)
        return (cells, chars)
    }

    /// Formats the localized Original C++ `LoadDB` timed status message
    /// (`upstream/src/system.h:491-495`: `"Loaded %s (%d cells, %d characters) in %lld milliseconds."`).
    func formatLoadedStatusMessage(
        filename: String,
        sheet: Sheet,
        elapsedMilliseconds: Int64
    ) -> String {
        let counts = Self.documentCellAndCharacterCounts(for: sheet)
        return formatLoadedStatusMessage(
            filename: filename,
            cellCount: counts.cellCount,
            characterCount: counts.characterCount,
            elapsedMilliseconds: elapsedMilliseconds
        )
    }

    /// Formats the localized Original C++ `LoadDB` timed status message with explicit counts and elapsed ms.
    func formatLoadedStatusMessage(
        filename: String,
        cellCount: Int,
        characterCount: Int,
        elapsedMilliseconds: Int64
    ) -> String {
        let ms = max(Int64(0), elapsedMilliseconds)
        let template = localization.tr("Loaded %s (%d cells, %d characters) in %lld milliseconds.")
        var formatted = template.replacingOccurrences(of: "%s", with: filename)
        formatted = Self.replaceFormatInts(formatted, [cellCount, characterCount])
        formatted = formatted.replacingOccurrences(of: "%lld", with: "\(ms)")
        return formatted
    }

    @discardableResult
    func openDocument(
        at rawURL: URL,
        password: String? = nil,
        asTemplate: Bool = false,
        addToRecent: Bool = true,
        allowPasswordPrompt: Bool = true,
        updateLastOpenDirectory: Bool = true
    ) throws -> SheetDocument? {
        let loadStartNs = DispatchTime.now().uptimeNanoseconds
        let fileURL = rawURL.standardizedFileURL
        let canonicalPath = Self.canonicalFileURL(fileURL).path

        if !asTemplate {
            if let existing = documents.first(where: { $0.fileURL.map { Self.canonicalFileURL($0).path } == canonicalPath }) {
                if updateLastOpenDirectory {
                    rememberLastOpenDirectory(for: fileURL)
                }
                activateDocument(existing)
                return existing
            }
            // R093: Guard against overlapping concurrent opens of the same canonical file path.
            if openingPaths.contains(canonicalPath) {
                return documents.first(where: { $0.fileURL.map { Self.canonicalFileURL($0).path } == canonicalPath })
            }
        }
        if !asTemplate {
            openingPaths.insert(canonicalPath)
        }
        defer {
            if !asTemplate {
                openingPaths.remove(canonicalPath)
            }
        }

        let ext = fileURL.pathExtension.lowercased()
        let rawData = try Data(contentsOf: fileURL)

        let isTSFFMagic = rawData.count >= 4 && rawData.prefix(4).elementsEqual([0x54, 0x53, 0x46, 0x46])
        if !isTSFFMagic && ["xml", "opml", "csv", "tsv", "txt"].contains(ext) {
            if !asTemplate && updateLastOpenDirectory {
                rememberLastOpenDirectory(for: fileURL)
            }
            return try importExchangeData(rawData, fileExtension: ext, sourceName: fileURL.lastPathComponent)
        }

        var workingData = rawData
        var usedRecovery = false
        let siblingRecURL = siblingRecoveryFileURL(for: fileURL)
        let hashedRecURL: URL = {
            let hash = Self.sha256Hex(Data(canonicalPath.utf8)).prefix(32)
            return recoveryDirectoryURL.appendingPathComponent("\(hash).cts")
        }()
        let availableRecoveryURL: URL? = FileManager.default.isReadableFile(atPath: siblingRecURL.path)
            ? siblingRecURL
            : (FileManager.default.isReadableFile(atPath: hashedRecURL.path) ? hashedRecURL : nil)

        if !asTemplate, let recCandidate = availableRecoveryURL {
            if !queuedRecoveryChoices.isEmpty {
                let scriptedChoice = queuedRecoveryChoices.removeFirst()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if scriptedChoice == "cancel" {
                    return nil
                } else if scriptedChoice == "yes",
                          let recBytes = try? Data(contentsOf: recCandidate) {
                    workingData = recBytes
                    usedRecovery = true
                }
            } else if !launchConfig.headless && password == nil {
                let alert = NSAlert()
                alert.messageText = localization.tr("Autosave load")
                alert.informativeText = localization.tr("A temporary autosave file exists, would you like to load it instead?")
                alert.addButton(withTitle: localization.tr("Yes"))
                alert.addButton(withTitle: localization.tr("No"))
                alert.addButton(withTitle: localization.tr("Cancel"))
                let response = alert.runModal()
                if response == .alertThirdButtonReturn {
                    return nil
                } else if response == .alertFirstButtonReturn,
                          let recBytes = try? Data(contentsOf: recCandidate) {
                    workingData = recBytes
                    usedRecovery = true
                }
            }
        }

        let hdr = try TreeSheetsCTS.header(workingData)
        var derivedProtection: CTSProtection? = nil
        if hdr.encrypted {
            // `upstream/src/system.h:350-353` & `encryption.h:78-97`: reject truncated/corrupted encrypted headers
            // before prompting for a password.
            try TreeSheetsEncryption.validateEncryptedHeader(workingData)
            if let password {
                let decrypted = try TreeSheetsEncryption.unprotect(encryptedData: workingData, password: password)
                workingData = decrypted.data
                derivedProtection = decrypted.protection
            } else if !allowPasswordPrompt {
                throw TreeSheetsError.passwordRequired
            } else {
                encryptedDialogErrorMessage = ""
                activeDialog = .openEncryptedPassword(
                    fileURL: fileURL,
                    data: workingData,
                    diskDigest: asTemplate ? nil : Self.sha256Hex(rawData),
                    isReload: false,
                    isRecoveredCopy: usedRecovery,
                    asTemplate: asTemplate,
                    addToRecent: addToRecent
                )
                bumpRevision()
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
        if let password, !password.isEmpty, !asTemplate {
            documentPasswords[linkedClusterID(for: doc.id)] = password
        }
        doc.diskDigest = asTemplate ? nil : Self.sha256Hex(rawData)
        if usedRecovery || asTemplate {
            if usedRecovery {
                doc.saved = nil
                doc.markWritten(doc.saveVersion, recovery: true)
            }
        }

        addDocument(doc, insertFirst: false, activate: true)
        if !asTemplate {
            if updateLastOpenDirectory {
                rememberLastOpenDirectory(for: fileURL)
            }
            if addToRecent {
                recordRecentFile(fileURL)
            }
        }
        let loadEndNs = DispatchTime.now().uptimeNanoseconds
        let elapsedMs: Int64 = loadEndNs >= loadStartNs
            ? Int64((loadEndNs - loadStartNs) / 1_000_000)
            : 0
        statusMessage = formatLoadedStatusMessage(
            filename: fileURL.path,
            sheet: sheet,
            elapsedMilliseconds: elapsedMs
        )
        bumpRevision(persistSession: true)
        return doc
    }

    func setDocumentPassword(_ password: String, for doc: SheetDocument) throws {
        let cluster = linkedClusterID(for: doc.id)
        if password.isEmpty {
            // `upstream/src/document.h:2253-2255, 2521-2522`: empty password on unencrypted doc is a clean no-op.
            if doc.protection == nil {
                statusMessage = localization.tr("Password unchanged.")
                return
            }
            documentPasswords.removeValue(forKey: cluster)
            doc.setProtection(nil)
            statusMessage = localization.tr("The document will be saved unencrypted.")
        } else {
            let prot = try TreeSheetsEncryption.deriveProtection(password: password)
            documentPasswords[cluster] = password
            doc.setProtection(prot)
            // Plaintext-leak hygiene: purge any pre-existing unencrypted recovery copy on disk once password protection is enabled.
            discardPlaintextRecoveryCopies(for: doc)
            statusMessage = localization.tr("The document will be encrypted when saved.")
        }
        syncLinkedViews(from: doc)
    }

    /// Validates and applies the Set Password dialog (`A_SETPASSWORD`, `upstream/src/document.h:2514-2533`).
    /// Returns `nil` on success (dialog dismissed) or a localized error message when passwords differ / encryption fails.
    @discardableResult
    func applySetPasswordDialog(password: String, confirm: String, for doc: SheetDocument? = nil) -> String? {
        guard let target = doc ?? activeDocument else {
            if case .setPassword = activeDialog {
                activeDialog = nil
            }
            return nil
        }
        guard password == confirm else {
            let msg = localization.tr("The passwords differ.")
            statusMessage = msg
            bumpRevision()
            return msg
        }
        do {
            try setDocumentPassword(password, for: target)
            if case .setPassword = activeDialog {
                activeDialog = nil
            }
            bumpRevision()
            return nil
        } catch {
            let msg = localization.tr(error.localizedDescription)
            statusMessage = msg
            bumpRevision()
            return msg
        }
    }

    /// Cancels the Set Password dialog (`A_SETPASSWORD`, `upstream/src/document.h:2519, 2526`):
    /// emits localized `"Password unchanged."` without dirtying the document.
    func cancelSetPasswordDialog() {
        if case .setPassword = activeDialog {
            activeDialog = nil
        }
        statusMessage = localization.tr("Password unchanged.")
        bumpRevision()
    }

    /// Applies the Filter by Tags dialog (`A_FILTERBYTAGS`, `upstream/src/document.h:2940-2957`).
    /// Empty selection leaves prior `filterTags` and active filter unchanged (`wxGetSelectedChoices(...) <= 0`).
    @discardableResult
    func applyFilterByTagsDialog(selectedTags: Set<String>, for doc: SheetDocument? = nil) throws -> Bool {
        guard let target = doc ?? activeDocument else {
            if case .filterByTag = activeDialog {
                activeDialog = nil
            }
            return false
        }
        guard !target.doc.tags.isEmpty else {
            throw TreeSheetsError.invalidDimensions("There are no tags in this document.")
        }
        guard !selectedTags.isEmpty else {
            if case .filterByTag = activeDialog {
                activeDialog = nil
            }
            bumpRevision()
            return false
        }
        let fOpts = FilterOptions(
            union: settings.filterUnion,
            showSubgrids: settings.filterShowSubgrids,
            showRows: settings.filterShowRows
        )
        try target.applyFilter(
            .tags(selectedTags),
            options: fOpts,
            viewOptions: settings.viewOptions,
            variables: variables(for: target)
        )
        syncLinkedViews(from: target)
        if case .filterByTag = activeDialog {
            activeDialog = nil
        }
        bumpRevision()
        return true
    }

    /// Cancels the Filter by Tags dialog (`upstream/src/document.h:2948-2951`), leaving `filterTags` & active filter unchanged.
    func cancelFilterByTagsDialog() {
        if case .filterByTag = activeDialog {
            activeDialog = nil
        }
        bumpRevision()
    }

    private func discardPlaintextRecoveryCopies(for doc: SheetDocument) {
        let fm = FileManager.default
        let recURL = recoveryFileURL(for: doc)
        if fm.fileExists(atPath: recURL.path) && !TreeSheetsEncryption.isEncryptedFile(at: recURL) {
            try? fm.removeItem(at: recURL)
        }
        if let fileURL = doc.fileURL {
            for tmpURL in [siblingRecoveryFileURL(for: fileURL), siblingRecoveryFileURL(for: Self.canonicalFileURL(fileURL))] {
                if fm.fileExists(atPath: tmpURL.path) && !TreeSheetsEncryption.isEncryptedFile(at: tmpURL) {
                    try? fm.removeItem(at: tmpURL)
                }
            }
        }
    }

    func completeEncryptedOpen(
        fileURL: URL,
        encryptedData: Data,
        diskDigest: String? = nil,
        password: String,
        isReload: Bool,
        isRecoveredCopy: Bool = false,
        asTemplate: Bool = false,
        addToRecent: Bool = true
    ) throws {
        let loadStartNs = DispatchTime.now().uptimeNanoseconds
        let decrypted = try TreeSheetsEncryption.unprotect(encryptedData: encryptedData, password: password)
        let sheet = try TreeSheetsCTS.readCTS(decrypted.data)
        let canonicalPath = Self.canonicalFileURL(fileURL).path
        let resolvedDigest = diskDigest ?? Self.sha256Hex(encryptedData)
        if isReload, let existing = documents.first(where: { $0.fileURL.map { Self.canonicalFileURL($0).path } == canonicalPath }) {
            let previousView = existing.doc.view
            existing.finish(cancel: true)
            existing.doc = sheet
            existing.clearUndoRedoHistory()
            if existing.doc.view.isEmpty && !previousView.isEmpty && existing.doc.cell(at: previousView)?.grid != nil {
                existing.doc.view = previousView
            }
            existing.maintainView()
            existing.protection = decrypted.protection
            documentPasswords[linkedClusterID(for: existing.id)] = password
            existing.diskDigest = resolvedDigest
            existing.saved = existing.saveVersion
            existing.markWritten(existing.saveVersion, recovery: false)
            syncLinkedViews(from: existing)
            for sib in siblingsInCluster(of: existing.id) where sib.id != existing.id {
                sib.clearUndoRedoHistory()
            }
            discardRecoveryCopy(for: existing)
            encryptedDialogErrorMessage = ""
            activeDialog = nil
            statusMessage = localization.tr("File has been re-loaded because of modifications of another program / computer")
            bumpRevision()
            return
        }
        let doc = SheetDocument(
            doc: sheet,
            name: asTemplate ? "" : fileURL.lastPathComponent,
            fileURL: asTemplate ? nil : fileURL.standardizedFileURL
        )
        doc.protection = decrypted.protection
        if !password.isEmpty && !asTemplate {
            documentPasswords[linkedClusterID(for: doc.id)] = password
        }
        doc.diskDigest = asTemplate ? nil : resolvedDigest
        if isRecoveredCopy {
            doc.saved = nil
            doc.markWritten(doc.saveVersion, recovery: true)
        }
        encryptedDialogErrorMessage = ""
        activeDialog = nil
        addDocument(doc, insertFirst: false, activate: true)
        if !asTemplate {
            rememberLastOpenDirectory(for: fileURL)
            if addToRecent {
                recordRecentFile(fileURL)
            }
        }
        let loadEndNs = DispatchTime.now().uptimeNanoseconds
        let elapsedMs: Int64 = loadEndNs >= loadStartNs
            ? Int64((loadEndNs - loadStartNs) / 1_000_000)
            : 0
        statusMessage = formatLoadedStatusMessage(
            filename: fileURL.path,
            sheet: sheet,
            elapsedMilliseconds: elapsedMs
        )
        bumpRevision(persistSession: true)
    }

    @discardableResult
    func attemptUnlockPendingEncryptedDialog(password: String) -> Bool {
        guard case .openEncryptedPassword(
            let fileURL,
            let data,
            let diskDigest,
            let isReload,
            let isRecoveredCopy,
            let asTemplate,
            let addToRecent
        ) = activeDialog else {
            return false
        }
        do {
            try completeEncryptedOpen(
                fileURL: fileURL,
                encryptedData: data,
                diskDigest: diskDigest,
                password: password,
                isReload: isReload,
                isRecoveredCopy: isRecoveredCopy,
                asTemplate: asTemplate,
                addToRecent: addToRecent
            )
            return true
        } catch {
            statusMessage = error.localizedDescription
            encryptedDialogErrorMessage = error.localizedDescription
            bumpRevision()
            return false
        }
    }

    @discardableResult
    func cancelPendingEncryptedDialog() -> Bool {
        guard case .openEncryptedPassword(let fileURL, let data, _, let isReload, _, _, _) = activeDialog else {
            return false
        }
        encryptedDialogErrorMessage = ""
        if isReload {
            cancelEncryptedReload(fileURL: fileURL, encryptedData: data)
        } else {
            activeDialog = nil
            bumpRevision()
        }
        return true
    }

    /// Returns the bundled `examples/` directory URL (`upstream/src/document.h:2654` `GetDocPath("examples")`).
    func examplesDirectoryURL() -> URL? {
        AppResources.examplesRootURL()
    }

    @discardableResult
    func openExample(named relativeName: String) throws -> SheetDocument {
        if let existing = documents.first(where: { $0.fileURL == nil && $0.name == (relativeName as NSString).lastPathComponent }) {
            activateDocument(existing)
            return existing
        }
        let loadStartNs = DispatchTime.now().uptimeNanoseconds
        guard let url = AppResources.exampleURL(named: relativeName) else {
            throw TreeSheetsError.corruptedFile("Cannot open example \(relativeName)")
        }
        let data = try Data(contentsOf: url)
        let sheet = try TreeSheetsCTS.readCTS(data)
        let doc = SheetDocument(doc: sheet, name: url.lastPathComponent, fileURL: nil)
        addDocument(doc, insertFirst: false, activate: true)
        let loadEndNs = DispatchTime.now().uptimeNanoseconds
        let elapsedMs: Int64 = loadEndNs >= loadStartNs
            ? Int64((loadEndNs - loadStartNs) / 1_000_000)
            : 0
        statusMessage = formatLoadedStatusMessage(
            filename: url.path,
            sheet: sheet,
            elapsedMilliseconds: elapsedMs
        )
        bumpRevision()
        return doc
    }

    /// Opens one or more bundled example `.cts` files by relative name (`A_HELP_EXAMPLES`, `upstream/src/document.h:2650-2658`).
    @discardableResult
    func openExamples(named relativeNames: [String]) throws -> [SheetDocument] {
        var opened: [SheetDocument] = []
        for name in relativeNames where !name.isEmpty {
            let doc = try openExample(named: name)
            opened.append(doc)
        }
        return opened
    }

    /// Opens one or more example `.cts` files by URL (`A_HELP_EXAMPLES`, `upstream/src/document.h:2650-2658`).
    /// Files inside `examplesDirectoryURL()` open as detached examples so bundled app resources stay immutable;
    /// external `.cts` files open through `openDocument(at:)`.
    @discardableResult
    func openExamples(at urls: [URL]) throws -> [SheetDocument] {
        guard !urls.isEmpty else { return [] }
        let examplesRootPath: String? = examplesDirectoryURL().map {
            let p = $0.standardizedFileURL.path
            return p.hasSuffix("/") ? p : p + "/"
        }
        var opened: [SheetDocument] = []
        for rawURL in urls {
            let url = rawURL.standardizedFileURL
            if let rootPrefix = examplesRootPath, url.path.hasPrefix(rootPrefix) {
                let rel = String(url.path.dropFirst(rootPrefix.count))
                let doc = try openExample(named: rel)
                opened.append(doc)
            } else if let doc = try openDocument(at: url, addToRecent: false) {
                opened.append(doc)
            }
        }
        return opened
    }

    /// Opens the native multi-select `NSOpenPanel` rooted in `examples/` (`upstream/src/document.h:2650-2658`).
    func openExamplesWithSystemPanel() {
        guard !launchConfig.headless else { return }
        let panel = NSOpenPanel()
        panel.title = localization.tr("Open example...")
        panel.message = localization.tr("Please select example file(s) to load:")
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType(filenameExtension: "cts") ?? .data]
        if let dir = examplesDirectoryURL() {
            panel.directoryURL = dir
        }
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            do {
                _ = try openExamples(at: panel.urls)
            } catch {
                statusMessage = localization.tr(error.localizedDescription)
                bumpRevision()
            }
        }
    }

    func serializeCTSBytes(for doc: SheetDocument) throws -> Data {
        let sheetToSave = doc.sheetForSave()
        return try serializeCTSBytes(sheet: sheetToSave, protection: doc.protection)
    }

    private func serializeCTSBytes(sheet: Sheet, protection: CTSProtection?) throws -> Data {
        let rawCTS = try TreeSheetsCTS.writeCTS(sheet)
        if let protection {
            return try TreeSheetsEncryption.protect(ctsData: rawCTS, protection: protection)
        }
        return rawCTS
    }

    private func captureSaveSnapshot(for doc: SheetDocument) -> PendingSaveAsSnapshot {
        let cluster = linkedClusterID(for: doc.id)
        return PendingSaveAsSnapshot(
            documentID: doc.id,
            version: doc.saveVersion,
            sheet: doc.sheetForSave(),
            protection: doc.protection,
            password: documentPasswords[cluster],
            filtered: doc.filtered,
            variables: variables(for: doc)
        )
    }

    /// Captures the pre-dialog `Save As` snapshot so subsequent edits made while the `Save As` dialog is open
    /// never corrupt the saved primary/companion files or silently lose their dirty flag (`desktop-export.ts` lines 206–234).
    func beginPendingSaveAs(for doc: SheetDocument? = nil) -> Bool {
        guard let target = doc ?? activeDocument else { return false }
        target.finish()
        pendingSaveAsSnapshot = captureSaveSnapshot(for: target)
        return true
    }

    func cancelPendingSaveAs() {
        guard pendingSaveAsSnapshot != nil else { return }
        pendingSaveAsSnapshot = nil
        statusMessage = localization.tr("Save cancelled.")
        bumpRevision()
    }

    @discardableResult
    func completePendingSaveAs(to targetURL: URL) -> Bool {
        guard let snap = pendingSaveAsSnapshot else { return false }
        pendingSaveAsSnapshot = nil
        guard let doc = documents.first(where: { $0.id == snap.documentID }) else { return false }
        return writeSnapshotToDestination(snap, for: doc, rawDestination: targetURL)
    }

    @discardableResult
    private func writeSnapshotToDestination(_ snap: PendingSaveAsSnapshot, for doc: SheetDocument, rawDestination: URL) -> Bool {
        var destination = rawDestination.standardizedFileURL
        if destination.pathExtension.isEmpty {
            destination = destination.appendingPathExtension("cts")
        }
        do {
            let saveStart = ContinuousClock.now
            let bytes = try serializeCTSBytes(sheet: snap.sheet, protection: snap.protection)
            let previousFileURL = doc.fileURL
            try writeCTSFileAtomically(bytes, to: destination, createBackup: settings.backupOnSave)

            // `upstream/src/document.h:434-439`: discard `.tmp` recovery files ONLY after the new save succeeds!
            discardRecoveryCopy(for: doc)
            if let previousFileURL {
                let fm = FileManager.default
                try? fm.removeItem(at: siblingRecoveryFileURL(for: previousFileURL))
                try? fm.removeItem(at: siblingRecoveryFileURL(for: Self.canonicalFileURL(previousFileURL)))
                pendingConflictPaths.remove(previousFileURL.standardizedFileURL.path)
                pendingConflictPaths.remove(Self.canonicalFileURL(previousFileURL).path)
            }
            pendingConflictPaths.remove(destination.standardizedFileURL.path)
            pendingConflictPaths.remove(Self.canonicalFileURL(destination).path)
            doc.fileURL = destination
            doc.name = destination.lastPathComponent
            doc.diskDigest = Self.sha256Hex(bytes)
            doc.markWritten(snap.version, recovery: false)
            discardRecoveryCopy(for: doc)
            // Compact unreferenced images out of the live document table without touching in-memory undo/redo snapshots
            // (`upstream/src/document.h:307-318`, `system.h:925-938`).
            _ = doc.compactUnusedImages()
            pruneSharedMetalImageCache()
            if let pw = snap.password, !pw.isEmpty {
                documentPasswords[linkedClusterID(for: doc.id)] = pw
            }
            syncLinkedViews(from: doc)
            rememberLastOpenDirectory(for: destination)
            recordRecentFile(destination)

            var companionError: String? = nil
            if (snap.sheet.autoExport & 7) != 0 {
                do {
                    try writeAutoExportCompanions(
                        sheet: snap.sheet,
                        filtered: snap.filtered,
                        variables: snap.variables,
                        alongside: destination
                    )
                } catch {
                    companionError = error.localizedDescription
                }
            }

            // `upstream/src/document.h:296, 358, 384-385`: localized timed save status message.
            let elapsed = saveStart.duration(to: .now)
            let elapsedMs = max(
                Int64(0),
                elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000
            )
            let savedMessage = localization
                .tr("Saved %s successfully (in %lld milliseconds).")
                .replacingOccurrences(of: "%s", with: destination.path)
                .replacingOccurrences(of: "%lld", with: "\(elapsedMs)")
            if let companionError {
                statusMessage = "\(savedMessage) · \(localization.tr("Export failed")) \(companionError)"
            } else {
                statusMessage = savedMessage
            }
            bumpRevision(persistSession: true)
            return true
        } catch {
            statusMessage = error.localizedDescription
            bumpRevision()
            return false
        }
    }

    @discardableResult
    func saveDocument(_ doc: SheetDocument, saveAs: Bool = false, explicitURL: URL? = nil, keepEditing: Bool = false) -> Bool {
        if !keepEditing {
            doc.finish()
        }
        // Capture pre-dialog snapshot BEFORE running `NSSavePanel` (`workbench.ts:586` & `desktop-export.ts:206-234`)!
        let snapshot = captureSaveSnapshot(for: doc)
        var targetURL: URL? = explicitURL ?? (saveAs ? nil : doc.fileURL)
        if targetURL == nil {
            guard !launchConfig.headless else {
                statusMessage = localization.tr("Save cancelled.")
                bumpRevision()
                return false
            }
            let panel = NSSavePanel()
            panel.title = localization.tr("Save As…")
            panel.allowedContentTypes = [UTType(filenameExtension: "cts") ?? .data]
            if let initialDir = doc.fileURL?.deletingLastPathComponent() ?? openPanelInitialDirectoryURL() {
                panel.directoryURL = initialDir
            }
            let fallbackName = doc.name.isEmpty ? "untitled.cts" : (doc.name.lowercased().hasSuffix(".cts") ? doc.name : "\(doc.name).cts")
            panel.nameFieldStringValue = fallbackName
            guard panel.runModal() == .OK, let chosen = panel.url else {
                // `upstream/src/document.h:2286`: cancelled Save/SaveAs reports `"Save cancelled."`
                // without modifying `doc.fileURL` or clearing `doc.dirty`.
                statusMessage = localization.tr("Save cancelled.")
                bumpRevision()
                return false
            }
            targetURL = chosen
        }

        guard let destination = targetURL else { return false }
        return writeSnapshotToDestination(snapshot, for: doc, rawDestination: destination)
    }

    private func writeCTSFileAtomically(_ bytes: Data, to destination: URL, createBackup: Bool) throws {
        let fm = FileManager.default
        let dir = destination.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let bakURL = destination.deletingPathExtension().appendingPathExtension("bak")
        if bakURL.standardizedFileURL.path != destination.standardizedFileURL.path {
            let newIsEncrypted = (bytes.count >= 6 && bytes[4] >= 30 && bytes[5] == 1)
            if fm.fileExists(atPath: destination.path) {
                let oldIsEncrypted = TreeSheetsEncryption.isEncryptedFile(at: destination)
                // `upstream/src/document.h:425-433`: on first save with a password, remove any backup rather than copying plaintext.
                if newIsEncrypted && !oldIsEncrypted {
                    try? fm.removeItem(at: bakURL)
                } else if createBackup {
                    try? fm.removeItem(at: bakURL)
                    try? fm.copyItem(at: destination, to: bakURL)
                }
            }
            // Plaintext-leak hygiene: never leave a stale plaintext `.bak` next to an encrypted `.cts`.
            if newIsEncrypted && fm.fileExists(atPath: bakURL.path) && !TreeSheetsEncryption.isEncryptedFile(at: bakURL) {
                try? fm.removeItem(at: bakURL)
            }
        }

        try Self.writeDataAtomically(bytes, to: destination)
    }

    private func writeAutoExportCompanions(for doc: SheetDocument, alongside ctsURL: URL) throws {
        try writeAutoExportCompanions(
            sheet: doc.sheetForSave(),
            filtered: doc.filtered,
            variables: variables(for: doc),
            alongside: ctsURL
        )
    }

    private func writeAutoExportCompanions(
        sheet: Sheet,
        filtered: Set<CellPath>?,
        variables: [String: Cell],
        alongside ctsURL: URL
    ) throws {
        let flags = sheet.autoExport
        guard (flags & 7) != 0 else { return }
        let evaluated = TreeSheetsFormulas.evaluateAll(in: sheet, variables: variables)
        let baseStem = ctsURL.deletingPathExtension()
        var errors: [String] = []

        if (flags & 3) != 0 {
            do {
                let mode: HTMLExportMode = ((flags & 3) == 1) ? .tableWithExternalImages : .table
                let htmlOut = TreeSheetsHTML.exportHTML(
                    doc: sheet,
                    view: [],
                    mode: mode,
                    evaluated: evaluated,
                    settings: HTMLSettings(
                        font: settings.viewOptions.font,
                        fixedFont: settings.viewOptions.fixedFont,
                        filename: ctsURL.path
                    )
                )
                let htmlURL = baseStem.appendingPathExtension("html")
                try writeHTMLExport(htmlOut, to: htmlURL)
            } catch {
                errors.append(error.localizedDescription)
            }
        }

        if (flags & 4) != 0 {
            do {
                let pdfData = try TreeSheetsVectorPDFRenderer.renderPDF(
                    sheet: sheet,
                    options: settings.viewOptions,
                    settings: nil,
                    filter: filtered,
                    formulaResults: evaluated
                )
                let pdfURL = baseStem.appendingPathExtension("pdf")
                try Self.writeDataAtomically(pdfData, to: pdfURL)
            } catch {
                errors.append(error.localizedDescription)
            }
        }

        if !errors.isEmpty {
            throw TreeSheetsError.corruptedFile(errors.joined(separator: " · "))
        }
    }

    @discardableResult
    func closeDocument(_ doc: SheetDocument, allowQuitOrTutorialFallback: Bool = true, scriptedResponse: String? = nil) -> Bool {
        doc.finish()
        syncLinkedViews(from: doc)

        let siblings = siblingsInCluster(of: doc.id)
        let isLastInstanceOfDocument = (siblings.count <= 1)

        if isLastInstanceOfDocument && doc.dirty {
            if let scripted = scriptedResponse?.lowercased() {
                activateDocument(doc, focusCanvas: false)
                if scripted == "cancel" {
                    return false
                } else if scripted == "save" {
                    if !saveDocument(doc) { return false }
                } else if scripted == "discard" {
                    // Approved for discard; proceed to close & clean up `.tmp`/recovery copies (`upstream/src/document.h:1891-1896`).
                } else {
                    return false
                }
            } else if !launchConfig.headless {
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
        }

        if isLastInstanceOfDocument {
            discardRecoveryCopy(for: doc)
            let cluster = linkedClusterID(for: doc.id)
            documentVariables.removeValue(forKey: cluster)
            documentPasswords.removeValue(forKey: cluster)
        }
        linkedDocumentClusters.removeValue(forKey: doc.id)

        let wasActive = (activeDocument?.id == doc.id)
        let owningGroupBefore = tabLayout?.group(containing: doc.id)
        if let idx = documents.firstIndex(where: { $0.id == doc.id }) {
            documents.remove(at: idx)
        }
        tabLayout = tabLayout?.closeTab(doc.id)
        pruneSharedMetalImageCache()

        if documents.isEmpty {
            if allowQuitOrTutorialFallback {
                let tutorialName = localization.tutorialExampleName(reference: false)
                if (try? openExample(named: tutorialName)) == nil {
                    createNewDocument(cols: 10, rows: 10)
                }
            } else {
                activeDocumentID = ""
                bumpRevision(persistSession: true)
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

    /// Confirms all dirty documents on application exit (`⌘Q` / `EXIT`), matching `workbench.ts` lines 721–752:
    /// 1) Writes named dirty `.cts` files automatically if `SAVEDISMISS` is enabled.
    /// 2) Unminimizes the window before prompting if any dirty tab (e.g. untitled dirty tab) still requires confirmation.
    /// 3) Keeps ALL recovery copies intact if the user clicks `Cancel` on ANY tab during the quit sequence!
    func confirmCloseAllDirtyDocuments(scriptedResponses: [String]? = nil) -> Bool {
        let preExitActiveDoc = activeDocument
        let preExitLayout = tabLayout

        saveOnDismissIfEnabled()

        if launchConfig.headless && scriptedResponses == nil {
            for doc in documents {
                discardRecoveryCopy(for: doc)
            }
            saveSession()
            return true
        }

        var responseQueue = scriptedResponses ?? []
        var processedClusters = Set<String>()

        for doc in documents {
            let cluster = linkedClusterID(for: doc.id)
            guard processedClusters.insert(cluster).inserted else { continue }
            doc.finish()
            syncLinkedViews(from: doc)
            guard doc.dirty else { continue }

            // Bring window out of dock / minimized state before showing quit confirmation (`desktop-window.ts` line 169)
            if isWindowMinimized || (mainWindow?.isMiniaturized == true) {
                restoreWindowFromMinimized()
            }
            activateDocument(doc, focusCanvas: false)

            if scriptedResponses != nil {
                let choice = responseQueue.isEmpty ? "cancel" : responseQueue.removeFirst().lowercased()
                if choice == "cancel" {
                    return false
                } else if choice == "save" {
                    if !saveDocument(doc) {
                        return false
                    }
                } else if choice == "discard" {
                    // Approved for discard; keep recovery copy on disk until ALL tabs have been approved!
                } else {
                    return false
                }
            } else {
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
        }

        // Every dirty tab has been saved or explicitly discarded — restore pre-exit active tab & layout (`workbench.ts` lines 723, 742) and remove recovery files!
        if let preExitActiveDoc, documents.contains(where: { $0.id == preExitActiveDoc.id }) {
            activeDocumentID = preExitActiveDoc.id
            if let preExitLayout {
                tabLayout = preExitLayout.selectTab(preExitActiveDoc.id)
            }
        }
        for doc in documents {
            discardRecoveryCopy(for: doc)
        }
        saveSession()
        return true
    }

    private func recordRecentFile(_ url: URL) {
        let stdPath = url.standardizedFileURL.path
        guard stdPath.lowercased().hasSuffix(".cts") else { return }
        let targetCanonical = Self.canonicalFileURL(url).path
        settings.recentFiles.removeAll { existing in
            existing == stdPath || Self.canonicalFileURL(URL(fileURLWithPath: existing)).path == targetCanonical
        }
        settings.recentFiles.insert(stdPath, at: 0)
        if settings.recentFiles.count > 12 {
            settings.recentFiles = Array(settings.recentFiles.prefix(12))
        }
        savePreferences()
        rebuildMenus?()
    }

    /// Prunes non-existent / unreadable entries from `settings.recentFiles` while preserving
    /// canonical symlink deduplication, persisting to `preferences.json` if anything changed.
    @discardableResult
    func pruneRecentFiles() -> [String] {
        let fm = FileManager.default
        var seenCanonical = Set<String>()
        var pruned: [String] = []
        pruned.reserveCapacity(settings.recentFiles.count)
        for path in settings.recentFiles {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir),
                  !isDir.boolValue,
                  fm.isReadableFile(atPath: path) else {
                continue
            }
            let canonical = Self.canonicalFileURL(URL(fileURLWithPath: path)).path
            if seenCanonical.insert(canonical).inserted {
                pruned.append(path)
            }
        }
        if pruned != settings.recentFiles {
            settings.recentFiles = pruned
            savePreferences()
            bumpRevision()
        }
        return pruned
    }

    /// Empties `settings.recentFiles`, persists preferences, rebuilds menus, and emits localized status (`CLEARRECENT`).
    func clearRecentFiles() {
        settings.recentFiles.removeAll()
        savePreferences()
        rebuildMenus?()
        statusMessage = localization.tr("Recent files cleared.")
        bumpRevision()
    }

    // MARK: - Import, Export & Native macOS Printing

    /// Returns `NSOpenPanel.allowedContentTypes` for any `IMP*` import command.
    /// Original C++ (`upstream/src/document.h:2574-2575`) passes `"*.*"` so users can import
    /// `.md`, `.log`, `.plist`, `.svg`, `.xhtml`, `.dat`, or extensionless files via any `IMP*` command.
    static func importPanelAllowedContentTypes(for commandID: String) -> [UTType] {
        _ = commandID
        return []
    }

    /// Imports one or more exchange files (XML/OPML/CSV/TSV/indented TXT) in order (`upstream/src/document.h:2573-2578`).
    @discardableResult
    func importExchangeFiles(at urls: [URL], commandID: String? = nil) throws -> [SheetDocument] {
        var imported: [SheetDocument] = []
        imported.reserveCapacity(urls.count)
        for url in urls {
            imported.append(try importExchangeFile(at: url, commandID: commandID))
        }
        return imported
    }

    @discardableResult
    func importExchangeFile(at url: URL, commandID: String? = nil) throws -> SheetDocument {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            statusMessage = localization.tr("File load error.")
            bumpRevision()
            throw error
        }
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
        let cmd = (commandID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let ext = fileExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        do {
            switch cmd {
            case "IMPXML":
                sheet = try TreeSheetsExchange.fromXML(data: data, includeAttributes: false)
            case "IMPXMLA":
                sheet = try TreeSheetsExchange.fromXML(data: data, includeAttributes: true)
            case "IMPOPML":
                sheet = try TreeSheetsExchange.fromXML(data: data, includeAttributes: false)
            case "IMPTXTI":
                var s = Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: settings.defaultColumnWidth)
                s.root.grid = try TreeSheetsExchange.indented(
                    data: data,
                    defaultWidth: settings.defaultColumnWidth,
                    clampDepth: true
                )
                sheet = s
            case "IMPTXTC":
                var s = Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: settings.defaultColumnWidth)
                s.root.grid = try TreeSheetsExchange.delimited(
                    data: data,
                    separator: ",",
                    defaultWidth: settings.defaultColumnWidth
                )
                sheet = s
            case "IMPTXTS":
                var s = Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: settings.defaultColumnWidth)
                s.root.grid = try TreeSheetsExchange.delimited(
                    data: data,
                    separator: ";",
                    defaultWidth: settings.defaultColumnWidth
                )
                sheet = s
            case "IMPTXTT":
                var s = Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: settings.defaultColumnWidth)
                s.root.grid = try TreeSheetsExchange.delimited(
                    data: data,
                    separator: "\t",
                    defaultWidth: settings.defaultColumnWidth
                )
                sheet = s
            default:
                // Only infer format from `fileExtension` when `cmd` is empty (generic open / drag-and-drop).
                if ext == "xml" || ext == "opml" {
                    sheet = try TreeSheetsExchange.fromXML(data: data, includeAttributes: false)
                } else if ext == "txt" {
                    var s = Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: settings.defaultColumnWidth)
                    s.root.grid = try TreeSheetsExchange.indented(
                        data: data,
                        defaultWidth: settings.defaultColumnWidth,
                        clampDepth: true
                    )
                    sheet = s
                } else {
                    let sep: Character = (ext == "tsv") ? "\t" : ","
                    var s = Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: settings.defaultColumnWidth)
                    s.root.grid = try TreeSheetsExchange.delimited(
                        data: data,
                        separator: sep,
                        defaultWidth: settings.defaultColumnWidth
                    )
                    sheet = s
                }
            }
        } catch {
            // `upstream/src/system.h:708-709`: never create a corrupt/empty tab; report `"File load error."`.
            statusMessage = localization.tr("File load error.")
            bumpRevision()
            throw error
        }

        let imported = SheetDocument(doc: sheet, name: sourceName.isEmpty ? "" : "\(sourceName).cts", fileURL: nil)
        imported.saved = nil
        addDocument(imported, insertFirst: false, activate: true)
        statusMessage = "\(localization.tr("Loaded")) \(sourceName)"
        bumpRevision()
        return imported
    }

    /// Resolves the initial `NSSavePanel.directoryURL` for `Export()` (`upstream/src/document.h:1899-1900`):
    /// prefers the document's parent directory (when valid), falling back to `openPanelInitialDirectoryURL()`.
    func exportPanelInitialDirectoryURL(for doc: SheetDocument) -> URL? {
        if let fileURL = doc.fileURL {
            let dirURL = fileURL.standardizedFileURL.deletingLastPathComponent()
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue {
                return dirURL
            }
        }
        return openPanelInitialDirectoryURL()
    }

    /// Emits localized `"Export cancelled."` (`upstream/src/document.h:1902`) and bumps UI revision.
    func cancelPendingExport() {
        statusMessage = localization.tr("Export cancelled.")
        bumpRevision()
    }

    /// Emits localized `"Open file cancelled."` (`upstream/src/system.h:560`) and bumps UI revision.
    func cancelPendingOpen() {
        statusMessage = localization.tr("Open file cancelled.")
        bumpRevision()
    }

    func exportDocument(_ doc: SheetDocument, commandID: String, destinationURL explicitURL: URL? = nil) throws -> URL? {
        doc.finish()
        let extMap: [String: String] = [
            "EXPHTMLTE": "html",
            "EXPHTMLTI": "html",
            "EXPHTMLT": "html",
            "EXPHTMLB": "html",
            "EXPHTMLO": "html",
            "EXPSVG": "svg",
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
            guard !launchConfig.headless else {
                cancelPendingExport()
                return nil
            }
            let panel = NSSavePanel()
            if let initialDir = exportPanelInitialDirectoryURL(for: doc) {
                panel.directoryURL = initialDir
            }
            let stem = (doc.name as NSString).deletingPathExtension
            let defaultBase = stem.isEmpty ? "untitled" : stem
            panel.nameFieldStringValue = "\(defaultBase).\(fileExt)"
            if commandID == "EXPIMAGE" {
                // `upstream/src/document.h:2553-2559`: allow both PNG and WebP exports.
                panel.title = localization.tr("Choose image file to save:")
                panel.allowedContentTypes = [.png, .webP]
            } else if let ut = UTType(filenameExtension: fileExt) {
                panel.allowedContentTypes = [ut]
            }
            guard panel.runModal() == .OK, let chosen = panel.url else {
                cancelPendingExport()
                return nil
            }
            targetURL = chosen
        }
        guard var dest = targetURL?.standardizedFileURL else { return nil }
        // `upstream/src/document.h:1903-1907`: append default export extension when user provides an extensionless filename.
        if dest.pathExtension.isEmpty {
            dest = dest.appendingPathExtension(fileExt)
        }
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
                    filename: doc.fileURL?.path ?? doc.name
                )
            )
            do {
                try writeHTMLExport(out, to: dest)
            } catch {
                let imageErrMsg = localization.tr("Error writing image file!")
                if error.localizedDescription == imageErrMsg {
                    statusMessage = imageErrMsg
                    bumpRevision()
                    throw error
                }
                let msg = localization.tr("Error writing to file.")
                statusMessage = msg
                bumpRevision()
                throw TreeSheetsError.corruptedFile(msg)
            }

        case "EXPSVG":
            do {
                let svgData = try renderVectorSVGData(for: doc, cropToSelection: false, includeLinks: true)
                try Self.writeDataAtomically(svgData, to: dest)
            } catch {
                // `upstream/src/document.h:2127-2129`
                let msg = localization.tr("Error exporting to SVG file!")
                statusMessage = msg
                bumpRevision()
                throw TreeSheetsError.corruptedFile(msg)
            }

        case "EXPPDF":
            do {
                let pdfData = try renderVectorPDFData(for: doc, usePrintSettings: false)
                try Self.writeDataAtomically(pdfData, to: dest)
            } catch {
                // `upstream/src/document.h:2134-2136`
                let msg = localization.tr("Error exporting to PDF file!")
                statusMessage = msg
                bumpRevision()
                throw TreeSheetsError.corruptedFile(msg)
            }

        case "EXPIMAGE":
            do {
                let imageData = try renderExportImageData(for: doc, destinationURL: dest, scale: 2.0)
                try Self.writeDataAtomically(imageData, to: dest)
            } catch {
                // `upstream/src/document.h:2121-2122`
                let msg = localization.tr("Error writing to file.")
                statusMessage = msg
                bumpRevision()
                throw TreeSheetsError.corruptedFile(msg)
            }

        case "EXPXML":
            do {
                let xmlText = TreeSheetsExchange.xml(viewCell, depth: 0, includeHeader: true)
                try Self.writeDataAtomically(Data(xmlText.utf8), to: dest)
            } catch {
                let msg = localization.tr("Error writing to file.")
                statusMessage = msg
                bumpRevision()
                throw TreeSheetsError.corruptedFile(msg)
            }

        case "EXPCSV", "EXPTSV":
            do {
                let sep: Character = (commandID == "EXPCSV") ? "," : "\t"
                let outText: String
                if let g = viewCell.grid {
                    outText = TreeSheetsExchange.csv(g, separator: sep, gridPath: viewPath, evaluated: evaluated) + "\n"
                } else {
                    let val = evaluated[viewPath] ?? viewCell.text
                    if commandID == "EXPTSV" && !val.hasPrefix("\"") && !val.contains("\t") {
                        outText = val
                    } else {
                        outText = "\"\(val.replacingOccurrences(of: "\"", with: "\"\""))\""
                    }
                }
                try Self.writeDataAtomically(Data(outText.utf8), to: dest)
            } catch {
                let msg = localization.tr("Error writing to file.")
                statusMessage = msg
                bumpRevision()
                throw TreeSheetsError.corruptedFile(msg)
            }

        case "EXPTEXT":
            do {
                let txt = TreeSheetsExchange.plain(viewCell, depth: 0, path: viewPath, evaluated: evaluated)
                try Self.writeDataAtomically(Data(txt.utf8), to: dest)
            } catch {
                let msg = localization.tr("Error writing to file.")
                statusMessage = msg
                bumpRevision()
                throw TreeSheetsError.corruptedFile(msg)
            }

        case "EXPMD":
            do {
                let md = TreeSheetsExchange.exportMarkdown(doc.doc, view: viewPath, evaluated: evaluated)
                try Self.writeDataAtomically(Data(md.utf8), to: dest)
            } catch {
                let msg = localization.tr("Error writing to file.")
                statusMessage = msg
                bumpRevision()
                throw TreeSheetsError.corruptedFile(msg)
            }

        case "EXPJSON":
            do {
                let json = try TreeSheetsExchange.exportJSON(doc.doc, view: viewPath, evaluated: evaluated)
                try Self.writeDataAtomically(Data(json.utf8), to: dest)
            } catch {
                let msg = localization.tr("Error writing to file.")
                statusMessage = msg
                bumpRevision()
                throw TreeSheetsError.corruptedFile(msg)
            }

        default:
            throw TreeSheetsError.invalidDimensions("Unsupported export format \(commandID)")
        }

        // `upstream/src/document.h:2143`
        statusMessage = localization.tr("File exported successfully.")
        bumpRevision()
        return dest
    }

    private func writeHTMLExport(_ result: HTMLExportResult, to htmlURL: URL) throws {
        let dir = htmlURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Self.writeDataAtomically(Data(result.page.utf8), to: htmlURL)
        for pic in result.images {
            let picName = TreeSheetsPictures.pictureName(pic)
            let picURL = dir.appendingPathComponent(picName)
            if picURL.standardizedFileURL.path != htmlURL.standardizedFileURL.path {
                do {
                    try Self.writeDataAtomically(pic.bytes, to: picURL)
                } catch {
                    let msg = localization.tr("Error writing image file!")
                    statusMessage = msg
                    throw TreeSheetsError.corruptedFile(msg)
                }
            }
        }
    }

    func renderVectorSVGString(
        for doc: SheetDocument,
        cropToSelection: Bool = false,
        includeLinks: Bool = true
    ) throws -> String {
        let evaluated = doc.evaluatedFormulas(variables: variables(for: doc))
        let layoutRoot = TreeSheetsLayout.layout(
            sheet: doc.doc,
            options: settings.viewOptions,
            filter: doc.filtered,
            formulaResults: evaluated
        )
        if cropToSelection {
            return try TreeSheetsVectorSVGRenderer.renderSelectionSVG(
                sheet: doc.doc,
                layoutRoot: layoutRoot,
                options: settings.viewOptions,
                formulaResults: evaluated,
                selection: doc.doc.selection,
                includeLinks: includeLinks
            )
        }
        return TreeSheetsVectorSVGRenderer.renderSVG(
            sheet: doc.doc,
            layoutRoot: layoutRoot,
            options: settings.viewOptions,
            formulaResults: evaluated,
            cropRect: nil,
            includeLinks: includeLinks
        )
    }

    func renderVectorSVGData(
        for doc: SheetDocument,
        cropToSelection: Bool = false,
        includeLinks: Bool = true
    ) throws -> Data {
        Data(try renderVectorSVGString(for: doc, cropToSelection: cropToSelection, includeLinks: includeLinks).utf8)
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

    func renderRetinaPNGData(
        for doc: SheetDocument,
        scale: CGFloat = 2.0,
        cropPath: CellPath? = nil,
        cropToSelection: Bool = false
    ) throws -> Data {
        if sharedMetalRenderer == nil {
            sharedMetalRenderer = try TreeSheetsMetalRenderer()
        }
        guard let renderer = sharedMetalRenderer else {
            throw TreeSheetsError.corruptedFile("Metal renderer unavailable.")
        }
        let evaluated = doc.evaluatedFormulas(variables: variables(for: doc))
        var cleanOpts = settings.viewOptions
        cleanOpts.search = ""
        cleanOpts.darken = false
        let layoutRoot = TreeSheetsLayout.layout(
            sheet: doc.doc,
            options: cleanOpts,
            filter: doc.filtered,
            formulaResults: evaluated
        )

        let viewportSize: CGSize
        let camera: CanvasCamera
        if cropToSelection, let sel = doc.doc.selection {
            if sel.isThin {
                throw TreeSheetsError.invalidDimensions("This operation doesn't work on thin selections.")
            }
            if let selRect = TreeSheetsLayout.selectionRect(for: sel, in: layoutRoot, sheet: doc.doc) {
                viewportSize = CGSize(width: max(1.0, ceil(selRect.width)), height: max(1.0, ceil(selRect.height)))
                camera = CanvasCamera(panX: -selRect.minX, panY: -selRect.minY, zoom: 1.0)
            } else {
                let fullSize = TreeSheetsLayout.documentSize(for: layoutRoot)
                viewportSize = CGSize(width: max(1.0, ceil(fullSize.width)), height: max(1.0, ceil(fullSize.height)))
                camera = CanvasCamera(panX: 0.0, panY: 0.0, zoom: 1.0)
            }
        } else if let cropPath,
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

    /// Renders `doc` as Lossless WebP when `destinationURL` ends in `.webp` (case-insensitive)
    /// or crisp Retina PNG otherwise (`upstream/src/document.h:2103-2117`).
    func renderExportImageData(
        for doc: SheetDocument,
        destinationURL: URL,
        scale: CGFloat = 2.0,
        cropPath: CellPath? = nil,
        cropToSelection: Bool = false
    ) throws -> Data {
        guard destinationURL.pathExtension.lowercased() == "webp" else {
            return try renderRetinaPNGData(
                for: doc,
                scale: scale,
                cropPath: cropPath,
                cropToSelection: cropToSelection
            )
        }
        if sharedMetalRenderer == nil {
            sharedMetalRenderer = try TreeSheetsMetalRenderer()
        }
        guard let renderer = sharedMetalRenderer else {
            throw TreeSheetsError.corruptedFile("Metal renderer unavailable.")
        }
        let evaluated = doc.evaluatedFormulas(variables: variables(for: doc))
        var cleanOpts = settings.viewOptions
        cleanOpts.search = ""
        cleanOpts.darken = false
        let layoutRoot = TreeSheetsLayout.layout(
            sheet: doc.doc,
            options: cleanOpts,
            filter: doc.filtered,
            formulaResults: evaluated
        )

        let viewportSize: CGSize
        let camera: CanvasCamera
        if cropToSelection, let sel = doc.doc.selection {
            if sel.isThin {
                throw TreeSheetsError.invalidDimensions("This operation doesn't work on thin selections.")
            }
            if let selRect = TreeSheetsLayout.selectionRect(for: sel, in: layoutRoot, sheet: doc.doc) {
                viewportSize = CGSize(width: max(1.0, ceil(selRect.width)), height: max(1.0, ceil(selRect.height)))
                camera = CanvasCamera(panX: -selRect.minX, panY: -selRect.minY, zoom: 1.0)
            } else {
                let fullSize = TreeSheetsLayout.documentSize(for: layoutRoot)
                viewportSize = CGSize(width: max(1.0, ceil(fullSize.width)), height: max(1.0, ceil(fullSize.height)))
                camera = CanvasCamera(panX: 0.0, panY: 0.0, zoom: 1.0)
            }
        } else if let cropPath,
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
        return try renderer.renderLosslessWebPData(scene: scene)
    }

    func printActiveDocument() {
        guard let doc = activeDocument, !launchConfig.headless else { return }
        do {
            let pdfData = try renderVectorPDFData(for: doc, usePrintSettings: true)
            guard let provider = CGDataProvider(data: pdfData as CFData),
                  let cgPDF = CGPDFDocument(provider),
                  let firstPage = cgPDF.page(at: 1) else {
                return
            }
            let box = firstPage.getBoxRect(.mediaBox)
            let pageCount = max(1, cgPDF.numberOfPages)
            let totalFrame = NSRect(x: 0, y: 0, width: box.width, height: box.height * CGFloat(pageCount))
            let printView = VectorPDFPrintView(frame: totalFrame, pdfDocument: cgPDF, pageSize: box.size)
            let printInfo = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
            printInfo.paperSize = box.size
            printInfo.orientation = doc.printing.landscape ? .landscape : .portrait
            printInfo.leftMargin = 0
            printInfo.rightMargin = 0
            printInfo.topMargin = 0
            printInfo.bottomMargin = 0
            printInfo.horizontalPagination = .fit
            printInfo.verticalPagination = (pageCount > 1) ? .automatic : .fit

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

    // MARK: - System Clipboard (`SystemPasteboardControlling`) (`R006`, `R026`, `R027`, `R028`, `R068`, `R070`)

    func copyOrCutToSystemPasteboard(doc: SheetDocument, mode: CopyMode, isCut: Bool) throws {
        // Match `upstream/src/document.h:3105-3128` (`wxID_CUT`, `wxID_COPY`, `A_COPYWI`, `A_COPYCT`):
        // 1. Reject thin selections with exact C++ `NoThin()`.
        if let sel = doc.doc.selection, sel.isThin {
            throw TreeSheetsError.invalidDimensions("This operation doesn't work on thin selections.")
        }
        // 2. While inline-editing, a collapsed caret (`cursor == cursorend`) returns localized `"No text selected."`
        //    without mutating the pasteboard or cell.
        if let edit = doc.editing, edit.caret.start == edit.caret.end {
            throw TreeSheetsError.invalidDimensions("No text selected.")
        }

        // Match `upstream/src/document.h:1128-1145, 1197-1222` (`CopyTextRange`):
        // plain `COPY` / `CUT` while inline-editing copies/cuts the selected text slice (`caret.start..<caret.end`),
        // retaining sliced rich runs & hyperlinks when rich, while `COPYWI`/`COPYCT` copy cells.
        if mode == .normal, doc.editing != nil {
            guard let rangeCopy = doc.copyEditingTextRange() else {
                throw TreeSheetsError.invalidDimensions("No text selected.")
            }
            if let richClip = rangeCopy.richClipboard {
                let ctsTile = try? TreeSheetsCTS.writeCTS(richClip.sheet)
                do {
                    try pasteboard.writeRich(
                        text: richClip.text,
                        html: nil,
                        ctsData: ctsTile
                    )
                } catch {
                    // R027 / R028: fall back to plain text; if also rejected, throw before mutating clipboard or cutting.
                    try pasteboard.writePlainText(richClip.text)
                }
                internalClipboard = (changeCount: pasteboard.changeCount, payload: richClip, matchesClipboard: true)
            } else {
                try pasteboard.writePlainText(rangeCopy.text)
                if let existing = internalClipboard {
                    internalClipboard = (changeCount: existing.changeCount, payload: existing.payload, matchesClipboard: false)
                }
            }
            if isCut {
                doc.eraseText(before: true, word: false)
            }
            return
        }

        let preCopyVersion = doc.saveVersion
        let preCopySelection = doc.doc.selection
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

        // Compute clipboard payload BEFORE mutating pasteboard or erasing cells (`R028`!).
        let clip = try doc.copySelection(
            mode: mode,
            viewOptions: settings.viewOptions,
            variables: variables(for: doc),
            flatHidden: flatClosure
        )

        if mode == .continuousText {
            try pasteboard.writePlainText(clip.text)
            internalClipboard = nil
        } else {
            let ctsTile = try? TreeSheetsCTS.writeCTS(clip.sheet)
            do {
                try pasteboard.writeRich(
                    text: clip.text,
                    html: clip.htmlFragment.isEmpty ? nil : clip.htmlFragment,
                    ctsData: ctsTile
                )
            } catch {
                // R027: When rich clipboard writes are unavailable, fall back to writing plain text!
                // R028: If plain-text write is ALSO rejected, this throws BEFORE overwriting `internalClipboard` or cutting cells!
                try pasteboard.writePlainText(clip.text)
            }
            internalClipboard = (changeCount: pasteboard.changeCount, payload: clip, matchesClipboard: true)
        }

        if isCut && doc.saveVersion == preCopyVersion && doc.doc.selection == preCopySelection {
            doc.eraseCells()
        }
    }

    func pasteFromSystemPasteboard(doc: SheetDocument, commandID: String) throws {
        if commandID == "PASTESTYLE" {
            if let internalClip = internalClipboard, internalClip.changeCount == pasteboard.changeCount {
                try doc.pasteStyle(from: internalClip.payload.sheet)
                return
            }
            if let tileData = pasteboard.readCTSData(),
               let tileSheet = try? TreeSheetsCTS.readCTS(tileData) {
                try doc.pasteStyle(from: tileSheet)
                return
            }
            // R028: Retain and use the last successful internal structured copy source for `PASTESTYLE`!
            if let internalClip = internalClipboard {
                try doc.pasteStyle(from: internalClip.payload.sheet)
                return
            }
            throw TreeSheetsError.invalidDimensions("No style to paste.")
        }

        let forceTable = (commandID == "PASTETSV")
        let forcePlain = (commandID == "PASTETEXT")
        let plainStr = pasteboard.readString()

        // Match `upstream/src/document.h:4233-4292` & `cell.h:594-612` & `text.h:1330-1356`:
        // - `PASTETEXT` while inline-editing strips rich runs/links (`astext = true`) and inserts filtered plain text.
        // - `PASTE` while inline-editing overlays rich runs/links when clipboard matches a rich substring or single cell,
        //   otherwise inserts plain text filtered 1-for-1 via `Text::FilterControls`.
        if (commandID == "PASTE" || commandID == "PASTETEXT"), doc.editing != nil {
            if !forcePlain {
                var richSheet: Sheet? = nil
                if let internalClip = internalClipboard,
                   internalClip.matchesClipboard,
                   internalClip.changeCount == pasteboard.changeCount {
                    richSheet = internalClip.payload.sheet
                } else if let tileData = pasteboard.readCTSData(),
                          let tileSheet = try? TreeSheetsCTS.readCTS(tileData) {
                    richSheet = tileSheet
                } else if let internalClip = internalClipboard,
                          internalClip.matchesClipboard,
                          let plainStr,
                          plainStr == internalClip.payload.text,
                          pasteboard.readImageData() == nil {
                    richSheet = internalClip.payload.sheet
                }
                if let richSheet,
                   let grid = richSheet.root.grid,
                   grid.cells.count == 1,
                   let single = grid.cells.first,
                   single.grid == nil,
                   !single.text.isEmpty,
                   doc.pasteRichTextInEditor(from: single, sourceImages: richSheet.images) {
                    return
                }
            }
            if let raw = plainStr, !raw.isEmpty {
                doc.typeText(raw)
            }
            return
        }

        if !forceTable && !forcePlain {
            if let internalClip = internalClipboard,
               internalClip.matchesClipboard,
               internalClip.changeCount == pasteboard.changeCount {
                try doc.pasteSheet(internalClip.payload.sheet)
                return
            }
            if let tileData = pasteboard.readCTSData(),
               let tileSheet = try? TreeSheetsCTS.readCTS(tileData) {
                try doc.pasteSheet(tileSheet)
                return
            }
            if let internalClip = internalClipboard,
               internalClip.matchesClipboard,
               let plainStr,
               plainStr == internalClip.payload.text,
               pasteboard.readImageData() == nil {
                try doc.pasteSheet(internalClip.payload.sheet)
                return
            }
            // `upstream/src/document.h:3358-3360`: File URLs on clipboard route through single-file `PasteOrDrop`
            // (including Finder file copy which also places the bare filename in `.string`).
            let fileURLs = pasteboard.readFileURLs()
            let plainIsEmptyOrBareFileName = (plainStr ?? "").isEmpty
                || (fileURLs.count == 1 && plainStr == fileURLs[0].lastPathComponent)
            if !fileURLs.isEmpty && plainIsEmptyOrBareFileName {
                handleDroppedFiles(fileURLs, on: doc)
                return
            }
            // R068 & `upstream/src/document.h:4310-4333` & `macos.mm:4-41`:
            // Import PNG/JPEG/TIFF clipboard bitmap with Retina scaleFactor, honoring `DEFAULTJPEG`.
            if (plainStr ?? "").isEmpty, let clipboardImage = pasteboard.readImageWithScale() {
                let pic = try makePicture(
                    fromImageData: clipboardImage.data,
                    scale: clipboardImage.scale,
                    applyDefaultImageFormat: true
                )
                doc.putPicture(pic)
                lastPicture = doc.lastInsertedPicture ?? pic
                return
            }
        }

        if let str = plainStr, !str.isEmpty {
            try doc.paste(text: str, forceTable: forceTable)
        }
    }

    func makePicture(
        fromImageData imageBytes: Data,
        scale rawScale: Double = 1.0,
        applyDefaultImageFormat: Bool = false
    ) throws -> TreeSheetsCore.Picture {
        let scale = TreeSheetsPictures.imageScale(rawScale)
        let bytes = [UInt8](imageBytes)
        let isPNG = bytes.count >= 8 && bytes.prefix(8).elementsEqual([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
        let isJPEG = bytes.count >= 3 && bytes[0] == 0xff && bytes[1] == 0xd8 && bytes[2] == 0xff
        let preferJPEG = applyDefaultImageFormat && settings.defaultJPEG

        if isPNG && !preferJPEG {
            let pic = TreeSheetsCore.Picture(format: .png, scale: scale, bytes: imageBytes)
            let (w, h) = TreeSheetsPictures.pixels(pic)
            if w > 0 && h > 0 { return pic }
        }
        if isJPEG {
            let orientation = TreeSheetsPictures.jpegExifOrientation(imageBytes)
            let needsOrientationTransform = orientation.map { (2...8).contains($0) } ?? false
            if !needsOrientationTransform {
                // `upstream/src/document.h:4779-4787`: preserve original JPEG bytes verbatim
                // without generational decode/re-encode quality loss when EXIF orientation is normal/absent.
                let pic = TreeSheetsCore.Picture(format: .jpeg, scale: scale, bytes: imageBytes)
                let (w, h) = TreeSheetsPictures.pixels(pic)
                if w > 0 && h > 0 {
                    return pic
                }
            }
            // `R072`: rotated/mirrored EXIF JPEGs (`2...8`) decode upright and re-encode cleanly.
            let rgba = try TreeSheetsImageResampler.decodeRGBA(imageBytes)
            let encoded = try TreeSheetsImageResampler.encode(rgba, format: .jpeg)
            return TreeSheetsCore.Picture(format: .jpeg, scale: scale, bytes: encoded)
        }

        let rgba = try TreeSheetsImageResampler.decodeRGBA(imageBytes)
        let targetFmt: PictureFormat = preferJPEG ? .jpeg : .png
        let encoded = try TreeSheetsImageResampler.encode(rgba, format: targetFmt)
        return TreeSheetsCore.Picture(format: targetFmt, scale: scale, bytes: encoded)
    }

    /// Persists all 9 `Options > Colors…` values (`upstream/src/wxtools.h:500-505`, `tsframe.h:1625-1630`)
    /// to `preferences.json` and immediately refreshes the canvas.
    func applyColorPreferences(_ draft: ColorPreferencesDraft) {
        settings.viewOptions.cursorColor = draft.cursorColor & 0xffffff
        settings.viewOptions.hoverShadowColor = draft.hoverShadowColor & 0xffffff
        settings.viewOptions.searchColor = draft.searchColor & 0xffffff
        settings.viewOptions.linkColor = draft.linkColor & 0xffffff
        settings.viewOptions.operationColor = draft.operationColor & 0xffffff
        settings.viewOptions.varAssignColor = draft.varAssignColor & 0xffffff
        settings.viewOptions.varReadColor = draft.varReadColor & 0xffffff
        settings.viewOptions.viewColor = draft.viewColor & 0xffffff
        settings.customColor = draft.customColor & 0xffffff
        savePreferences()
        bumpRevision()
    }

    /// Restores all 9 `Options > Colors…` preferences to original C++ defaults (`upstream/src/system.h:104-114`).
    func resetColorPreferencesToDefaults() {
        applyColorPreferences(.defaults)
    }

    /// Synchronizes `TreeSheetsGlyphAtlas` font configuration and updates every open `MetalCanvasView`
    /// (`upstream/src/tsframe.h:2406-2419` `TabsReset()`, `document.h:1850-1864` `ResetFont()`).
    func refreshCanvasesForFontChange() {
        let defaultScale = Double(mainWindow?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        if let renderer = sharedMetalRenderer {
            _ = try? renderer.glyphAtlas.syncFontConfiguration(
                font: settings.viewOptions.font,
                fixedFont: settings.viewOptions.fixedFont,
                baseSize: settings.viewOptions.baseSize,
                backingScale: defaultScale
            )
        }
        for canvas in WorkbenchFocusHelper.allMetalCanvases(in: mainWindow) {
            let canvasScale = Double(canvas.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
            if let renderer = canvas.renderer, renderer !== sharedMetalRenderer {
                _ = try? renderer.glyphAtlas.syncFontConfiguration(
                    font: settings.viewOptions.font,
                    fixedFont: settings.viewOptions.fixedFont,
                    baseSize: settings.viewOptions.baseSize,
                    backingScale: canvasScale
                )
            }
            var nextCfg = canvas.configuration
            nextCfg.viewOptions.font = settings.viewOptions.font
            nextCfg.viewOptions.fixedFont = settings.viewOptions.fixedFont
            nextCfg.viewOptions.baseSize = settings.viewOptions.baseSize
            canvas.applyHostUpdate(document: canvas.document, configuration: nextCfg, delegate: canvas.delegate)
        }
        fontAtlasSyncCount += 1
    }

    /// Mirrors `case wxID_SELECT_FONT` & `case A_SET_FIXED_FONT` (`upstream/src/document.h:2707-2735`):
    /// clamps base text size strictly to `10...20` (`g_min_deftextsize...g_max_deftextsize`), updates BOTH
    /// `defaultBaseSize` (`g_deftextsize_default`) and `viewOptions.baseSize` (`g_deftextsize`), persists font
    /// family & size without dirtying any open documents, and refreshes every open canvas & `GlyphAtlas`.
    @discardableResult
    func applyFontSettings(isFixedFont: Bool, fontFamily: String?, pointSize: Int) -> Bool {
        let trimmed = fontFamily?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let clamped = Double(max(TreeSheetsConstants.minDefaultTextSize, min(TreeSheetsConstants.maxDefaultTextSize, pointSize)))

        let nextFont = (!isFixedFont && !trimmed.isEmpty) ? trimmed : settings.viewOptions.font
        let nextFixedFont = (isFixedFont && !trimmed.isEmpty) ? trimmed : settings.viewOptions.fixedFont
        let didChange = nextFont != settings.viewOptions.font
            || nextFixedFont != settings.viewOptions.fixedFont
            || abs(clamped - settings.viewOptions.baseSize) > 1e-9
            || abs(clamped - settings.defaultBaseSize) > 1e-9

        if case .fontPrompt = activeDialog {
            activeDialog = nil
        }

        guard didChange else {
            return false
        }

        settings.viewOptions.font = nextFont
        settings.viewOptions.fixedFont = nextFixedFont
        settings.defaultBaseSize = clamped
        settings.viewOptions.baseSize = clamped
        savePreferences()
        refreshCanvasesForFontChange()
        bumpRevision()
        return true
    }

    /// Cancels an active `.fontPrompt` sheet with strict C++ cancel hygiene (`upstream/src/document.h:2715-2734`):
    /// leaves font family, base size, preferences, documents' dirty state, `GlyphAtlas`, and canvas revision untouched.
    func cancelFontDialog() {
        if case .fontPrompt = activeDialog {
            activeDialog = nil
        }
    }

    /// Mirrors `case A_DEFBGCOL` in `upstream/src/document.h:2792-2805`:
    /// propagates the new document background top-down to every cell whose background matched the
    /// previous document background and whose parent now has the new background, while preserving
    /// cells with custom background colors (and their subtrees).
    func applyDocumentBackgroundColor(_ color: UInt32, to doc: SheetDocument) {
        let masked = color & 0xffffff
        let oldBg = doc.doc.root.background
        doc.change {
            func propagate(_ cell: inout Cell, isRoot: Bool, parentHasNewColor: Bool) {
                if cell.background == oldBg && (isRoot || parentHasNewColor) {
                    cell.background = masked
                }
                let thisHasNewColor = (cell.background == masked)
                if cell.grid != nil {
                    for idx in cell.grid!.cells.indices {
                        propagate(&cell.grid!.cells[idx], isRoot: false, parentHasNewColor: thisHasNewColor)
                    }
                }
            }
            propagate(&doc.doc.root, isRoot: true, parentHasNewColor: true)
        }
        syncLinkedViews(from: doc)
        bumpRevision()
    }

    // MARK: - Picture, Symbol Icon, Color & Layout Queries

    func insertSymbolIcon(named iconName: String, recursive: Bool = false) {
        guard let doc = activeDocument,
              let iconData = AppResources.nuvolaIconData(named: iconName),
              let pic = try? makePicture(fromImageData: iconData) else {
            return
        }
        let targets = doc.multiSelectedCellPaths(recursive: recursive)
        guard !targets.isEmpty else { return }
        var storedPic: TreeSheetsCore.Picture? = nil
        doc.change {
            let idx = TreeSheetsPictures.pictureIndex(in: &doc.doc, picture: pic)
            storedPic = doc.doc.images[idx]
            for entry in targets {
                doc.doc.root.modifyCell(at: entry.path) { $0.image = idx }
            }
        }
        if let storedPic {
            doc.recordLastPicture(storedPic)
            lastPicture = storedPic
        }
        settings.lastIconName = iconName
        savePreferences()
        syncLinkedViews(from: doc)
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
        syncLinkedViews(from: doc)
        bumpRevision()
    }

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

    private func resolveFileDropCTSChoice(for url: URL) -> FileDropCTSChoice {
        if !queuedFileDropCTSChoices.isEmpty {
            return queuedFileDropCTSChoices.removeFirst()
        }
        if launchConfig.headless {
            return .openFile
        }
        let alert = NSAlert()
        alert.messageText = url.path
        alert.informativeText = localization.tr(
            "It seems that you are about to paste or drop a TreeSheets file. What would you like to do?"
        )
        alert.addButton(withTitle: localization.tr("Open TreeSheets file"))
        alert.addButton(withTitle: localization.tr("Paste file path"))
        alert.addButton(withTitle: localization.tr("Cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .openFile
        case .alertSecondButtonReturn:
            return .pastePath
        default:
            return .cancel
        }
    }

    /// Mirrors `Document::PasteOrDrop(const wxFileDataObject &)` (`upstream/src/document.h:4241-4272`):
    /// - Rejects multi-file paste/drop with `"Can paste or drop only exactly one file."`
    /// - Detects `"TSFF"` binary magic regardless of extension and runs the 3-choice prompt
    ///   (Open TreeSheets file / Paste file path / Cancel).
    /// - For non-TSFF single files, attempts image decode into the target cell (`ThinExpand`),
    ///   falling back to pasting the file path string in one atomic undo step.
    func handleDroppedFiles(_ urls: [URL], on doc: SheetDocument) {
        activateDocument(doc)
        guard urls.count == 1 else {
            statusMessage = localization.tr("Can paste or drop only exactly one file.")
            return
        }
        let url = urls[0]
        var droppedIsDir: ObjCBool = false
        let droppedLower = url.lastPathComponent.lowercased()
        let isRegularDroppedFile = FileManager.default.fileExists(atPath: url.path, isDirectory: &droppedIsDir)
            && !droppedIsDir.boolValue
        let isDroppedPluginBundle = isRegularDroppedFile && (
            droppedLower.hasSuffix(".tsplugin.json")
            || droppedLower.hasSuffix(".tsplugin.zip")
            || (droppedLower.hasSuffix(".zip") && PluginBundleImporter.archiveContainsPluginManifest(at: url))
        )
        if isDroppedPluginBundle {
            do {
                _ = try installPluginBundle(from: url, emitStatus: true)
            } catch {
                statusMessage = localization.tr("Plugin install failed: %s")
                    .replacingOccurrences(of: "%s", with: error.localizedDescription)
                bumpRevision()
            }
            return
        }
        if Self.hasTSFFMagic(at: url) {
            switch resolveFileDropCTSChoice(for: url) {
            case .openFile:
                do {
                    _ = try openDocument(at: url)
                } catch {
                    statusMessage = error.localizedDescription
                }
                return
            case .cancel:
                return
            case .pastePath:
                if doc.pasteSingleFilePath(url.path) {
                    syncLinkedViews(from: doc)
                    bumpRevision()
                }
                return
            }
        }

        if let bytes = try? Data(contentsOf: url),
           let pic = try? makePicture(fromImageData: bytes) {
            doc.putPicture(pic)
            lastPicture = doc.lastInsertedPicture ?? pic
            syncLinkedViews(from: doc)
            bumpRevision()
            return
        }

        if doc.pasteSingleFilePath(url.path) {
            syncLinkedViews(from: doc)
            bumpRevision()
        }
    }

    // MARK: - Command Checked State (`isCommandChecked`)

    func isCommandChecked(_ id: String) -> Bool {
        let p = settings
        switch id {
        case "SHOWTBAR": return p.showToolbar
        case "SHOWSBAR": return p.showStatusBar
        case "SHOWDEPTHHUD": return p.showSpatialDepthHUD
        case "SHOWMINIMAP": return p.showSpatialMinimap
        case "BOTTOMTABS": return p.bottomTabs
        case "CENTERED": return p.viewOptions.centered
        case "THINSELC": return p.viewOptions.thin
        case "SHRINKTEXT": return p.viewOptions.shrink
        case "FASTRENDER": return p.viewOptions.fast
        case "INNERBORDERCOLOR": return p.viewOptions.innerBorder
        case "INVERTRENDER": return p.inverted
        case "FULLSCREEN": return isFullScreen
        case "SCALED": return p.viewOptions.scaled
        case "CASESENSITIVESEARCH": return p.viewOptions.caseSensitive
        case "RESTRICTVIEW": return p.restrictSearchToView
        case "MAKEBAKS": return p.backupOnSave
        case "AUTOSAVE": return p.autoSaveRecovery
        case "FSWATCH": return p.autoReloadFiles
        case "SAVEDISMISS": return p.saveOnDeactivate
        case "MINCLOSE", "MINIMIZEONCLOSE": return p.minimizeOnClose
        case "STARTMINIMIZED": return p.startMinimized
        case "GLOBALKEY": return p.globalHotKey
        case "TOTRAY": return p.minimizeToTray
        case "SINGLETRAY": return p.singleClickTray
        case "HOVERZOOM": return p.hoverZoom
        case "HOVERSHADOW": return p.viewOptions.hoverShadow
        case "ZOOMSCR": return p.zoomWheel
        case "FLATCOPY": return p.flatCopy
        case "FILTERSHOWROWS": return p.filterShowRows
        case "FILTERSHOWSUBGRIDS": return p.filterShowSubgrids
        case "FILTERUNION": return p.filterUnion
        case "DEFAULTIMAGE_PNG": return !p.defaultJPEG
        case "DEFAULTIMAGE_JPEG", "DEFAULTJPEG": return p.defaultJPEG
        case "KEYMAP_CLASSIC": return p.keymapPreset == .classic
        case "KEYMAP_MACBOOK": return p.keymapPreset == .macbookModern
        case "AGENTSERVER": return agentServerRunning
        case "FORMAT": return inspectorOpen
        case "FIND", "SEARCH": return findMode == .find
        case "REPLACE": return findMode == .replace
        case "ROUND0": return Int(p.viewOptions.roundness) == 0
        case "ROUND1": return Int(p.viewOptions.roundness) == 1
        case "ROUND2": return Int(p.viewOptions.roundness) == 2
        case "ROUND3": return Int(p.viewOptions.roundness) == 3
        case "ROUND4": return Int(p.viewOptions.roundness) == 4
        case "ROUND5": return Int(p.viewOptions.roundness) == 5
        case "ROUND6": return Int(p.viewOptions.roundness) == 6
        default: break
        }

        if id.hasPrefix("ROUND"), let n = Int(id.dropFirst(5)) {
            return Int(p.viewOptions.roundness) == n
        }
        if id.hasPrefix("transition:") {
            let pluginID = String(id.dropFirst("transition:".count))
            return p.hierarchyTransitionPluginID == pluginID
        }
        if id.hasPrefix("theme:") {
            let themeID = String(id.dropFirst("theme:".count))
            return activeMatchingThemePluginID == themeID
        }
        if id.hasPrefix("lang:") {
            let code = String(id.dropFirst(5))
            if code.isEmpty || p.languagePreference.isEmpty {
                return p.languagePreference == code
            }
            if p.languagePreference == code {
                return true
            }
            return AppLocalization.resolveCatalogCode(preference: p.languagePreference)
                == AppLocalization.resolveCatalogCode(preference: code)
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
        return doc.isCommandChecked(id)
    }

    // MARK: - Full Command Dispatcher (`runCommand(_:recursive:)`)

    func runCommand(_ rawID: String, recursive: Bool = false) {
        guard !isTerminating else { return }
        let normalized = normalizeCommandAlias(rawID)
        do {
            try dispatchCommand(rawID, recursive: recursive)
        } catch {
            statusMessage = localization.tr(error.localizedDescription)
        }
        if let active = activeDocument {
            syncLinkedViews(from: active)
        }
        bumpRevision()

        // Match `workbench.ts:1275,1485`: return keyboard focus to the active canvas after toolbar/menu actions
        // unless the command opened a modal dialog, print preview, Find/Replace input, or Formula Bar.
        let keepsExternalFieldFocus: Set<String> = [
            "FIND", "REPLACE", "FORMULABAR",
            "OPENCELLCOLOR", "CELLCOLOR", "OPENTEXTCOLOR", "TEXTCOLOR",
            "OPENBORDCOLOR", "BORDCOLOR", "OPENIMGDROPDOWN", "DDIMAGE",
            "REPLACEONCE", "REPLACEONCEJ", "REPLACEALL"
        ]
        if !launchConfig.headless,
           activeDialog == nil,
           !showPrintPreview,
           !keepsExternalFieldFocus.contains(normalized) {
            if normalized == "SEARCHNEXT" || normalized == "SEARCHPREV" {
                let inTextField = (mainWindow?.firstResponder is NSTextView) && !(mainWindow?.firstResponder is MetalCanvasView)
                if !inTextField {
                    focusActiveCanvas()
                }
            } else {
                focusActiveCanvas()
            }
        }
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
        case "RESIZEVIEW": return "IMGRESIZE"
        case "IMGDIM": return "IMAGESCW"
        case "FILTERSEARCH": return "FILTERS"
        case "FILTERTAG", "TAGFILTER": return "FILTERBYTAGS"
        case "FILTERDATE", "FILTEREDITRANGE": return "FILTERRANGE"
        case "FILTEREDITED": return "FILTER10"
        case "FILTERCLEAR": return "FILTEROFF"
        case "MINIMIZEONCLOSE": return "MINCLOSE"
        case "PREVIEW": return "PRINTPREVIEW"
        case "SEARCH": return "FIND"
        case "TUTORIAL": return "HELP"
        case "OPREF", "OPERATIONREFERENCE": return "HELP_OP_REF"
        case "PREFERENCES", "SETFONT", "A_SETFONT": return "SELECT_FONT"
        case "SETFIXEDFONT", "A_SET_FIXED_FONT", "A_SETFIXEDFONT": return "SET_FIXED_FONT"
        case "NEWGRID": return "ENTERGRIDN"
        case "PLUGINMANAGER", "PLUGINS": return "MANAGEPLUGINS"
        default: return id
        }
    }

    /// Evicts stale Metal GPU image textures no longer referenced by any open document or `lastPicture`
    /// (`upstream/src/document.h:2604`, `system.h:925-938`).
    @discardableResult
    func pruneSharedMetalImageCache() -> Int {
        guard let renderer = sharedMetalRenderer else { return 0 }
        var activeKeys = Set<String>()
        for openDoc in documents {
            for pic in openDoc.doc.images {
                activeKeys.insert(TreeSheetsPictures.pictureName(pic))
            }
        }
        if let lastPic = lastPicture {
            activeKeys.insert(TreeSheetsPictures.pictureName(lastPic))
        }
        return renderer.pruneImageCache(retainingKeys: activeKeys)
    }

    /// Initial folder for Lobster script file pickers (`upstream/src/tsframe.h:2520-2529` `ScriptDir`).
    func scriptPickerInitialDirectoryURL() -> URL? {
        let fm = FileManager.default
        if let lastScript = settings.userScripts.last {
            let parent = URL(fileURLWithPath: lastScript).deletingLastPathComponent()
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue {
                return parent
            }
        }
        return AppResources.scriptsRootURL()
    }

    /// Adds scripts to `settings.userScripts` with canonical path deduplication (`upstream/src/tsframe.h:1742, 2475-2477`).
    @discardableResult
    func addUserScripts(at urls: [URL]) -> Int {
        var existingCanonical = Set(settings.userScripts.map { Self.canonicalFileURL(URL(fileURLWithPath: $0)).path })
        var added = 0
        for url in urls {
            let canonical = Self.canonicalFileURL(url).path
            guard !canonical.isEmpty else { continue }
            if existingCanonical.insert(canonical).inserted {
                settings.userScripts.append(canonical)
                added += 1
            }
        }
        if added > 0 {
            savePreferences()
            rebuildMenus?()
        }
        return added
    }

    /// Removes a script from `settings.userScripts` matching exact or canonical path (`upstream/src/tsframe.h:1748-1755, 2480-2485`).
    @discardableResult
    func removeUserScript(at path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let targetCanonical = Self.canonicalFileURL(URL(fileURLWithPath: trimmed)).path
        let before = settings.userScripts.count
        settings.userScripts.removeAll { existing in
            existing == trimmed || Self.canonicalFileURL(URL(fileURLWithPath: existing)).path == targetCanonical
        }
        if settings.userScripts.count != before {
            savePreferences()
            rebuildMenus?()
            return true
        }
        return false
    }

    // MARK: - Full `A_RUNSCRIPTCODE` ("Run Lobster code") Editor Dialog (`upstream/src/tsframe.h:1642-1735`)

    var lobsterScriptEditorTitle: String {
        let base = localization.tr("Run Lobster code")
        let file = lobsterScriptEditorDraft.scriptFile.trimmingCharacters(in: .whitespacesAndNewlines)
        return file.isEmpty ? base : "\(base) - \(file)"
    }

    func availableMenuScriptsForEditor() -> [MenuScriptItem] {
        var items: [MenuScriptItem] = []
        var seenCanonical = Set<String>()
        let bundledNames = bundledScriptsOverride ?? AppResources.allBundledScriptNames()
        for name in bundledNames {
            if let url = AppResources.bundledScriptURL(named: name) {
                let canonical = Self.canonicalFileURL(url).path
                if seenCanonical.insert(canonical).inserted {
                    items.append(MenuScriptItem(
                        label: (name as NSString).deletingPathExtension,
                        path: canonical,
                        isBundled: true
                    ))
                }
            }
        }
        for rawPath in settings.userScripts {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let canonical = Self.canonicalFileURL(URL(fileURLWithPath: trimmed)).path
            if seenCanonical.insert(canonical).inserted {
                items.append(MenuScriptItem(
                    label: (canonical as NSString).lastPathComponent,
                    path: canonical,
                    isBundled: false
                ))
            }
        }
        return items
    }

    func isScriptInUserMenu(_ scriptPath: String) -> Bool {
        let trimmed = scriptPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let targetCanonical = Self.canonicalFileURL(URL(fileURLWithPath: trimmed)).path
        return settings.userScripts.contains { existing in
            existing == trimmed || Self.canonicalFileURL(URL(fileURLWithPath: existing)).path == targetCanonical
        }
    }

    var canOpenLobsterScriptFromMenu: Bool {
        !availableMenuScriptsForEditor().isEmpty
    }

    /// `upstream/src/tsframe.h:1652`: disabled when `scriptFile` is already in `settings.userScripts`.
    var canSaveAndAddLobsterScriptToMenu: Bool {
        !isScriptInUserMenu(lobsterScriptEditorDraft.scriptFile)
    }

    func openLobsterScriptEditor() {
        lobsterScriptEditorDraft = LobsterScriptEditorDraft(
            code: settings.lastLobsterScript,
            scriptFile: settings.lastLobsterScriptFile,
            errorMessage: ""
        )
        activeDialog = .lobsterScriptRunner(
            initialCode: settings.lastLobsterScript,
            initialFile: settings.lastLobsterScriptFile
        )
        bumpRevision()
    }

    /// `upstream/src/tsframe.h:1659-1668`: reads `.lobster` file into editor, updates `scriptFile`,
    /// and sets localized `"Cannot open file."` on failure.
    @discardableResult
    func openLobsterScriptIntoEditor(at url: URL) -> Bool {
        let stdURL = url.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: stdURL.path, isDirectory: &isDir),
              !isDir.boolValue,
              let code = try? String(contentsOf: stdURL, encoding: .utf8) else {
            let msg = localization.tr("Cannot open file.")
            lobsterScriptEditorDraft.errorMessage = msg
            statusMessage = msg
            bumpRevision()
            return false
        }
        let canonicalPath = Self.canonicalFileURL(stdURL).path
        lobsterScriptEditorDraft.code = code
        lobsterScriptEditorDraft.scriptFile = canonicalPath
        lobsterScriptEditorDraft.errorMessage = ""
        settings.lastLobsterScript = code
        settings.lastLobsterScriptFile = canonicalPath
        if case .lobsterScriptRunner = activeDialog {
            activeDialog = .lobsterScriptRunner(initialCode: code, initialFile: canonicalPath)
        }
        savePreferences()
        bumpRevision()
        return true
    }

    @discardableResult
    func openLobsterScriptFromMenu(_ target: String) -> Bool {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            let msg = localization.tr("Cannot open file.")
            lobsterScriptEditorDraft.errorMessage = msg
            statusMessage = msg
            bumpRevision()
            return false
        }
        if let bundledURL = AppResources.bundledScriptURL(named: trimmed.lowercased().hasSuffix(".lobster") ? trimmed : "\(trimmed).lobster")
            ?? AppResources.bundledScriptURL(named: trimmed) {
            return openLobsterScriptIntoEditor(at: bundledURL)
        }
        return openLobsterScriptIntoEditor(at: URL(fileURLWithPath: trimmed))
    }

    /// `upstream/src/tsframe.h:1670-1692`: saves editor code to existing `scriptFile` or prompts/uses `explicitURL`,
    /// appending `.lobster` if the chosen filename has no extension, writing atomically, and optionally adding to Script menu.
    @discardableResult
    func saveLobsterScriptFromEditor(
        code: String,
        to explicitURL: URL? = nil,
        addToMenu: Bool = false
    ) -> Bool {
        var targetURL: URL? = explicitURL
        let needsExtNormalization: Bool
        if targetURL != nil {
            needsExtNormalization = true
        } else if !lobsterScriptEditorDraft.scriptFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            targetURL = URL(fileURLWithPath: lobsterScriptEditorDraft.scriptFile)
            needsExtNormalization = false
        } else {
            guard !launchConfig.headless else {
                return false
            }
            let panel = NSSavePanel()
            panel.title = localization.tr("Choose Lobster file to write")
            panel.allowedContentTypes = [UTType(filenameExtension: "lobster") ?? .plainText]
            if !settings.userScripts.isEmpty, let initialDir = scriptPickerInitialDirectoryURL() {
                panel.directoryURL = initialDir
            }
            panel.nameFieldStringValue = "script.lobster"
            guard panel.runModal() == .OK, let chosen = panel.url else {
                return false
            }
            targetURL = chosen
            needsExtNormalization = true
        }

        guard var destination = targetURL?.standardizedFileURL else { return false }
        if needsExtNormalization && destination.pathExtension.isEmpty {
            destination = destination.appendingPathExtension("lobster")
        }

        do {
            try Self.writeDataAtomically(Data(code.utf8), to: destination)
        } catch {
            let msg = localization.tr("Error writing to file!")
            lobsterScriptEditorDraft.errorMessage = msg
            statusMessage = msg
            bumpRevision()
            return false
        }

        let canonicalPath = Self.canonicalFileURL(destination).path
        lobsterScriptEditorDraft.code = code
        lobsterScriptEditorDraft.scriptFile = canonicalPath
        lobsterScriptEditorDraft.errorMessage = ""
        settings.lastLobsterScript = code
        settings.lastLobsterScriptFile = canonicalPath
        if addToMenu {
            _ = addUserScripts(at: [destination])
        }
        if case .lobsterScriptRunner = activeDialog {
            activeDialog = .lobsterScriptRunner(initialCode: code, initialFile: canonicalPath)
        }
        savePreferences()
        bumpRevision()
        return true
    }

    /// `upstream/src/tsframe.h:1728`: Cancel/Close still persists drafted `scriptCode` to `settings.lastLobsterScript`.
    func cancelLobsterScriptEditor(code: String) {
        lobsterScriptEditorDraft.code = code
        lobsterScriptEditorDraft.errorMessage = ""
        settings.lastLobsterScript = code
        savePreferences()
        activeDialog = nil
        bumpRevision()
    }

    /// `upstream/src/tsframe.h:1728-1732`: persists drafted `code`, closes dialog, and executes with
    /// `file: scriptFile.isEmpty ? "code" : scriptFile`.
    @discardableResult
    func runLobsterScriptFromEditor(code: String) async throws -> String {
        lobsterScriptEditorDraft.code = code
        lobsterScriptEditorDraft.errorMessage = ""
        settings.lastLobsterScript = code
        savePreferences()

        let fileArg = lobsterScriptEditorDraft.scriptFile.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveFile = fileArg.isEmpty ? "code" : fileArg
        activeDialog = nil
        bumpRevision()

        guard !code.isEmpty else {
            return ""
        }
        do {
            let res = try await lobsterEngine.runScript(file: effectiveFile, code: code)
            if !res.isEmpty {
                statusMessage = res
            }
            bumpRevision()
            return res
        } catch {
            statusMessage = error.localizedDescription
            bumpRevision()
            throw error
        }
    }

    /// Cycles active tab across all split panes and tabs in visual display order (`upstream/src/tsframe.h:2244-2249`).
    func cycleTabs(delta: Int) {
        guard documents.count > 1, let active = activeDocument else { return }
        var orderedIDs: [String] = []
        var seen = Set<String>()
        let liveIDs = Set(documents.map(\.id))
        if let layout = tabLayout {
            for group in layout.groups {
                for tid in group.tabs where liveIDs.contains(tid) && seen.insert(tid).inserted {
                    orderedIDs.append(tid)
                }
            }
        }
        for openDoc in documents where seen.insert(openDoc.id).inserted {
            orderedIDs.append(openDoc.id)
        }
        guard orderedIDs.count > 1, let curIdx = orderedIDs.firstIndex(of: active.id) else { return }
        let step = delta >= 0 ? 1 : (orderedIDs.count - 1)
        let nextID = orderedIDs[(curIdx + step) % orderedIDs.count]
        if let nextDoc = documents.first(where: { $0.id == nextID }) {
            activateDocument(nextDoc)
        }
    }

    func openGridSizePrompt(isSubgrid: Bool, initialRows: Int = 10, initialColumns: Int = 10) {
        gridSizePromptDraft.reset(rows: initialRows, columns: initialColumns)
        activeDialog = .gridSizePrompt(isSubgrid: isSubgrid)
    }

    func submitGridSizePrompt(isSubgrid: Bool) throws {
        guard let dims = gridSizePromptDraft.parsedDimensions else {
            throw TreeSheetsError.invalidDimensions("Enter rows and columns between 1 and 256.")
        }
        if isSubgrid {
            try activeDocument?.enterGrid(
                cols: dims.cols,
                rows: dims.rows,
                width: settings.defaultColumnWidth
            )
            activeDocument?.zoomTiny(options: settings.viewOptions)
        } else {
            createNewDocument(cols: dims.cols, rows: dims.rows)
        }
        activeDialog = nil
        bumpRevision()
    }

    /// Cancels the grid-size modal sheet (`upstream/src/document.h:2612, 3325`):
    /// emits localized `"No subgrid created."` for `ENTERGRIDN` and `"New file cancelled."` for `NEW`.
    func cancelGridSizePrompt(isSubgrid: Bool) {
        activeDialog = nil
        if isSubgrid {
            statusMessage = localization.tr("No subgrid created.")
        } else {
            statusMessage = localization.tr("New file cancelled.")
        }
        bumpRevision()
    }

    func applyTagToSelection(_ tagText: String, in doc: SheetDocument) throws {
        try doc.applyTag(tagText)
        statusMessage = ""
    }

    private func resolveTemplateURL(_ pathOrName: String) -> URL? {
        let direct = URL(fileURLWithPath: pathOrName).standardizedFileURL
        if FileManager.default.isReadableFile(atPath: direct.path) {
            return direct
        }
        let stem = ((pathOrName as NSString).lastPathComponent as NSString).deletingPathExtension
        if let matched = settings.templates.first(where: {
            $0 == pathOrName
                || ($0 as NSString).lastPathComponent == pathOrName
                || (($0 as NSString).lastPathComponent as NSString).deletingPathExtension == stem
        }) {
            return URL(fileURLWithPath: matched).standardizedFileURL
        }
        let inTemplatesDir = templatesDirectoryURL.appendingPathComponent(
            pathOrName.lowercased().hasSuffix(".cts") ? pathOrName : "\(pathOrName).cts"
        ).standardizedFileURL
        if FileManager.default.isReadableFile(atPath: inTemplatesDir.path) {
            return inTemplatesDir
        }
        return nil
    }

    private func runBundledOrUserScript(namedOrAt target: String) throws {
        if let bundledURL = AppResources.bundledScriptURL(named: target.lowercased().hasSuffix(".lobster") ? target : "\(target).lobster")
            ?? AppResources.bundledScriptURL(named: target) {
            let code = try String(contentsOf: bundledURL, encoding: .utf8)
            Task { @MainActor in
                do {
                    _ = try await self.lobsterEngine.runScript(file: bundledURL.path, code: code)
                } catch {
                    self.statusMessage = error.localizedDescription
                }
                self.bumpRevision()
            }
            return
        }
        let resolvedPath: String
        if FileManager.default.isReadableFile(atPath: target) {
            resolvedPath = target
        } else if let hit = settings.userScripts.first(where: {
            $0 == target
                || ($0 as NSString).lastPathComponent == target
                || (($0 as NSString).lastPathComponent as NSString).deletingPathExtension == target
        }) {
            resolvedPath = hit
        } else {
            throw TreeSheetsError.scriptError("Script not found: \(target)")
        }
        let code = try String(contentsOfFile: resolvedPath, encoding: .utf8)
        Task { @MainActor in
            do {
                _ = try await self.lobsterEngine.runScript(file: resolvedPath, code: code)
            } catch {
                self.statusMessage = error.localizedDescription
            }
            self.bumpRevision()
        }
    }

    private func dispatchCommand(_ rawID: String, recursive: Bool) throws {
        // 1. Dynamic prefixed & indexed commands (`tab:`, `example:`, `recent:`, `template:`, `TEMPLATE`, `script:`, `SCRIPT`, `tag:`, `TAGSET`, `FILE1`..`FILE9`)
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
            if !FileManager.default.isReadableFile(atPath: path) {
                _ = pruneRecentFiles()
                rebuildMenus?()
            }
            _ = try openDocument(at: URL(fileURLWithPath: path))
            return
        }
        if rawID.count == 5, rawID.hasPrefix("FILE"), let idx = Int(rawID.dropFirst(4)), idx >= 1, idx <= 9 {
            // Match `AppMenus.populateRecentMenu` by pruning missing files cleanly (`upstream/src/tsframe.h:198-219`).
            let beforeCount = settings.recentFiles.count
            let existing = pruneRecentFiles()
            if existing.count != beforeCount {
                rebuildMenus?()
            }
            let pos = idx - 1
            if pos < existing.count {
                _ = try openDocument(at: URL(fileURLWithPath: existing[pos]))
            }
            return
        }
        if rawID.hasPrefix("template:") {
            let spec = String(rawID.dropFirst(9))
            let url = resolveTemplateURL(spec) ?? URL(fileURLWithPath: spec)
            _ = try openTemplate(at: url)
            return
        }
        if rawID.hasPrefix("TEMPLATE:") {
            let spec = String(rawID.dropFirst(9))
            if let idx = Int(spec), idx >= 0, idx < settings.templates.count {
                _ = try openTemplate(at: URL(fileURLWithPath: settings.templates[idx]))
            } else if let url = resolveTemplateURL(spec) {
                _ = try openTemplate(at: url)
            } else {
                _ = pruneMissingTemplates()
                let errMsg = localization.tr("File load error.")
                statusMessage = errMsg
                throw TreeSheetsError.corruptedFile(errMsg)
            }
            return
        }
        if rawID.count > 8, rawID.hasPrefix("TEMPLATE"), let idx = Int(rawID.dropFirst(8)) {
            if idx >= 0 && idx < settings.templates.count {
                _ = try openTemplate(at: URL(fileURLWithPath: settings.templates[idx]))
            }
            return
        }
        if rawID == "CLEARRECENT" {
            clearRecentFiles()
            return
        }
        if rawID.hasPrefix("lang:") {
            let pref = String(rawID.dropFirst(5))
            // R056: Validate and load catalog BEFORE updating persisted preference so missing language packs leave working locale intact.
            try localization.trySetLanguage(pref)
            settings.languagePreference = pref
            savePreferences()
            return
        }
        if rawID.hasPrefix("script:") {
            let scriptName = String(rawID.dropFirst(7))
            try runBundledOrUserScript(namedOrAt: scriptName)
            return
        }
        if rawID.hasPrefix("userscript:") {
            let path = String(rawID.dropFirst(11))
            try runBundledOrUserScript(namedOrAt: path)
            return
        }
        if rawID.hasPrefix("theme:") {
            let themeID = String(rawID.dropFirst("theme:".count))
            _ = applyThemePlugin(id: themeID)
            return
        }
        if rawID.hasPrefix("transitionspeed:") {
            let spec = String(rawID.dropFirst("transitionspeed:".count)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let preset = HierarchyTransitionSpeedPreset(rawValue: spec) {
                _ = setHierarchyTransitionDurationScale(preset.durationScale)
            } else if let num = Double(spec), num.isFinite {
                _ = setHierarchyTransitionDurationScale(num)
            }
            return
        }
        if rawID.hasPrefix("pluginscript:") {
            let pluginID = String(rawID.dropFirst("pluginscript:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let plugin = loadedScriptPlugins.first(where: { $0.id == pluginID }) else {
                throw TreeSheetsError.scriptError(
                    localization.tr("Script plugin not found: %s").replacingOccurrences(of: "%s", with: pluginID)
                )
            }
            guard isScriptPluginEnabled(plugin.id) else {
                throw TreeSheetsError.scriptError(
                    localization.tr("Script plugin '%s' is disabled.").replacingOccurrences(of: "%s", with: plugin.displayName)
                )
            }
            guard activeDocument != nil else {
                throw TreeSheetsError.scriptError(localization.tr("No document open."))
            }
            guard FileManager.default.isReadableFile(atPath: plugin.scriptURL.path) else {
                throw TreeSheetsError.scriptError(
                    localization.tr("Script file not found: %s").replacingOccurrences(of: "%s", with: plugin.scriptFile)
                )
            }
            activeScriptPluginTask = Task { @MainActor in
                do {
                    _ = try await self.runScriptPlugin(id: plugin.id)
                } catch {
                    self.statusMessage = error.localizedDescription
                }
                self.bumpRevision()
            }
            return
        }
        if rawID.hasPrefix("SCRIPT:") {
            let spec = String(rawID.dropFirst(7))
            let combined = AppResources.allBundledScriptNames() + settings.userScripts
            if let idx = Int(spec), idx >= 0, idx < combined.count {
                try runBundledOrUserScript(namedOrAt: combined[idx])
            } else {
                try runBundledOrUserScript(namedOrAt: spec)
            }
            return
        }
        if rawID != "SCRIPTREFERENCE", rawID.count > 6, rawID.hasPrefix("SCRIPT"), let idx = Int(rawID.dropFirst(6)) {
            let combined = AppResources.allBundledScriptNames() + settings.userScripts
            if idx >= 0 && idx < combined.count {
                try runBundledOrUserScript(namedOrAt: combined[idx])
            }
            return
        }
        if rawID.hasPrefix("tag:"), let doc = activeDocument {
            let tagText = String(rawID.dropFirst(4))
            try applyTagToSelection(tagText, in: doc)
            return
        }
        if rawID.hasPrefix("TAGSET:"), let doc = activeDocument {
            let spec = String(rawID.dropFirst(7))
            if let idx = Int(spec), idx >= 0, idx < doc.doc.tags.count {
                try applyTagToSelection(doc.doc.tags[idx].name, in: doc)
            } else {
                try applyTagToSelection(spec, in: doc)
            }
            return
        }
        if rawID.count > 6, rawID.hasPrefix("TAGSET"), let idx = Int(rawID.dropFirst(6)), let doc = activeDocument {
            guard idx >= 0 && idx < doc.doc.tags.count else {
                throw TreeSheetsError.invalidDimensions("No tags.")
            }
            try applyTagToSelection(doc.doc.tags[idx].name, in: doc)
            return
        }

        let id = normalizeCommandAlias(rawID)

        // 2. App / File / Options commands independent of active selection
        switch id {
        case "NOP":
            return
        case "NEW":
            if launchConfig.headless {
                createNewDocument(cols: 10, rows: 10)
            } else {
                openGridSizePrompt(isSubgrid: false)
            }
            return
        case "NEWQUICK":
            createNewDocument(cols: 10, rows: 10)
            return
        case "TEMPLATE":
            if let firstTemplate = settings.templates.first {
                _ = try openTemplate(at: URL(fileURLWithPath: firstTemplate))
            } else if !launchConfig.headless {
                try dispatchCommand("OPENTEMPLATE", recursive: false)
            }
            return
        case "SCRIPT":
            let combined = AppResources.allBundledScriptNames() + settings.userScripts
            if let firstScript = combined.first {
                try runBundledOrUserScript(namedOrAt: firstScript)
            } else {
                openLobsterScriptEditor()
            }
            return
        case "SETLANG":
            activeDialog = .languagePrompt(currentPreference: settings.languagePreference)
            return
        case "OSX_HIDE":
            if !launchConfig.headless { NSApp.hide(nil) }
            return
        case "OSX_HIDEOTHERS":
            if !launchConfig.headless { NSApp.hideOtherApplications(nil) }
            return
        case "OSX_SHOWALL":
            if !launchConfig.headless { NSApp.unhideAllApplications(nil) }
            return
        case "OPEN", "OPENTEMPLATE", "ADDTEMPLATE":
            guard !launchConfig.headless else { return }
            let panel = NSOpenPanel()
            // `upstream/src/tsframe.h:1768-1782`: multi-select enabled for OPEN, OPENTEMPLATE, and ADDTEMPLATE.
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = false
            let exts = (id == "OPEN") ? ["cts", "xml", "opml", "csv", "tsv", "txt"] : ["cts"]
            panel.allowedContentTypes = exts.compactMap { UTType(filenameExtension: $0) }
            if id == "OPEN" {
                if let initialDir = openPanelInitialDirectoryURL() {
                    panel.directoryURL = initialDir
                }
            } else if let initialDir = templatePickerInitialDirectoryURL() {
                panel.directoryURL = initialDir
            }
            if panel.runModal() == .OK, !panel.urls.isEmpty {
                if id == "ADDTEMPLATE" {
                    _ = addTemplateFiles(at: panel.urls)
                } else if id == "OPENTEMPLATE" {
                    _ = try? openTemplates(at: panel.urls)
                } else {
                    for url in panel.urls {
                        _ = try? openDocument(at: url, asTemplate: false)
                    }
                }
            } else if id == "OPEN" || id == "OPENTEMPLATE" {
                cancelPendingOpen()
            }
            return
        case "ADDCURTEMPLATE":
            // `upstream/src/tsframe.h:1787-1795`: A template is a file, so the document needs one.
            guard let doc = activeDocument else { return }
            guard let existingURL = doc.fileURL else {
                statusMessage = localization.tr("Please save the document first.")
                bumpRevision()
                return
            }
            _ = addTemplateFile(at: existingURL)
            return
        case "SAVETEMPLATE":
            if let doc = activeDocument {
                if doc.fileURL != nil {
                    _ = try saveCurrentDocumentAsTemplate()
                } else if launchConfig.headless {
                    _ = try saveCurrentDocumentAsTemplate(named: doc.name.isEmpty ? "template" : doc.name)
                } else {
                    let suggested = doc.name.isEmpty ? "my-template" : (doc.name as NSString).deletingPathExtension
                    activeDialog = .saveTemplateNamePrompt(suggestedName: suggested)
                }
            }
            return
        case "DETTEMPLATE":
            guard !settings.templates.isEmpty else { return }
            if launchConfig.headless {
                removeTemplate(path: settings.templates.last!)
            } else {
                activeDialog = .removeFromList(kind: .template, items: settings.templates)
            }
            return
        case "FORMAT":
            if inspectorOpen {
                closeInspector()
            } else {
                inspectorOpen = true
                saveSession()
            }
            return
        case "CUSTKEY":
            activeDialog = .customizeShortcuts()
            return
        case "COMMANDPALETTE":
            activeDocument?.finish()
            activeDialog = .quickJump(initialQuery: ">")
            return
        case "SELECT_FONT":
            activeDialog = .fontPrompt(isFixedFont: false)
            return
        case "SET_FIXED_FONT":
            activeDialog = .fontPrompt(isFixedFont: true)
            return
        case "COLORS":
            // `upstream/src/tsframe.h:1625-1630`, `wxtools.h:474-505`
            activeDialog = .colorsPreferences
            return
        case "RESETPERSPECTIVE":
            // `upstream/src/tsframe.h:1600-1605`
            settings.showToolbar = true
            settings.showStatusBar = true
            savePreferences()
            bumpRevision()
            return
        case "AGENTSERVER":
            // `upstream/src/tsframe.h:1758-1763`: toggle agent socket server with localized status strings.
            if agentServerRunning {
                agentServer.stop()
                agentServerRunning = false
                statusMessage = localization.tr("Agent socket closed")
            } else {
                try agentServer.start()
                agentServerRunning = true
                let endpoint = agentServer.socketPath ?? ""
                statusMessage = localization.tr("Agent socket: %s")
                    .replacingOccurrences(of: "%s", with: endpoint)
            }
            bumpRevision()
            return
        case "RUNSCRIPTCODE":
            openLobsterScriptEditor()
            return
        case "RUNSCRIPT", "ADDSCRIPT":
            guard !launchConfig.headless else { return }
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = (id == "ADDSCRIPT")
            panel.canChooseDirectories = false
            panel.allowedContentTypes = [UTType(filenameExtension: "lobster") ?? .plainText]
            if let initialDir = scriptPickerInitialDirectoryURL() {
                panel.directoryURL = initialDir
            }
            if panel.runModal() == .OK {
                if id == "ADDSCRIPT" {
                    _ = addUserScripts(at: panel.urls)
                } else {
                    for url in panel.urls {
                        if let code = try? String(contentsOf: url, encoding: .utf8) {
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
            }
            return
        case "DETSCRIPT":
            guard !settings.userScripts.isEmpty else { return }
            if launchConfig.headless {
                if let last = settings.userScripts.last {
                    _ = removeUserScript(at: last)
                }
            } else {
                activeDialog = .removeFromList(kind: .userScript, items: settings.userScripts)
            }
            return
        case "HELP", "HELP_OP_REF":
            let name = localization.tutorialExampleName(reference: id == "HELP_OP_REF")
            _ = try openExample(named: name)
            return
        case "HELP_MACBOOK_TUTORIAL":
            _ = openMacBookModernTutorial()
            return
        case "HELP_SHORTCUT_CHEATSHEET":
            _ = openShortcutCheatSheet()
            return
        case "KEYMAP_CLASSIC":
            setKeymapPreset(.classic)
            return
        case "KEYMAP_MACBOOK":
            setKeymapPreset(.macbookModern)
            return
        case "HELP_EXAMPLES":
            activeDialog = .openExamplePicker
            return
        case "TUTORIALWEBPAGE":
            if let url = AppResources.tutorialWebpageURL(
                languagePreference: settings.languagePreference,
                resolvedCatalog: localization.resolvedCatalog,
                docsDirectoryOverride: docsDirectoryOverride
            ) {
                lastOpenedHelpURL = url
                if !launchConfig.headless {
                    NSWorkspace.shared.open(url)
                }
            } else {
                lastOpenedHelpURL = nil
                statusMessage = localization.tr("Tutorial web page could not be found.")
            }
            return
        case "SCRIPTREFERENCE":
            if let url = AppResources.docFileURL(
                named: "script_reference.html",
                docsDirectoryOverride: docsDirectoryOverride
            ) {
                lastOpenedHelpURL = url
                if !launchConfig.headless {
                    NSWorkspace.shared.open(url)
                }
            } else {
                lastOpenedHelpURL = nil
                statusMessage = localization.tr("Script reference could not be found.")
            }
            return
        case "CHECKUPDATES":
            activeDialog = .checkUpdates
            if !launchConfig.headless {
                checkForUpdates(silent: false)
            }
            bumpRevision()
            return
        case "ABOUT":
            // `upstream/src/document.h:2619-2642`: present localized About dialog cleanly in both GUI and headless inspection.
            statusMessage = ""
            activeDialog = .about
            return
        case "FULLSCREEN":
            toggleFullScreen()
            return
        case "MANAGEPLUGINS":
            statusMessage = ""
            activeDialog = .pluginManager
            return
        case "RELOADPLUGINS":
            _ = reloadAllPlugins(emitStatus: true)
            return
        case "OPENPLUGINSFOLDER":
            openPluginsFolder()
            return
        case "INSTALLSTARTERPLUGINS":
            _ = installStarterSamplePlugins()
            return
        case "INSTALLPLUGIN":
            promptInstallPlugin()
            return
        case "RESETTHEMECOLORS":
            resetThemeColorsToClassic()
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
        case "RELOAD":
            guard let rawFileURL = doc.fileURL else { return }
            let fileURL = rawFileURL.standardizedFileURL
            guard FileManager.default.isReadableFile(atPath: fileURL.path),
                  let diskData = try? Data(contentsOf: fileURL) else {
                statusMessage = "\(doc.name) · Cannot read file from disk."
                return
            }
            let digest = Self.sha256Hex(diskData)
            if doc.dirty {
                isWaitingForExternalReloadConflictChoice = true
                lastExternalConflictPrompt = externalReloadConflictPrompt(for: fileURL)
                if !queuedExternalConflictChoices.isEmpty {
                    let shouldReload = queuedExternalConflictChoices.removeFirst()
                    resolveDirtyReloadConflict(documentID: doc.id, fileURL: fileURL, reloadFromDisk: shouldReload)
                } else {
                    activeDialog = .dirtyReloadConflict(documentID: doc.id, fileURL: fileURL)
                }
            } else {
                reloadDocumentFromDisk(doc, fileURL: fileURL, diskData: diskData, digest: digest)
            }
            return
        case "SAVEALL":
            // Order active tab first, followed by background tabs (`upstream/src/system.h:641-646`, `workbench.ts:1284`),
            // saving file-backed tabs even when clean so view zoom changes (`ts.zoom(-1)` -> `SAVEALL`) persist `.cts` & companions,
            // while skipping untouched clean untitled tabs and aggregating companion export warnings across all tabs.
            let activeIdx = documents.firstIndex(where: { $0.id == doc.id }) ?? 0
            let orderedTabs = Array(documents[activeIdx...]) + Array(documents[..<activeIdx])
            var savedClusters = Set<String>()
            var savedNames: [String] = []
            var errors: [String] = []
            for tab in orderedTabs {
                let cluster = linkedClusterID(for: tab.id)
                guard savedClusters.insert(cluster).inserted else { continue }
                if tab.fileURL == nil && (launchConfig.headless || !tab.dirty) {
                    continue
                }
                if !saveDocument(tab, saveAs: false) {
                    errors.append("\(tab.name) · Save failed")
                } else {
                    savedNames.append(tab.name)
                    let exportFailToken = localization.tr("Export failed")
                    if statusMessage.contains(exportFailToken) {
                        errors.append(statusMessage)
                    }
                }
            }
            if !errors.isEmpty {
                statusMessage = errors.joined(separator: "\n")
            } else if savedNames.count > 1 {
                statusMessage = "\(localization.tr("Saved")) \(savedNames.joined(separator: ", "))"
            }
            return
        case "CLOSE":
            _ = closeDocument(doc)
            return
        case "EXIT":
            NSApp.terminate(nil)
            return
        case "PREVSIBLING", "NEXTSIBLING":
            _ = stepSiblingSubgrid(delta: (id == "NEXTSIBLING") ? 1 : -1, in: doc)
            return
        case "QUICKJUMP":
            doc.finish()
            activeDialog = .quickJump(initialQuery: "")
            return
        case "VIEWBACK":
            _ = navigateViewBack(in: doc)
            return
        case "VIEWFORWARD":
            _ = navigateViewForward(in: doc)
            return
        case "NEXTFILE", "PREVFILE":
            cycleTabs(delta: (id == "NEXTFILE") ? 1 : -1)
            return
        case "SPLITHORIZONTAL":
            splitActivePane(axis: .x)
            return
        case "SPLITVERTICAL":
            splitActivePane(axis: .y)
            return
        case "CLONESPLITHORIZONTAL":
            _ = cloneDocumentInSplitPane(doc, axis: .x)
            return
        case "CLONESPLITVERTICAL":
            _ = cloneDocumentInSplitPane(doc, axis: .y)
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
        case "PRINTPREVIEW":
            doc.finish()
            showPrintPreview = true
            return
        case "PRINT":
            printActiveDocument()
            return
        case "AUTOEXPORT_HTML_NONE", "AUTOEXPORT_HTML_WITH_IMAGES", "AUTOEXPORT_HTML_WITHOUT_IMAGES":
            let modes = ["AUTOEXPORT_HTML_NONE", "AUTOEXPORT_HTML_WITH_IMAGES", "AUTOEXPORT_HTML_WITHOUT_IMAGES"]
            if let modeBits = modes.firstIndex(of: id) {
                doc.setAutoExport((doc.doc.autoExport & 4) | UInt8(modeBits))
                syncLinkedViews(from: doc)
            }
            return
        case "AUTOEXPORT_PDF":
            doc.setAutoExport(doc.doc.autoExport ^ 4)
            syncLinkedViews(from: doc)
            return

        // Import & Export
        case "IMPXML", "IMPXMLA", "IMPOPML", "IMPTXTC", "IMPTXTS", "IMPTXTT", "IMPTXTI":
            guard !launchConfig.headless else { return }
            let panel = NSOpenPanel()
            let importPrompt = localization.tr("Please select file(s) to import:")
            panel.title = importPrompt
            panel.message = importPrompt
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = false
            panel.allowedContentTypes = Self.importPanelAllowedContentTypes(for: id)
            if let initialDir = openPanelInitialDirectoryURL() {
                panel.directoryURL = initialDir
            }
            if panel.runModal() == .OK, !panel.urls.isEmpty {
                do {
                    _ = try importExchangeFiles(at: panel.urls, commandID: id)
                } catch {
                    statusMessage = localization.tr("File load error.")
                    bumpRevision()
                }
            }
            return
        case "EXPHTMLTE", "EXPHTMLTI", "EXPHTMLT", "EXPHTMLB", "EXPHTMLO",
             "EXPSVG", "EXPPDF", "EXPIMAGE", "EXPXML", "EXPCSV", "EXPTSV", "EXPTEXT", "EXPMD", "EXPJSON":
            _ = try exportDocument(doc, commandID: id)
            return

        // Clipboard
        case "COPY", "COPYWI", "COPYCT", "CUT":
            let mode: CopyMode = (id == "COPYWI") ? .withImages : ((id == "COPYCT") ? .continuousText : .normal)
            try copyOrCutToSystemPasteboard(doc: doc, mode: mode, isCut: id == "CUT")
            return
        case "COPYBM":
            let png = try renderRetinaPNGData(for: doc, scale: 2.0, cropToSelection: true)
            try pasteboard.writePNG(png)
            statusMessage = localization.tr("Bitmap copied to clipboard")
            return
        case "COPYSVG":
            let svg = try renderVectorSVGString(for: doc, cropToSelection: true, includeLinks: true)
            try pasteboard.writeSVG(svg)
            statusMessage = localization.tr("SVG copied to clipboard")
            return
        case "PASTE", "PASTESTYLE", "PASTETSV", "PASTETEXT":
            try pasteFromSystemPasteboard(doc: doc, commandID: id)
            return

        // Find & Replace & Formula Bar & Inspector Swatch Pickers (`R024`)
        case "FIND":
            findMode = .find
            settings.viewOptions.darken = !settings.viewOptions.search.isEmpty
            findFocusToken &+= 1
            return
        case "REPLACE":
            findMode = .replace
            settings.viewOptions.darken = !settings.viewOptions.search.isEmpty
            findFocusToken &+= 1
            return
        case "FORMULABAR":
            inspectorOpen = true
            formulaFocusToken &+= 1
            saveSession()
            return
        case "OPENCELLCOLOR", "CELLCOLOR":
            inspectorOpen = true
            activeInspectorPicker = .cell
            saveSession()
            return
        case "OPENTEXTCOLOR", "TEXTCOLOR":
            inspectorOpen = true
            activeInspectorPicker = .text
            saveSession()
            return
        case "OPENBORDCOLOR", "BORDCOLOR":
            inspectorOpen = true
            activeInspectorPicker = .border
            saveSession()
            return
        case "OPENIMGDROPDOWN", "DDIMAGE":
            inspectorOpen = true
            activeInspectorPicker = .symbol
            saveSession()
            return
        case "TAGSET":
            guard !doc.multiSelectedCellPaths(recursive: false).isEmpty else {
                throw TreeSheetsError.missingSelection
            }
            let tagNames = doc.doc.tags.map(\.name)
            guard !tagNames.isEmpty else {
                throw TreeSheetsError.invalidDimensions("No tags.")
            }
            if tagNames.count == 1 || launchConfig.headless {
                try applyTagToSelection(tagNames[0], in: doc)
            } else {
                activeDialog = .applyTagPrompt(tags: tagNames)
            }
            return
        case "COLCELL":
            // `upstream/src/document.h:3845, 3929`: requires single selected cell (`OneCell()`).
            guard let c = doc.one else {
                throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
            }
            settings.customColor = c.background & 0xffffff
            savePreferences()
            statusMessage = ""
            return
        case "CLEARSEARCH":
            // `upstream/src/document.h:2895-2899`, `tsframe.h:2006-2011`: clear search query & darken flag and focus active canvas.
            clearSearch()
            statusMessage = ""
            focusActiveCanvas()
            return
        case "CLEARREPLACE":
            // `upstream/src/document.h:2889-2893`: clear replace string and focus active canvas.
            replaceText = ""
            statusMessage = ""
            focusActiveCanvas()
            return
        case "SEARCHNEXT", "SEARCHPREV":
            // `upstream/src/document.h:2807-2821`: when search string is empty, seed search from the single selected cell.
            if settings.viewOptions.search.isEmpty {
                if let cell = doc.one, let path = doc.onePath {
                    let evaluated = doc.evaluatedFormulas(variables: variables(for: doc))
                    let text = evaluated[path] ?? cell.text
                    if text.isEmpty {
                        statusMessage = localization.tr("No text to search for.")
                    } else {
                        updateSearch(text)
                        if findMode == nil { findMode = .find }
                    }
                } else {
                    statusMessage = localization.tr("You need to select one cell if you want to search for its text.")
                }
                return
            }
            let match = doc.findNext(
                term: settings.viewOptions.search,
                caseSensitive: settings.viewOptions.caseSensitive,
                restrictToView: settings.restrictSearchToView,
                reverse: id == "SEARCHPREV",
                viewOptions: settings.viewOptions,
                variables: variables(for: doc)
            )
            statusMessage = (match == nil) ? localization.tr("No matches for search.") : ""
            return
        case "REPLACEONCE", "REPLACEONCEJ", "REPLACEALL":
            // `upstream/src/document.h:2866-2887`: report missing search/selection and replacement / SearchNext result.
            if settings.viewOptions.search.isEmpty {
                statusMessage = localization.tr("No search.")
                return
            }
            if id != "REPLACEALL" && doc.grid == nil {
                statusMessage = localization.tr("This operation requires a selection.")
                return
            }
            if let mode = ReplaceMode(rawValue: id) {
                let outcome = doc.replaceDetailed(
                    mode: mode,
                    term: settings.viewOptions.search,
                    replacement: replaceText,
                    caseSensitive: settings.viewOptions.caseSensitive,
                    restrictToView: settings.restrictSearchToView,
                    viewOptions: settings.viewOptions,
                    variables: variables(for: doc)
                )
                if mode == .onceAndNext {
                    // `upstream/src/document.h:2884`: `return SearchNext(false, true, false);`
                    statusMessage = (outcome.nextMatch == nil) ? localization.tr("No matches for search.") : ""
                } else {
                    statusMessage = localization.tr("Text has been replaced.")
                }
            }
            return

        // Links & Notes
        case "HYPERLINK":
            // `upstream/src/document.h:3875-3901`: requires a single selected cell with non-empty target range `[from, to)`.
            guard doc.one != nil else {
                throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
            }
            guard let draft = doc.selectedLinkDraft(variables: variables(for: doc)) else {
                statusMessage = localization.tr("No text in this cell.")
                return
            }
            statusMessage = ""
            hyperlinkDialogDraft.reset(target: draft.target, internalLink: draft.internalLink)
            activeDialog = .editHyperlink(
                initialTarget: draft.target,
                initialInternal: draft.internalLink
            )
            return
        case "BROWSE", "BROWSEF":
            // Matches `Document::Action` `A_BROWSE` / `A_BROWSEF` (`upstream/src/document.h:3731-3772`, `main.cpp:18`).
            let targets = doc.multiSelectedCellPaths(recursive: false)
            guard !targets.isEmpty else { return }
            lastOpenedLinks = []
            let vars = variables(for: doc)
            let maxLaunches = 20

            if id == "BROWSE", let c = doc.one, !c.links.isEmpty {
                let link: TextLink?
                if let editState = doc.editing {
                    let focusUTF16 = editState.caret.backward ? editState.caret.start : editState.caret.end
                    let pos = TreeSheetsTextNavigation.scalarOffset(in: c.text, fromUTF16: focusUTF16)
                    let linkAt: (Int) -> TextLink? = { p in
                        c.links.first { $0.start <= p && p < $0.start + $0.length }
                    }
                    link = linkAt(pos) ?? (pos > 0 ? linkAt(pos - 1) : nil)
                } else {
                    link = c.links.first
                }
                if let link {
                    openLinkTarget(link.target, internalLink: link.internalLink, in: doc)
                    return
                }
            }

            let editSlice: String? = {
                guard doc.one != nil, let c = doc.one, let range = TreeSheetsEditCommands.textRange(in: doc) else {
                    return nil
                }
                let scalars = Array(c.text.unicodeScalars)
                let lo = max(0, min(scalars.count, range.0))
                let hi = max(lo, min(scalars.count, range.1))
                return TreeSheetsTextNavigation.string(from: scalars[lo..<hi])
            }()

            var launched = 0
            var returnMessage = ""
            for entry in targets {
                if launched >= maxLaunches {
                    returnMessage = localization.tr("Maximum number of launches reached.")
                    break
                }
                let rawText = (targets.count == 1 ? editSlice : nil)
                    ?? doc.cellDisplayText(at: entry.path, variables: vars)
                let ok: Bool
                if id == "BROWSEF" {
                    ok = openLocalFileTarget(rawText, in: doc)
                    if !ok {
                        returnMessage = localization.tr("At least one file could not be opened.")
                    }
                } else {
                    ok = openBrowserOrFileTarget(rawText, in: doc)
                    if !ok {
                        returnMessage = localization.tr("The browser could not open at least one link.")
                    }
                }
                if ok {
                    launched += 1
                }
            }
            if !returnMessage.isEmpty {
                statusMessage = returnMessage
            }
            return
        case "EDITNOTE":
            // `upstream/src/document.h:3383-3416`: allow single cell OR thin selection (lazy expand on non-empty commit);
            // reject multi-cell non-thin selections with `OneCell()`.
            if let c = doc.one {
                activeDialog = .editNote(initialNote: c.note)
            } else if doc.doc.selection?.isThin == true {
                activeDialog = .editNote(initialNote: "")
            } else {
                throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
            }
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

        // Subgrid with size dialog (`upstream/src/document.h:3311-3336`)
        case "ENTERGRIDN":
            guard let sel = doc.doc.selection else {
                throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
            }
            let isSingleThin = (sel.w == 1 && sel.h == 0) || (sel.w == 0 && sel.h == 1)
            let isSingleCell = (sel.w == 1 && sel.h == 1)
            guard isSingleCell || isSingleThin else {
                throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
            }
            if doc.one?.grid != nil {
                try doc.enterGrid(width: settings.defaultColumnWidth)
                doc.zoomTiny(options: settings.viewOptions)
            } else {
                openGridSizePrompt(isSubgrid: true)
            }
            return

        // Image commands (`upstream/src/document.h:3450-3467`)
        case "IMAGE":
            try validateImageInsertSelection(in: doc)
            guard !launchConfig.headless else { return }
            let originatingPath = doc.onePath
            let originatingSelection = doc.doc.selection
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            panel.allowedContentTypes = [.png, .jpeg, .tiff, .gif, .bmp, .heic]
            if panel.runModal() == .OK, let url = panel.url {
                try insertImageFromFile(
                    at: url,
                    into: doc,
                    originatingPath: originatingPath,
                    originatingSelection: originatingSelection
                )
            }
            return
        case "LASTIMAGE":
            // `upstream/src/document.h:3047, 3519-3561`: missing selection -> `NoSel()`;
            // nil `lastPicture` or thin selection -> clean zero-undo no-op; otherwise recursive apply in 1 undo step.
            guard doc.doc.selection != nil else {
                throw TreeSheetsError.missingSelection
            }
            doc.repeatLastPicture(lastPicture)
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
            // `upstream/src/document.h:3047, 3638, 3643-3645`: default 50, bounds 5...400.
            guard doc.doc.selection != nil else {
                throw TreeSheetsError.missingSelection
            }
            guard doc.doc.selectedCells(recursive: true).contains(where: { $0.image >= 0 && $0.image < doc.doc.images.count }) else {
                statusMessage = ""
                return
            }
            activeDialog = .scaleOrResampleImage(mode: .viewScalePercent, initialValue: ImageSizePromptMode.viewScalePercent.defaultValue)
            return
        case "IMAGESCN":
            // `upstream/src/document.h:3047, 3664-3672, 4745-4767`: no-image selection is a clean zero-undo no-op;
            // resets display scale to `FromDIP(1.0)` (`1.0` on macOS).
            guard doc.doc.selection != nil else {
                throw TreeSheetsError.missingSelection
            }
            doc.scaleSelectedPicturesInView(percent: nil)
            return
        case "IMGRESAMPLE", "IMAGESCW":
            // `upstream/src/document.h:3047, 3638-3641`: default 500, bounds 10...4000.
            guard doc.doc.selection != nil else {
                throw TreeSheetsError.missingSelection
            }
            guard doc.doc.selectedCells(recursive: true).contains(where: { $0.image >= 0 && $0.image < doc.doc.images.count }) else {
                statusMessage = ""
                return
            }
            activeDialog = .scaleOrResampleImage(mode: .resampleWidth, initialValue: ImageSizePromptMode.resampleWidth.defaultValue)
            return
        case "IMAGESCP":
            // `upstream/src/document.h:3047, 3638, 3643-3645`: default 50, bounds 5...400.
            guard doc.doc.selection != nil else {
                throw TreeSheetsError.missingSelection
            }
            guard doc.doc.selectedCells(recursive: true).contains(where: { $0.image >= 0 && $0.image < doc.doc.images.count }) else {
                statusMessage = ""
                return
            }
            activeDialog = .scaleOrResampleImage(mode: .resamplePercent, initialValue: ImageSizePromptMode.resamplePercent.defaultValue)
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
            try pasteboard.writePNG(pngData)
            statusMessage = localization.tr("Bitmap copied to clipboard")
            return
        case "IMAGESVA":
            let pics = doc.deduplicatedSelectedPictures()
            guard let first = pics.first else {
                throw TreeSheetsError.invalidDimensions("There are no images in the selection.")
            }
            guard !launchConfig.headless else { return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "image.\(first.format.fileExtension)"
            if panel.runModal() == .OK, let url = panel.url {
                _ = try saveSelectedPicturesToDisk(in: doc, destinationURL: url)
            } else {
                _ = try saveSelectedPicturesToDisk(in: doc, destinationURL: nil)
            }
            return

        // Filters
        case "FILTEROFF", "FILTERMATCHNEXT", "FILTERBYCELLBG", "FILTERBYTEXT", "FILTERBYSTYLE",
             "FILTERNOTE", "FILTERS", "FILTERBYTAGS", "FILTERRANGE", "FILTERM", "FILTERL",
             "FILTER5", "FILTER10", "FILTER20", "FILTER25", "FILTER50":
            try handleFilterCommand(id, on: doc)
            return

        // Global Font Size & Colors & Dialogs (`upstream/src/document.h:2737-2749`, `main.cpp:28-29, 48-49`)
        case "INCFONTSIZE", "DECFONTSIZE", "RESETFONTSIZE":
            let minBase = Double(TreeSheetsConstants.minDefaultTextSize)
            let maxBase = Double(TreeSheetsConstants.maxDefaultTextSize)
            let next: Double = (id == "RESETFONTSIZE")
                ? settings.defaultBaseSize
                : (settings.viewOptions.baseSize + (id == "INCFONTSIZE" ? 1.0 : -1.0))
            let clamped = max(minBase, min(maxBase, next))
            if abs(clamped - settings.viewOptions.baseSize) > 1e-9 {
                settings.viewOptions.baseSize = clamped
                savePreferences()
                refreshCanvasesForFontChange()
            }
            return
        case "DEFAULTMAXCOLWIDTH":
            activeDialog = .numberPrompt(kind: .defaultColumnWidth, currentValue: settings.defaultColumnWidth)
            return
        case "PRINTSCALE":
            // `upstream/src/document.h:2761-2766`: default `0`, bounds `0...5000`, title `"Set Print Scale"`,
            // prompt `"How many pixels wide should a page be? (0 for auto fit)"`.
            activeDialog = .numberPrompt(kind: .printScaleWidth, currentValue: Self.printScaleDefaultValue)
            return
        case "DEFBGCOL":
            activeDialog = .backgroundColorPrompt(currentColor: doc.doc.root.background)
            return
        case "LASTCELLCOLOR":
            // `upstream/src/document.h:3565-3574`: always non-recursive (selected cells only, not nested children).
            applyColor(settings.cellColor, target: .cell, recursive: false)
            return
        case "LASTTEXTCOLOR":
            applyColor(settings.textColor, target: .text, recursive: false)
            return
        case "LASTBORDCOLOR":
            applyColor(settings.borderColor, target: .border, recursive: false)
            return
        case "AUP", "ADOWN", "ALEFT", "ARIGHT":
            if let canvas = WorkbenchFocusHelper.activeMetalCanvas(in: mainWindow, activeDocumentID: doc.id) {
                _ = canvas.scrollCanvasCommand(id)
            }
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
            zoomTinyThrough: { [weak self] in
                guard let self else { return }
                let evaluated = doc.evaluatedFormulas(variables: self.variables(for: doc))
                doc.zoomTiny(through: true, options: self.settings.viewOptions, evaluated: evaluated)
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
                guard let box = TreeSheetsLayout.box(for: path, in: rootBox),
                      box.textWidth != nil,
                      !box.lines.isEmpty else {
                    return nil
                }
                return box.lines.map { WrappedLine(text: $0.text, start: $0.start) }
            },
            isFullScreen: { [weak self] in
                self?.isFullScreen ?? false
            },
            exitFullScreen: { [weak self] in
                self?.exitFullScreenIfNeeded()
            },
            shrink: settings.viewOptions.shrink,
            baseSize: Int(settings.viewOptions.baseSize.rounded()),
            recursive: recursive,
            thin: settings.viewOptions.thin,
            width: settings.defaultColumnWidth,
            variables: currentVars,
            message: { [weak self] msg in
                guard let self else { return }
                self.statusMessage = msg.isEmpty ? "" : self.localization.tr(msg)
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

    @discardableResult
    func toggleSettingIfApplicable(_ id: String) -> Bool {
        var didToggle = true
        switch id {
        case "SHOWTBAR":
            // `upstream/src/tsframe.h:1616-1624`: guard toolbar visibility toggle while fullscreen.
            guard !isFullScreen else { return true }
            settings.showToolbar.toggle()
        case "SHOWSBAR":
            // `upstream/src/tsframe.h:1606-1615`: guard statusbar visibility toggle while fullscreen.
            guard !isFullScreen else { return true }
            settings.showStatusBar.toggle()
        case "SHOWDEPTHHUD": settings.showSpatialDepthHUD.toggle()
        case "SHOWMINIMAP": settings.showSpatialMinimap.toggle()
        case "BOTTOMTABS": settings.bottomTabs.toggle()
        case "CENTERED":
            // `upstream/src/tsframe.h:1848-1856` (`A_CENTERED`): reset scroll/overscroll anchor across open canvases and refresh.
            settings.viewOptions.centered.toggle()
            for canvas in WorkbenchFocusHelper.allMetalCanvases(in: mainWindow) {
                var nextCfg = canvas.configuration
                nextCfg.viewOptions.centered = settings.viewOptions.centered
                canvas.applyHostUpdate(document: canvas.document, configuration: nextCfg, delegate: canvas.delegate)
            }
        case "THINSELC": settings.viewOptions.thin.toggle()
        case "SHRINKTEXT":
            // `upstream/src/tsframe.h:1857-1866` (`A_SHRINKTEXT`): invalidate layout caches immediately across open canvases.
            settings.viewOptions.shrink.toggle()
            for canvas in WorkbenchFocusHelper.allMetalCanvases(in: mainWindow) {
                var nextCfg = canvas.configuration
                nextCfg.viewOptions.shrink = settings.viewOptions.shrink
                canvas.applyHostUpdate(document: canvas.document, configuration: nextCfg, delegate: canvas.delegate)
            }
        case "FASTRENDER": settings.viewOptions.fast.toggle()
        case "INNERBORDERCOLOR": settings.viewOptions.innerBorder.toggle()
        case "INVERTRENDER": settings.inverted.toggle()
        case "SCALED":
            // `upstream/src/document.h:2901-2906`
            settings.viewOptions.scaled.toggle()
            statusMessage = settings.viewOptions.scaled
                ? localization.tr("Now viewing TreeSheet to fit to the screen exactly, press F12 to return to normal.")
                : localization.tr("1:1 scale restored.")
        case "CASESENSITIVESEARCH":
            // `upstream/src/document.h:2823-2832`: toggle case sensitivity and re-evaluate active search
            // without jumping selection (`SearchNext(false, false, false)`).
            settings.viewOptions.caseSensitive.toggle()
            if let doc = activeDocument {
                let query = settings.viewOptions.search
                if !query.isEmpty {
                    let match = doc.findNext(
                        term: query,
                        caseSensitive: settings.viewOptions.caseSensitive,
                        restrictToView: settings.restrictSearchToView,
                        reverse: false,
                        jump: false,
                        viewOptions: settings.viewOptions,
                        variables: variables(for: doc)
                    )
                    statusMessage = (match == nil) ? localization.tr("No matches for search.") : ""
                }
            }
        case "RESTRICTVIEW": settings.restrictSearchToView.toggle()
        case "MAKEBAKS": settings.backupOnSave.toggle()
        case "AUTOSAVE": settings.autoSaveRecovery.toggle()
        case "FSWATCH":
            settings.autoReloadFiles.toggle()
            pendingConflictPaths.removeAll()
            if activeDialog == nil {
                isWaitingForExternalReloadConflictChoice = false
            }
            if settings.autoReloadFiles {
                for doc in documents {
                    if let url = doc.fileURL?.standardizedFileURL,
                       let diskData = try? Data(contentsOf: url) {
                        doc.diskDigest = Self.sha256Hex(diskData)
                    }
                }
            }
        case "SAVEDISMISS": settings.saveOnDeactivate.toggle()
        case "MINCLOSE", "MINIMIZEONCLOSE": settings.minimizeOnClose.toggle()
        case "STARTMINIMIZED": settings.startMinimized.toggle()
        case "GLOBALKEY":
            settings.globalHotKey.toggle()
            applyGlobalHotKeySetting(settings.globalHotKey)
        case "TOTRAY":
            settings.minimizeToTray.toggle()
            if !settings.minimizeToTray && trayIconController.isVisible {
                restoreWindowFromMinimized()
            }
        case "SINGLETRAY":
            settings.singleClickTray.toggle()
            trayIconController.updateSingleClick(settings.singleClickTray)
        case "ROUND0": settings.viewOptions.roundness = 0.0
        case "ROUND1": settings.viewOptions.roundness = 1.0
        case "ROUND2": settings.viewOptions.roundness = 2.0
        case "ROUND3": settings.viewOptions.roundness = 3.0
        case "ROUND4": settings.viewOptions.roundness = 4.0
        case "ROUND5": settings.viewOptions.roundness = 5.0
        case "ROUND6": settings.viewOptions.roundness = 6.0
        case "HOVERZOOM": settings.hoverZoom.toggle()
        case "HOVERSHADOW":
            // `upstream/src/tsframe.h:1837-1845` (`A_HOVERSHADOW`): when turned OFF, clear stale hover shade across all open canvases immediately.
            settings.viewOptions.hoverShadow.toggle()
            if !settings.viewOptions.hoverShadow {
                for canvas in WorkbenchFocusHelper.allMetalCanvases(in: mainWindow) {
                    var nextCfg = canvas.configuration
                    nextCfg.viewOptions.hoverShadow = false
                    _ = canvas.controller.clearHover()
                    canvas.applyHostUpdate(document: canvas.document, configuration: nextCfg, delegate: canvas.delegate)
                }
            }
        case "ZOOMSCR": settings.zoomWheel.toggle()
        case "FLATCOPY": settings.flatCopy.toggle()
        case "FILTERSHOWROWS":
            settings.filterShowRows.toggle()
            reapplyActiveFilterDisplayExpansion()
        case "FILTERSHOWSUBGRIDS":
            settings.filterShowSubgrids.toggle()
            reapplyActiveFilterDisplayExpansion()
        case "FILTERUNION": settings.filterUnion.toggle()
        case "DEFAULTIMAGE_PNG": settings.defaultJPEG = false
        case "DEFAULTIMAGE_JPEG": settings.defaultJPEG = true
        case "DEFAULTJPEG": settings.defaultJPEG.toggle()
        default:
            if id.hasPrefix("ROUND"), let r = Int(id.dropFirst(5)), (0...6).contains(r) {
                settings.viewOptions.roundness = Double(r)
            } else if id.hasPrefix("transition:") {
                let pluginID = String(id.dropFirst("transition:".count))
                let plugin = HierarchyTransitionRegistry.shared.plugin(for: pluginID)
                settings.hierarchyTransitionPluginID = plugin.id
                statusMessage = "\(localization.tr("Hierarchy Transition")): \(localization.tr(plugin.displayName))"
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

    private func reapplyActiveFilterDisplayExpansion() {
        // `upstream/src/document.h:2962-2979` (`A_FILTERSHOWROWS` / `A_FILTERSHOWSUBGRIDS`):
        // immediately re-run `RecomputeFilteredDisplay` on open documents with active filters.
        let fOpts = FilterOptions(
            union: settings.filterUnion,
            showSubgrids: settings.filterShowSubgrids,
            showRows: settings.filterShowRows
        )
        for doc in documents where doc.filtered != nil {
            doc.recomputeFilteredDisplay(options: fOpts)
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
            try doc.applyFilter(.off, options: fOpts, viewOptions: settings.viewOptions, variables: vars)
        case "FILTERMATCHNEXT":
            let matched = try doc.applyFilter(.nextMatch, options: fOpts, viewOptions: settings.viewOptions, variables: vars)
            if matched == nil {
                statusMessage = localization.tr("No matches for filter.")
            }
        case "FILTERBYCELLBG":
            try doc.applyFilter(.byCellBackground, options: fOpts, viewOptions: settings.viewOptions, variables: vars)
        case "FILTERBYTEXT":
            try doc.applyFilter(.byCellText, options: fOpts, viewOptions: settings.viewOptions, variables: vars)
        case "FILTERBYSTYLE":
            try doc.applyFilter(.byCellStyle, options: fOpts, viewOptions: settings.viewOptions, variables: vars)
        case "FILTERNOTE":
            try doc.applyFilter(.hasNote, options: fOpts, viewOptions: settings.viewOptions, variables: vars)
        case "FILTERS":
            try doc.applyFilter(
                .search(term: settings.viewOptions.search, caseSensitive: settings.viewOptions.caseSensitive),
                options: fOpts,
                viewOptions: settings.viewOptions,
                restrictToView: settings.restrictSearchToView,
                variables: vars
            )
        case "FILTERM":
            try doc.applyFilter(.moreRecent, options: fOpts, viewOptions: settings.viewOptions, variables: vars)
        case "FILTERL":
            try doc.applyFilter(.lessRecent, options: fOpts, viewOptions: settings.viewOptions, variables: vars)
        case "FILTERBYTAGS":
            // `upstream/src/document.h:2940-2957`: exact error when no tags exist + persisted `filtertags` pre-selection.
            let tagNames = doc.doc.tags.map(\.name)
            guard !tagNames.isEmpty else {
                throw TreeSheetsError.invalidDimensions("There are no tags in this document.")
            }
            let validSet = Set(tagNames)
            doc.filterTags = doc.filterTags.intersection(validSet)
            let preselected = tagNames.filter { doc.filterTags.contains($0) }
            activeDialog = .filterByTag(tags: tagNames, preselected: preselected)
        case "FILTERRANGE":
            let fmt = DateFormatter()
            fmt.calendar = Calendar(identifier: .gregorian)
            fmt.dateFormat = "yyyy-MM-dd"
            let today = fmt.string(from: Date())
            activeDialog = .filterDateRange(from: today, to: today)
        default:
            if id.hasPrefix("FILTER"), let pct = Int(id.dropFirst(6)) {
                try doc.applyFilter(.recentPercent(pct), options: fOpts, viewOptions: settings.viewOptions, variables: vars)
            }
        }
    }

    /// Validates selection for `A_IMAGE` (`upstream/src/document.h:3450-3453`):
    /// single cell OR thin selection allowed; multi-cell non-thin or missing selection throws exact C++ `OneCell()`.
    func validateImageInsertSelection(in doc: SheetDocument) throws {
        let isThin = doc.doc.selection?.isThin == true
        if doc.one == nil && !isThin {
            throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
        }
    }

    /// Inserts an image file into `doc` (`A_IMAGE`, `upstream/src/document.h:3450-3467`).
    /// Passing `url == nil` models cancelling the file selector (zero grid expansion, zero undo).
    func insertImageFromFile(
        at url: URL?,
        into doc: SheetDocument,
        originatingPath explicitOriginatingPath: CellPath? = nil,
        originatingSelection explicitOriginatingSelection: GridSelection? = nil
    ) throws {
        try validateImageInsertSelection(in: doc)
        let originatingPath = explicitOriginatingPath ?? doc.onePath
        let originatingSelection = explicitOriginatingSelection ?? doc.doc.selection
        guard let url else { return }
        let bytes = try Data(contentsOf: url)
        let pic = try makePicture(fromImageData: bytes)
        if let originatingPath {
            if doc.doc.cell(at: originatingPath) != nil {
                doc.putPicture(pic, targetPath: originatingPath)
                lastPicture = doc.lastInsertedPicture ?? pic
            }
        } else if doc.doc.selection == originatingSelection {
            doc.putPicture(pic)
            lastPicture = doc.lastInsertedPicture ?? pic
        }
    }

    /// Asynchronous image insertion preserving the initiating cell (`R069`, `io.ts:191-201`) even if selection moves while choosing a file.
    func insertPictureAsync(on doc: SheetDocument, chooseImageData: () async throws -> Data?) async throws {
        try validateImageInsertSelection(in: doc)
        let originatingPath = doc.onePath
        let originatingSelection = doc.doc.selection
        guard let bytes = try await chooseImageData() else { return }
        let pic = try makePicture(fromImageData: bytes)
        if let originatingPath {
            if doc.doc.cell(at: originatingPath) != nil {
                doc.putPicture(pic, targetPath: originatingPath)
                lastPicture = doc.lastInsertedPicture ?? pic
            }
        } else if doc.doc.selection == originatingSelection {
            doc.putPicture(pic)
            lastPicture = doc.lastInsertedPicture ?? pic
        }
        syncLinkedViews(from: doc)
        bumpRevision()
    }

    /// Exports deduplicated original images from the current selection (`IMAGESVA`, `upstream/src/document.h:3674-3702`).
    /// Passing `destinationURL == nil` handles save-panel cancellation cleanly with `"Save cancelled."`.
    @discardableResult
    func saveSelectedPicturesToDisk(in doc: SheetDocument, destinationURL: URL?) throws -> [URL] {
        let pics = doc.deduplicatedSelectedPictures()
        guard !pics.isEmpty else {
            throw TreeSheetsError.invalidDimensions("There are no images in the selection.")
        }
        guard let destinationURL else {
            statusMessage = localization.tr("Save cancelled.")
            bumpRevision()
            return []
        }
        let dir = destinationURL.deletingLastPathComponent()
        let stem = destinationURL.deletingPathExtension().lastPathComponent
        var written: [URL] = []
        for (i, pic) in pics.enumerated() {
            let suffix = (i == 0) ? "" : "\(i)"
            let outURL = dir.appendingPathComponent("\(stem)\(suffix).\(pic.format.fileExtension)")
            try Self.writeDataAtomically(pic.bytes, to: outURL)
            written.append(outURL)
        }
        statusMessage = localization.tr("Image(s) have been saved to disk.")
        bumpRevision()
        return written
    }

    /// Exact C++ `A_PRINTSCALE` default and bounds (`upstream/src/document.h:2761-2766`).
    static let printScaleDefaultValue: Int = 0
    static let printScaleBounds: ClosedRange<Int> = 0...5000

    /// Shared dialog commit path for `A_IMAGESCW` (`10...4000`), `A_IMAGESCP` (`5...400`), and `A_IMAGESCF` (`5...400`)
    /// (`upstream/src/document.h:3634-3662`). Used by both `DialogSheets` and headless tests.
    func applyScaleOrResampleImageDialog(
        mode: ImageSizePromptMode,
        value: Int,
        for doc: SheetDocument? = nil
    ) throws {
        guard let targetDoc = doc ?? activeDocument else {
            throw TreeSheetsError.scriptError("No document open.")
        }
        guard mode.bounds.contains(value) else {
            throw TreeSheetsError.invalidDimensions(
                "Enter a value between \(mode.bounds.lowerBound) and \(mode.bounds.upperBound)."
            )
        }
        switch mode {
        case .viewScalePercent:
            targetDoc.scaleSelectedPicturesInView(percent: Double(value))
        case .resampleWidth:
            try resampleSelectedImages(in: targetDoc, targetWidth: value)
        case .resamplePercent:
            try resampleSelectedImages(in: targetDoc, percent: Double(value))
        }
        syncLinkedViews(from: targetDoc)
        if case .scaleOrResampleImage = activeDialog {
            activeDialog = nil
        }
        bumpRevision()
    }

    /// Shared dialog commit path for `A_PRINTSCALE` (`0...5000`, `upstream/src/document.h:2761-2766`).
    /// Used by both `DialogSheets` and headless tests.
    func applyPrintScaleDialog(value: Int, for doc: SheetDocument? = nil) throws {
        guard let targetDoc = doc ?? activeDocument else {
            throw TreeSheetsError.scriptError("No document open.")
        }
        guard Self.printScaleBounds.contains(value) else {
            throw TreeSheetsError.invalidDimensions(
                "Enter a value between \(Self.printScaleBounds.lowerBound) and \(Self.printScaleBounds.upperBound)."
            )
        }
        targetDoc.printing.scaleWidthPixels = Double(value)
        if case .numberPrompt(kind: .printScaleWidth, _) = activeDialog {
            activeDialog = nil
        }
        bumpRevision()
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
        var convertedByIndex: [Int: TreeSheetsCore.Picture] = [:]
        var updates: [(path: CellPath, picture: TreeSheetsCore.Picture)] = []
        for entry in targets {
            guard let cell = doc.doc.cell(at: entry.path),
                  cell.image >= 0,
                  cell.image < doc.doc.images.count else {
                continue
            }
            let original = doc.doc.images[cell.image]
            guard original.format != format else { continue }
            let converted: TreeSheetsCore.Picture
            if let cached = convertedByIndex[cell.image] {
                converted = cached
            } else {
                let encoded = try TreeSheetsImageResampler.convertPicture(original, to: format)
                convertedByIndex[cell.image] = encoded
                converted = encoded
            }
            updates.append((entry.path, converted))
        }
        guard !updates.isEmpty else {
            // `upstream/src/document.h:3723`: zero undo snapshot and zero dirty bit when nothing converted.
            statusMessage = localization.tr("No image found to convert")
            return
        }
        doc.change {
            for item in updates {
                let idx = TreeSheetsPictures.pictureIndex(in: &doc.doc, picture: item.picture)
                doc.doc.root.modifyCell(at: item.path) { $0.image = idx }
            }
        }
        // `upstream/src/document.h:3726-3728`
        statusMessage = (format == .jpeg)
            ? localization.tr("Images in selected cells have been converted to JPEG format.")
            : localization.tr("Images in selected cells have been converted to PNG format.")
    }

    /// Mirrors `Document::OpenFile` (`upstream/src/document.h:1274-1278`):
    /// resolves relative paths against the current document's directory (with `docs/` bundle fallback)
    /// and opens `.cts` documents in-app or other existing files via `NSWorkspace`.
    @discardableResult
    func openLocalFileTarget(_ rawTarget: String, in doc: SheetDocument) -> Bool {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if trimmed.hasPrefix("docs/") {
            let base = (trimmed as NSString).lastPathComponent
            if let docURL = AppResources.docFileURL(named: base) {
                lastOpenedLinks.append(docURL.absoluteString)
                return launchConfig.headless ? true : NSWorkspace.shared.open(docURL)
            }
        }

        guard let resolvedURL = TreeSheetsRichText.resolveLocalFileURL(trimmed, relativeTo: doc.fileURL) else {
            return false
        }
        guard FileManager.default.fileExists(atPath: resolvedURL.path) else {
            return false
        }
        lastOpenedLinks.append(resolvedURL.absoluteString)
        if resolvedURL.pathExtension.lowercased() == "cts" {
            return (try? openDocument(at: resolvedURL)) != nil
        }
        return launchConfig.headless ? true : NSWorkspace.shared.open(resolvedURL)
    }

    /// Mirrors `A_BROWSE` plain-text fallback (`upstream/src/document.h:3748`):
    /// launches URLs with a scheme or embedded URL in the default browser, falling back to an existing local file.
    @discardableResult
    private func openBrowserOrFileTarget(_ rawTarget: String, in doc: SheetDocument) -> Bool {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if let url = TreeSheetsRichText.extractURL(from: trimmed) {
            if url.isFileURL {
                return openLocalFileTarget(url.path, in: doc)
            }
            lastOpenedLinks.append(url.absoluteString)
            return launchConfig.headless ? true : NSWorkspace.shared.open(url)
        }
        return openLocalFileTarget(trimmed, in: doc)
    }

    /// Mirrors `Document::FollowLink` (`upstream/src/document.h:1282-1293`):
    /// jumps to the nearest matching cell for internal links, or opens URLs / local files relative to `doc.fileURL`.
    /// Commits a hyperlink edit matching `Document::Action(A_HYPERLINK)` (`upstream/src/document.h:3916-3926`):
    /// trims whitespace, applies `[from, to)` preserving inline editing if active, normalizes runs/links,
    /// and sets `"No matching cell found!"` when an internal non-empty target has no matching cell.
    @discardableResult
    func commitHyperlink(target rawTarget: String, internalLink: Bool) throws -> Bool {
        guard let doc = activeDocument else {
            throw TreeSheetsError.missingSelection
        }
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        let applied = try doc.applyHyperlink(target: trimmed, internalLink: internalLink)
        guard applied else {
            statusMessage = localization.tr("No text in this cell.")
            return false
        }
        if internalLink && !trimmed.isEmpty && doc.findLinkTarget(trimmed, variables: variables(for: doc)) == nil {
            statusMessage = localization.tr("No matching cell found!")
        } else {
            statusMessage = ""
        }
        syncLinkedViews(from: doc)
        bumpRevision()
        return true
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
                statusMessage = localization.tr("No matching cell found!")
            }
            bumpRevision()
            return
        }

        let opened: Bool
        if TreeSheetsRichText.hasURLScheme(trimmed) {
            if let url = URL(string: trimmed) {
                if url.isFileURL {
                    opened = openLocalFileTarget(url.path, in: doc)
                } else {
                    lastOpenedLinks.append(url.absoluteString)
                    opened = launchConfig.headless ? true : NSWorkspace.shared.open(url)
                }
            } else {
                opened = false
            }
        } else {
            opened = openLocalFileTarget(trimmed, in: doc)
        }
        if !opened {
            statusMessage = localization.tr("The link could not be opened.")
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
            let fh = try FileHandle(forWritingTo: tempURL)
            do {
                try fh.synchronize()
                try fh.close()
            } catch {
                try? fh.close()
                throw error
            }
            let rc = tempURL.path.withCString { srcPtr in
                url.path.withCString { dstPtr in
                    Darwin.rename(srcPtr, dstPtr)
                }
            }
            if rc != 0 {
                let err = errno
                try? fm.removeItem(at: tempURL)
                let msg = String(cString: strerror(err))
                throw TreeSheetsError.corruptedFile("Cannot write \(url.lastPathComponent): \(msg)")
            }
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    // MARK: - Zero-Bridge GitHub Releases Self-Updater (`AppUpdater.swift`)

    private func scheduleSilentStartupUpdateCheck() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !self.launchConfig.headless else { return }
            self.checkForUpdates(silent: true)
        }
    }

    func checkForUpdates(silent: Bool = false) {
        if case .downloading = updateState { return }
        updateTask?.cancel()
        if !silent {
            updateState = .checking
            bumpRevision()
        }
        updateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if let info = try await AppUpdater.checkForUpdates() {
                    if !silent {
                        self.dismissedUpdateVersion = nil
                    }
                    self.updateState = .available(info)
                    self.statusMessage = self.localization.tr("Update available: v%s")
                        .replacingOccurrences(of: "%s", with: info.version)
                } else if !silent {
                    self.updateState = .upToDate
                    self.statusMessage = self.localization.tr("You're up to date (v%s).")
                        .replacingOccurrences(of: "%s", with: AppUpdater.currentVersion)
                }
            } catch {
                if !silent {
                    self.updateState = .failed(error.localizedDescription)
                    self.statusMessage = self.localization.tr("Update check failed: %s")
                        .replacingOccurrences(of: "%s", with: error.localizedDescription)
                }
            }
            self.bumpRevision()
        }
    }

    func dismissUpdateBanner() {
        if case .available(let info) = updateState {
            dismissedUpdateVersion = info.version
            bumpRevision()
        }
    }

    func installAvailableUpdate() {
        guard case .available(let info) = updateState else { return }
        updateTask?.cancel()
        updateState = .downloading(
            localization.tr("Downloading v%s…").replacingOccurrences(of: "%s", with: info.version)
        )
        bumpRevision()
        updateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                self.saveSession()
                try await AppUpdater.downloadAndInstall(info)
                self.updateState = .downloading(self.localization.tr("Installing and restarting…"))
                self.bumpRevision()
                NSApp.terminate(nil)
            } catch {
                self.updateState = .failed(error.localizedDescription)
                self.statusMessage = self.localization.tr("Update failed: %s")
                    .replacingOccurrences(of: "%s", with: error.localizedDescription)
                self.bumpRevision()
            }
        }
    }

    /// Builds localized About dialog metadata matching `upstream/src/document.h:2619-2642`.
    func aboutInfo() -> TreeSheetsAboutInfo {
        TreeSheetsAboutInfo(
            name: "TreeSheets",
            version: TreeSheetsAboutInfo.appVersion,
            copyright: "(C) 2026 Wouter van Oortmerssen and Tobias Predel",
            tagline: localization.tr("The Free Form Hierarchical Information Organizer"),
            usesLabel: localization.tr("Uses"),
            libraries: [
                "Swift + Apple Metal (Native macOS)",
                "Lobster (Apache License 2.0)",
                "Monocypher (BSD 2-Clause License)",
                "libunibreak (zlib License)"
            ],
            iconsAttributionHeader: localization.tr("Some icons are based on vscode-icons by Microsoft (CC BY 4.0):"),
            iconsSourceURL: "https://github.com/microsoft/vscode-icons",
            iconsLicenseURL: "https://creativecommons.org/licenses/by/4.0/"
        )
    }
}

// MARK: - Native Vector PDF Print View (`NSPrintOperation`, single- & multi-page)

private final class VectorPDFPrintView: NSView {
    private let pdfDocument: CGPDFDocument
    private let pageSize: CGSize

    init(frame frameRect: NSRect, pdfDocument: CGPDFDocument, pageSize: CGSize) {
        self.pdfDocument = pdfDocument
        self.pageSize = pageSize
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func knowsPageRange(_ range: NSRangePointer) -> Bool {
        range.pointee = NSRange(location: 1, length: max(1, pdfDocument.numberOfPages))
        return true
    }

    override func rectForPage(_ page: Int) -> NSRect {
        let zeroBased = max(0, page - 1)
        return NSRect(
            x: 0.0,
            y: CGFloat(zeroBased) * pageSize.height,
            width: pageSize.width,
            height: pageSize.height
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let pageCount = max(1, pdfDocument.numberOfPages)
        for pageNum in 1...pageCount {
            let pageRect = rectForPage(pageNum)
            guard dirtyRect.intersects(pageRect), let pdfPage = pdfDocument.page(at: pageNum) else {
                continue
            }
            ctx.saveGState()
            ctx.translateBy(x: pageRect.minX, y: pageRect.maxY)
            ctx.scaleBy(x: 1.0, y: -1.0)
            ctx.drawPDFPage(pdfPage)
            ctx.restoreGState()
        }
    }
}
