import Darwin
import Foundation
import TreeSheetsCore
import TreeSheetsMetal

// MARK: - TreeSheetsPluginKit: Drop-In Lobster Command / Script Plugins

/// JSON manifest schema for drop-in `"kind": "script"` Lobster command plugins.
struct ScriptPluginManifest: Codable, Sendable, Equatable {
    let kind: String?
    let id: String
    let displayName: String
    let description: String?
    let scriptFile: String
    let version: String?
    let author: String?

    init(
        kind: String? = "script",
        id: String,
        displayName: String,
        description: String? = nil,
        scriptFile: String,
        version: String? = nil,
        author: String? = nil
    ) {
        self.kind = kind
        self.id = id
        self.displayName = displayName
        self.description = description
        self.scriptFile = scriptFile
        self.version = version
        self.author = author
    }
}

/// Validated drop-in Lobster command plugin loaded from `<userDataDirectory>/plugins/`.
struct ScriptPlugin: Identifiable, Sendable, Equatable {
    let id: String
    let displayName: String
    let descriptionText: String
    let scriptFile: String
    let scriptURL: URL
    let manifestURL: URL
    let version: String
    let author: String
    let manifestLabel: String

    /// Primary editable file for a user script plugin (`.lobster` script file, falling back to manifest).
    var primaryEditableFileURL: URL {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: scriptURL.path, isDirectory: &isDir), !isDir.boolValue {
            return scriptURL.standardizedFileURL
        }
        return manifestURL.standardizedFileURL
    }
}

/// Result of scanning and loading drop-in `"kind": "script"` plugins from disk.
struct ScriptPluginLoadReport: Sendable, Equatable {
    let plugins: [ScriptPlugin]
    let errors: [String]

    init(plugins: [ScriptPlugin] = [], errors: [String] = []) {
        self.plugins = plugins
        self.errors = errors
    }

    var loadedIDs: [String] {
        plugins.map(\.id)
    }
}

/// Combined result of reloading transition (`.metal`), script (`.lobster`), and theme color-palette drop-in plugins.
struct UnifiedPluginLoadReport: Sendable, Equatable {
    let transitionReport: PluginLoadReport
    let scriptReport: ScriptPluginLoadReport
    let themeReport: ThemePluginLoadReport
    let errors: [String]

    init(
        transitionReport: PluginLoadReport = PluginLoadReport(),
        scriptReport: ScriptPluginLoadReport = ScriptPluginLoadReport(),
        themeReport: ThemePluginLoadReport = ThemePluginLoadReport(),
        errors: [String]? = nil
    ) {
        self.transitionReport = transitionReport
        self.scriptReport = scriptReport
        self.themeReport = themeReport
        self.errors = errors ?? Self.mergeErrors(
            transitionErrors: transitionReport.errors,
            scriptErrors: scriptReport.errors,
            themeErrors: themeReport.errors
        )
    }

    var totalLoadedCount: Int {
        transitionReport.loadedIDs.count + scriptReport.plugins.count + themeReport.plugins.count
    }

    var shaderErrorsByPluginID: [String: String] {
        transitionReport.shaderErrorsByPluginID
    }

    /// Merges errors from all three loaders without duplicating identical unreadable or malformed-JSON diagnostics
    /// for the same manifest file.
    private static func mergeErrors(
        transitionErrors: [String],
        scriptErrors: [String],
        themeErrors: [String]
    ) -> [String] {
        var merged: [String] = []
        var seenExact = Set<String>()
        var seenSharedManifestFailures = Set<String>()

        func sharedFailureKey(for message: String) -> String? {
            if let range = message.range(of: ": malformed JSON manifest") {
                return String(message[..<range.lowerBound]) + "|malformed"
            }
            if let range = message.range(of: ": unreadable manifest") {
                return String(message[..<range.lowerBound]) + "|unreadable"
            }
            return nil
        }

        func append(_ list: [String], recordShared: Bool) {
            for err in list {
                if let key = sharedFailureKey(for: err) {
                    if !recordShared && seenSharedManifestFailures.contains(key) {
                        continue
                    }
                    seenSharedManifestFailures.insert(key)
                }
                if seenExact.insert(err).inserted {
                    merged.append(err)
                }
            }
        }

        append(transitionErrors, recordShared: true)
        append(scriptErrors, recordShared: false)
        append(themeErrors, recordShared: false)
        return merged
    }
}

// MARK: - TreeSheetsPluginKit: Drop-In Color Palette Theme Plugins

/// Optional `#RRGGBB` CSS hex color overrides inside a `"kind": "theme"` plugin manifest.
struct ThemePluginColorsManifest: Codable, Sendable, Equatable {
    let cursorColor: String?
    let hoverShadowColor: String?
    let searchColor: String?
    let linkColor: String?
    let operationColor: String?
    let varAssignColor: String?
    let varReadColor: String?
    let viewColor: String?
    let customColor: String?
}

/// JSON manifest schema for drop-in `"kind": "theme"` color-palette plugins.
struct ThemePluginManifest: Codable, Sendable, Equatable {
    let kind: String?
    let id: String
    let displayName: String
    let description: String?
    let version: String?
    let author: String?
    let colors: ThemePluginColorsManifest?
}

/// Built-in or drop-in user color palette theme.
struct ThemePlugin: Identifiable, Sendable, Equatable {
    static let classicID = "classic"
    static let warmPaperID = "warmPaper"
    static let nordicSlateID = "nordicSlate"

    /// Protected built-in theme IDs that user manifests cannot overwrite.
    static let builtInThemeIDs: Set<String> = [
        classicID,
        warmPaperID,
        nordicSlateID
    ]

    let id: String
    let displayName: String
    let descriptionText: String
    let colors: ColorPreferencesDraft
    let isBuiltIn: Bool
    let version: String
    let author: String
    let manifestLabel: String
    let manifestURL: URL?

    /// Primary editable file for a user theme plugin (`.tsplugin.json` manifest), or `nil` for built-in themes.
    var primaryEditableFileURL: URL? {
        guard !isBuiltIn else { return nil }
        return manifestURL?.standardizedFileURL
    }

    /// Compact 5-color swatch dots displayed in the Plugins Manager card.
    var previewSwatches: [UInt32] {
        [
            colors.cursorColor,
            colors.linkColor,
            colors.searchColor,
            colors.operationColor,
            colors.viewColor
        ]
    }

    private static func hex(_ css: String, fallback: UInt32) -> UInt32 {
        TreeSheetsColor.fromCSSHex(css) ?? fallback
    }

    /// 3 curated built-in palettes (`Classic TreeSheets` stays untouched default unless explicitly applied!).
    static let builtInThemes: [ThemePlugin] = [
        ThemePlugin(
            id: classicID,
            displayName: "Classic TreeSheets",
            descriptionText: "Original TreeSheets system color palette matching classic defaults.",
            colors: .defaults,
            isBuiltIn: true,
            version: "",
            author: "",
            manifestLabel: "built-in",
            manifestURL: nil
        ),
        ThemePlugin(
            id: warmPaperID,
            displayName: "Warm Paper",
            descriptionText: "Gentle warm paper and ink accents crafted for comfortable long writing sessions.",
            colors: ColorPreferencesDraft(
                cursorColor: hex("#b45309", fallback: TreeSheetsConstants.defaultCursorColor),
                hoverShadowColor: hex("#a89f91", fallback: TreeSheetsConstants.defaultHoverShadowColor),
                searchColor: hex("#c2410c", fallback: TreeSheetsConstants.defaultSearchColor),
                linkColor: hex("#1d6f8a", fallback: TreeSheetsConstants.defaultLinkColor),
                operationColor: hex("#f3e8d2", fallback: TreeSheetsConstants.defaultOperationColor),
                varAssignColor: hex("#ede3d2", fallback: TreeSheetsConstants.defaultVarAssignColor),
                varReadColor: hex("#e0edf2", fallback: TreeSheetsConstants.defaultVarReadColor),
                viewColor: hex("#e4efe0", fallback: TreeSheetsConstants.defaultViewColor),
                customColor: hex("#d97706", fallback: TreeSheetsConstants.defaultCustomColor)
            ),
            isBuiltIn: true,
            version: "",
            author: "",
            manifestLabel: "built-in",
            manifestURL: nil
        ),
        ThemePlugin(
            id: nordicSlateID,
            displayName: "Nordic Slate",
            descriptionText: "Crisp Nordic blue and cool slate accents with high readability.",
            colors: ColorPreferencesDraft(
                cursorColor: hex("#2563eb", fallback: TreeSheetsConstants.defaultCursorColor),
                hoverShadowColor: hex("#7c8b9e", fallback: TreeSheetsConstants.defaultHoverShadowColor),
                searchColor: hex("#e11d48", fallback: TreeSheetsConstants.defaultSearchColor),
                linkColor: hex("#0284c7", fallback: TreeSheetsConstants.defaultLinkColor),
                operationColor: hex("#e2e8f0", fallback: TreeSheetsConstants.defaultOperationColor),
                varAssignColor: hex("#dbeafe", fallback: TreeSheetsConstants.defaultVarAssignColor),
                varReadColor: hex("#e0e7ff", fallback: TreeSheetsConstants.defaultVarReadColor),
                viewColor: hex("#d1fae5", fallback: TreeSheetsConstants.defaultViewColor),
                customColor: hex("#475569", fallback: TreeSheetsConstants.defaultCustomColor)
            ),
            isBuiltIn: true,
            version: "",
            author: "",
            manifestLabel: "built-in",
            manifestURL: nil
        )
    ]
}

/// Result of scanning and loading drop-in `"kind": "theme"` color-palette plugins from disk.
struct ThemePluginLoadReport: Sendable, Equatable {
    let plugins: [ThemePlugin]
    let errors: [String]

    init(plugins: [ThemePlugin] = [], errors: [String] = []) {
        self.plugins = plugins
        self.errors = errors
    }

    var loadedIDs: [String] {
        plugins.map(\.id)
    }
}

/// Scans `<userDataDirectory>/plugins/` for drop-in `"kind": "theme"` manifests,
/// parsing `#RRGGBB` CSS hex into native TreeSheets `0xBBGGRR` colors with partial-override inheritance.
enum ThemePluginLoader {
    static func reload(from directory: URL) -> ThemePluginLoadReport {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
            return ThemePluginLoadReport()
        }

        let manifestURLs = HierarchyTransitionPluginLoader.discoverManifestURLs(in: directory)
        var loaded: [ThemePlugin] = []
        var seenIDs = Set<String>()
        var errors: [String] = []

        for manifestURL in manifestURLs {
            let label = relativeLabel(for: manifestURL, under: directory)
            let data: Data
            do {
                data = try Data(contentsOf: manifestURL)
            } catch {
                errors.append("\(label): unreadable manifest (\(error.localizedDescription))")
                continue
            }

            let rawJSONObject: Any
            do {
                rawJSONObject = try JSONSerialization.jsonObject(with: data, options: [])
            } catch {
                errors.append("\(label): malformed JSON manifest (\(error.localizedDescription))")
                continue
            }
            guard let rawDict = rawJSONObject as? [String: Any] else {
                errors.append("\(label): malformed JSON manifest (expected JSON object).")
                continue
            }

            // Cleanly ignore non-theme manifests (handled by transition & script loaders).
            let rawKind = (rawDict["kind"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard rawKind == "theme" else {
                continue
            }

            let manifest: ThemePluginManifest
            do {
                manifest = try JSONDecoder().decode(ThemePluginManifest.self, from: data)
            } catch {
                errors.append("\(label): malformed theme plugin manifest (\(error.localizedDescription))")
                continue
            }

            let pluginID = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pluginID.isEmpty else {
                errors.append("\(label): theme plugin 'id' must not be empty.")
                continue
            }

            guard !ThemePlugin.builtInThemeIDs.contains(pluginID) else {
                errors.append("\(label): theme plugin ID '\(pluginID)' is reserved for a built-in theme.")
                continue
            }

            guard seenIDs.insert(pluginID).inserted else {
                errors.append("\(label): duplicate theme plugin ID '\(pluginID)'.")
                continue
            }

            let displayName = manifest.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !displayName.isEmpty else {
                errors.append("\(label): theme plugin '\(pluginID)' must specify a non-empty 'displayName'.")
                continue
            }

            guard let rawColors = manifest.colors else {
                errors.append("\(label): theme plugin '\(pluginID)' must specify a 'colors' object.")
                continue
            }

            var parseErrors: [String] = []
            func resolveColor(_ hexString: String?, key: String, fallback: UInt32) -> UInt32 {
                guard let rawHex = hexString else {
                    return fallback
                }
                let trimmed = rawHex.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, let parsed = TreeSheetsColor.fromCSSHex(trimmed) else {
                    parseErrors.append("invalid hex color '\(rawHex)' for '\(key)' (expected #RRGGBB)")
                    return fallback
                }
                return parsed
            }

            let draft = ColorPreferencesDraft(
                cursorColor: resolveColor(rawColors.cursorColor, key: "cursorColor", fallback: TreeSheetsConstants.defaultCursorColor),
                hoverShadowColor: resolveColor(rawColors.hoverShadowColor, key: "hoverShadowColor", fallback: TreeSheetsConstants.defaultHoverShadowColor),
                searchColor: resolveColor(rawColors.searchColor, key: "searchColor", fallback: TreeSheetsConstants.defaultSearchColor),
                linkColor: resolveColor(rawColors.linkColor, key: "linkColor", fallback: TreeSheetsConstants.defaultLinkColor),
                operationColor: resolveColor(rawColors.operationColor, key: "operationColor", fallback: TreeSheetsConstants.defaultOperationColor),
                varAssignColor: resolveColor(rawColors.varAssignColor, key: "varAssignColor", fallback: TreeSheetsConstants.defaultVarAssignColor),
                varReadColor: resolveColor(rawColors.varReadColor, key: "varReadColor", fallback: TreeSheetsConstants.defaultVarReadColor),
                viewColor: resolveColor(rawColors.viewColor, key: "viewColor", fallback: TreeSheetsConstants.defaultViewColor),
                customColor: resolveColor(rawColors.customColor, key: "customColor", fallback: TreeSheetsConstants.defaultCustomColor)
            )

            if !parseErrors.isEmpty {
                errors.append("\(label): theme plugin '\(pluginID)' has \(parseErrors.joined(separator: "; ")).")
                continue
            }

            let description = (manifest.description?.trimmingCharacters(in: .whitespacesAndNewlines))
                .flatMap { $0.isEmpty ? nil : $0 }
                ?? "User color palette theme (\(label))."
            let version = manifest.version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let author = manifest.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            loaded.append(
                ThemePlugin(
                    id: pluginID,
                    displayName: displayName,
                    descriptionText: description,
                    colors: draft,
                    isBuiltIn: false,
                    version: version,
                    author: author,
                    manifestLabel: label,
                    manifestURL: manifestURL.standardizedFileURL
                )
            )
        }

        return ThemePluginLoadReport(plugins: loaded, errors: errors)
    }

    private static func relativeLabel(for url: URL, under directory: URL) -> String {
        let dirPath = directory.standardizedFileURL.path
        let filePath = url.standardizedFileURL.path
        let prefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        if filePath.hasPrefix(prefix) {
            return String(filePath.dropFirst(prefix.count))
        }
        return url.lastPathComponent
    }
}

// MARK: - Starter Sample Plugin Installer (`INSTALLSTARTERPLUGINS`)

struct StarterPluginsInstallReport: Sendable, Equatable {
    let directoryURL: URL
    let createdFiles: [String]
    let skippedFiles: [String]
}

/// Non-destructively installs 3 ready-to-edit starter sample bundles inside `<pluginsDir>/starter-examples/`:
/// 1. `starter-ripple-transition/` (custom `.metal` shader transition)
/// 2. `starter-wordcount-script/` (working `.lobster` command plugin)
/// 3. `starter-warm-theme/` (`"kind": "theme"` color palette plugin)
/// Existing files are never overwritten so user customizations remain intact.
enum StarterPluginInstaller {
    static let starterExamplesFolderName = "starter-examples"
    static let starterRipplePluginID = "starterRipple"
    static let starterWordCountPluginID = "starterWordCount"
    static let starterWarmThemePluginID = "starterSolarizedPaper"

    static let starterRippleManifestJSON: String = """
    {
      "kind": "transition",
      "id": "starterRipple",
      "displayName": "Starter Water Ripple",
      "description": "Sample custom Metal shader transition creating concentric ripples from the focused cell.",
      "duration": 0.38,
      "basePreset": "spatialGather",
      "shaderFile": "ripple.metal",
      "fragmentFunction": "\(HierarchyTransitionPluginLoader.starterRippleFragmentFunctionName)"
    }
    """

    static let starterWordCountManifestJSON: String = """
    {
      "kind": "script",
      "id": "starterWordCount",
      "displayName": "Starter Sheet Word Count",
      "description": "Counts words and non-empty cells across the active sheet and reports them in the status bar.",
      "scriptFile": "wordcount.lobster",
      "version": "1.0.0",
      "author": "TreeSheets Starter Kit"
    }
    """

    static let starterWordCountLobsterCode: String = """
    // TreeSheetsPluginKit Starter Script — Sheet Word Count
    // Edit this file and click "Reload Plugins" inside TreeSheets to customize!

    import std

    var words = 0
    var non_empty_cells = 0

    def count_words_in(s) -> int:
        var count = 0
        var in_word = false
        for(s.length) i:
            let ch = s[i]
            let is_space = ch == ' ' or ch == '\\t' or ch == '\\n' or ch == '\\r'
            if is_space:
                in_word = false
            else:
                if not in_word:
                    count++
                    in_word = true
        return count

    def walk_cell() -> void:
        let text = ts.get_text()
        let w = count_words_in(text)
        if w > 0:
            non_empty_cells++
            words += w
        for(ts.num_children()) i:
            ts.goto_child(i)
            walk_cell()
            ts.goto_parent()

    ts.goto_root()
    walk_cell()
    ts.set_status_message("Sheet word count: {words} word(s) across {non_empty_cells} cell(s)")
    """

    static let starterWarmThemeManifestJSON: String = """
    {
      "kind": "theme",
      "id": "starterSolarizedPaper",
      "displayName": "Starter Solarized Paper",
      "description": "Sample drop-in theme plugin with a warm eye-friendly color palette.",
      "version": "1.0.0",
      "author": "TreeSheets Starter Kit",
      "colors": {
        "cursorColor": "#1d4ed8",
        "hoverShadowColor": "#93a1a1",
        "searchColor": "#dc322f",
        "linkColor": "#268bd2",
        "operationColor": "#eee8d5",
        "varAssignColor": "#f4ecd8",
        "varReadColor": "#e3f2fd",
        "viewColor": "#e8f5e9",
        "customColor": "#b58900"
      }
    }
    """

    @discardableResult
    static func install(into pluginsDirectory: URL) -> StarterPluginsInstallReport {
        let fm = FileManager.default
        let baseDir = pluginsDirectory.standardizedFileURL
        try? fm.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let readmeURL = baseDir.appendingPathComponent("README.txt")
        if !fm.fileExists(atPath: readmeURL.path) {
            try? Data(HierarchyTransitionPluginLoader.readmeTemplate.utf8).write(to: readmeURL, options: .atomic)
        }

        let starterRoot = baseDir.appendingPathComponent(starterExamplesFolderName, isDirectory: true)
        let files: [(relativePath: String, content: String)] = [
            (
                "starter-ripple-transition/manifest.tsplugin.json",
                starterRippleManifestJSON + "\n"
            ),
            (
                "starter-ripple-transition/ripple.metal",
                HierarchyTransitionPluginLoader.starterRippleShaderMSL + "\n"
            ),
            (
                "starter-wordcount-script/manifest.tsplugin.json",
                starterWordCountManifestJSON + "\n"
            ),
            (
                "starter-wordcount-script/wordcount.lobster",
                starterWordCountLobsterCode + "\n"
            ),
            (
                "starter-warm-theme/manifest.tsplugin.json",
                starterWarmThemeManifestJSON + "\n"
            )
        ]

        var created: [String] = []
        var skipped: [String] = []

        for entry in files {
            let destURL = starterRoot.appendingPathComponent(entry.relativePath)
            let parentDir = destURL.deletingLastPathComponent()
            try? fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            let relFromPlugins = "\(starterExamplesFolderName)/\(entry.relativePath)"
            if fm.fileExists(atPath: destURL.path) {
                skipped.append(relFromPlugins)
            } else {
                do {
                    try Data(entry.content.utf8).write(to: destURL, options: .atomic)
                    created.append(relFromPlugins)
                } catch {
                    // Best-effort write; skipped list remains strictly for pre-existing files.
                }
            }
        }

        return StarterPluginsInstallReport(
            directoryURL: starterRoot,
            createdFiles: created,
            skippedFiles: skipped
        )
    }
}

/// Scans a user `plugins/` directory for drop-in `"kind": "script"` manifests (`*.tsplugin.json`,
/// `<subfolder>/manifest.tsplugin.json`, `<subfolder>/plugin.json`) with lexical + symlink containment.
enum ScriptPluginLoader {
    static func reload(from directory: URL) -> ScriptPluginLoadReport {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
            return ScriptPluginLoadReport()
        }

        let manifestURLs = HierarchyTransitionPluginLoader.discoverManifestURLs(in: directory)
        var loaded: [ScriptPlugin] = []
        var seenIDs = Set<String>()
        var errors: [String] = []

        for manifestURL in manifestURLs {
            let label = relativeLabel(for: manifestURL, under: directory)
            let data: Data
            do {
                data = try Data(contentsOf: manifestURL)
            } catch {
                errors.append("\(label): unreadable manifest (\(error.localizedDescription))")
                continue
            }

            let rawJSONObject: Any
            do {
                rawJSONObject = try JSONSerialization.jsonObject(with: data, options: [])
            } catch {
                errors.append("\(label): malformed JSON manifest (\(error.localizedDescription))")
                continue
            }
            guard let rawDict = rawJSONObject as? [String: Any] else {
                errors.append("\(label): malformed JSON manifest (expected JSON object).")
                continue
            }

            // Cleanly ignore `"kind": "transition"` or omitted `"kind"` manifests (handled by `HierarchyTransitionPluginLoader`).
            let rawKind = (rawDict["kind"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard rawKind == "script" else {
                continue
            }

            let manifest: ScriptPluginManifest
            do {
                manifest = try JSONDecoder().decode(ScriptPluginManifest.self, from: data)
            } catch {
                errors.append("\(label): malformed script plugin manifest (\(error.localizedDescription))")
                continue
            }

            let pluginID = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pluginID.isEmpty else {
                errors.append("\(label): script plugin 'id' must not be empty.")
                continue
            }

            guard seenIDs.insert(pluginID).inserted else {
                errors.append("\(label): duplicate script plugin ID '\(pluginID)'.")
                continue
            }

            let displayName = manifest.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !displayName.isEmpty else {
                errors.append("\(label): script plugin '\(pluginID)' must specify a non-empty 'displayName'.")
                continue
            }

            let scriptRel = manifest.scriptFile.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !scriptRel.isEmpty else {
                errors.append("\(label): script plugin '\(pluginID)' has empty 'scriptFile'.")
                continue
            }
            guard scriptRel.lowercased().hasSuffix(".lobster") else {
                errors.append("\(label): script plugin '\(pluginID)' scriptFile '\(scriptRel)' must be a .lobster file.")
                continue
            }

            switch resolveContainedScriptURL(relativeScriptFile: scriptRel, manifestURL: manifestURL) {
            case .failure(let reason):
                errors.append("\(label): \(reason)")
                continue
            case .success(let scriptURL):
                var scriptIsDir: ObjCBool = false
                guard fm.fileExists(atPath: scriptURL.path, isDirectory: &scriptIsDir),
                      !scriptIsDir.boolValue,
                      fm.isReadableFile(atPath: scriptURL.path) else {
                    errors.append("\(label): script file '\(scriptRel)' does not exist or is unreadable.")
                    continue
                }
                do {
                    let source = try String(contentsOf: scriptURL, encoding: .utf8)
                    if source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        errors.append("\(label): script file '\(scriptRel)' is empty.")
                        continue
                    }
                } catch {
                    errors.append("\(label): failed reading script file '\(scriptRel)' (\(error.localizedDescription)).")
                    continue
                }

                let description = (manifest.description?.trimmingCharacters(in: .whitespacesAndNewlines))
                    .flatMap { $0.isEmpty ? nil : $0 }
                    ?? "User Lobster script plugin (\(label))."
                let version = manifest.version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let author = manifest.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                loaded.append(
                    ScriptPlugin(
                        id: pluginID,
                        displayName: displayName,
                        descriptionText: description,
                        scriptFile: scriptRel,
                        scriptURL: scriptURL,
                        manifestURL: manifestURL.standardizedFileURL,
                        version: version,
                        author: author,
                        manifestLabel: label
                    )
                )
            }
        }

        return ScriptPluginLoadReport(plugins: loaded, errors: errors)
    }

    private static func relativeLabel(for url: URL, under directory: URL) -> String {
        let dirPath = directory.standardizedFileURL.path
        let filePath = url.standardizedFileURL.path
        let prefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        if filePath.hasPrefix(prefix) {
            return String(filePath.dropFirst(prefix.count))
        }
        return url.lastPathComponent
    }

    private enum ScriptPathError: Error, CustomStringConvertible {
        case invalid(String)

        var description: String {
            switch self {
            case .invalid(let msg): return msg
            }
        }
    }

    /// Verifies that `relativeScriptFile` resolves strictly inside the plugin's directory via
    /// both lexical `.standardizedFileURL` and symlink-resolved `.resolvingSymlinksInPath().standardizedFileURL`
    /// (plus direct symlink destination validation for dangling symlinks).
    private static func resolveContainedScriptURL(
        relativeScriptFile: String,
        manifestURL: URL
    ) -> Result<URL, ScriptPathError> {
        if (relativeScriptFile as NSString).isAbsolutePath
            || relativeScriptFile.hasPrefix("/")
            || relativeScriptFile.hasPrefix("~") {
            return .failure(.invalid("path traversal rejected: scriptFile '\(relativeScriptFile)' must be relative to the plugin directory."))
        }

        let pluginDirStd = manifestURL.deletingLastPathComponent().standardizedFileURL
        let candidateStd = pluginDirStd.appendingPathComponent(relativeScriptFile).standardizedFileURL
        guard isStrictlyInside(candidate: candidateStd, directory: pluginDirStd) else {
            return .failure(.invalid("path traversal rejected: scriptFile '\(relativeScriptFile)' escapes plugin directory."))
        }

        let pluginDirReal = pluginDirStd.resolvingSymlinksInPath().standardizedFileURL
        let candidateReal = candidateStd.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictlyInside(candidate: candidateReal, directory: pluginDirReal) else {
            return .failure(.invalid("path traversal rejected: symlinked scriptFile '\(relativeScriptFile)' escapes plugin directory."))
        }

        // Also catch dangling symlinks whose destination points outside the plugin directory.
        let fm = FileManager.default
        if let symDest = try? fm.destinationOfSymbolicLink(atPath: candidateStd.path) {
            let resolvedDest: URL
            if (symDest as NSString).isAbsolutePath {
                resolvedDest = URL(fileURLWithPath: symDest).standardizedFileURL
            } else {
                resolvedDest = candidateStd.deletingLastPathComponent().appendingPathComponent(symDest).standardizedFileURL
            }
            let resolvedDestReal = resolvedDest.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(candidate: resolvedDestReal, directory: pluginDirReal) else {
                return .failure(.invalid("path traversal rejected: symlinked scriptFile '\(relativeScriptFile)' escapes plugin directory."))
            }
        }

        return .success(candidateStd)
    }

    private static func isStrictlyInside(candidate: URL, directory: URL) -> Bool {
        let dirPath = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        let candPath = candidate.path
        return candPath.hasPrefix(dirPath) && candPath.count > dirPath.count
    }
}

/// Unified loader coordinating `HierarchyTransitionPluginLoader`, `ScriptPluginLoader`, and `ThemePluginLoader`.
enum UnifiedPluginManager {
    @discardableResult
    static func reloadAll(
        from directory: URL,
        transitionRegistry: HierarchyTransitionRegistry = .shared
    ) -> UnifiedPluginLoadReport {
        let transitionReport = HierarchyTransitionPluginLoader.reload(
            from: directory,
            into: transitionRegistry
        )
        let scriptReport = ScriptPluginLoader.reload(from: directory)
        let themeReport = ThemePluginLoader.reload(from: directory)
        return UnifiedPluginLoadReport(
            transitionReport: transitionReport,
            scriptReport: scriptReport,
            themeReport: themeReport
        )
    }
}

/// Plugin source-file resolution helpers with symlink-safe containment inside `<userDataDirectory>/plugins/`.
enum PluginManager {
    /// Resolves the primary editable source file strictly inside `pluginsDirectory` for a user plugin:
    /// - `.transition`: symlink-safe contained `.metal` shader file if present, otherwise its manifest URL.
    /// - `.script`: symlink-safe contained `.lobster` script file if present, otherwise its manifest URL.
    /// - `.theme`: its `.tsplugin.json` manifest URL.
    /// - Built-in plugins or files escaping `pluginsDirectory` return `nil`.
    static func primaryEditableFileURL(
        for pluginID: String,
        kind: UserPluginKind,
        pluginsDirectory: URL,
        transitionRegistry: HierarchyTransitionRegistry = .shared,
        scriptPlugins: [ScriptPlugin] = [],
        themePlugins: [ThemePlugin] = []
    ) -> URL? {
        let trimmedID = pluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return nil }

        let fm = FileManager.default
        let pluginsRootStd = pluginsDirectory.standardizedFileURL
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: pluginsRootStd.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            return nil
        }
        let pluginsRootReal = pluginsRootStd.resolvingSymlinksInPath().standardizedFileURL

        switch kind {
        case .transition:
            guard !HierarchyTransitionRegistry.builtInPluginIDs.contains(trimmedID),
                  let manifestURL = transitionRegistry.userPluginManifestURL(for: trimmedID) else {
                return nil
            }
            let manifestStd = manifestURL.standardizedFileURL
            guard isContainedRegularFile(
                manifestStd,
                insideStd: pluginsRootStd,
                insideReal: pluginsRootReal,
                fm: fm
            ) else {
                return nil
            }
            if let data = try? Data(contentsOf: manifestStd),
               let rawDict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any],
               let rawShader = (rawDict["shaderFile"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawShader.isEmpty,
               !(rawShader as NSString).isAbsolutePath,
               !rawShader.hasPrefix("/"),
               !rawShader.hasPrefix("~"),
               !rawShader.contains("\\") {
                let pluginDirStd = manifestStd.deletingLastPathComponent().standardizedFileURL
                let pluginDirReal = pluginDirStd.resolvingSymlinksInPath().standardizedFileURL
                let shaderCand = pluginDirStd.appendingPathComponent(rawShader).standardizedFileURL
                if isContainedRegularFile(shaderCand, insideStd: pluginDirStd, insideReal: pluginDirReal, fm: fm),
                   isContainedRegularFile(shaderCand, insideStd: pluginsRootStd, insideReal: pluginsRootReal, fm: fm) {
                    return shaderCand
                }
            }
            return manifestStd

        case .script:
            guard let script = scriptPlugins.first(where: { $0.id == trimmedID }) else {
                return nil
            }
            let scriptStd = script.scriptURL.standardizedFileURL
            if isContainedRegularFile(scriptStd, insideStd: pluginsRootStd, insideReal: pluginsRootReal, fm: fm) {
                return scriptStd
            }
            let manifestStd = script.manifestURL.standardizedFileURL
            if isContainedRegularFile(manifestStd, insideStd: pluginsRootStd, insideReal: pluginsRootReal, fm: fm) {
                return manifestStd
            }
            return nil

        case .theme:
            guard !ThemePlugin.builtInThemeIDs.contains(trimmedID),
                  let theme = themePlugins.first(where: { $0.id == trimmedID && !$0.isBuiltIn }),
                  let manifestURL = theme.manifestURL else {
                return nil
            }
            let manifestStd = manifestURL.standardizedFileURL
            guard isContainedRegularFile(
                manifestStd,
                insideStd: pluginsRootStd,
                insideReal: pluginsRootReal,
                fm: fm
            ) else {
                return nil
            }
            return manifestStd
        }
    }

    private static func isContainedRegularFile(
        _ candidateStd: URL,
        insideStd: URL,
        insideReal: URL,
        fm: FileManager
    ) -> Bool {
        guard isStrictlyInside(candidate: candidateStd, directory: insideStd) else {
            return false
        }
        if let symDest = try? fm.destinationOfSymbolicLink(atPath: candidateStd.path) {
            let resolvedDest: URL
            if (symDest as NSString).isAbsolutePath {
                resolvedDest = URL(fileURLWithPath: symDest).standardizedFileURL
            } else {
                resolvedDest = candidateStd.deletingLastPathComponent().appendingPathComponent(symDest).standardizedFileURL
            }
            let resolvedDestReal = resolvedDest.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(candidate: resolvedDestReal, directory: insideReal) else {
                return false
            }
        }
        let candidateReal = candidateStd.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictlyInside(candidate: candidateReal, directory: insideReal) else {
            return false
        }
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: candidateStd.path, isDirectory: &isDir) && !isDir.boolValue
    }

    private static func isStrictlyInside(candidate: URL, directory: URL) -> Bool {
        let dirPath = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        let candPath = candidate.path
        return candPath.hasPrefix(dirPath) && candPath.count > dirPath.count
    }
}

// MARK: - 1-Click Plugin Bundle Importer (`INSTALLPLUGIN` & Drag-and-Drop)

enum PluginKind: String, CaseIterable, Identifiable, Sendable, Equatable {
    case transition
    case script
    case theme

    var id: String { rawValue }
}

typealias UserPluginKind = PluginKind

struct InstalledPluginResult: Sendable, Equatable {
    let kind: PluginKind
    let id: String
    let displayName: String
    let destinationDirectory: URL
    let manifestURL: URL
    let copiedFiles: [String]
    let didOverwriteExisting: Bool
}

typealias PluginBundleImportResult = InstalledPluginResult

struct PluginPackRestoreReport: Sendable, Equatable {
    let restoredPlugins: [PluginBundleImportResult]
    let upgradedCount: Int
    let installedCount: Int
}

enum PluginBundleImportError: LocalizedError, Equatable {
    case sourceNotFound(String)
    case noManifestInDirectory(String)
    case multipleManifestsInDirectory(String)
    case duplicatePluginID(String)
    case unsupportedFileType(String)
    case unreadableManifest(String)
    case malformedManifest(String)
    case unsupportedKind(String)
    case invalidPluginID(String)
    case reservedBuiltInID(String)
    case missingDisplayName(String)
    case pathTraversalRejected(String)
    case missingReferencedFile(String)
    case invalidThemeColors(String)
    case invalidTransitionDuration(String)
    case invalidArchive(String)
    case copyFailed(String)

    var errorDescription: String? {
        switch self {
        case .sourceNotFound(let msg),
             .noManifestInDirectory(let msg),
             .multipleManifestsInDirectory(let msg),
             .duplicatePluginID(let msg),
             .unsupportedFileType(let msg),
             .unreadableManifest(let msg),
             .malformedManifest(let msg),
             .unsupportedKind(let msg),
             .invalidPluginID(let msg),
             .reservedBuiltInID(let msg),
             .missingDisplayName(let msg),
             .pathTraversalRejected(let msg),
             .missingReferencedFile(let msg),
             .invalidThemeColors(let msg),
             .invalidTransitionDuration(let msg),
             .invalidArchive(let msg),
             .copyFailed(let msg):
            return msg
        }
    }
}

/// Validates and atomically installs a `.tsplugin.zip` / `.zip` plugin archive, multi-plugin backup
/// `.zip` pack, standalone `.tsplugin.json` manifest (+ referenced sibling `.metal` / `.lobster` file),
/// or a plugin bundle directory into `<pluginsDir>/<sanitized-id>/`.
enum PluginBundleImporter {
    static let maxArchiveEntryCount: Int = 256
    static let maxArchiveUncompressedBytes: UInt64 = 32 * 1024 * 1024
    static let backupPackFolderName: String = "treesheets-plugins-backup"

    /// Performs a read-only, zero-extraction Central Directory scan to determine whether `archiveURL`
    /// is a valid ZIP archive containing at least one TreeSheets plugin manifest entry
    /// (`manifest.tsplugin.json`, `plugin.json`, or `*.tsplugin.json`).
    static func archiveContainsPluginManifest(at archiveURL: URL) -> Bool {
        guard let entries = try? inspectZipCentralDirectory(at: archiveURL, enforceSecurity: false) else {
            return false
        }
        return entries.contains { entry in
            isManifestZipEntry(entry.name)
        }
    }

    /// Determines via read-only Central Directory scan whether `sourceURL` is a multi-plugin backup
    /// pack `.zip` (such as a `treesheets-plugins-backup.zip` created by `exportAllUserPlugins`, or a
    /// plain `.zip` containing multiple plugin manifests). Single-plugin `.tsplugin.zip` files without
    /// a `treesheets-plugins-backup/` root remain strictly single-plugin so ambiguous `.tsplugin.zip`
    /// bundles continue to be rejected cleanly.
    static func shouldRestoreAsBackupPack(at sourceURL: URL) -> Bool {
        let fm = FileManager.default
        let resolved = sourceURL.standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        let lower = resolved.lastPathComponent.lowercased()
        guard lower.hasSuffix(".zip") else { return false }
        guard let entries = try? inspectZipCentralDirectory(at: resolved, enforceSecurity: false) else {
            return false
        }

        var manifestCount = 0
        var visibleTopLevelNames = Set<String>()
        for entry in entries {
            let components = entry.name.split(separator: "/").map(String.init)
            guard let first = components.first, !first.isEmpty else { continue }
            if first == "__MACOSX" || first == ".DS_Store" || components.contains("__MACOSX") {
                continue
            }
            visibleTopLevelNames.insert(first)
            if isManifestZipEntry(entry.name) {
                manifestCount += 1
            }
        }
        guard manifestCount > 0 else { return false }
        if visibleTopLevelNames.count == 1 && visibleTopLevelNames.contains(backupPackFolderName) {
            return true
        }
        if !lower.hasSuffix(".tsplugin.zip") && manifestCount >= 2 {
            return true
        }
        return false
    }

    private static func isManifestZipEntry(_ name: String) -> Bool {
        guard !name.hasSuffix("/") else { return false }
        let components = name.split(separator: "/").map(String.init)
        if components.contains("__MACOSX") { return false }
        guard let fileName = components.last?.lowercased() else { return false }
        return fileName == "manifest.tsplugin.json"
            || fileName == "plugin.json"
            || fileName.hasSuffix(".tsplugin.json")
    }

    static func installPlugin(
        from sourceURL: URL,
        into pluginsDir: URL
    ) throws -> InstalledPluginResult {
        let fm = FileManager.default
        let resolvedSource = sourceURL.standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedSource.path, isDirectory: &isDir) else {
            throw PluginBundleImportError.sourceNotFound("Plugin source not found: \(resolvedSource.lastPathComponent)")
        }

        if !isDir.boolValue {
            let lowerName = resolvedSource.lastPathComponent.lowercased()
            if lowerName.hasSuffix(".tsplugin.zip") || lowerName.hasSuffix(".zip") {
                return try installPluginArchive(from: resolvedSource, into: pluginsDir)
            }
        }

        let sourceManifestURL: URL
        let sourceBaseDir: URL
        let isDirectoryImport = isDir.boolValue

        if isDirectoryImport {
            sourceBaseDir = resolvedSource
            sourceManifestURL = try locateDirectoryManifest(in: resolvedSource, fm: fm)
        } else {
            let lowerName = resolvedSource.lastPathComponent.lowercased()
            guard lowerName.hasSuffix(".tsplugin.json") || lowerName == "plugin.json" else {
                throw PluginBundleImportError.unsupportedFileType(
                    "Unsupported plugin file '\(resolvedSource.lastPathComponent)' (expected .tsplugin.zip, .zip, .tsplugin.json, plugin.json, or a plugin folder)."
                )
            }
            sourceManifestURL = resolvedSource
            sourceBaseDir = resolvedSource.deletingLastPathComponent().standardizedFileURL
        }

        let plan = try validatePluginPlan(
            sourceManifestURL: sourceManifestURL,
            sourceBaseDir: sourceBaseDir,
            isDirectoryImport: isDirectoryImport,
            pluginsDir: pluginsDir,
            fm: fm
        )

        let pluginsRoot = pluginsDir.standardizedFileURL
        do {
            try fm.createDirectory(at: pluginsRoot, withIntermediateDirectories: true)
        } catch {
            throw PluginBundleImportError.copyFailed("Could not create plugins directory: \(error.localizedDescription)")
        }

        let stagingDir = pluginsRoot.appendingPathComponent(".tsplugin-stage-\(UUID().uuidString)", isDirectory: true)
        var didMoveStaging = false
        defer {
            if !didMoveStaging {
                try? fm.removeItem(at: stagingDir)
            }
        }

        let staged = try stageValidatedPlugin(plan, into: stagingDir, fm: fm)

        let didOverwrite = fm.fileExists(atPath: plan.destDir.path)
        do {
            if didOverwrite {
                _ = try fm.replaceItemAt(plan.destDir, withItemAt: stagingDir, backupItemName: nil, options: [])
                didMoveStaging = true
            } else {
                try fm.moveItem(at: stagingDir, to: plan.destDir)
                didMoveStaging = true
            }
        } catch {
            throw PluginBundleImportError.copyFailed("Failed installing plugin '\(plan.pluginID)': \(error.localizedDescription)")
        }

        let finalManifestURL = plan.destDir.appendingPathComponent(staged.destManifestRelativeName).standardizedFileURL
        return InstalledPluginResult(
            kind: plan.kind,
            id: plan.pluginID,
            displayName: plan.displayName,
            destinationDirectory: plan.destDir,
            manifestURL: finalManifestURL,
            copiedFiles: staged.copiedRelativePaths.sorted(),
            didOverwriteExisting: didOverwrite
        )
    }

    private struct ValidatedPluginPlan {
        let kind: PluginKind
        let pluginID: String
        let displayName: String
        let sanitizedDirName: String
        let destDir: URL
        let sourceManifestURL: URL
        let manifestData: Data
        let isDirectoryImport: Bool
        let directoryFilesToCopy: [(relativePath: String, sourceURL: URL)]
        let referencedAsset: (relativePath: String, sourceURL: URL)?
    }

    private static func validatePluginPlan(
        sourceManifestURL: URL,
        sourceBaseDir: URL,
        isDirectoryImport: Bool,
        pluginsDir: URL,
        fm: FileManager
    ) throws -> ValidatedPluginPlan {
        // Read and parse manifest JSON BEFORE touching destination filesystem
        let manifestData: Data
        do {
            manifestData = try Data(contentsOf: sourceManifestURL)
        } catch {
            throw PluginBundleImportError.unreadableManifest(
                "Unreadable plugin manifest '\(sourceManifestURL.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        let rawJSONObject: Any
        do {
            rawJSONObject = try JSONSerialization.jsonObject(with: manifestData, options: [])
        } catch {
            throw PluginBundleImportError.malformedManifest(
                "Malformed JSON in '\(sourceManifestURL.lastPathComponent)': \(error.localizedDescription)"
            )
        }
        guard let rawDict = rawJSONObject as? [String: Any] else {
            throw PluginBundleImportError.malformedManifest(
                "Malformed plugin manifest '\(sourceManifestURL.lastPathComponent)': expected a JSON object."
            )
        }

        let kind: PluginKind
        if let rawKind = rawDict["kind"] as? String {
            let normalized = rawKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized.isEmpty || normalized == "transition" {
                kind = .transition
            } else if normalized == "script" {
                kind = .script
            } else if normalized == "theme" {
                kind = .theme
            } else {
                throw PluginBundleImportError.unsupportedKind(
                    "Unsupported plugin kind '\(rawKind)' (expected 'transition', 'script', or 'theme')."
                )
            }
        } else if rawDict["kind"] != nil && !(rawDict["kind"] is NSNull) {
            throw PluginBundleImportError.malformedManifest(
                "Plugin 'kind' must be a string ('transition', 'script', or 'theme')."
            )
        } else {
            kind = .transition
        }

        let pluginID: String
        let displayName: String
        var referencedAsset: (relativePath: String, sourceURL: URL)? = nil

        switch kind {
        case .transition:
            let manifest: TransitionPluginManifest
            do {
                manifest = try JSONDecoder().decode(TransitionPluginManifest.self, from: manifestData)
            } catch {
                throw PluginBundleImportError.malformedManifest(
                    "Malformed transition plugin manifest: \(error.localizedDescription)"
                )
            }
            pluginID = try validatePluginID(manifest.id, kind: .transition)
            displayName = try validateDisplayName(manifest.displayName, pluginID: pluginID)

            if let rawDuration = manifest.duration {
                guard rawDuration.isFinite && rawDuration >= 0.0 else {
                    throw PluginBundleImportError.invalidTransitionDuration(
                        "Plugin '\(pluginID)' has invalid duration '\(rawDuration)'."
                    )
                }
            }

            if let rawShaderFile = manifest.shaderFile {
                let shaderRel = rawShaderFile.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !shaderRel.isEmpty else {
                    throw PluginBundleImportError.missingReferencedFile(
                        "Plugin '\(pluginID)' has an empty 'shaderFile' path."
                    )
                }
                let shaderURL = try resolveContainedAssetURL(
                    relativePath: shaderRel,
                    baseDir: sourceBaseDir,
                    fieldName: "shaderFile"
                )
                try validateReadableNonEmptyUTF8File(at: shaderURL, label: shaderRel)
                referencedAsset = (shaderRel, shaderURL)
            }

        case .script:
            let manifest: ScriptPluginManifest
            do {
                manifest = try JSONDecoder().decode(ScriptPluginManifest.self, from: manifestData)
            } catch {
                throw PluginBundleImportError.malformedManifest(
                    "Malformed script plugin manifest: \(error.localizedDescription)"
                )
            }
            pluginID = try validatePluginID(manifest.id, kind: .script)
            displayName = try validateDisplayName(manifest.displayName, pluginID: pluginID)

            let scriptRel = manifest.scriptFile.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !scriptRel.isEmpty else {
                throw PluginBundleImportError.missingReferencedFile(
                    "Script plugin '\(pluginID)' has an empty 'scriptFile' path."
                )
            }
            guard scriptRel.lowercased().hasSuffix(".lobster") else {
                throw PluginBundleImportError.malformedManifest(
                    "Script plugin '\(pluginID)' scriptFile '\(scriptRel)' must be a .lobster file."
                )
            }
            let scriptURL = try resolveContainedAssetURL(
                relativePath: scriptRel,
                baseDir: sourceBaseDir,
                fieldName: "scriptFile"
            )
            try validateReadableNonEmptyUTF8File(at: scriptURL, label: scriptRel)
            referencedAsset = (scriptRel, scriptURL)

        case .theme:
            let manifest: ThemePluginManifest
            do {
                manifest = try JSONDecoder().decode(ThemePluginManifest.self, from: manifestData)
            } catch {
                throw PluginBundleImportError.malformedManifest(
                    "Malformed theme plugin manifest: \(error.localizedDescription)"
                )
            }
            pluginID = try validatePluginID(manifest.id, kind: .theme)
            displayName = try validateDisplayName(manifest.displayName, pluginID: pluginID)

            guard let rawColors = manifest.colors else {
                throw PluginBundleImportError.invalidThemeColors(
                    "Theme plugin '\(pluginID)' must specify a 'colors' object."
                )
            }
            try validateThemeColors(rawColors, pluginID: pluginID)
        }

        // In directory mode, validate the entire directory tree for symlink traversal before copying anything.
        var directoryFilesToCopy: [(relativePath: String, sourceURL: URL)] = []
        if isDirectoryImport {
            directoryFilesToCopy = try collectSafeDirectoryFiles(in: sourceBaseDir, fm: fm)
        }

        let sanitizedDirName = sanitizeDirectoryName(pluginID)
        guard !sanitizedDirName.isEmpty else {
            throw PluginBundleImportError.invalidPluginID("Plugin ID '\(pluginID)' cannot be mapped to a safe folder name.")
        }

        let pluginsRoot = pluginsDir.standardizedFileURL
        let destDir = pluginsRoot.appendingPathComponent(sanitizedDirName, isDirectory: true).standardizedFileURL
        guard isStrictlyInside(candidate: destDir, directory: pluginsRoot) else {
            throw PluginBundleImportError.pathTraversalRejected(
                "Path traversal rejected: destination directory for plugin '\(pluginID)' escapes plugins folder."
            )
        }

        return ValidatedPluginPlan(
            kind: kind,
            pluginID: pluginID,
            displayName: displayName,
            sanitizedDirName: sanitizedDirName,
            destDir: destDir,
            sourceManifestURL: sourceManifestURL,
            manifestData: manifestData,
            isDirectoryImport: isDirectoryImport,
            directoryFilesToCopy: directoryFilesToCopy,
            referencedAsset: referencedAsset
        )
    }

    private static func stageValidatedPlugin(
        _ plan: ValidatedPluginPlan,
        into stagingDir: URL,
        fm: FileManager
    ) throws -> (copiedRelativePaths: [String], destManifestRelativeName: String) {
        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        } catch {
            throw PluginBundleImportError.copyFailed("Could not create staging directory: \(error.localizedDescription)")
        }

        var copiedRelativePaths: [String] = []
        let destManifestRelativeName: String

        if plan.isDirectoryImport {
            destManifestRelativeName = plan.sourceManifestURL.lastPathComponent
            for entry in plan.directoryFilesToCopy {
                let targetURL = stagingDir.appendingPathComponent(entry.relativePath).standardizedFileURL
                guard isStrictlyInside(candidate: targetURL, directory: stagingDir.standardizedFileURL) else {
                    throw PluginBundleImportError.pathTraversalRejected(
                        "Path traversal rejected while staging '\(entry.relativePath)'."
                    )
                }
                do {
                    try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let fileData = try Data(contentsOf: entry.sourceURL)
                    try fileData.write(to: targetURL, options: .atomic)
                    copiedRelativePaths.append(entry.relativePath)
                } catch let importErr as PluginBundleImportError {
                    throw importErr
                } catch {
                    throw PluginBundleImportError.copyFailed("Failed staging plugin files: \(error.localizedDescription)")
                }
            }
        } else {
            destManifestRelativeName = "manifest.tsplugin.json"
            let stagedManifestURL = stagingDir.appendingPathComponent(destManifestRelativeName)
            do {
                try plan.manifestData.write(to: stagedManifestURL, options: .atomic)
                copiedRelativePaths.append(destManifestRelativeName)
                if let asset = plan.referencedAsset {
                    let normalizedRel = normalizedRelativePath(asset.relativePath)
                    let stagedAssetURL = stagingDir.appendingPathComponent(normalizedRel).standardizedFileURL
                    guard isStrictlyInside(candidate: stagedAssetURL, directory: stagingDir.standardizedFileURL) else {
                        throw PluginBundleImportError.pathTraversalRejected(
                            "Path traversal rejected while staging '\(asset.relativePath)'."
                        )
                    }
                    try fm.createDirectory(at: stagedAssetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let assetData = try Data(contentsOf: asset.sourceURL)
                    try assetData.write(to: stagedAssetURL, options: .atomic)
                    copiedRelativePaths.append(normalizedRel)
                }
            } catch let importErr as PluginBundleImportError {
                throw importErr
            } catch {
                throw PluginBundleImportError.copyFailed("Failed staging plugin files: \(error.localizedDescription)")
            }
        }

        return (copiedRelativePaths, destManifestRelativeName)
    }

    /// Atomically validates and restores a multi-plugin (or single-plugin) backup pack `.zip` archive
    /// (such as one exported by `PluginBundleArchiver.exportAllUserPlugins`) into `pluginsDirectory`.
    /// Performs strict all-or-nothing pre-flight security & manifest validation before mutating `pluginsDirectory`.
    @discardableResult
    static func restorePluginBackupArchive(
        from archiveURL: URL,
        into pluginsDirectory: URL
    ) throws -> PluginPackRestoreReport {
        let fm = FileManager.default
        let resolvedArchive = archiveURL.standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedArchive.path, isDirectory: &isDir), !isDir.boolValue else {
            throw PluginBundleImportError.sourceNotFound("Plugin backup archive not found: \(resolvedArchive.lastPathComponent)")
        }
        let lowerName = resolvedArchive.lastPathComponent.lowercased()
        guard lowerName.hasSuffix(".zip") || lowerName.hasSuffix(".tsplugin.zip") else {
            throw PluginBundleImportError.unsupportedFileType(
                "Unsupported backup archive '\(resolvedArchive.lastPathComponent)' (expected .zip)."
            )
        }

        // 1. Pre-extraction Central Directory + Local File Header security inspection (blocks zip-slip,
        //    absolute paths, symlinks S_IFLNK, >256 files, and >32MB uncompressed bombs before extraction).
        _ = try inspectZipCentralDirectory(at: resolvedArchive, enforceSecurity: true)

        let extractRoot = fm.temporaryDirectory
            .appendingPathComponent("tsplugin-pack-restore-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        defer { try? fm.removeItem(at: extractRoot) }

        do {
            try fm.createDirectory(at: extractRoot, withIntermediateDirectories: true)
        } catch {
            throw PluginBundleImportError.copyFailed(
                "Could not create backup restore staging directory: \(error.localizedDescription)"
            )
        }

        // 2. Extract into isolated temp directory using macOS native `/usr/bin/ditto -x -k`.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-x", "-k", resolvedArchive.path, extractRoot.path]
        let stderrPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrPipe
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            throw PluginBundleImportError.invalidArchive(
                "Failed to extract plugin backup archive '\(resolvedArchive.lastPathComponent)': \(error.localizedDescription)"
            )
        }
        guard proc.terminationStatus == 0 else {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let suffix = errText.isEmpty ? "" : " (\(errText))"
            throw PluginBundleImportError.invalidArchive(
                "Invalid or corrupted plugin backup archive '\(resolvedArchive.lastPathComponent)'\(suffix)."
            )
        }

        // 3. Post-extraction verification BEFORE touching `pluginsDirectory`:
        //    rejects any symlink (including dangling), escaping path, or actual extracted size/count bomb.
        try verifyExtractedStagingTree(at: extractRoot, fm: fm)

        // 4. Identify pack root (`treesheets-plugins-backup/` or top-level container) and discover all manifests.
        let topEntries = (try? fm.contentsOfDirectory(
            at: extractRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let visibleTopEntries = topEntries.filter {
            let name = $0.lastPathComponent
            return name != "__MACOSX" && name != ".DS_Store"
        }

        let packRoot: URL
        let hasExplicitBackupRoot: Bool
        if visibleTopEntries.count == 1 {
            let singleEntry = visibleTopEntries[0].standardizedFileURL
            var singleIsDir: ObjCBool = false
            if fm.fileExists(atPath: singleEntry.path, isDirectory: &singleIsDir), singleIsDir.boolValue {
                if singleEntry.lastPathComponent == backupPackFolderName {
                    packRoot = singleEntry
                    hasExplicitBackupRoot = true
                } else if (try? locateDirectoryManifest(in: singleEntry, fm: fm)) == nil {
                    packRoot = singleEntry
                    hasExplicitBackupRoot = false
                } else {
                    packRoot = extractRoot
                    hasExplicitBackupRoot = false
                }
            } else {
                packRoot = extractRoot
                hasExplicitBackupRoot = false
            }
        } else {
            packRoot = extractRoot
            hasExplicitBackupRoot = false
        }

        var allManifests: [URL] = []
        func collectManifests(_ dir: URL, depth: Int) {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = item.lastPathComponent
                if name == "__MACOSX" || name == ".DS_Store" { continue }
                var childIsDir: ObjCBool = false
                guard fm.fileExists(atPath: item.path, isDirectory: &childIsDir) else { continue }
                if childIsDir.boolValue {
                    if depth < 6 { collectManifests(item, depth: depth + 1) }
                } else {
                    let lower = name.lowercased()
                    if lower == "manifest.tsplugin.json" || lower == "plugin.json" || lower.hasSuffix(".tsplugin.json") {
                        allManifests.append(item.standardizedFileURL)
                    }
                }
            }
        }
        collectManifests(packRoot, depth: 0)

        guard !allManifests.isEmpty else {
            throw PluginBundleImportError.noManifestInDirectory(
                "No manifest.tsplugin.json, plugin.json, or *.tsplugin.json found in '\(resolvedArchive.lastPathComponent)'."
            )
        }

        // 5. Group manifests by owning directory and enforce strict ambiguity rules.
        var groupedByDir: [URL: [URL]] = [:]
        for manifestURL in allManifests {
            let parentDir = manifestURL.deletingLastPathComponent().standardizedFileURL
            groupedByDir[parentDir, default: []].append(manifestURL)
        }

        var candidateSources: [(manifestURL: URL, baseDir: URL, isDirectoryImport: Bool)] = []
        for dir in groupedByDir.keys.sorted(by: { $0.path < $1.path }) {
            let manifestsInDir = (groupedByDir[dir] ?? []).sorted(by: { $0.path < $1.path })
            if manifestsInDir.count > 1 {
                // Inside a plugin subfolder, multiple manifests in the exact same directory is always ambiguous.
                // At the root of an explicit `treesheets-plugins-backup/` folder, distinct top-level standalone
                // `<id>.tsplugin.json` files are valid (provided none are generic `manifest.tsplugin.json` / `plugin.json`).
                let allowRootStandalonePair = (dir == packRoot) && hasExplicitBackupRoot && manifestsInDir.allSatisfy { url in
                    let lower = url.lastPathComponent.lowercased()
                    return lower != "manifest.tsplugin.json" && lower != "plugin.json" && lower.hasSuffix(".tsplugin.json")
                }
                guard allowRootStandalonePair else {
                    throw PluginBundleImportError.multipleManifestsInDirectory(
                        "Plugin folder '\(dir.lastPathComponent)' contains multiple plugin manifests."
                    )
                }
                for manifestURL in manifestsInDir {
                    candidateSources.append((manifestURL, dir, false))
                }
            } else if let onlyManifest = manifestsInDir.first {
                let hasNestedManifestInSubdir = allManifests.contains { other in
                    other.path != onlyManifest.path && isStrictlyInside(candidate: other, directory: dir)
                }
                let isDirImport: Bool
                if dir == packRoot {
                    isDirImport = (allManifests.count == 1) && !hasNestedManifestInSubdir
                } else {
                    isDirImport = !hasNestedManifestInSubdir
                }
                candidateSources.append((onlyManifest, dir, isDirImport))
            }
        }

        // 6. All-or-nothing pre-flight validation of EVERY plugin in the backup pack BEFORE mutating `pluginsDirectory`.
        var validatedPlans: [ValidatedPluginPlan] = []
        var seenPluginIDs = Set<String>()
        var seenDestFoldersLower = Set<String>()

        for candidate in candidateSources {
            let plan = try validatePluginPlan(
                sourceManifestURL: candidate.manifestURL,
                sourceBaseDir: candidate.baseDir,
                isDirectoryImport: candidate.isDirectoryImport,
                pluginsDir: pluginsDirectory,
                fm: fm
            )
            guard seenPluginIDs.insert(plan.pluginID).inserted else {
                throw PluginBundleImportError.duplicatePluginID(
                    "Plugin backup archive contains duplicate plugin ID '\(plan.pluginID)'."
                )
            }
            guard seenDestFoldersLower.insert(plan.sanitizedDirName.lowercased()).inserted else {
                throw PluginBundleImportError.duplicatePluginID(
                    "Plugin backup archive contains colliding destination folder '\(plan.sanitizedDirName)'."
                )
            }
            validatedPlans.append(plan)
        }

        // 7. Record any pre-existing manifests inside `pluginsDirectory` by ID so upgrades from
        //    different subfolder layouts (e.g. `starter-examples/`) clean up stale duplicates cleanly.
        let pluginsRoot = pluginsDirectory.standardizedFileURL
        var existingManifestByID: [String: URL] = [:]
        var rootIsDir: ObjCBool = false
        if fm.fileExists(atPath: pluginsRoot.path, isDirectory: &rootIsDir), rootIsDir.boolValue {
            for manifestURL in HierarchyTransitionPluginLoader.discoverManifestURLs(in: pluginsRoot) {
                if let data = try? Data(contentsOf: manifestURL),
                   let dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any],
                   let existingID = (dict["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !existingID.isEmpty {
                    existingManifestByID[existingID] = manifestURL.standardizedFileURL
                }
            }
        }

        // 8. Phase 1 Staging: stage ALL validated plugins into hidden sibling directories before committing ANY.
        do {
            try fm.createDirectory(at: pluginsRoot, withIntermediateDirectories: true)
        } catch {
            throw PluginBundleImportError.copyFailed("Could not create plugins directory: \(error.localizedDescription)")
        }

        struct StagedPlan {
            let plan: ValidatedPluginPlan
            let stagingDir: URL
            let copiedRelativePaths: [String]
            let destManifestRelativeName: String
            var committed: Bool
        }

        var stagedPlans: [StagedPlan] = []
        defer {
            for entry in stagedPlans where !entry.committed {
                try? fm.removeItem(at: entry.stagingDir)
            }
        }

        for plan in validatedPlans {
            let stagingDir = pluginsRoot.appendingPathComponent(".tsplugin-stage-\(UUID().uuidString)", isDirectory: true)
            let staged = try stageValidatedPlugin(plan, into: stagingDir, fm: fm)
            stagedPlans.append(
                StagedPlan(
                    plan: plan,
                    stagingDir: stagingDir,
                    copiedRelativePaths: staged.copiedRelativePaths,
                    destManifestRelativeName: staged.destManifestRelativeName,
                    committed: false
                )
            )
        }

        // 9. Phase 2 Atomic Commit: install/upgrade each validated plugin atomically into `<pluginsDir>/<sanitized-id>/`.
        var restoredResults: [PluginBundleImportResult] = []
        var upgradedCount = 0
        var installedCount = 0

        for idx in stagedPlans.indices {
            let plan = stagedPlans[idx].plan
            let stagingDir = stagedPlans[idx].stagingDir
            var didOverwrite = fm.fileExists(atPath: plan.destDir.path)

            do {
                if didOverwrite {
                    _ = try fm.replaceItemAt(plan.destDir, withItemAt: stagingDir, backupItemName: nil, options: [])
                    stagedPlans[idx].committed = true
                } else {
                    try fm.moveItem(at: stagingDir, to: plan.destDir)
                    stagedPlans[idx].committed = true
                }
            } catch {
                throw PluginBundleImportError.copyFailed("Failed restoring plugin '\(plan.pluginID)': \(error.localizedDescription)")
            }

            // If an older copy with the same plugin ID existed at a different path inside `pluginsDirectory`,
            // remove the stale duplicate safely so reload never reports a duplicate plugin ID.
            if let oldManifest = existingManifestByID[plan.pluginID],
               !isStrictlyInside(candidate: oldManifest, directory: plan.destDir),
               fm.fileExists(atPath: oldManifest.path) {
                _ = try? PluginBundleUninstaller.uninstallUserPlugin(
                    manifestURL: oldManifest,
                    pluginsDirectory: pluginsRoot,
                    kind: plan.kind,
                    pluginID: plan.pluginID
                )
                didOverwrite = true
            }

            if didOverwrite {
                upgradedCount += 1
            } else {
                installedCount += 1
            }

            let finalManifestURL = plan.destDir.appendingPathComponent(stagedPlans[idx].destManifestRelativeName).standardizedFileURL
            restoredResults.append(
                PluginBundleImportResult(
                    kind: plan.kind,
                    id: plan.pluginID,
                    displayName: plan.displayName,
                    destinationDirectory: plan.destDir,
                    manifestURL: finalManifestURL,
                    copiedFiles: stagedPlans[idx].copiedRelativePaths.sorted(),
                    didOverwriteExisting: didOverwrite
                )
            )
        }

        return PluginPackRestoreReport(
            restoredPlugins: restoredResults,
            upgradedCount: upgradedCount,
            installedCount: installedCount
        )
    }

    static func sanitizeDirectoryName(_ rawID: String) -> String {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = ""
        for scalar in trimmed.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" {
                out.unicodeScalars.append(scalar)
            } else {
                out.append("-")
            }
        }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: "-_."))
    }

    private static func locateDirectoryManifest(in directory: URL, fm: FileManager) throws -> URL {
        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw PluginBundleImportError.unreadableManifest(
                "Could not read plugin folder '\(directory.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        var manifestTSPlugin: URL? = nil
        var pluginJSON: URL? = nil
        var otherTSPlugin: [URL] = []

        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            var childIsDir: ObjCBool = false
            guard fm.fileExists(atPath: entry.path, isDirectory: &childIsDir), !childIsDir.boolValue else {
                continue
            }
            let lower = entry.lastPathComponent.lowercased()
            if lower == "manifest.tsplugin.json" {
                manifestTSPlugin = entry.standardizedFileURL
            } else if lower == "plugin.json" {
                pluginJSON = entry.standardizedFileURL
            } else if lower.hasSuffix(".tsplugin.json") {
                otherTSPlugin.append(entry.standardizedFileURL)
            }
        }

        if let preferred = manifestTSPlugin { return preferred }
        if let fallback = pluginJSON { return fallback }
        if otherTSPlugin.count == 1 { return otherTSPlugin[0] }
        if otherTSPlugin.count > 1 {
            throw PluginBundleImportError.multipleManifestsInDirectory(
                "Plugin folder '\(directory.lastPathComponent)' contains multiple .tsplugin.json manifests."
            )
        }
        throw PluginBundleImportError.noManifestInDirectory(
            "No manifest.tsplugin.json, plugin.json, or *.tsplugin.json found in '\(directory.lastPathComponent)'."
        )
    }

    private static func validatePluginID(_ rawID: String, kind: PluginKind) throws -> String {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw PluginBundleImportError.invalidPluginID("Plugin 'id' must not be empty.")
        }
        if trimmed.contains("/") || trimmed.contains("\\") || trimmed.contains("..") || trimmed.contains("\0") {
            throw PluginBundleImportError.pathTraversalRejected(
                "Path traversal rejected: plugin 'id' ('\(trimmed)') must not contain path separators or '..'."
            )
        }
        switch kind {
        case .transition:
            if HierarchyTransitionRegistry.builtInPluginIDs.contains(trimmed) {
                throw PluginBundleImportError.reservedBuiltInID(
                    "Plugin ID '\(trimmed)' is reserved for a built-in transition plugin."
                )
            }
        case .theme:
            if ThemePlugin.builtInThemeIDs.contains(trimmed) {
                throw PluginBundleImportError.reservedBuiltInID(
                    "Theme plugin ID '\(trimmed)' is reserved for a built-in theme."
                )
            }
        case .script:
            break
        }
        return trimmed
    }

    private static func validateDisplayName(_ rawName: String, pluginID: String) throws -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw PluginBundleImportError.missingDisplayName(
                "Plugin '\(pluginID)' must specify a non-empty 'displayName'."
            )
        }
        return trimmed
    }

    private static func validateThemeColors(_ colors: ThemePluginColorsManifest, pluginID: String) throws {
        let pairs: [(String, String?)] = [
            ("cursorColor", colors.cursorColor),
            ("hoverShadowColor", colors.hoverShadowColor),
            ("searchColor", colors.searchColor),
            ("linkColor", colors.linkColor),
            ("operationColor", colors.operationColor),
            ("varAssignColor", colors.varAssignColor),
            ("varReadColor", colors.varReadColor),
            ("viewColor", colors.viewColor),
            ("customColor", colors.customColor)
        ]
        var bad: [String] = []
        for (key, value) in pairs {
            guard let rawHex = value else { continue }
            let trimmed = rawHex.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || TreeSheetsColor.fromCSSHex(trimmed) == nil {
                bad.append("invalid hex color '\(rawHex)' for '\(key)' (expected #RRGGBB)")
            }
        }
        if !bad.isEmpty {
            throw PluginBundleImportError.invalidThemeColors(
                "Theme plugin '\(pluginID)' has \(bad.joined(separator: "; "))."
            )
        }
    }

    private static func resolveContainedAssetURL(
        relativePath: String,
        baseDir: URL,
        fieldName: String
    ) throws -> URL {
        if (relativePath as NSString).isAbsolutePath
            || relativePath.hasPrefix("/")
            || relativePath.hasPrefix("~")
            || relativePath.contains("\\") {
            throw PluginBundleImportError.pathTraversalRejected(
                "Path traversal rejected: \(fieldName) '\(relativePath)' must be relative to the plugin directory."
            )
        }

        let baseStd = baseDir.standardizedFileURL
        let candidateStd = baseStd.appendingPathComponent(relativePath).standardizedFileURL
        guard isStrictlyInside(candidate: candidateStd, directory: baseStd) else {
            throw PluginBundleImportError.pathTraversalRejected(
                "Path traversal rejected: \(fieldName) '\(relativePath)' escapes plugin directory."
            )
        }

        let baseReal = baseStd.resolvingSymlinksInPath().standardizedFileURL
        let candidateReal = candidateStd.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictlyInside(candidate: candidateReal, directory: baseReal) else {
            throw PluginBundleImportError.pathTraversalRejected(
                "Path traversal rejected: symlinked \(fieldName) '\(relativePath)' escapes plugin directory."
            )
        }

        let fm = FileManager.default
        if let symDest = try? fm.destinationOfSymbolicLink(atPath: candidateStd.path) {
            let resolvedDest: URL
            if (symDest as NSString).isAbsolutePath {
                resolvedDest = URL(fileURLWithPath: symDest).standardizedFileURL
            } else {
                resolvedDest = candidateStd.deletingLastPathComponent().appendingPathComponent(symDest).standardizedFileURL
            }
            let resolvedDestReal = resolvedDest.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(candidate: resolvedDestReal, directory: baseReal) else {
                throw PluginBundleImportError.pathTraversalRejected(
                    "Path traversal rejected: symlinked \(fieldName) '\(relativePath)' escapes plugin directory."
                )
            }
        }

        return candidateStd
    }

    private static func validateReadableNonEmptyUTF8File(at url: URL, label: String) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir),
              !isDir.boolValue,
              fm.isReadableFile(atPath: url.path) else {
            throw PluginBundleImportError.missingReferencedFile(
                "Referenced file '\(label)' does not exist or is unreadable."
            )
        }
        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw PluginBundleImportError.missingReferencedFile("Referenced file '\(label)' is empty.")
            }
        } catch let importErr as PluginBundleImportError {
            throw importErr
        } catch {
            throw PluginBundleImportError.missingReferencedFile(
                "Referenced file '\(label)' could not be read as UTF-8: \(error.localizedDescription)"
            )
        }
    }

    private static func collectSafeDirectoryFiles(
        in rootDir: URL,
        fm: FileManager
    ) throws -> [(relativePath: String, sourceURL: URL)] {
        let rootStd = rootDir.standardizedFileURL
        let rootReal = rootStd.resolvingSymlinksInPath().standardizedFileURL
        var results: [(relativePath: String, sourceURL: URL)] = []
        var visitedDirs = Set<String>([rootReal.path])

        func walk(_ currentDir: URL, relPrefix: String, depth: Int) throws {
            let entries: [URL]
            do {
                entries = try fm.contentsOfDirectory(
                    at: currentDir,
                    includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )
            } catch {
                throw PluginBundleImportError.copyFailed(
                    "Could not inspect plugin directory '\(currentDir.lastPathComponent)': \(error.localizedDescription)"
                )
            }

            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = entry.lastPathComponent
                if name == ".DS_Store" || name == "__MACOSX" { continue }
                let relPath = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"

                // Reject any symlink escaping the plugin bundle directory (including dangling symlinks).
                if let symDest = try? fm.destinationOfSymbolicLink(atPath: entry.path) {
                    let resolvedDest: URL
                    if (symDest as NSString).isAbsolutePath {
                        resolvedDest = URL(fileURLWithPath: symDest).standardizedFileURL
                    } else {
                        resolvedDest = entry.deletingLastPathComponent().appendingPathComponent(symDest).standardizedFileURL
                    }
                    let resolvedDestReal = resolvedDest.resolvingSymlinksInPath().standardizedFileURL
                    guard isStrictlyInside(candidate: resolvedDestReal, directory: rootReal) else {
                        throw PluginBundleImportError.pathTraversalRejected(
                            "Path traversal rejected: symlink '\(relPath)' escapes plugin directory."
                        )
                    }
                }

                let entryReal = entry.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
                guard isStrictlyInside(candidate: entryReal, directory: rootReal) else {
                    throw PluginBundleImportError.pathTraversalRejected(
                        "Path traversal rejected: '\(relPath)' resolves outside plugin directory."
                    )
                }

                var childIsDir: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &childIsDir) else { continue }
                if childIsDir.boolValue {
                    guard depth < 6 else { continue }
                    guard visitedDirs.insert(entryReal.path).inserted else { continue }
                    try walk(entry, relPrefix: relPath, depth: depth + 1)
                } else {
                    results.append((relPath, entry.standardizedFileURL))
                }
            }
        }

        try walk(rootStd, relPrefix: "", depth: 0)
        return results
    }

    private static func normalizedRelativePath(_ raw: String) -> String {
        var components: [String] = []
        for part in raw.split(separator: "/") {
            let s = String(part)
            if s.isEmpty || s == "." { continue }
            components.append(s)
        }
        return components.joined(separator: "/")
    }

    private static func isStrictlyInside(candidate: URL, directory: URL) -> Bool {
        let dirPath = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        let candPath = candidate.path
        return candPath.hasPrefix(dirPath) && candPath.count > dirPath.count
    }

    // MARK: - Zip-Slip & Symlink-Safe `.tsplugin.zip` Archive Import

    private struct ZipEntrySummary {
        let name: String
        let uncompressedSize: UInt64
        let isSymlink: Bool
    }

    private static func installPluginArchive(
        from archiveURL: URL,
        into pluginsDir: URL
    ) throws -> InstalledPluginResult {
        // 1. Pre-extraction Central Directory & Local File Header security inspection (rejects zip-slip,
        //    absolute paths, symlinks, and bomb/oversized archives before extracting a single byte).
        _ = try inspectZipCentralDirectory(at: archiveURL, enforceSecurity: true)

        let fm = FileManager.default
        let extractRoot = fm.temporaryDirectory
            .appendingPathComponent("tsplugin-zip-extract-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        defer { try? fm.removeItem(at: extractRoot) }

        do {
            try fm.createDirectory(at: extractRoot, withIntermediateDirectories: true)
        } catch {
            throw PluginBundleImportError.copyFailed(
                "Could not create archive staging directory: \(error.localizedDescription)"
            )
        }

        // 2. Extract into the isolated temporary staging directory using macOS native `/usr/bin/ditto -x -k`.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-x", "-k", archiveURL.path, extractRoot.path]
        let stderrPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrPipe
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            throw PluginBundleImportError.invalidArchive(
                "Failed to extract plugin archive '\(archiveURL.lastPathComponent)': \(error.localizedDescription)"
            )
        }
        guard proc.terminationStatus == 0 else {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let suffix = errText.isEmpty ? "" : " (\(errText))"
            throw PluginBundleImportError.invalidArchive(
                "Invalid or corrupted plugin archive '\(archiveURL.lastPathComponent)'\(suffix)."
            )
        }

        // 3. Post-extraction verification BEFORE copying anything into `pluginsDir`:
        //    reject symlinks, any path escaping `extractRoot`, and actual extracted size/count bombs.
        try verifyExtractedStagingTree(at: extractRoot, fm: fm)

        // 4. Locate the single unambiguous plugin bundle root inside `extractRoot` and verify exactly one manifest.
        let bundleRoot = try locateExtractedArchiveBundleRoot(
            in: extractRoot,
            archiveName: archiveURL.lastPathComponent,
            fm: fm
        )

        // 5. Delegate to standard validated + atomic directory install into `<pluginsDir>/<sanitized-id>/`.
        return try installPlugin(from: bundleRoot, into: pluginsDir)
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        let b0 = UInt16(data[offset])
        let b1 = UInt16(data[offset + 1]) << 8
        return b0 | b1
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        let b0 = UInt32(data[offset])
        let b1 = UInt32(data[offset + 1]) << 8
        let b2 = UInt32(data[offset + 2]) << 16
        let b3 = UInt32(data[offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    private static func inspectZipCentralDirectory(
        at archiveURL: URL,
        enforceSecurity: Bool
    ) throws -> [ZipEntrySummary] {
        let data: Data
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: archiveURL.path)
            if let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
               fileSize > maxArchiveUncompressedBytes {
                throw PluginBundleImportError.invalidArchive(
                    "Plugin archive exceeds maximum allowed size (\(maxArchiveUncompressedBytes / (1024 * 1024)) MB)."
                )
            }
            data = try Data(contentsOf: archiveURL, options: [.mappedIfSafe])
        } catch let importErr as PluginBundleImportError {
            throw importErr
        } catch {
            throw PluginBundleImportError.invalidArchive(
                "Could not read plugin archive '\(archiveURL.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        guard data.count >= 22 else {
            throw PluginBundleImportError.invalidArchive(
                "Invalid or corrupted plugin archive '\(archiveURL.lastPathComponent)'."
            )
        }

        // Locate End-of-Central-Directory record (`0x06054b50`).
        let minSearch = max(0, data.count - 65557)
        var eocdOffset: Int? = nil
        var cursor = data.count - 22
        while cursor >= minSearch {
            if readUInt32LE(data, at: cursor) == 0x06054b50 {
                let commentLen = Int(readUInt16LE(data, at: cursor + 20))
                if cursor + 22 + commentLen == data.count {
                    eocdOffset = cursor
                    break
                }
            }
            cursor -= 1
        }

        guard let eocd = eocdOffset else {
            throw PluginBundleImportError.invalidArchive(
                "Invalid or corrupted plugin archive '\(archiveURL.lastPathComponent)'."
            )
        }

        let diskNumber = readUInt16LE(data, at: eocd + 4)
        let cdDisk = readUInt16LE(data, at: eocd + 6)
        guard diskNumber == 0 && cdDisk == 0 else {
            throw PluginBundleImportError.invalidArchive(
                "Multi-volume plugin archives are not supported."
            )
        }

        let totalEntries = readUInt16LE(data, at: eocd + 10)
        let cdSize = readUInt32LE(data, at: eocd + 12)
        let cdOffset = readUInt32LE(data, at: eocd + 16)

        if totalEntries == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF {
            throw PluginBundleImportError.invalidArchive(
                "Plugin archive exceeds maximum allowed safety limits."
            )
        }

        guard totalEntries > 0 else {
            throw PluginBundleImportError.invalidArchive(
                "Plugin archive '\(archiveURL.lastPathComponent)' is empty."
            )
        }

        if enforceSecurity && Int(totalEntries) > maxArchiveEntryCount {
            throw PluginBundleImportError.invalidArchive(
                "Plugin archive exceeds maximum allowed file count (\(maxArchiveEntryCount))."
            )
        }

        let cdStart = Int(cdOffset)
        let cdEnd = cdStart + Int(cdSize)
        guard cdStart >= 0, cdEnd <= data.count, cdEnd <= eocd else {
            throw PluginBundleImportError.invalidArchive(
                "Invalid or corrupted plugin archive '\(archiveURL.lastPathComponent)'."
            )
        }

        var entries: [ZipEntrySummary] = []
        entries.reserveCapacity(Int(totalEntries))
        var offset = cdStart
        var totalUncompressed: UInt64 = 0

        for _ in 0..<Int(totalEntries) {
            guard offset + 46 <= cdEnd,
                  readUInt32LE(data, at: offset) == 0x02014b50 else {
                throw PluginBundleImportError.invalidArchive(
                    "Invalid or corrupted plugin archive '\(archiveURL.lastPathComponent)'."
                )
            }

            let uncompSize32 = readUInt32LE(data, at: offset + 24)
            let nameLen = Int(readUInt16LE(data, at: offset + 28))
            let extraLen = Int(readUInt16LE(data, at: offset + 30))
            let commentLen = Int(readUInt16LE(data, at: offset + 32))
            let externalAttr = readUInt32LE(data, at: offset + 38)
            let localHeaderOffset = Int(readUInt32LE(data, at: offset + 42))

            let headerTotal = 46 + nameLen + extraLen + commentLen
            guard offset + headerTotal <= cdEnd else {
                throw PluginBundleImportError.invalidArchive(
                    "Invalid or corrupted plugin archive '\(archiveURL.lastPathComponent)'."
                )
            }

            let nameRange = (offset + 46)..<(offset + 46 + nameLen)
            let nameBytes = data[nameRange]
            if nameBytes.contains(0) {
                throw PluginBundleImportError.pathTraversalRejected(
                    "Path traversal rejected in plugin archive: entry name contains NUL byte."
                )
            }
            guard let entryName = String(data: nameBytes, encoding: .utf8), !entryName.isEmpty else {
                throw PluginBundleImportError.invalidArchive(
                    "Invalid entry filename encoding in plugin archive '\(archiveURL.lastPathComponent)'."
                )
            }

            if enforceSecurity {
                try validateSafeArchiveEntryPath(entryName)

                // Cross-check Local File Header filename to block split-view ZIP parser confusion attacks.
                guard localHeaderOffset >= 0,
                      localHeaderOffset + 30 <= data.count,
                      readUInt32LE(data, at: localHeaderOffset) == 0x04034b50 else {
                    throw PluginBundleImportError.invalidArchive(
                        "Invalid local file header in plugin archive '\(archiveURL.lastPathComponent)'."
                    )
                }
                let localNameLen = Int(readUInt16LE(data, at: localHeaderOffset + 26))
                guard localHeaderOffset + 30 + localNameLen <= data.count else {
                    throw PluginBundleImportError.invalidArchive(
                        "Invalid local file header in plugin archive '\(archiveURL.lastPathComponent)'."
                    )
                }
                let localNameBytes = data[(localHeaderOffset + 30)..<(localHeaderOffset + 30 + localNameLen)]
                if localNameBytes != nameBytes {
                    throw PluginBundleImportError.pathTraversalRejected(
                        "Path traversal rejected: mismatched local and central archive headers for '\(entryName)'."
                    )
                }
            }

            let unixMode = (externalAttr >> 16) & 0o170000
            let isSymlink = (unixMode == 0o120000)
            if enforceSecurity {
                if isSymlink {
                    throw PluginBundleImportError.pathTraversalRejected(
                        "Path traversal rejected: symbolic link '\(entryName)' is not allowed in plugin archives."
                    )
                }
                if unixMode == 0o060000 || unixMode == 0o020000 || unixMode == 0o010000 {
                    throw PluginBundleImportError.invalidArchive(
                        "Special device or FIFO entry '\(entryName)' is not allowed in plugin archives."
                    )
                }
                if uncompSize32 == 0xFFFFFFFF {
                    throw PluginBundleImportError.invalidArchive(
                        "Plugin archive exceeds maximum allowed extracted size (\(maxArchiveUncompressedBytes / (1024 * 1024)) MB)."
                    )
                }
                let (nextTotal, overflow) = totalUncompressed.addingReportingOverflow(UInt64(uncompSize32))
                if overflow || nextTotal > maxArchiveUncompressedBytes {
                    throw PluginBundleImportError.invalidArchive(
                        "Plugin archive exceeds maximum allowed extracted size (\(maxArchiveUncompressedBytes / (1024 * 1024)) MB)."
                    )
                }
                totalUncompressed = nextTotal
            }

            entries.append(ZipEntrySummary(
                name: entryName,
                uncompressedSize: UInt64(uncompSize32),
                isSymlink: isSymlink
            ))
            offset += headerTotal
        }

        return entries
    }

    private static func validateSafeArchiveEntryPath(_ entryName: String) throws {
        if entryName.hasPrefix("/")
            || entryName.hasPrefix("~")
            || entryName.contains("\\")
            || entryName.contains("\0") {
            throw PluginBundleImportError.pathTraversalRejected(
                "Path traversal rejected in plugin archive: '\(entryName)'."
            )
        }
        // Reject Windows drive-letter prefixes such as `C:...`
        if entryName.count >= 2 {
            let secondIdx = entryName.index(after: entryName.startIndex)
            if entryName[secondIdx] == ":" {
                throw PluginBundleImportError.pathTraversalRejected(
                    "Path traversal rejected in plugin archive: '\(entryName)'."
                )
            }
        }
        for rawSegment in entryName.split(separator: "/", omittingEmptySubsequences: false) {
            if rawSegment == ".." {
                throw PluginBundleImportError.pathTraversalRejected(
                    "Path traversal rejected in plugin archive: '\(entryName)'."
                )
            }
        }
    }

    private static func verifyExtractedStagingTree(at extractRoot: URL, fm: FileManager) throws {
        let rootStd = extractRoot.standardizedFileURL
        let rootReal = rootStd.resolvingSymlinksInPath().standardizedFileURL
        var totalFiles = 0
        var totalBytes: UInt64 = 0

        func walk(_ dir: URL, depth: Int) throws {
            let children: [URL]
            do {
                children = try fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                    options: []
                )
            } catch {
                throw PluginBundleImportError.invalidArchive(
                    "Could not inspect extracted archive contents: \(error.localizedDescription)"
                )
            }

            for child in children {
                let childStd = child.standardizedFileURL
                // Reject ANY symbolic link in the extracted tree (including dangling symlinks).
                if (try? fm.destinationOfSymbolicLink(atPath: childStd.path)) != nil {
                    throw PluginBundleImportError.pathTraversalRejected(
                        "Path traversal rejected: symbolic link '\(childStd.lastPathComponent)' is not allowed in plugin archives."
                    )
                }

                let childReal = childStd.resolvingSymlinksInPath().standardizedFileURL
                guard isStrictlyInside(candidate: childReal, directory: rootReal) else {
                    throw PluginBundleImportError.pathTraversalRejected(
                        "Path traversal rejected: extracted entry '\(childStd.lastPathComponent)' escapes staging directory."
                    )
                }

                var childIsDir: ObjCBool = false
                guard fm.fileExists(atPath: childStd.path, isDirectory: &childIsDir) else {
                    continue
                }
                if childIsDir.boolValue {
                    guard depth < 12 else {
                        throw PluginBundleImportError.invalidArchive(
                            "Plugin archive directory nesting exceeds maximum allowed depth."
                        )
                    }
                    try walk(childStd, depth: depth + 1)
                } else {
                    totalFiles += 1
                    if totalFiles > maxArchiveEntryCount {
                        throw PluginBundleImportError.invalidArchive(
                            "Plugin archive exceeds maximum allowed file count (\(maxArchiveEntryCount))."
                        )
                    }
                    let attrs = try fm.attributesOfItem(atPath: childStd.path)
                    let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                    let (nextTotal, overflow) = totalBytes.addingReportingOverflow(size)
                    if overflow || nextTotal > maxArchiveUncompressedBytes {
                        throw PluginBundleImportError.invalidArchive(
                            "Plugin archive exceeds maximum allowed extracted size (\(maxArchiveUncompressedBytes / (1024 * 1024)) MB)."
                        )
                    }
                    totalBytes = nextTotal
                }
            }
        }

        try walk(rootStd, depth: 0)
    }

    private static func locateExtractedArchiveBundleRoot(
        in extractRoot: URL,
        archiveName: String,
        fm: FileManager
    ) throws -> URL {
        // Count every plugin manifest anywhere under `extractRoot` (ignoring `__MACOSX` / hidden metadata)
        // to ensure the archive contains a single unambiguous plugin manifest.
        var allManifests: [URL] = []
        func findManifests(_ dir: URL, depth: Int) {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = item.lastPathComponent
                if name == "__MACOSX" || name == ".DS_Store" { continue }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: item.path, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    if depth < 6 { findManifests(item, depth: depth + 1) }
                } else {
                    let lower = name.lowercased()
                    if lower == "manifest.tsplugin.json" || lower == "plugin.json" || lower.hasSuffix(".tsplugin.json") {
                        allManifests.append(item.standardizedFileURL)
                    }
                }
            }
        }
        findManifests(extractRoot, depth: 0)

        if allManifests.isEmpty {
            throw PluginBundleImportError.noManifestInDirectory(
                "No manifest.tsplugin.json, plugin.json, or *.tsplugin.json found in '\(archiveName)'."
            )
        }
        if allManifests.count > 1 {
            throw PluginBundleImportError.multipleManifestsInDirectory(
                "Plugin archive '\(archiveName)' contains multiple plugin manifests."
            )
        }

        // Check if `extractRoot` directly contains the manifest, or a single top-level bundle folder does.
        if (try? locateDirectoryManifest(in: extractRoot, fm: fm)) != nil {
            return extractRoot
        }

        let topEntries = (try? fm.contentsOfDirectory(
            at: extractRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let visibleTopEntries = topEntries.filter {
            let name = $0.lastPathComponent
            return name != "__MACOSX" && name != ".DS_Store"
        }
        let topDirs = visibleTopEntries.filter { entry in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: entry.path, isDirectory: &isDir) && isDir.boolValue
        }

        if visibleTopEntries.count == 1, let singleDir = topDirs.first,
           (try? locateDirectoryManifest(in: singleDir, fm: fm)) != nil {
            return singleDir.standardizedFileURL
        }

        throw PluginBundleImportError.noManifestInDirectory(
            "No manifest.tsplugin.json, plugin.json, or *.tsplugin.json found at the root of '\(archiveName)'."
        )
    }
}

// MARK: - Portable `.tsplugin.zip` Plugin Bundle Archiver

struct ExportedPluginArchiveResult: Sendable, Equatable {
    let archiveURL: URL
    let pluginID: String
    let displayName: String
    let kind: PluginKind
    let archivedFiles: [String]
}

struct PluginPackExportReport: Sendable, Equatable {
    let archiveURL: URL
    let pluginCount: Int
    let archivedFiles: [String]
    let skippedEntries: [String]
}

enum PluginBundleArchiveError: LocalizedError, Equatable {
    case builtInPluginProtected(String)
    case pluginNotFound(String)
    case noUserPluginsToBackup(String)
    case pathOutsidePluginsDirectory(String)
    case invalidManifest(String)
    case archiveCreationFailed(String)

    var errorDescription: String? {
        switch self {
        case .builtInPluginProtected(let msg),
             .pluginNotFound(let msg),
             .noUserPluginsToBackup(let msg),
             .pathOutsidePluginsDirectory(let msg),
             .invalidManifest(let msg),
             .archiveCreationFailed(let msg):
            return msg
        }
    }
}

/// Exports a validated user plugin strictly inside `<userDataDirectory>/plugins/` as a portable
/// `.tsplugin.zip` archive containing ONLY that plugin's clean bundle (manifest + referenced
/// `.metal`/`.lobster` asset or dedicated unshared plugin folder).
enum PluginBundleArchiver {
    @discardableResult
    static func exportPluginArchive(
        manifestURL: URL,
        pluginsDirectory: URL,
        to destinationURL: URL,
        kind: PluginKind? = nil,
        pluginID: String? = nil
    ) throws -> ExportedPluginArchiveResult {
        if let rawID = pluginID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty {
            try assertNotBuiltIn(id: rawID, kind: kind)
        }

        let fm = FileManager.default
        let pluginsDirStd = pluginsDirectory.standardizedFileURL
        var pluginsIsDir: ObjCBool = false
        guard fm.fileExists(atPath: pluginsDirStd.path, isDirectory: &pluginsIsDir),
              pluginsIsDir.boolValue else {
            throw PluginBundleArchiveError.pathOutsidePluginsDirectory(
                "Plugins directory does not exist: \(pluginsDirStd.path)"
            )
        }
        let pluginsDirReal = pluginsDirStd.resolvingSymlinksInPath().standardizedFileURL

        let manifestStd = manifestURL.standardizedFileURL
        guard isStrictlyInside(candidate: manifestStd, directory: pluginsDirStd) else {
            throw PluginBundleArchiveError.pathOutsidePluginsDirectory(
                "Refused export: manifest '\(manifestStd.path)' is not strictly inside plugins directory."
            )
        }
        if let symDest = try? fm.destinationOfSymbolicLink(atPath: manifestStd.path) {
            let resolvedDest: URL
            if (symDest as NSString).isAbsolutePath {
                resolvedDest = URL(fileURLWithPath: symDest).standardizedFileURL
            } else {
                resolvedDest = manifestStd.deletingLastPathComponent().appendingPathComponent(symDest).standardizedFileURL
            }
            let resolvedDestReal = resolvedDest.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(candidate: resolvedDestReal, directory: pluginsDirReal) else {
                throw PluginBundleArchiveError.pathOutsidePluginsDirectory(
                    "Refused export: symlinked manifest escapes plugins directory."
                )
            }
        }

        let manifestReal = manifestStd.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictlyInside(candidate: manifestReal, directory: pluginsDirReal) else {
            throw PluginBundleArchiveError.pathOutsidePluginsDirectory(
                "Refused export: resolved manifest path escapes plugins directory."
            )
        }

        var manifestIsDir: ObjCBool = false
        guard fm.fileExists(atPath: manifestStd.path, isDirectory: &manifestIsDir),
              !manifestIsDir.boolValue else {
            throw PluginBundleArchiveError.pluginNotFound(
                "Plugin manifest not found: \(manifestStd.lastPathComponent)"
            )
        }

        // Parse manifest metadata & enforce built-in protection.
        let manifestData: Data
        do {
            manifestData = try Data(contentsOf: manifestStd)
        } catch {
            throw PluginBundleArchiveError.invalidManifest(
                "Could not read plugin manifest '\(manifestStd.lastPathComponent)': \(error.localizedDescription)"
            )
        }
        guard let rawDict = (try? JSONSerialization.jsonObject(with: manifestData, options: [])) as? [String: Any] else {
            throw PluginBundleArchiveError.invalidManifest(
                "Malformed plugin manifest '\(manifestStd.lastPathComponent)'."
            )
        }

        let resolvedKind: PluginKind
        if let rawKind = rawDict["kind"] as? String {
            let norm = rawKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if norm.isEmpty || norm == "transition" {
                resolvedKind = .transition
            } else if norm == "script" {
                resolvedKind = .script
            } else if norm == "theme" {
                resolvedKind = .theme
            } else {
                throw PluginBundleArchiveError.invalidManifest("Unsupported plugin kind '\(rawKind)'.")
            }
        } else {
            resolvedKind = kind ?? .transition
        }

        let resolvedID = ((rawDict["id"] as? String) ?? pluginID ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedID.isEmpty else {
            throw PluginBundleArchiveError.invalidManifest("Plugin manifest is missing 'id'.")
        }
        try assertNotBuiltIn(id: resolvedID, kind: resolvedKind)

        let displayName = ((rawDict["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 } ?? resolvedID

        let sanitizedFolderName = PluginBundleImporter.sanitizeDirectoryName(resolvedID)
        guard !sanitizedFolderName.isEmpty else {
            throw PluginBundleArchiveError.invalidManifest("Plugin ID '\(resolvedID)' cannot be mapped to a safe bundle folder.")
        }

        var referencedAssets: [String] = []
        if let shader = (rawDict["shaderFile"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !shader.isEmpty {
            referencedAssets.append(shader)
        }
        if let script = (rawDict["scriptFile"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !script.isEmpty {
            referencedAssets.append(script)
        }

        let parentDirStd = manifestStd.deletingLastPathComponent().standardizedFileURL
        let parentDirReal = parentDirStd.resolvingSymlinksInPath().standardizedFileURL

        // Determine whether this plugin lives in a dedicated unshared subdirectory strictly inside `pluginsDirectory`.
        var filesToStage: [(relativePath: String, sourceURL: URL)] = []
        var usedDedicatedSubdir = false
        if parentDirReal != pluginsDirReal
            && isStrictlyInside(candidate: parentDirStd, directory: pluginsDirStd)
            && isStrictlyInside(candidate: parentDirReal, directory: pluginsDirReal) {
            let manifestsInSubtree = discoverAllManifestURLs(in: parentDirStd, rootReal: pluginsDirReal, fm: fm)
            let otherManifests = manifestsInSubtree.filter {
                $0.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path != manifestReal.path
            }
            if otherManifests.isEmpty {
                usedDedicatedSubdir = true
                filesToStage = try collectSafeExportFiles(
                    in: parentDirStd,
                    pluginsDirReal: pluginsDirReal,
                    fm: fm
                )
            }
        }

        if !usedDedicatedSubdir {
            // Standalone top-level manifest or shared folder: stage ONLY the manifest + referenced asset(s).
            filesToStage.append(("manifest.tsplugin.json", manifestStd))
            for relAsset in referencedAssets {
                guard let assetURL = resolveContainedExportAsset(
                    relativePath: relAsset,
                    baseDirStd: parentDirStd,
                    pluginsDirStd: pluginsDirStd,
                    pluginsDirReal: pluginsDirReal,
                    fm: fm
                ) else {
                    throw PluginBundleArchiveError.pathOutsidePluginsDirectory(
                        "Refused export: referenced asset '\(relAsset)' escapes plugins directory."
                    )
                }
                var assetIsDir: ObjCBool = false
                guard fm.fileExists(atPath: assetURL.path, isDirectory: &assetIsDir), !assetIsDir.boolValue else {
                    throw PluginBundleArchiveError.pluginNotFound(
                        "Referenced plugin asset not found: \(relAsset)"
                    )
                }
                filesToStage.append((normalizedRelativePath(relAsset), assetURL))
            }
        }

        // Stage clean bundle into an isolated temp directory, zip via `/usr/bin/ditto -c -k --sequesterRsrc --keepParent`,
        // then atomically write to `destinationURL`.
        let tempRoot = fm.temporaryDirectory
            .appendingPathComponent("tsplugin-export-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        defer { try? fm.removeItem(at: tempRoot) }

        let bundleFolder = tempRoot.appendingPathComponent(sanitizedFolderName, isDirectory: true)
        do {
            try fm.createDirectory(at: bundleFolder, withIntermediateDirectories: true)
        } catch {
            throw PluginBundleArchiveError.archiveCreationFailed(
                "Could not create export staging folder: \(error.localizedDescription)"
            )
        }

        var stagedRelativePaths: [String] = []
        for entry in filesToStage {
            let targetURL = bundleFolder.appendingPathComponent(entry.relativePath).standardizedFileURL
            guard isStrictlyInside(candidate: targetURL, directory: bundleFolder.standardizedFileURL) else {
                throw PluginBundleArchiveError.pathOutsidePluginsDirectory(
                    "Refused export: staged file '\(entry.relativePath)' escapes bundle folder."
                )
            }
            do {
                try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let fileBytes = try Data(contentsOf: entry.sourceURL)
                try fileBytes.write(to: targetURL, options: .atomic)
                stagedRelativePaths.append(entry.relativePath)
            } catch {
                throw PluginBundleArchiveError.archiveCreationFailed(
                    "Failed staging '\(entry.relativePath)': \(error.localizedDescription)"
                )
            }
        }

        let tempZipURL = tempRoot.appendingPathComponent("\(sanitizedFolderName).tsplugin.zip")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", bundleFolder.path, tempZipURL.path]
        let stderrPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrPipe
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            throw PluginBundleArchiveError.archiveCreationFailed(
                "Failed to launch archive tool: \(error.localizedDescription)"
            )
        }
        guard proc.terminationStatus == 0 else {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let suffix = errText.isEmpty ? "" : " (\(errText))"
            throw PluginBundleArchiveError.archiveCreationFailed(
                "Failed to create plugin archive\(suffix)."
            )
        }

        let destStd = destinationURL.standardizedFileURL
        do {
            try fm.createDirectory(at: destStd.deletingLastPathComponent(), withIntermediateDirectories: true)
            let zipBytes = try Data(contentsOf: tempZipURL)
            try zipBytes.write(to: destStd, options: .atomic)
        } catch {
            throw PluginBundleArchiveError.archiveCreationFailed(
                "Failed writing plugin archive to '\(destStd.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        return ExportedPluginArchiveResult(
            archiveURL: destStd,
            pluginID: resolvedID,
            displayName: displayName,
            kind: resolvedKind,
            archivedFiles: stagedRelativePaths.sorted()
        )
    }

    /// Exports all valid user plugin bundles/files inside `<userDataDirectory>/plugins/` into a single
    /// portable `.zip` backup archive, skipping `README.txt`, `.DS_Store`, hidden entries, and any
    /// symbolic links or paths escaping `pluginsDirectory`. Writes atomically via temp file + move/replace.
    @discardableResult
    static func exportAllUserPlugins(
        from pluginsDirectory: URL,
        to destinationZipURL: URL
    ) throws -> PluginPackExportReport {
        let fm = FileManager.default
        let pluginsDirStd = pluginsDirectory.standardizedFileURL
        var pluginsIsDir: ObjCBool = false
        guard fm.fileExists(atPath: pluginsDirStd.path, isDirectory: &pluginsIsDir),
              pluginsIsDir.boolValue else {
            throw PluginBundleArchiveError.noUserPluginsToBackup("No user plugins to back up.")
        }
        let pluginsDirReal = pluginsDirStd.resolvingSymlinksInPath().standardizedFileURL

        var collectedFiles: [(relativePath: String, sourceURL: URL)] = []
        var skippedEntries: [String] = []
        var discoveredManifestCount = 0
        var visitedDirs = Set<String>([pluginsDirReal.path])

        func isPluginManifestFileName(_ name: String) -> Bool {
            let lower = name.lowercased()
            return lower == "manifest.tsplugin.json"
                || lower == "plugin.json"
                || lower.hasSuffix(".tsplugin.json")
        }

        func walk(_ currentDir: URL, relPrefix: String, depth: Int) throws {
            let entries: [URL]
            do {
                entries = try fm.contentsOfDirectory(
                    at: currentDir,
                    includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                    options: []
                )
            } catch {
                throw PluginBundleArchiveError.archiveCreationFailed(
                    "Could not read plugins folder '\(currentDir.lastPathComponent)': \(error.localizedDescription)"
                )
            }

            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = entry.lastPathComponent
                let relPath = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"

                // Skip macOS metadata, hidden files/staging folders, and root `README.txt`.
                if name == ".DS_Store" || name == "__MACOSX" || name.hasPrefix(".") {
                    skippedEntries.append(relPath)
                    continue
                }
                if depth == 0 && name.lowercased() == "readme.txt" {
                    skippedEntries.append(relPath)
                    continue
                }

                // Explicitly skip ALL symlinks (including dangling or escaping symlinks) for safe portable backup.
                let isSymlinkByResource = (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
                let isSymlinkByReadlink = (try? fm.destinationOfSymbolicLink(atPath: entry.path)) != nil
                if isSymlinkByResource || isSymlinkByReadlink {
                    skippedEntries.append(relPath)
                    continue
                }

                // Verify strict lexical & symlink-resolved containment inside `pluginsDirReal`.
                let entryStd = entry.standardizedFileURL
                let entryReal = entryStd.resolvingSymlinksInPath().standardizedFileURL
                guard isStrictlyInside(candidate: entryStd, directory: pluginsDirStd),
                      isStrictlyInside(candidate: entryReal, directory: pluginsDirReal) else {
                    skippedEntries.append(relPath)
                    continue
                }

                var childIsDir: ObjCBool = false
                guard fm.fileExists(atPath: entryStd.path, isDirectory: &childIsDir) else {
                    skippedEntries.append(relPath)
                    continue
                }

                if childIsDir.boolValue {
                    guard depth < 6, visitedDirs.insert(entryReal.path).inserted else {
                        skippedEntries.append(relPath)
                        continue
                    }
                    try walk(entryStd, relPrefix: relPath, depth: depth + 1)
                } else {
                    if isPluginManifestFileName(name) {
                        discoveredManifestCount += 1
                    }
                    collectedFiles.append((relPath, entryStd))
                }
            }
        }

        try walk(pluginsDirStd, relPrefix: "", depth: 0)

        guard discoveredManifestCount > 0, !collectedFiles.isEmpty else {
            throw PluginBundleArchiveError.noUserPluginsToBackup("No user plugins to back up.")
        }

        // Stage clean backup tree into isolated temp directory and archive via `/usr/bin/ditto`.
        let tempRoot = fm.temporaryDirectory
            .appendingPathComponent("tsplugin-pack-backup-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        defer { try? fm.removeItem(at: tempRoot) }

        let packFolderName = "treesheets-plugins-backup"
        let bundleFolder = tempRoot.appendingPathComponent(packFolderName, isDirectory: true)
        do {
            try fm.createDirectory(at: bundleFolder, withIntermediateDirectories: true)
        } catch {
            throw PluginBundleArchiveError.archiveCreationFailed(
                "Could not create plugin backup staging folder: \(error.localizedDescription)"
            )
        }

        var stagedRelativePaths: [String] = []
        for entry in collectedFiles {
            let targetURL = bundleFolder.appendingPathComponent(entry.relativePath).standardizedFileURL
            guard isStrictlyInside(candidate: targetURL, directory: bundleFolder.standardizedFileURL) else {
                skippedEntries.append(entry.relativePath)
                continue
            }
            do {
                try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let fileBytes = try Data(contentsOf: entry.sourceURL)
                try fileBytes.write(to: targetURL, options: .atomic)
                stagedRelativePaths.append(entry.relativePath)
            } catch {
                throw PluginBundleArchiveError.archiveCreationFailed(
                    "Failed staging '\(entry.relativePath)': \(error.localizedDescription)"
                )
            }
        }

        let tempZipURL = tempRoot.appendingPathComponent("\(packFolderName).zip")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", bundleFolder.path, tempZipURL.path]
        let stderrPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrPipe
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            throw PluginBundleArchiveError.archiveCreationFailed(
                "Failed to launch archive tool: \(error.localizedDescription)"
            )
        }
        guard proc.terminationStatus == 0 else {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let suffix = errText.isEmpty ? "" : " (\(errText))"
            throw PluginBundleArchiveError.archiveCreationFailed(
                "Failed to create plugin backup archive\(suffix)."
            )
        }

        // Install atomically via sibling temp file + replace/move in destination directory.
        let destStd = destinationZipURL.standardizedFileURL
        let destParent = destStd.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: destParent, withIntermediateDirectories: true)
            let stagedDestTemp = destParent.appendingPathComponent(".tsplugin-backup-\(UUID().uuidString).tmp.zip")
            defer {
                if fm.fileExists(atPath: stagedDestTemp.path) {
                    try? fm.removeItem(at: stagedDestTemp)
                }
            }
            try fm.copyItem(at: tempZipURL, to: stagedDestTemp)
            if fm.fileExists(atPath: destStd.path) {
                _ = try fm.replaceItemAt(destStd, withItemAt: stagedDestTemp)
            } else {
                try fm.moveItem(at: stagedDestTemp, to: destStd)
            }
        } catch {
            throw PluginBundleArchiveError.archiveCreationFailed(
                "Failed writing plugin backup archive to '\(destStd.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        return PluginPackExportReport(
            archiveURL: destStd,
            pluginCount: discoveredManifestCount,
            archivedFiles: stagedRelativePaths.sorted(),
            skippedEntries: skippedEntries.sorted()
        )
    }

    private static func assertNotBuiltIn(id: String, kind: PluginKind?) throws {
        switch kind {
        case .transition:
            if HierarchyTransitionRegistry.builtInPluginIDs.contains(id) {
                throw PluginBundleArchiveError.builtInPluginProtected(
                    "Built-in transition plugin '\(id)' cannot be exported."
                )
            }
        case .theme:
            if ThemePlugin.builtInThemeIDs.contains(id) {
                throw PluginBundleArchiveError.builtInPluginProtected(
                    "Built-in theme plugin '\(id)' cannot be exported."
                )
            }
        case .script:
            break
        case nil:
            if HierarchyTransitionRegistry.builtInPluginIDs.contains(id)
                || ThemePlugin.builtInThemeIDs.contains(id) {
                throw PluginBundleArchiveError.builtInPluginProtected(
                    "Built-in plugin '\(id)' cannot be exported."
                )
            }
        }
    }

    private static func collectSafeExportFiles(
        in bundleRoot: URL,
        pluginsDirReal: URL,
        fm: FileManager
    ) throws -> [(relativePath: String, sourceURL: URL)] {
        let rootStd = bundleRoot.standardizedFileURL
        let rootReal = rootStd.resolvingSymlinksInPath().standardizedFileURL
        var results: [(relativePath: String, sourceURL: URL)] = []
        var visitedDirs = Set<String>([rootReal.path])

        func walk(_ currentDir: URL, relPrefix: String, depth: Int) throws {
            let entries: [URL]
            do {
                entries = try fm.contentsOfDirectory(
                    at: currentDir,
                    includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )
            } catch {
                throw PluginBundleArchiveError.archiveCreationFailed(
                    "Could not read plugin folder '\(currentDir.lastPathComponent)': \(error.localizedDescription)"
                )
            }

            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = entry.lastPathComponent
                if name == ".DS_Store" || name == "__MACOSX" { continue }
                let relPath = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"

                if let symDest = try? fm.destinationOfSymbolicLink(atPath: entry.path) {
                    let resolvedDest: URL
                    if (symDest as NSString).isAbsolutePath {
                        resolvedDest = URL(fileURLWithPath: symDest).standardizedFileURL
                    } else {
                        resolvedDest = entry.deletingLastPathComponent().appendingPathComponent(symDest).standardizedFileURL
                    }
                    let resolvedDestReal = resolvedDest.resolvingSymlinksInPath().standardizedFileURL
                    guard isStrictlyInside(candidate: resolvedDestReal, directory: rootReal),
                          isStrictlyInside(candidate: resolvedDestReal, directory: pluginsDirReal) else {
                        throw PluginBundleArchiveError.pathOutsidePluginsDirectory(
                            "Refused export: symlink '\(relPath)' escapes plugin directory."
                        )
                    }
                }

                let entryReal = entry.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
                guard isStrictlyInside(candidate: entryReal, directory: rootReal),
                      isStrictlyInside(candidate: entryReal, directory: pluginsDirReal) else {
                    throw PluginBundleArchiveError.pathOutsidePluginsDirectory(
                        "Refused export: '\(relPath)' resolves outside plugin directory."
                    )
                }

                var childIsDir: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &childIsDir) else { continue }
                if childIsDir.boolValue {
                    guard depth < 6, visitedDirs.insert(entryReal.path).inserted else { continue }
                    try walk(entry, relPrefix: relPath, depth: depth + 1)
                } else {
                    results.append((relPath, entry.standardizedFileURL))
                }
            }
        }

        try walk(rootStd, relPrefix: "", depth: 0)
        return results
    }

    private static func resolveContainedExportAsset(
        relativePath: String,
        baseDirStd: URL,
        pluginsDirStd: URL,
        pluginsDirReal: URL,
        fm: FileManager
    ) -> URL? {
        if (relativePath as NSString).isAbsolutePath
            || relativePath.hasPrefix("/")
            || relativePath.hasPrefix("~")
            || relativePath.contains("\\") {
            return nil
        }
        let candidateStd = baseDirStd.appendingPathComponent(relativePath).standardizedFileURL
        guard isStrictlyInside(candidate: candidateStd, directory: baseDirStd),
              isStrictlyInside(candidate: candidateStd, directory: pluginsDirStd) else {
            return nil
        }
        if let symDest = try? fm.destinationOfSymbolicLink(atPath: candidateStd.path) {
            let resolvedDest: URL
            if (symDest as NSString).isAbsolutePath {
                resolvedDest = URL(fileURLWithPath: symDest).standardizedFileURL
            } else {
                resolvedDest = candidateStd.deletingLastPathComponent().appendingPathComponent(symDest).standardizedFileURL
            }
            let resolvedDestReal = resolvedDest.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(candidate: resolvedDestReal, directory: pluginsDirReal) else {
                return nil
            }
        }
        let candidateReal = candidateStd.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictlyInside(candidate: candidateReal, directory: pluginsDirReal) else {
            return nil
        }
        return candidateStd
    }

    private static func discoverAllManifestURLs(in directory: URL, rootReal: URL, fm: FileManager) -> [URL] {
        var manifests: [URL] = []
        var visitedDirs = Set<String>()
        let startReal = directory.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        visitedDirs.insert(startReal.path)

        func walk(_ dir: URL, depth: Int) {
            guard let entries = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else {
                return
            }
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &isDir) else { continue }
                let entryReal = entry.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
                guard isStrictlyInside(candidate: entryReal, directory: rootReal) else { continue }
                if isDir.boolValue {
                    guard depth < 6, visitedDirs.insert(entryReal.path).inserted else { continue }
                    walk(entry, depth: depth + 1)
                } else {
                    let lower = entry.lastPathComponent.lowercased()
                    if lower == "manifest.tsplugin.json" || lower == "plugin.json" || lower.hasSuffix(".tsplugin.json") {
                        manifests.append(entry.standardizedFileURL)
                    }
                }
            }
        }

        walk(directory, depth: 0)
        return manifests
    }

    private static func normalizedRelativePath(_ raw: String) -> String {
        var components: [String] = []
        for part in raw.split(separator: "/") {
            let s = String(part)
            if s.isEmpty || s == "." { continue }
            components.append(s)
        }
        return components.joined(separator: "/")
    }

    private static func isStrictlyInside(candidate: URL, directory: URL) -> Bool {
        let dirPath = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        let candPath = candidate.path
        return candPath.hasPrefix(dirPath) && candPath.count > dirPath.count
    }
}

// MARK: - Safe Sandboxed User Plugin Uninstaller

struct UninstalledPluginResult: Sendable, Equatable {
    let removedURLs: [URL]
    let removedContainingDirectory: Bool
}

enum PluginBundleUninstallError: LocalizedError, Equatable {
    case builtInPluginProtected(String)
    case pluginNotFound(String)
    case pathOutsidePluginsDirectory(String)
    case removeFailed(String)

    var errorDescription: String? {
        switch self {
        case .builtInPluginProtected(let msg),
             .pluginNotFound(let msg),
             .pathOutsidePluginsDirectory(let msg),
             .removeFailed(let msg):
            return msg
        }
    }
}

/// Safely uninstalls user drop-in plugins strictly inside `<userDataDirectory>/plugins/`:
/// - Refuses built-in transition & theme plugin IDs.
/// - Verifies lexical & symlink-resolved containment strictly inside `pluginsDirectory` (never removing
///   `pluginsDirectory` itself or anything outside it).
/// - Removes a dedicated plugin subfolder when no other plugin manifests share that folder, or removes
///   a top-level manifest plus its unshared sibling `shaderFile` / `scriptFile`.
enum PluginBundleUninstaller {
    @discardableResult
    static func uninstallUserPlugin(
        manifestURL: URL,
        pluginsDirectory: URL,
        kind: PluginKind? = nil,
        pluginID: String? = nil
    ) throws -> UninstalledPluginResult {
        if let rawID = pluginID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty {
            try assertNotBuiltIn(id: rawID, kind: kind)
        }

        let fm = FileManager.default
        let pluginsDirStd = pluginsDirectory.standardizedFileURL
        var pluginsIsDir: ObjCBool = false
        guard fm.fileExists(atPath: pluginsDirStd.path, isDirectory: &pluginsIsDir),
              pluginsIsDir.boolValue else {
            throw PluginBundleUninstallError.pathOutsidePluginsDirectory(
                "Plugins directory does not exist: \(pluginsDirStd.path)"
            )
        }
        let pluginsDirReal = pluginsDirStd.resolvingSymlinksInPath().standardizedFileURL

        let manifestStd = manifestURL.standardizedFileURL
        guard isStrictlyInside(candidate: manifestStd, directory: pluginsDirStd) else {
            throw PluginBundleUninstallError.pathOutsidePluginsDirectory(
                "Refused uninstall: target '\(manifestStd.path)' is not strictly inside plugins directory."
            )
        }

        // Catch symlinks (including dangling ones) whose destination escapes `pluginsDirectory`.
        if let symDest = try? fm.destinationOfSymbolicLink(atPath: manifestStd.path) {
            let resolvedDest: URL
            if (symDest as NSString).isAbsolutePath {
                resolvedDest = URL(fileURLWithPath: symDest).standardizedFileURL
            } else {
                resolvedDest = manifestStd.deletingLastPathComponent().appendingPathComponent(symDest).standardizedFileURL
            }
            let resolvedDestReal = resolvedDest.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(candidate: resolvedDestReal, directory: pluginsDirReal) else {
                throw PluginBundleUninstallError.pathOutsidePluginsDirectory(
                    "Refused uninstall: symlinked manifest escapes plugins directory."
                )
            }
        }

        let manifestReal = manifestStd.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictlyInside(candidate: manifestReal, directory: pluginsDirReal) else {
            throw PluginBundleUninstallError.pathOutsidePluginsDirectory(
                "Refused uninstall: resolved manifest path escapes plugins directory."
            )
        }

        var manifestIsDir: ObjCBool = false
        guard fm.fileExists(atPath: manifestStd.path, isDirectory: &manifestIsDir),
              !manifestIsDir.boolValue else {
            throw PluginBundleUninstallError.pluginNotFound(
                "Plugin manifest not found: \(manifestStd.lastPathComponent)"
            )
        }

        // Parse manifest JSON (best-effort) to double-check built-in ID protection and discover sibling assets.
        let parsedManifest = parseManifestMetadata(at: manifestStd)
        if let manifestID = parsedManifest.id {
            try assertNotBuiltIn(id: manifestID, kind: parsedManifest.kind ?? kind)
        }

        let parentDirStd = manifestStd.deletingLastPathComponent().standardizedFileURL
        let parentDirReal = parentDirStd.resolvingSymlinksInPath().standardizedFileURL

        // Dedicated plugin subdirectory: if `parentDir` sits strictly inside `pluginsDirectory` and holds
        // no other plugin manifests anywhere inside it, remove the entire plugin folder cleanly.
        if parentDirReal != pluginsDirReal
            && isStrictlyInside(candidate: parentDirStd, directory: pluginsDirStd)
            && isStrictlyInside(candidate: parentDirReal, directory: pluginsDirReal) {
            let manifestsInSubtree = discoverAllManifestURLs(in: parentDirStd, rootReal: pluginsDirReal, fm: fm)
            let otherManifests = manifestsInSubtree.filter {
                $0.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path != manifestReal.path
            }
            if otherManifests.isEmpty {
                do {
                    try fm.removeItem(at: parentDirStd)
                } catch {
                    throw PluginBundleUninstallError.removeFailed(
                        "Failed removing plugin folder '\(parentDirStd.lastPathComponent)': \(error.localizedDescription)"
                    )
                }
                return UninstalledPluginResult(removedURLs: [parentDirStd], removedContainingDirectory: true)
            }
        }

        // Top-level manifest (`plugins/foo.tsplugin.json`) or shared folder:
        // collect assets referenced by OTHER manifests in `pluginsDirectory` so shared files are preserved.
        let allManifests = discoverAllManifestURLs(in: pluginsDirStd, rootReal: pluginsDirReal, fm: fm)
        var otherReferencedCanonicalPaths = Set<String>()
        for otherURL in allManifests {
            let otherReal = otherURL.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
            if otherReal.path == manifestReal.path { continue }
            let otherMeta = parseManifestMetadata(at: otherURL)
            let otherBaseDir = otherURL.deletingLastPathComponent().standardizedFileURL
            for relAsset in otherMeta.referencedRelativeFiles {
                if let assetURL = resolveContainedAsset(
                    relativePath: relAsset,
                    baseDirStd: otherBaseDir,
                    pluginsDirStd: pluginsDirStd,
                    pluginsDirReal: pluginsDirReal,
                    fm: fm
                ) {
                    otherReferencedCanonicalPaths.insert(
                        assetURL.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path
                    )
                }
            }
        }

        var removedURLs: [URL] = []
        do {
            try fm.removeItem(at: manifestStd)
            removedURLs.append(manifestStd)
        } catch {
            throw PluginBundleUninstallError.removeFailed(
                "Failed removing plugin manifest '\(manifestStd.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        for relAsset in parsedManifest.referencedRelativeFiles {
            guard let assetURL = resolveContainedAsset(
                relativePath: relAsset,
                baseDirStd: parentDirStd,
                pluginsDirStd: pluginsDirStd,
                pluginsDirReal: pluginsDirReal,
                fm: fm
            ) else {
                continue
            }
            let assetRealPath = assetURL.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard !otherReferencedCanonicalPaths.contains(assetRealPath) else {
                continue
            }
            var assetIsDir: ObjCBool = false
            guard fm.fileExists(atPath: assetURL.path, isDirectory: &assetIsDir),
                  !assetIsDir.boolValue else {
                continue
            }
            do {
                try fm.removeItem(at: assetURL)
                removedURLs.append(assetURL)
            } catch {
                // Manifest is already removed; report removal failure cleanly if sibling deletion errors.
                throw PluginBundleUninstallError.removeFailed(
                    "Failed removing plugin asset '\(assetURL.lastPathComponent)': \(error.localizedDescription)"
                )
            }
        }

        return UninstalledPluginResult(removedURLs: removedURLs, removedContainingDirectory: false)
    }

    private struct ManifestMetadata {
        let kind: PluginKind?
        let id: String?
        let referencedRelativeFiles: [String]
    }

    private static func assertNotBuiltIn(id: String, kind: PluginKind?) throws {
        switch kind {
        case .transition:
            if HierarchyTransitionRegistry.builtInPluginIDs.contains(id) {
                throw PluginBundleUninstallError.builtInPluginProtected(
                    "Built-in transition plugin '\(id)' cannot be uninstalled."
                )
            }
        case .theme:
            if ThemePlugin.builtInThemeIDs.contains(id) {
                throw PluginBundleUninstallError.builtInPluginProtected(
                    "Built-in theme plugin '\(id)' cannot be uninstalled."
                )
            }
        case .script:
            break
        case nil:
            if HierarchyTransitionRegistry.builtInPluginIDs.contains(id)
                || ThemePlugin.builtInThemeIDs.contains(id) {
                throw PluginBundleUninstallError.builtInPluginProtected(
                    "Built-in plugin '\(id)' cannot be uninstalled."
                )
            }
        }
    }

    private static func parseManifestMetadata(at manifestURL: URL) -> ManifestMetadata {
        guard let data = try? Data(contentsOf: manifestURL),
              let dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any] else {
            return ManifestMetadata(kind: nil, id: nil, referencedRelativeFiles: [])
        }
        let kind: PluginKind?
        if let rawKind = dict["kind"] as? String {
            let norm = rawKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if norm.isEmpty || norm == "transition" {
                kind = .transition
            } else if norm == "script" {
                kind = .script
            } else if norm == "theme" {
                kind = .theme
            } else {
                kind = nil
            }
        } else {
            kind = .transition
        }
        let id = (dict["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var refs: [String] = []
        if let shader = (dict["shaderFile"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !shader.isEmpty {
            refs.append(shader)
        }
        if let script = (dict["scriptFile"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !script.isEmpty {
            refs.append(script)
        }
        return ManifestMetadata(kind: kind, id: id?.isEmpty == false ? id : nil, referencedRelativeFiles: refs)
    }

    private static func resolveContainedAsset(
        relativePath: String,
        baseDirStd: URL,
        pluginsDirStd: URL,
        pluginsDirReal: URL,
        fm: FileManager
    ) -> URL? {
        if (relativePath as NSString).isAbsolutePath
            || relativePath.hasPrefix("/")
            || relativePath.hasPrefix("~")
            || relativePath.contains("\\") {
            return nil
        }
        let candidateStd = baseDirStd.appendingPathComponent(relativePath).standardizedFileURL
        guard isStrictlyInside(candidate: candidateStd, directory: pluginsDirStd) else {
            return nil
        }
        if let symDest = try? fm.destinationOfSymbolicLink(atPath: candidateStd.path) {
            let resolvedDest: URL
            if (symDest as NSString).isAbsolutePath {
                resolvedDest = URL(fileURLWithPath: symDest).standardizedFileURL
            } else {
                resolvedDest = candidateStd.deletingLastPathComponent().appendingPathComponent(symDest).standardizedFileURL
            }
            let resolvedDestReal = resolvedDest.resolvingSymlinksInPath().standardizedFileURL
            guard isStrictlyInside(candidate: resolvedDestReal, directory: pluginsDirReal) else {
                return nil
            }
        }
        let candidateReal = candidateStd.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictlyInside(candidate: candidateReal, directory: pluginsDirReal) else {
            return nil
        }
        return candidateStd
    }

    private static func discoverAllManifestURLs(in directory: URL, rootReal: URL, fm: FileManager) -> [URL] {
        var manifests: [URL] = []
        var visitedDirs = Set<String>()
        let startReal = directory.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        visitedDirs.insert(startReal.path)

        func walk(_ dir: URL, depth: Int) {
            guard let entries = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else {
                return
            }
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &isDir) else { continue }
                let entryReal = entry.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
                guard isStrictlyInside(candidate: entryReal, directory: rootReal) else { continue }
                if isDir.boolValue {
                    guard depth < 6, visitedDirs.insert(entryReal.path).inserted else { continue }
                    walk(entry, depth: depth + 1)
                } else {
                    let lower = entry.lastPathComponent.lowercased()
                    if lower == "manifest.tsplugin.json" || lower == "plugin.json" || lower.hasSuffix(".tsplugin.json") {
                        manifests.append(entry.standardizedFileURL)
                    }
                }
            }
        }

        walk(directory, depth: 0)
        return manifests
    }

    private static func isStrictlyInside(candidate: URL, directory: URL) -> Bool {
        let dirPath = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        let candPath = candidate.path
        return candPath.hasPrefix(dirPath) && candPath.count > dirPath.count
    }
}

// MARK: - Live `plugins/` Directory Auto-Reload Watcher

/// Lightweight, leak-free filesystem watcher monitoring `<userDataDirectory>/plugins/` (plus subdirectories
/// up to depth 3 and plugin files `.tsplugin.json`, `plugin.json`, `.metal`, `.lobster`) using
/// `DispatchSource.makeFileSystemObjectSource` + debounced directory/file fingerprint verification.
final class PluginDirectoryWatcher: @unchecked Sendable {
    private static let maxWatchedDescriptors = 160
    private static let maxContentHashBytes: Int64 = 512 * 1024

    private struct FileFingerprint: Equatable {
        let isDirectory: Bool
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let contentHash: UInt64
    }

    private struct DirectorySnapshot {
        let fingerprint: [String: FileFingerprint]
        let watchDirectories: [URL]
        let watchFiles: [URL]
    }

    let directoryURL: URL
    let debounceInterval: TimeInterval

    private let queue = DispatchQueue(label: "com.treesheets.plugin-directory-watcher", qos: .utility)
    private let callbackQueue: DispatchQueue
    private let onChange: @Sendable () -> Void

    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private var parentSource: DispatchSourceFileSystemObject? = nil
    private var pendingWorkItem: DispatchWorkItem? = nil
    private var lastFingerprint: [String: FileFingerprint] = [:]
    private var running: Bool = false

    private let stateLock = NSLock()
    private var cachedIsRunning: Bool = false
    private var cachedWatchedCount: Int = 0

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedIsRunning
    }

    var watchedDescriptorCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedWatchedCount
    }

    init(
        directoryURL: URL,
        debounceInterval: TimeInterval = 0.15,
        callbackQueue: DispatchQueue = .main,
        onChange: @escaping @Sendable () -> Void
    ) {
        self.directoryURL = directoryURL.standardizedFileURL
        self.debounceInterval = max(0.02, debounceInterval)
        self.callbackQueue = callbackQueue
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    /// Starts watching `directoryURL` (arming baseline snapshot & `DispatchSource` descriptors synchronously).
    func start() {
        queue.sync {
            guard !running else { return }
            running = true
            let snapshot = Self.scanDirectory(directoryURL)
            lastFingerprint = snapshot.fingerprint
            rebuildSources(for: snapshot)
            updateCachedState()
        }
    }

    /// Cancels all active `DispatchSource` descriptors and pending debounce tasks cleanly.
    func stop() {
        queue.sync {
            guard running || !sources.isEmpty || parentSource != nil || pendingWorkItem != nil else { return }
            running = false
            pendingWorkItem?.cancel()
            pendingWorkItem = nil
            for (_, source) in sources {
                source.cancel()
            }
            sources.removeAll()
            parentSource?.cancel()
            parentSource = nil
            updateCachedState()
        }
    }

    /// Resynchronizes the watcher's baseline snapshot & watched descriptors without firing `onChange`
    /// (called after internal plugin installs so the app does not trigger a redundant duplicate reload).
    func refreshBaseline() {
        queue.sync {
            guard running else { return }
            pendingWorkItem?.cancel()
            pendingWorkItem = nil
            let snapshot = Self.scanDirectory(directoryURL)
            lastFingerprint = snapshot.fingerprint
            rebuildSources(for: snapshot)
            updateCachedState()
        }
    }

    /// Explicitly scans `directoryURL` now; if changes are detected, refreshes descriptors and optionally
    /// invokes `onChange` immediately. Returns `true` if a change was detected.
    @discardableResult
    func scanNow(fireOnChange: Bool = true) -> Bool {
        var didChange = false
        queue.sync {
            let snapshot = Self.scanDirectory(directoryURL)
            if running {
                rebuildSources(for: snapshot)
                updateCachedState()
            }
            if snapshot.fingerprint != lastFingerprint {
                lastFingerprint = snapshot.fingerprint
                pendingWorkItem?.cancel()
                pendingWorkItem = nil
                didChange = true
            }
        }
        if didChange && fireOnChange {
            let cb = onChange
            callbackQueue.async {
                cb()
            }
        }
        return didChange
    }

    // MARK: - Internal Queue-Confined Helpers

    private func updateCachedState() {
        let count = sources.count + (parentSource == nil ? 0 : 1)
        let active = running
        stateLock.lock()
        cachedIsRunning = active
        cachedWatchedCount = count
        stateLock.unlock()
    }

    private func scheduleDebouncedScan() {
        guard running else { return }
        pendingWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            self.pendingWorkItem = nil
            let snapshot = Self.scanDirectory(self.directoryURL)
            self.rebuildSources(for: snapshot)
            self.updateCachedState()
            if snapshot.fingerprint != self.lastFingerprint {
                self.lastFingerprint = snapshot.fingerprint
                let cb = self.onChange
                self.callbackQueue.async {
                    cb()
                }
            }
        }
        pendingWorkItem = work
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }

    private func rebuildSources(for snapshot: DirectorySnapshot) {
        // Cancel existing sources (cancel handlers close each FD cleanly)
        for (_, source) in sources {
            source.cancel()
        }
        sources.removeAll(keepingCapacity: true)
        parentSource?.cancel()
        parentSource = nil

        guard running else { return }

        var remainingBudget = Self.maxWatchedDescriptors

        // If `plugins/` does not exist yet, watch its parent directory so external creation is detected live.
        if snapshot.watchDirectories.isEmpty {
            let parentDir = directoryURL.deletingLastPathComponent().standardizedFileURL
            if let src = makeSource(for: parentDir) {
                parentSource = src
            }
            return
        }

        // Prioritize directories first, then individual plugin files so in-place edits also trigger immediately.
        for dirURL in snapshot.watchDirectories where remainingBudget > 0 {
            if let src = makeSource(for: dirURL) {
                sources[dirURL.path] = src
                remainingBudget -= 1
            }
        }
        for fileURL in snapshot.watchFiles where remainingBudget > 0 {
            if sources[fileURL.path] != nil { continue }
            if let src = makeSource(for: fileURL) {
                sources[fileURL.path] = src
                remainingBudget -= 1
            }
        }
    }

    private func makeSource(for url: URL) -> DispatchSourceFileSystemObject? {
        let fd = Darwin.open(url.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .extend, .attrib],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.scheduleDebouncedScan()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        return source
    }

    private static func isWatchedPluginFileName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".tsplugin.json")
            || lower == "plugin.json"
            || lower.hasSuffix(".metal")
            || lower.hasSuffix(".lobster")
    }

    private static func fileFingerprint(for url: URL, isDirectory: Bool) -> FileFingerprint? {
        var st = Darwin.stat()
        let statResult: Int32 = url.path.withCString { cPath in
            stat(cPath, &st)
        }
        guard statResult == 0 else { return nil }
        var hash: UInt64 = 0
        if !isDirectory && st.st_size >= 0 && st.st_size <= maxContentHashBytes {
            if let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) {
                var h: UInt64 = 14695981039346656037
                for byte in data {
                    h ^= UInt64(byte)
                    h &*= 1099511628211
                }
                hash = h
            }
        }
        return FileFingerprint(
            isDirectory: isDirectory,
            inode: UInt64(st.st_ino),
            size: Int64(st.st_size),
            mtimeSec: Int(st.st_mtimespec.tv_sec),
            mtimeNsec: Int(st.st_mtimespec.tv_nsec),
            contentHash: hash
        )
    }

    private static func scanDirectory(_ rootDir: URL) -> DirectorySnapshot {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootDir.path, isDirectory: &isDir), isDir.boolValue else {
            return DirectorySnapshot(fingerprint: [:], watchDirectories: [], watchFiles: [])
        }

        let rootStd = rootDir.standardizedFileURL
        let rootReal = rootStd.resolvingSymlinksInPath().standardizedFileURL
        var fingerprints: [String: FileFingerprint] = [:]
        var dirs: [URL] = [rootStd]
        var files: [URL] = []
        var visited = Set<String>([rootReal.path])

        func isInsideRoot(_ candidate: URL) -> Bool {
            let dirPath = rootReal.path.hasSuffix("/") ? rootReal.path : rootReal.path + "/"
            return candidate.path.hasPrefix(dirPath) && candidate.path.count > dirPath.count
        }

        func walk(_ currentDir: URL, relPrefix: String, depth: Int) {
            guard let entries = try? fm.contentsOfDirectory(
                at: currentDir,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else {
                return
            }

            let sorted = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for entry in sorted {
                let name = entry.lastPathComponent
                let relPath = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
                var childIsDir: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &childIsDir) else { continue }

                let childReal = entry.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
                guard isInsideRoot(childReal) else { continue }

                if childIsDir.boolValue {
                    guard depth < 3 else { continue }
                    guard visited.insert(childReal.path).inserted else { continue }
                    dirs.append(entry.standardizedFileURL)
                    if let fp = fileFingerprint(for: entry, isDirectory: true) {
                        fingerprints[relPath] = fp
                    }
                    walk(entry, relPrefix: relPath, depth: depth + 1)
                } else if isWatchedPluginFileName(name) {
                    files.append(entry.standardizedFileURL)
                    if let fp = fileFingerprint(for: entry, isDirectory: false) {
                        fingerprints[relPath] = fp
                    }
                }
            }
        }

        walk(rootStd, relPrefix: "", depth: 0)
        return DirectorySnapshot(fingerprint: fingerprints, watchDirectories: dirs, watchFiles: files)
    }
}

// MARK: - TreeSheetsPluginKit 1-Click Plugin Scaffolder (`PluginScaffolder`)

struct PluginScaffoldResult: Sendable, Equatable {
    let kind: UserPluginKind
    let id: String
    let displayName: String
    let directoryURL: URL
    let manifestURL: URL
    let assetURL: URL?
    let createdFiles: [String]
}

enum PluginScaffoldError: LocalizedError, Equatable {
    case emptyDisplayName(String)
    case invalidPluginID(String)
    case reservedBuiltInID(String)
    case duplicatePluginID(String)
    case pathTraversalRejected(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyDisplayName(let msg),
             .invalidPluginID(let msg),
             .reservedBuiltInID(let msg),
             .duplicatePluginID(let msg),
             .pathTraversalRejected(let msg),
             .writeFailed(let msg):
            return msg
        }
    }
}

/// Atomically scaffolds a ready-to-run drop-in plugin bundle (`.transition`, `.script`, or `.theme`)
/// inside `<userDataDirectory>/plugins/<id>/` with strict pre-flight validation and zero partial writes on failure.
enum PluginScaffolder {
    static let maxPluginIDLength = 48
    static let fallbackSanitizedID = "custom-plugin"

    /// Converts a human display name into a clean lowercase `[a-z0-9_-]` plugin ID
    /// (e.g., `"My Pulse Glow"` -> `"my-pulse-glow"`), falling back to `"custom-plugin"` when empty/non-ASCII.
    static func sanitizedPluginID(from displayName: String) -> String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = ""
        var lastWasHyphen = false
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if (v >= 0x41 && v <= 0x5A) { // A-Z -> a-z
                if let lower = UnicodeScalar(v + 32) {
                    result.unicodeScalars.append(lower)
                    lastWasHyphen = false
                }
            } else if (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) { // a-z, 0-9
                result.unicodeScalars.append(scalar)
                lastWasHyphen = false
            } else if scalar == "_" {
                if !result.isEmpty {
                    result.append("_")
                    lastWasHyphen = false
                }
            } else if scalar == "-" || CharacterSet.whitespacesAndNewlines.contains(scalar) || !CharacterSet.alphanumerics.contains(scalar) {
                if !result.isEmpty && !lastWasHyphen {
                    result.append("-")
                    lastWasHyphen = true
                }
            } else {
                // Non-ASCII alphanumeric (e.g., CJK): separate tokens if needed without emitting invalid ID bytes.
                if !result.isEmpty && !lastWasHyphen {
                    result.append("-")
                    lastWasHyphen = true
                }
            }
        }
        var cleaned = result.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        if cleaned.count > maxPluginIDLength {
            cleaned = String(cleaned.prefix(maxPluginIDLength))
                .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        }
        return cleaned.isEmpty ? fallbackSanitizedID : cleaned
    }

    /// Validates `rawID` strictly against `[A-Za-z0-9_-]{1,48}`, path traversal, built-in IDs, and existing user IDs.
    static func validatePluginID(
        _ rawID: String,
        existingUserPluginIDs: Set<String>
    ) throws -> String {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw PluginScaffoldError.invalidPluginID("Plugin ID must not be empty.")
        }
        if trimmed == "." || trimmed == ".."
            || trimmed.contains("..")
            || trimmed.contains("/")
            || trimmed.contains("\\")
            || trimmed.contains(".")
            || trimmed.contains("\0") {
            throw PluginScaffoldError.pathTraversalRejected(
                "Path traversal rejected: plugin ID '\(trimmed)' must only use letters, digits, '-' and '_'."
            )
        }
        guard trimmed.count <= maxPluginIDLength else {
            throw PluginScaffoldError.invalidPluginID(
                "Plugin ID '\(trimmed)' must be between 1 and \(maxPluginIDLength) characters."
            )
        }
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            let isASCIIAlpha = (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
            let isASCIIDigit = (v >= 0x30 && v <= 0x39)
            let isAllowedPunct = (scalar == "-" || scalar == "_")
            guard isASCIIAlpha || isASCIIDigit || isAllowedPunct else {
                throw PluginScaffoldError.invalidPluginID(
                    "Plugin ID '\(trimmed)' may only contain ASCII letters, digits, '-' and '_'."
                )
            }
        }

        let builtInTransitionIDs = HierarchyTransitionRegistry.builtInIDs
        let builtInThemeIDs = Set(ThemePlugin.builtInThemes.map(\.id))
        if builtInTransitionIDs.contains(trimmed) || builtInThemeIDs.contains(trimmed) {
            throw PluginScaffoldError.reservedBuiltInID(
                "Plugin ID '\(trimmed)' is reserved for a built-in plugin."
            )
        }
        if existingUserPluginIDs.contains(trimmed) {
            throw PluginScaffoldError.duplicatePluginID(
                "A plugin with ID '\(trimmed)' already exists."
            )
        }
        return trimmed
    }

    /// Scaffolds a working `.transition`, `.script`, or `.theme` plugin atomically inside `<pluginsDirectory>/<id>/`.
    @discardableResult
    static func create(
        kind: UserPluginKind,
        displayName rawDisplayName: String,
        pluginID rawPluginID: String? = nil,
        description rawDescription: String = "",
        author rawAuthor: String = "",
        in pluginsDirectory: URL,
        existingUserPluginIDs: Set<String> = []
    ) throws -> PluginScaffoldResult {
        let displayName = rawDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !displayName.isEmpty else {
            throw PluginScaffoldError.emptyDisplayName("Plugin display name must not be empty.")
        }

        let candidateID: String
        if let explicit = rawPluginID {
            candidateID = explicit
        } else {
            candidateID = sanitizedPluginID(from: displayName)
        }

        let fm = FileManager.default
        let pluginsRootStd = pluginsDirectory.standardizedFileURL

        // Merge caller-supplied IDs with any manifests already on disk in `pluginsDirectory` across all 3 kinds.
        var allExistingIDs = existingUserPluginIDs
        var rootIsDir: ObjCBool = false
        if fm.fileExists(atPath: pluginsRootStd.path, isDirectory: &rootIsDir), rootIsDir.boolValue {
            for manifestURL in HierarchyTransitionPluginLoader.discoverManifestURLs(in: pluginsRootStd) {
                if let data = try? Data(contentsOf: manifestURL),
                   let dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any],
                   let existingID = (dict["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !existingID.isEmpty {
                    allExistingIDs.insert(existingID)
                }
            }
        }

        let validatedID = try validatePluginID(candidateID, existingUserPluginIDs: allExistingIDs)

        // Verify lexical containment strictly inside `<pluginsDirectory>/`.
        let destDirStd = pluginsRootStd.appendingPathComponent(validatedID, isDirectory: true).standardizedFileURL
        guard isStrictlyInside(candidate: destDirStd, directory: pluginsRootStd) else {
            throw PluginScaffoldError.pathTraversalRejected(
                "Path traversal rejected: destination folder escapes plugins directory."
            )
        }

        // Refuse overwriting an existing directory with the same name.
        if fm.fileExists(atPath: destDirStd.path) {
            throw PluginScaffoldError.duplicatePluginID(
                "Plugin folder '\(validatedID)' already exists."
            )
        }

        // Ensure `<pluginsDirectory>/` exists only after all pre-flight validation has succeeded.
        do {
            try fm.createDirectory(at: pluginsRootStd, withIntermediateDirectories: true)
        } catch {
            throw PluginScaffoldError.writeFailed(
                "Could not create plugins directory: \(error.localizedDescription)"
            )
        }

        // Double-check symlink-resolved containment inside resolved `<pluginsDirectory>/`.
        let pluginsRootReal = pluginsRootStd.resolvingSymlinksInPath().standardizedFileURL
        let destDirReal = pluginsRootReal.appendingPathComponent(validatedID, isDirectory: true).standardizedFileURL
        guard isStrictlyInside(candidate: destDirReal, directory: pluginsRootReal) else {
            throw PluginScaffoldError.pathTraversalRejected(
                "Path traversal rejected: resolved destination escapes plugins directory."
            )
        }

        let descriptionText = rawDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let authorText = rawAuthor.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAuthor = authorText.isEmpty ? "User" : authorText

        let manifestFileName = "\(validatedID).tsplugin.json"
        let manifestData: Data
        let assetFileName: String?
        let assetContents: String?

        switch kind {
        case .transition:
            let shaderName = "\(validatedID).metal"
            let resolvedDesc = descriptionText.isEmpty
                ? "Custom Metal hierarchy transition based on Spatial Gather & Disperse."
                : descriptionText
            let manifest = TransitionPluginManifest(
                kind: "transition",
                id: validatedID,
                displayName: displayName,
                description: resolvedDesc,
                duration: 0.40,
                basePreset: SpatialGatherTransitionPlugin.pluginID,
                shaderFile: shaderName,
                fragmentFunction: HierarchyTransitionPluginLoader.scaffoldTransitionFragmentFunctionName
            )
            manifestData = try encodeManifest(manifest)
            assetFileName = shaderName
            assetContents = HierarchyTransitionPluginLoader.scaffoldTransitionShaderMSL + "\n"

        case .script:
            let scriptName = "\(validatedID).lobster"
            let resolvedDesc = descriptionText.isEmpty
                ? "Custom Lobster command script walking the active sheet and summarizing its cells."
                : descriptionText
            let manifest = ScriptPluginManifest(
                kind: "script",
                id: validatedID,
                displayName: displayName,
                description: resolvedDesc,
                scriptFile: scriptName,
                version: "1.0.0",
                author: resolvedAuthor
            )
            manifestData = try encodeManifest(manifest)
            assetFileName = scriptName
            assetContents = makeScaffoldScriptCode(displayName: displayName) + "\n"

        case .theme:
            let resolvedDesc = descriptionText.isEmpty
                ? "Custom color palette theme for TreeSheets."
                : descriptionText
            let manifest = ThemePluginManifest(
                kind: "theme",
                id: validatedID,
                displayName: displayName,
                description: resolvedDesc,
                version: "1.0.0",
                author: resolvedAuthor,
                colors: ThemePluginColorsManifest(
                    cursorColor: "#2563eb",
                    hoverShadowColor: "#94a3b8",
                    searchColor: "#d97706",
                    linkColor: "#0284c7",
                    operationColor: "#e0f2fe",
                    varAssignColor: "#fef3c7",
                    varReadColor: "#ede9fe",
                    viewColor: "#dcfce7",
                    customColor: "#7c3aed"
                )
            )
            manifestData = try encodeManifest(manifest)
            assetFileName = nil
            assetContents = nil
        }

        // Write into a hidden sibling staging folder, then move atomically into place so partial folders never exist.
        let stagingDir = pluginsRootStd.appendingPathComponent(".tsplugin-scaffold-\(UUID().uuidString)", isDirectory: true)
        var didMove = false
        defer {
            if !didMove {
                try? fm.removeItem(at: stagingDir)
            }
        }

        var createdRelativeFiles: [String] = []
        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            let stagedManifestURL = stagingDir.appendingPathComponent(manifestFileName)
            try manifestData.write(to: stagedManifestURL, options: .atomic)
            createdRelativeFiles.append(manifestFileName)

            if let assetName = assetFileName, let assetBody = assetContents {
                let stagedAssetURL = stagingDir.appendingPathComponent(assetName)
                try Data(assetBody.utf8).write(to: stagedAssetURL, options: .atomic)
                createdRelativeFiles.append(assetName)
            }

            try fm.moveItem(at: stagingDir, to: destDirStd)
            didMove = true
        } catch {
            throw PluginScaffoldError.writeFailed(
                "Failed creating plugin '\(validatedID)': \(error.localizedDescription)"
            )
        }

        let finalManifestURL = destDirStd.appendingPathComponent(manifestFileName).standardizedFileURL
        let finalAssetURL = assetFileName.map { destDirStd.appendingPathComponent($0).standardizedFileURL }

        return PluginScaffoldResult(
            kind: kind,
            id: validatedID,
            displayName: displayName,
            directoryURL: destDirStd,
            manifestURL: finalManifestURL,
            assetURL: finalAssetURL,
            createdFiles: createdRelativeFiles.sorted()
        )
    }

    /// Atomically duplicates a built-in color palette theme (`classic`, `warmPaper`, `nordicSlate`)
    /// into a unique editable user theme bundle (e.g. `warmPaper-custom`, `warmPaper-custom-2`, ...)
    /// preserving its exact 9-color `#RRGGBB` palette.
    @discardableResult
    static func duplicateBuiltInTheme(
        themeID rawThemeID: String,
        pluginsDirectory: URL,
        existingUserIDs: Set<String> = []
    ) throws -> PluginScaffoldResult {
        let sourceID = rawThemeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sourceTheme = ThemePlugin.builtInThemes.first(where: { $0.id == sourceID }) else {
            throw PluginScaffoldError.invalidPluginID("Built-in theme '\(rawThemeID)' not found.")
        }

        let (uniqueID, copyIndex) = nextUniqueCustomID(
            baseID: sourceTheme.id,
            pluginsDirectory: pluginsDirectory,
            existingUserIDs: existingUserIDs
        )
        let displayName = copyIndex == 1
            ? "\(sourceTheme.displayName) (Custom)"
            : "\(sourceTheme.displayName) (Custom \(copyIndex))"

        let colors = sourceTheme.colors
        let manifest = ThemePluginManifest(
            kind: "theme",
            id: uniqueID,
            displayName: displayName,
            description: sourceTheme.descriptionText,
            version: "1.0.0",
            author: "User",
            colors: ThemePluginColorsManifest(
                cursorColor: TreeSheetsColor.cssHex(colors.cursorColor),
                hoverShadowColor: TreeSheetsColor.cssHex(colors.hoverShadowColor),
                searchColor: TreeSheetsColor.cssHex(colors.searchColor),
                linkColor: TreeSheetsColor.cssHex(colors.linkColor),
                operationColor: TreeSheetsColor.cssHex(colors.operationColor),
                varAssignColor: TreeSheetsColor.cssHex(colors.varAssignColor),
                varReadColor: TreeSheetsColor.cssHex(colors.varReadColor),
                viewColor: TreeSheetsColor.cssHex(colors.viewColor),
                customColor: TreeSheetsColor.cssHex(colors.customColor)
            )
        )
        let manifestData = try encodeManifest(manifest)
        return try writeStagedBundle(
            kind: .theme,
            validatedID: uniqueID,
            displayName: displayName,
            manifestFileName: "\(uniqueID).tsplugin.json",
            manifestData: manifestData,
            assetFileName: nil,
            assetContents: nil,
            in: pluginsDirectory
        )
    }

    /// Atomically duplicates a built-in hierarchy transition (such as `radialIris`, `spatialGather`,
    /// `heroZoom`, `spatialDepth`, `crossfade`, or `none`) into a unique editable user `.metal`
    /// transition bundle (e.g. `radialIris-custom`, `radialIris-custom-2`, ...) whose shader compiles
    /// cleanly with 0 Metal errors. Never alters the active `spatialGather` default.
    @discardableResult
    static func duplicateBuiltInTransition(
        pluginID rawPluginID: String,
        pluginsDirectory: URL,
        existingUserIDs: Set<String> = []
    ) throws -> PluginScaffoldResult {
        let sourceID = rawPluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard HierarchyTransitionRegistry.builtInPluginIDs.contains(sourceID) else {
            throw PluginScaffoldError.invalidPluginID("Built-in transition plugin '\(rawPluginID)' not found.")
        }
        let sourcePlugin = HierarchyTransitionRegistry.shared.plugin(for: sourceID)

        let (uniqueID, copyIndex) = nextUniqueCustomID(
            baseID: sourcePlugin.id,
            pluginsDirectory: pluginsDirectory,
            existingUserIDs: existingUserIDs
        )
        let displayName = copyIndex == 1
            ? "\(sourcePlugin.displayName) (Custom)"
            : "\(sourcePlugin.displayName) (Custom \(copyIndex))"

        let shaderFileName = "\(uniqueID).metal"
        let fragmentFnName: String
        let shaderContents: String
        if let builtInMSL = sourcePlugin.customFragmentShaderSource,
           !builtInMSL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fragmentFnName = sourcePlugin.customFragmentFunctionName
            shaderContents = """
            // TreeSheetsPluginKit Custom Transition Shader — Forked from \(sourcePlugin.displayName)
            // Edit this file and save (or click "Reload Plugins") to preview changes live at 120Hz.
            \(builtInMSL)
            """
        } else {
            fragmentFnName = HierarchyTransitionPluginLoader.scaffoldTransitionFragmentFunctionName
            shaderContents = """
            // TreeSheetsPluginKit Custom Transition Shader — Forked from \(sourcePlugin.displayName)
            \(HierarchyTransitionPluginLoader.scaffoldTransitionShaderMSL)
            """
        }

        let effectiveDuration = sourcePlugin.defaultDuration > 0.001 ? sourcePlugin.defaultDuration : 0.28
        let manifest = TransitionPluginManifest(
            kind: "transition",
            id: uniqueID,
            displayName: displayName,
            description: sourcePlugin.descriptionText,
            duration: effectiveDuration,
            basePreset: sourcePlugin.id,
            shaderFile: shaderFileName,
            fragmentFunction: fragmentFnName,
            respectsReduceMotion: sourcePlugin.respectsReduceMotionByFallingBackToCrossfade
        )
        let manifestData = try encodeManifest(manifest)
        return try writeStagedBundle(
            kind: .transition,
            validatedID: uniqueID,
            displayName: displayName,
            manifestFileName: "\(uniqueID).tsplugin.json",
            manifestData: manifestData,
            assetFileName: shaderFileName,
            assetContents: shaderContents + "\n",
            in: pluginsDirectory
        )
    }

    /// Atomically clones ANY user drop-in plugin across all 3 kinds (`.transition`, `.script`, `.theme`)
    /// into a unique editable copy (`<baseID>-copy`, `<baseID>-copy-2`, ...) inside `<pluginsDirectory>/<newID>/`:
    /// - Rejects built-in plugin IDs cleanly (use `duplicateBuiltInTheme` / `duplicateBuiltInTransition` instead).
    /// - Strictly validates lexical + component-walk symlink + symlink-resolved containment for the source manifest
    ///   and companion `.metal` shader or `.lobster` script inside `pluginsDirectory`.
    /// - Preserves ALL manifest fields (`kind`, `description`, `author`, `version`, `duration`, `basePreset`,
    ///   `respectsReduceMotion`, `fragmentFunction`, `colors`, and any custom keys) while rewriting `"id"`,
    ///   `"displayName"`, and `"shaderFile"` / `"scriptFile"` so editing the clone never mutates the original.
    @discardableResult
    static func duplicateUserPlugin(
        pluginID rawPluginID: String,
        kind: UserPluginKind,
        pluginsDirectory: URL,
        transitionRegistry: HierarchyTransitionRegistry = .shared,
        scriptPlugins: [ScriptPlugin] = [],
        themePlugins: [ThemePlugin] = []
    ) throws -> PluginScaffoldResult {
        let trimmedID = rawPluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw PluginScaffoldError.invalidPluginID("Plugin ID must not be empty.")
        }

        // Reject built-in IDs cleanly.
        switch kind {
        case .transition:
            if HierarchyTransitionRegistry.builtInPluginIDs.contains(trimmedID) {
                throw PluginScaffoldError.reservedBuiltInID(
                    "Built-in transition plugin '\(trimmedID)' cannot be duplicated as a user plugin."
                )
            }
        case .theme:
            if ThemePlugin.builtInThemeIDs.contains(trimmedID) {
                throw PluginScaffoldError.reservedBuiltInID(
                    "Built-in theme plugin '\(trimmedID)' cannot be duplicated as a user plugin."
                )
            }
        case .script:
            break
        }

        let fm = FileManager.default
        let pluginsRootStd = pluginsDirectory.standardizedFileURL
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: pluginsRootStd.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw PluginScaffoldError.pathTraversalRejected(
                "Plugins directory does not exist: \(pluginsRootStd.path)"
            )
        }

        // Resolve source manifest URL from the active registries / plugin arrays.
        let sourceManifestRawURL: URL
        switch kind {
        case .transition:
            guard let manifestURL = transitionRegistry.userPluginManifestURL(for: trimmedID) else {
                throw PluginScaffoldError.invalidPluginID("User transition plugin '\(trimmedID)' not found.")
            }
            sourceManifestRawURL = manifestURL
        case .script:
            guard let sourceScript = scriptPlugins.first(where: { $0.id == trimmedID }) else {
                throw PluginScaffoldError.invalidPluginID("User script plugin '\(trimmedID)' not found.")
            }
            sourceManifestRawURL = sourceScript.manifestURL
        case .theme:
            guard let sourceTheme = themePlugins.first(where: { $0.id == trimmedID }) else {
                throw PluginScaffoldError.invalidPluginID("User theme plugin '\(trimmedID)' not found.")
            }
            guard !sourceTheme.isBuiltIn else {
                throw PluginScaffoldError.reservedBuiltInID(
                    "Built-in theme plugin '\(trimmedID)' cannot be duplicated as a user plugin."
                )
            }
            guard let manifestURL = sourceTheme.manifestURL else {
                throw PluginScaffoldError.invalidPluginID("User theme plugin '\(trimmedID)' has no manifest file.")
            }
            sourceManifestRawURL = manifestURL
        }

        let manifestStd = sourceManifestRawURL.standardizedFileURL
        try validateSourcePathContainedWithoutSymlinks(
            candidateStd: manifestStd,
            pluginsRootStd: pluginsRootStd,
            kindLabel: "plugin manifest",
            fm: fm
        )

        var manifestIsDir: ObjCBool = false
        guard fm.fileExists(atPath: manifestStd.path, isDirectory: &manifestIsDir), !manifestIsDir.boolValue else {
            throw PluginScaffoldError.invalidPluginID(
                "Plugin manifest file does not exist: \(manifestStd.lastPathComponent)"
            )
        }

        let rawManifestData: Data
        do {
            rawManifestData = try Data(contentsOf: manifestStd)
        } catch {
            throw PluginScaffoldError.writeFailed(
                "Could not read plugin manifest '\(manifestStd.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        let parsedObject: Any
        do {
            parsedObject = try JSONSerialization.jsonObject(with: rawManifestData, options: [])
        } catch {
            throw PluginScaffoldError.invalidPluginID(
                "Malformed JSON in plugin manifest '\(manifestStd.lastPathComponent)': \(error.localizedDescription)"
            )
        }
        guard var manifestDict = parsedObject as? [String: Any] else {
            throw PluginScaffoldError.invalidPluginID(
                "Malformed plugin manifest '\(manifestStd.lastPathComponent)': expected a JSON object."
            )
        }

        // Verify manifest kind matches requested kind.
        let manifestKind: UserPluginKind
        if let rawKindStr = manifestDict["kind"] as? String {
            let norm = rawKindStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if norm.isEmpty || norm == "transition" {
                manifestKind = .transition
            } else if norm == "script" {
                manifestKind = .script
            } else if norm == "theme" {
                manifestKind = .theme
            } else {
                throw PluginScaffoldError.invalidPluginID(
                    "Unsupported plugin kind '\(rawKindStr)' in '\(manifestStd.lastPathComponent)'."
                )
            }
        } else if manifestDict["kind"] == nil || (manifestDict["kind"] is NSNull) {
            manifestKind = .transition
        } else {
            throw PluginScaffoldError.invalidPluginID(
                "Invalid plugin 'kind' in '\(manifestStd.lastPathComponent)'."
            )
        }
        guard manifestKind == kind else {
            throw PluginScaffoldError.invalidPluginID(
                "Plugin '\(trimmedID)' manifest kind '\(manifestKind.rawValue)' does not match '\(kind.rawValue)'."
            )
        }

        // Collect all existing IDs across all 3 kinds + disk + built-ins to guarantee a collision-free clone ID.
        var existingIDs = Set<String>()
        existingIDs.formUnion(transitionRegistry.loadedUserPluginIDs)
        existingIDs.formUnion(scriptPlugins.map(\.id))
        existingIDs.formUnion(themePlugins.map(\.id))
        existingIDs.insert(trimmedID)

        let rawBaseID = ((manifestDict["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 } ?? trimmedID
        let sanitizedBase = sanitizeBaseIDForCopy(rawBaseID)
        let (uniqueID, copyIndex) = nextUniqueCopyID(
            baseID: sanitizedBase,
            pluginsDirectory: pluginsRootStd,
            existingUserIDs: existingIDs
        )

        let originalDisplayName = ((manifestDict["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 } ?? rawBaseID
        let newDisplayName = copyIndex == 1
            ? "\(originalDisplayName) (Copy)"
            : "\(originalDisplayName) (Copy \(copyIndex))"

        let pluginDirStd = manifestStd.deletingLastPathComponent().standardizedFileURL
        let pluginDirReal = pluginDirStd.resolvingSymlinksInPath().standardizedFileURL

        // Validate and read companion asset verbatim when applicable (`.metal` for transition, `.lobster` for script).
        var copiedAssetFileName: String? = nil
        var copiedAssetData: Data? = nil

        switch kind {
        case .transition:
            if let rawShader = manifestDict["shaderFile"] as? String {
                let shaderRel = rawShader.trimmingCharacters(in: .whitespacesAndNewlines)
                if !shaderRel.isEmpty {
                    let shaderStd = try resolveValidatedCompanionAsset(
                        relativePath: shaderRel,
                        fieldName: "shaderFile",
                        pluginDirStd: pluginDirStd,
                        pluginDirReal: pluginDirReal,
                        pluginsRootStd: pluginsRootStd,
                        fm: fm
                    )
                    do {
                        copiedAssetData = try Data(contentsOf: shaderStd)
                    } catch {
                        throw PluginScaffoldError.writeFailed(
                            "Could not read transition shader file '\(shaderRel)': \(error.localizedDescription)"
                        )
                    }
                    let cleanShaderFileName = "\(uniqueID).metal"
                    copiedAssetFileName = cleanShaderFileName
                    manifestDict["shaderFile"] = cleanShaderFileName
                }
            } else if manifestDict["shaderFile"] != nil && !(manifestDict["shaderFile"] is NSNull) {
                throw PluginScaffoldError.invalidPluginID(
                    "Transition plugin '\(trimmedID)' has an invalid 'shaderFile' field."
                )
            }

        case .script:
            guard let rawScript = manifestDict["scriptFile"] as? String else {
                throw PluginScaffoldError.invalidPluginID(
                    "Script plugin '\(trimmedID)' does not declare a .lobster 'scriptFile'."
                )
            }
            let scriptRel = rawScript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !scriptRel.isEmpty, scriptRel.lowercased().hasSuffix(".lobster") else {
                throw PluginScaffoldError.invalidPluginID(
                    "Script plugin '\(trimmedID)' scriptFile '\(scriptRel)' must be a .lobster file."
                )
            }
            let scriptStd = try resolveValidatedCompanionAsset(
                relativePath: scriptRel,
                fieldName: "scriptFile",
                pluginDirStd: pluginDirStd,
                pluginDirReal: pluginDirReal,
                pluginsRootStd: pluginsRootStd,
                fm: fm
            )
            do {
                copiedAssetData = try Data(contentsOf: scriptStd)
            } catch {
                throw PluginScaffoldError.writeFailed(
                    "Could not read script file '\(scriptRel)': \(error.localizedDescription)"
                )
            }
            let cleanScriptFileName = "\(uniqueID).lobster"
            copiedAssetFileName = cleanScriptFileName
            manifestDict["scriptFile"] = cleanScriptFileName

        case .theme:
            break
        }

        // Rewrite only `"id"` and `"displayName"` (plus `"shaderFile"` / `"scriptFile"` above),
        // preserving every other manifest key (`kind`, `description`, `author`, `version`, `duration`,
        // `basePreset`, `respectsReduceMotion`, `fragmentFunction`, `colors`, extra custom keys).
        manifestDict["id"] = uniqueID
        manifestDict["displayName"] = newDisplayName

        var encodedManifest: Data
        do {
            encodedManifest = try JSONSerialization.data(
                withJSONObject: manifestDict,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            encodedManifest.append(0x0A)
        } catch {
            throw PluginScaffoldError.writeFailed(
                "Could not encode duplicated plugin manifest: \(error.localizedDescription)"
            )
        }

        return try writeStagedBundle(
            kind: kind,
            validatedID: uniqueID,
            displayName: newDisplayName,
            manifestFileName: "\(uniqueID).tsplugin.json",
            manifestData: encodedManifest,
            assetFileName: copiedAssetFileName,
            assetData: copiedAssetData,
            in: pluginsRootStd
        )
    }

    private static func sanitizeBaseIDForCopy(_ rawID: String) -> String {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        var cleaned = ""
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            let isASCIIAlpha = (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
            let isASCIIDigit = (v >= 0x30 && v <= 0x39)
            let isAllowedPunct = (scalar == "-" || scalar == "_")
            if isASCIIAlpha || isASCIIDigit || isAllowedPunct {
                cleaned.unicodeScalars.append(scalar)
            } else {
                cleaned.append("-")
            }
        }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        return cleaned.isEmpty ? fallbackSanitizedID : cleaned
    }

    private static func nextUniqueCopyID(
        baseID: String,
        pluginsDirectory: URL,
        existingUserIDs: Set<String>
    ) -> (id: String, copyIndex: Int) {
        let fm = FileManager.default
        let pluginsRootStd = pluginsDirectory.standardizedFileURL
        var taken = existingUserIDs
        taken.formUnion(collectDiskPluginIDs(in: pluginsRootStd))
        taken.formUnion(HierarchyTransitionRegistry.builtInPluginIDs)
        taken.formUnion(ThemePlugin.builtInThemeIDs)
        let takenLower = Set(taken.map { $0.lowercased() })

        let cleanBase = String(baseID.prefix(max(1, maxPluginIDLength - 10)))
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        let effectiveBase = cleanBase.isEmpty ? fallbackSanitizedID : cleanBase
        var copyIndex = 1
        while true {
            let suffix = copyIndex == 1 ? "-copy" : "-copy-\(copyIndex)"
            let maxBaseLen = max(1, maxPluginIDLength - suffix.count)
            let trimmedBase = String(effectiveBase.prefix(maxBaseLen))
                .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
            let candidate = "\(trimmedBase.isEmpty ? fallbackSanitizedID : trimmedBase)\(suffix)"
            let destPath = pluginsRootStd.appendingPathComponent(candidate, isDirectory: true).path
            if !taken.contains(candidate)
                && !takenLower.contains(candidate.lowercased())
                && !fm.fileExists(atPath: destPath) {
                return (candidate, copyIndex)
            }
            copyIndex += 1
        }
    }

    private static func resolveValidatedCompanionAsset(
        relativePath: String,
        fieldName: String,
        pluginDirStd: URL,
        pluginDirReal: URL,
        pluginsRootStd: URL,
        fm: FileManager
    ) throws -> URL {
        if (relativePath as NSString).isAbsolutePath
            || relativePath.hasPrefix("/")
            || relativePath.hasPrefix("~")
            || relativePath.contains("\\")
            || relativePath.contains("\0") {
            throw PluginScaffoldError.pathTraversalRejected(
                "Path traversal rejected: \(fieldName) '\(relativePath)' must be relative to the plugin directory."
            )
        }
        let assetStd = pluginDirStd.appendingPathComponent(relativePath).standardizedFileURL
        guard isStrictlyInside(candidate: assetStd, directory: pluginDirStd) else {
            throw PluginScaffoldError.pathTraversalRejected(
                "Path traversal rejected: \(fieldName) '\(relativePath)' escapes plugin directory."
            )
        }
        try validateSourcePathContainedWithoutSymlinks(
            candidateStd: assetStd,
            pluginsRootStd: pluginsRootStd,
            kindLabel: fieldName,
            fm: fm
        )
        let assetReal = assetStd.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictlyInside(candidate: assetReal, directory: pluginDirReal) else {
            throw PluginScaffoldError.pathTraversalRejected(
                "Path traversal rejected: resolved \(fieldName) '\(relativePath)' escapes plugin directory."
            )
        }
        var assetIsDir: ObjCBool = false
        guard fm.fileExists(atPath: assetStd.path, isDirectory: &assetIsDir), !assetIsDir.boolValue else {
            throw PluginScaffoldError.writeFailed(
                "Referenced \(fieldName) '\(relativePath)' does not exist."
            )
        }
        return assetStd
    }

    private static func validateSourcePathContainedWithoutSymlinks(
        candidateStd: URL,
        pluginsRootStd: URL,
        kindLabel: String,
        fm: FileManager
    ) throws {
        guard isStrictlyInside(candidate: candidateStd, directory: pluginsRootStd) else {
            throw PluginScaffoldError.pathTraversalRejected(
                "Refusing to duplicate \(kindLabel) outside plugins directory."
            )
        }

        let rootPrefix = pluginsRootStd.path.hasSuffix("/") ? pluginsRootStd.path : pluginsRootStd.path + "/"
        let relativePath = String(candidateStd.path.dropFirst(rootPrefix.count))
        let relativeComponents = relativePath.split(separator: "/").map(String.init)
        guard !relativeComponents.isEmpty else {
            throw PluginScaffoldError.pathTraversalRejected(
                "Refusing to duplicate invalid \(kindLabel) path."
            )
        }

        var walkURL = pluginsRootStd
        for component in relativeComponents {
            walkURL = walkURL.appendingPathComponent(component)
            if isSymbolicLink(atPath: walkURL.path, fm: fm) {
                throw PluginScaffoldError.pathTraversalRejected(
                    "Refusing to duplicate symlinked \(kindLabel) or directory '\(component)'."
                )
            }
        }

        let pluginsRootReal = pluginsRootStd.resolvingSymlinksInPath().standardizedFileURL
        let candidateReal = candidateStd.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictlyInside(candidate: candidateReal, directory: pluginsRootReal) else {
            throw PluginScaffoldError.pathTraversalRejected(
                "Refusing to duplicate \(kindLabel) whose resolved path escapes plugins directory."
            )
        }
    }

    private static func isSymbolicLink(atPath path: String, fm: FileManager) -> Bool {
        if (try? fm.destinationOfSymbolicLink(atPath: path)) != nil {
            return true
        }
        if let attrs = try? fm.attributesOfItem(atPath: path),
           let type = attrs[.type] as? FileAttributeType,
           type == .typeSymbolicLink {
            return true
        }
        return false
    }

    private static func collectDiskPluginIDs(in pluginsDirectory: URL) -> Set<String> {
        let fm = FileManager.default
        let pluginsRootStd = pluginsDirectory.standardizedFileURL
        var ids = Set<String>()
        var rootIsDir: ObjCBool = false
        if fm.fileExists(atPath: pluginsRootStd.path, isDirectory: &rootIsDir), rootIsDir.boolValue {
            for manifestURL in HierarchyTransitionPluginLoader.discoverManifestURLs(in: pluginsRootStd) {
                if let data = try? Data(contentsOf: manifestURL),
                   let dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any],
                   let existingID = (dict["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !existingID.isEmpty {
                    ids.insert(existingID)
                }
            }
        }
        return ids
    }

    private static func nextUniqueCustomID(
        baseID: String,
        pluginsDirectory: URL,
        existingUserIDs: Set<String>
    ) -> (id: String, copyIndex: Int) {
        let fm = FileManager.default
        let pluginsRootStd = pluginsDirectory.standardizedFileURL
        var taken = existingUserIDs
        taken.formUnion(collectDiskPluginIDs(in: pluginsRootStd))
        taken.formUnion(HierarchyTransitionRegistry.builtInPluginIDs)
        taken.formUnion(ThemePlugin.builtInThemeIDs)

        let cleanBase = String(baseID.prefix(max(1, maxPluginIDLength - 12)))
        var copyIndex = 1
        while true {
            let candidate = copyIndex == 1
                ? "\(cleanBase)-custom"
                : "\(cleanBase)-custom-\(copyIndex)"
            let destPath = pluginsRootStd.appendingPathComponent(candidate, isDirectory: true).path
            if !taken.contains(candidate) && !fm.fileExists(atPath: destPath) {
                return (candidate, copyIndex)
            }
            copyIndex += 1
        }
    }

    private static func writeStagedBundle(
        kind: UserPluginKind,
        validatedID: String,
        displayName: String,
        manifestFileName: String,
        manifestData: Data,
        assetFileName: String?,
        assetContents: String?,
        in pluginsDirectory: URL
    ) throws -> PluginScaffoldResult {
        try writeStagedBundle(
            kind: kind,
            validatedID: validatedID,
            displayName: displayName,
            manifestFileName: manifestFileName,
            manifestData: manifestData,
            assetFileName: assetFileName,
            assetData: assetContents.map { Data($0.utf8) },
            in: pluginsDirectory
        )
    }

    private static func writeStagedBundle(
        kind: UserPluginKind,
        validatedID: String,
        displayName: String,
        manifestFileName: String,
        manifestData: Data,
        assetFileName: String?,
        assetData: Data?,
        in pluginsDirectory: URL
    ) throws -> PluginScaffoldResult {
        let fm = FileManager.default
        let pluginsRootStd = pluginsDirectory.standardizedFileURL
        let destDirStd = pluginsRootStd.appendingPathComponent(validatedID, isDirectory: true).standardizedFileURL
        guard isStrictlyInside(candidate: destDirStd, directory: pluginsRootStd) else {
            throw PluginScaffoldError.pathTraversalRejected(
                "Path traversal rejected: destination folder escapes plugins directory."
            )
        }
        if fm.fileExists(atPath: destDirStd.path) {
            throw PluginScaffoldError.duplicatePluginID(
                "Plugin folder '\(validatedID)' already exists."
            )
        }

        do {
            try fm.createDirectory(at: pluginsRootStd, withIntermediateDirectories: true)
        } catch {
            throw PluginScaffoldError.writeFailed(
                "Could not create plugins directory: \(error.localizedDescription)"
            )
        }

        let pluginsRootReal = pluginsRootStd.resolvingSymlinksInPath().standardizedFileURL
        let destDirReal = pluginsRootReal.appendingPathComponent(validatedID, isDirectory: true).standardizedFileURL
        guard isStrictlyInside(candidate: destDirReal, directory: pluginsRootReal) else {
            throw PluginScaffoldError.pathTraversalRejected(
                "Path traversal rejected: resolved destination escapes plugins directory."
            )
        }

        let stagingDir = pluginsRootStd.appendingPathComponent(".tsplugin-scaffold-\(UUID().uuidString)", isDirectory: true)
        var didMove = false
        defer {
            if !didMove {
                try? fm.removeItem(at: stagingDir)
            }
        }

        var createdRelativeFiles: [String] = []
        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            let stagedManifestURL = stagingDir.appendingPathComponent(manifestFileName)
            try manifestData.write(to: stagedManifestURL, options: .atomic)
            createdRelativeFiles.append(manifestFileName)

            if let assetName = assetFileName, let assetBytes = assetData {
                let stagedAssetURL = stagingDir.appendingPathComponent(assetName)
                try assetBytes.write(to: stagedAssetURL, options: .atomic)
                createdRelativeFiles.append(assetName)
            }

            try fm.moveItem(at: stagingDir, to: destDirStd)
            didMove = true
        } catch {
            throw PluginScaffoldError.writeFailed(
                "Failed creating plugin '\(validatedID)': \(error.localizedDescription)"
            )
        }

        let finalManifestURL = destDirStd.appendingPathComponent(manifestFileName).standardizedFileURL
        let finalAssetURL = assetFileName.map { destDirStd.appendingPathComponent($0).standardizedFileURL }

        return PluginScaffoldResult(
            kind: kind,
            id: validatedID,
            displayName: displayName,
            directoryURL: destDirStd,
            manifestURL: finalManifestURL,
            assetURL: finalAssetURL,
            createdFiles: createdRelativeFiles.sorted()
        )
    }

    private static func encodeManifest<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            var encoded = try encoder.encode(value)
            encoded.append(0x0A)
            return encoded
        } catch {
            throw PluginScaffoldError.writeFailed(
                "Could not encode plugin manifest: \(error.localizedDescription)"
            )
        }
    }

    private static func makeScaffoldScriptCode(displayName: String) -> String {
        let safeLabel = displayName
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return """
        // TreeSheetsPluginKit Custom Script — \(safeLabel)
        // Edit this file and click "Reload Plugins" inside TreeSheets to run your updates immediately.

        import std

        var total_cells = 0
        var non_empty_cells = 0

        def walk_sheet() -> void:
            total_cells++
            let text = ts.get_text()
            if text.length > 0:
                non_empty_cells++
            for(ts.num_children()) i:
                ts.goto_child(i)
                walk_sheet()
                ts.goto_parent()

        ts.goto_root()
        walk_sheet()
        ts.set_status_message("\(safeLabel): {non_empty_cells} non-empty of {total_cells} cell(s)")
        """
    }

    /// Atomically updates all 9 `#RRGGBB` color entries in a user theme plugin's `.tsplugin.json` manifest
    /// while preserving all existing metadata and rejecting built-in themes or symlink/path escapes.
    @discardableResult
    static func updateUserThemeColors(
        pluginID: String,
        colors: ColorPreferencesDraft,
        pluginsDirectory: URL,
        themePlugins: [ThemePlugin]
    ) throws -> ThemePlugin {
        try ThemePluginEditor.updateUserThemeColors(
            pluginID: pluginID,
            colors: colors,
            pluginsDirectory: pluginsDirectory,
            themePlugins: themePlugins
        )
    }

    private static func isStrictlyInside(candidate: URL, directory: URL) -> Bool {
        let dirPath = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        let candPath = candidate.path
        return candPath.hasPrefix(dirPath) && candPath.count > dirPath.count
    }
}

// MARK: - Atomic User Theme Color Editor (`ThemePluginEditor`)

enum ThemePluginEditError: LocalizedError, Equatable {
    case builtInThemeProtected(String)
    case themeNotFound(String)
    case symlinkOrEscapeRejected(String)
    case invalidManifest(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .builtInThemeProtected(let msg),
             .themeNotFound(let msg),
             .symlinkOrEscapeRejected(let msg),
             .invalidManifest(let msg),
             .writeFailed(let msg):
            return msg
        }
    }
}

/// Safely and atomically updates the 9-color `"colors"` object of a user `"kind": "theme"` plugin
/// manifest strictly inside `<userDataDirectory>/plugins/`, preserving all other manifest fields.
enum ThemePluginEditor {
    @discardableResult
    static func updateUserThemeColors(
        pluginID rawPluginID: String,
        colors: ColorPreferencesDraft,
        pluginsDirectory: URL,
        themePlugins: [ThemePlugin]
    ) throws -> ThemePlugin {
        let trimmedID = rawPluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw ThemePluginEditError.themeNotFound("Theme plugin ID must not be empty.")
        }

        if ThemePlugin.builtInThemeIDs.contains(trimmedID) {
            throw ThemePluginEditError.builtInThemeProtected(
                "Built-in theme '\(trimmedID)' cannot be modified directly. Duplicate it to customize."
            )
        }

        guard let theme = themePlugins.first(where: { $0.id == trimmedID }) else {
            throw ThemePluginEditError.themeNotFound("Theme plugin '\(trimmedID)' not found.")
        }
        guard !theme.isBuiltIn else {
            throw ThemePluginEditError.builtInThemeProtected(
                "Built-in theme '\(trimmedID)' cannot be modified directly. Duplicate it to customize."
            )
        }
        guard let rawManifestURL = theme.manifestURL else {
            throw ThemePluginEditError.themeNotFound("Theme plugin '\(trimmedID)' has no editable manifest file.")
        }

        let fm = FileManager.default
        let pluginsRootStd = pluginsDirectory.standardizedFileURL
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: pluginsRootStd.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw ThemePluginEditError.symlinkOrEscapeRejected(
                "Plugins directory does not exist: \(pluginsRootStd.path)"
            )
        }

        let manifestStd = rawManifestURL.standardizedFileURL
        guard isStrictlyInside(candidate: manifestStd, directory: pluginsRootStd) else {
            throw ThemePluginEditError.symlinkOrEscapeRejected(
                "Refusing to edit theme manifest outside plugins directory."
            )
        }

        // Reject symbolic links on the manifest itself OR any intermediate folder inside `pluginsDirectory`.
        let rootPrefix = pluginsRootStd.path.hasSuffix("/") ? pluginsRootStd.path : pluginsRootStd.path + "/"
        let relativePath = String(manifestStd.path.dropFirst(rootPrefix.count))
        let relativeComponents = relativePath.split(separator: "/").map(String.init)
        guard !relativeComponents.isEmpty else {
            throw ThemePluginEditError.symlinkOrEscapeRejected(
                "Refusing to edit invalid theme manifest path."
            )
        }
        var walkURL = pluginsRootStd
        for component in relativeComponents {
            walkURL = walkURL.appendingPathComponent(component)
            if isSymbolicLink(atPath: walkURL.path, fm: fm) {
                throw ThemePluginEditError.symlinkOrEscapeRejected(
                    "Refusing to edit symlinked theme manifest or directory '\(component)'."
                )
            }
        }

        let pluginsRootReal = pluginsRootStd.resolvingSymlinksInPath().standardizedFileURL
        let manifestReal = manifestStd.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictlyInside(candidate: manifestReal, directory: pluginsRootReal) else {
            throw ThemePluginEditError.symlinkOrEscapeRejected(
                "Refusing to edit theme manifest whose resolved path escapes plugins directory."
            )
        }

        var manifestIsDir: ObjCBool = false
        guard fm.fileExists(atPath: manifestStd.path, isDirectory: &manifestIsDir), !manifestIsDir.boolValue else {
            throw ThemePluginEditError.themeNotFound(
                "Theme manifest file does not exist: \(manifestStd.lastPathComponent)"
            )
        }

        let existingData: Data
        do {
            existingData = try Data(contentsOf: manifestStd)
        } catch {
            throw ThemePluginEditError.invalidManifest(
                "Could not read theme manifest '\(manifestStd.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        let parsedObject: Any
        do {
            parsedObject = try JSONSerialization.jsonObject(with: existingData, options: [])
        } catch {
            throw ThemePluginEditError.invalidManifest(
                "Malformed JSON in theme manifest '\(manifestStd.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        guard var manifestDict = parsedObject as? [String: Any] else {
            throw ThemePluginEditError.invalidManifest(
                "Malformed theme manifest '\(manifestStd.lastPathComponent)': expected a JSON object."
            )
        }

        let rawKind = (manifestDict["kind"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard rawKind == "theme" else {
            throw ThemePluginEditError.invalidManifest(
                "Manifest '\(manifestStd.lastPathComponent)' is not a theme plugin."
            )
        }

        manifestDict["colors"] = [
            "cursorColor": TreeSheetsColor.cssHex(colors.cursorColor),
            "hoverShadowColor": TreeSheetsColor.cssHex(colors.hoverShadowColor),
            "searchColor": TreeSheetsColor.cssHex(colors.searchColor),
            "linkColor": TreeSheetsColor.cssHex(colors.linkColor),
            "operationColor": TreeSheetsColor.cssHex(colors.operationColor),
            "varAssignColor": TreeSheetsColor.cssHex(colors.varAssignColor),
            "varReadColor": TreeSheetsColor.cssHex(colors.varReadColor),
            "viewColor": TreeSheetsColor.cssHex(colors.viewColor),
            "customColor": TreeSheetsColor.cssHex(colors.customColor)
        ]

        var encodedData: Data
        do {
            encodedData = try JSONSerialization.data(
                withJSONObject: manifestDict,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            encodedData.append(0x0A)
        } catch {
            throw ThemePluginEditError.writeFailed(
                "Could not encode updated theme manifest: \(error.localizedDescription)"
            )
        }

        do {
            try encodedData.write(to: manifestStd, options: .atomic)
        } catch {
            throw ThemePluginEditError.writeFailed(
                "Could not write updated theme manifest '\(manifestStd.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        return ThemePlugin(
            id: theme.id,
            displayName: theme.displayName,
            descriptionText: theme.descriptionText,
            colors: colors,
            isBuiltIn: false,
            version: theme.version,
            author: theme.author,
            manifestLabel: theme.manifestLabel,
            manifestURL: manifestStd
        )
    }

    private static func isSymbolicLink(atPath path: String, fm: FileManager) -> Bool {
        if (try? fm.destinationOfSymbolicLink(atPath: path)) != nil {
            return true
        }
        if let attrs = try? fm.attributesOfItem(atPath: path),
           let type = attrs[.type] as? FileAttributeType,
           type == .typeSymbolicLink {
            return true
        }
        return false
    }

    private static func isStrictlyInside(candidate: URL, directory: URL) -> Bool {
        let dirPath = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        let candPath = candidate.path
        return candPath.hasPrefix(dirPath) && candPath.count > dirPath.count
    }
}

// MARK: - Atomic User Script Metadata & Lobster Source Editor (`ScriptPluginEditor`)

enum ScriptPluginEditError: LocalizedError, Equatable {
    case scriptNotFound(String)
    case scriptFileNotFound(String)
    case invalidMetadata(String)
    case invalidSource(String)
    case symlinkOrEscapeRejected(String)
    case invalidManifest(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .scriptNotFound(let msg),
             .scriptFileNotFound(let msg),
             .invalidMetadata(let msg),
             .invalidSource(let msg),
             .symlinkOrEscapeRejected(let msg),
             .invalidManifest(let msg),
             .writeFailed(let msg):
            return msg
        }
    }
}

struct UpdatedScriptPluginSummary: Sendable, Equatable {
    let id: String
    let displayName: String
    let description: String
    let author: String
    let version: String
    let manifestURL: URL
}

/// Safely and atomically edits user `"kind": "script"` manifests and `.lobster` source files
/// strictly inside `<userDataDirectory>/plugins/`, enforcing lexical + component-walk symlink +
/// real-path containment and size limits (<= 256 KiB).
enum ScriptPluginEditor {
    static let maxScriptFileBytes: Int = 256 * 1024

    @discardableResult
    static func updateUserScriptMetadata(
        pluginID rawPluginID: String,
        displayName rawDisplayName: String,
        description rawDescription: String,
        author rawAuthor: String,
        version rawVersion: String,
        pluginsDirectory: URL,
        scriptPlugins: [ScriptPlugin]
    ) throws -> UpdatedScriptPluginSummary {
        let trimmedID = rawPluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw ScriptPluginEditError.scriptNotFound("Script plugin ID must not be empty.")
        }

        let trimmedDisplayName = rawDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDisplayName.isEmpty else {
            throw ScriptPluginEditError.invalidMetadata("Script displayName must not be empty.")
        }

        let trimmedDescription = rawDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAuthor = rawAuthor.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVersion = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)

        let (_, manifestStd, existingDict) = try resolveAndLoadValidatedManifest(
            pluginID: trimmedID,
            pluginsDirectory: pluginsDirectory,
            scriptPlugins: scriptPlugins
        )

        var manifestDict = existingDict
        manifestDict["displayName"] = trimmedDisplayName
        manifestDict["description"] = trimmedDescription
        manifestDict["author"] = trimmedAuthor
        manifestDict["version"] = trimmedVersion

        var encodedData: Data
        do {
            encodedData = try JSONSerialization.data(
                withJSONObject: manifestDict,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            encodedData.append(0x0A)
        } catch {
            throw ScriptPluginEditError.writeFailed(
                "Could not encode updated script manifest: \(error.localizedDescription)"
            )
        }

        do {
            try encodedData.write(to: manifestStd, options: .atomic)
        } catch {
            throw ScriptPluginEditError.writeFailed(
                "Could not write updated script manifest '\(manifestStd.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        return UpdatedScriptPluginSummary(
            id: trimmedID,
            displayName: trimmedDisplayName,
            description: trimmedDescription,
            author: trimmedAuthor,
            version: trimmedVersion,
            manifestURL: manifestStd
        )
    }

    /// Reads the `.lobster` source file of a user script plugin strictly inside `<userDataDirectory>/plugins/`,
    /// enforcing lexical + component-walk symlink + real-path containment and a 256 KiB size limit.
    static func readUserScriptSource(
        pluginID rawPluginID: String,
        pluginsDirectory: URL,
        scriptPlugins: [ScriptPlugin]
    ) throws -> (url: URL, source: String) {
        let scriptURL = try resolveValidatedScriptFile(
            pluginID: rawPluginID,
            pluginsDirectory: pluginsDirectory,
            scriptPlugins: scriptPlugins
        )

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: scriptURL.path, isDirectory: &isDir), !isDir.boolValue else {
            throw ScriptPluginEditError.scriptFileNotFound(
                "Script file does not exist: \(scriptURL.lastPathComponent)"
            )
        }

        if let attrs = try? fm.attributesOfItem(atPath: scriptURL.path),
           let fileSize = (attrs[.size] as? NSNumber)?.intValue,
           fileSize > maxScriptFileBytes {
            throw ScriptPluginEditError.invalidSource(
                "Script file '\(scriptURL.lastPathComponent)' exceeds the 256 KiB limit (\(fileSize) bytes)."
            )
        }

        let data: Data
        do {
            data = try Data(contentsOf: scriptURL)
        } catch {
            throw ScriptPluginEditError.invalidSource(
                "Could not read script file '\(scriptURL.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        guard data.count <= maxScriptFileBytes else {
            throw ScriptPluginEditError.invalidSource(
                "Script file '\(scriptURL.lastPathComponent)' exceeds the 256 KiB limit (\(data.count) bytes)."
            )
        }

        guard let source = String(data: data, encoding: .utf8) else {
            throw ScriptPluginEditError.invalidSource(
                "Script file '\(scriptURL.lastPathComponent)' is not valid UTF-8 text."
            )
        }

        return (url: scriptURL, source: source)
    }

    /// Atomically writes updated `.lobster` source code for a user script plugin strictly inside
    /// `<userDataDirectory>/plugins/`, enforcing non-empty, symlink/containment, and 256 KiB size guards.
    @discardableResult
    static func updateUserScriptSource(
        pluginID rawPluginID: String,
        source: String,
        pluginsDirectory: URL,
        scriptPlugins: [ScriptPlugin]
    ) throws -> URL {
        let scriptURL = try resolveValidatedScriptFile(
            pluginID: rawPluginID,
            pluginsDirectory: pluginsDirectory,
            scriptPlugins: scriptPlugins
        )

        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ScriptPluginEditError.invalidSource("Lobster script source must not be empty.")
        }

        let data = Data(source.utf8)
        guard data.count <= maxScriptFileBytes else {
            throw ScriptPluginEditError.invalidSource(
                "Lobster script source exceeds the 256 KiB limit (\(data.count) bytes)."
            )
        }

        do {
            try data.write(to: scriptURL, options: .atomic)
        } catch {
            throw ScriptPluginEditError.writeFailed(
                "Could not write script file '\(scriptURL.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        return scriptURL
    }

    private static func resolveAndLoadValidatedManifest(
        pluginID trimmedID: String,
        pluginsDirectory: URL,
        scriptPlugins: [ScriptPlugin]
    ) throws -> (plugin: ScriptPlugin, manifestURL: URL, manifestDict: [String: Any]) {
        guard !trimmedID.isEmpty else {
            throw ScriptPluginEditError.scriptNotFound("Script plugin ID must not be empty.")
        }

        guard let existingScript = scriptPlugins.first(where: { $0.id == trimmedID }) else {
            throw ScriptPluginEditError.scriptNotFound("Script plugin '\(trimmedID)' not found.")
        }

        let fm = FileManager.default
        let pluginsRootStd = pluginsDirectory.standardizedFileURL
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: pluginsRootStd.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw ScriptPluginEditError.symlinkOrEscapeRejected(
                "Plugins directory does not exist: \(pluginsRootStd.path)"
            )
        }

        let manifestStd = existingScript.manifestURL.standardizedFileURL
        try validatePathContainedWithoutSymlinks(
            candidateStd: manifestStd,
            pluginsRootStd: pluginsRootStd,
            kindLabel: "script manifest",
            fm: fm
        )

        var manifestIsDir: ObjCBool = false
        guard fm.fileExists(atPath: manifestStd.path, isDirectory: &manifestIsDir), !manifestIsDir.boolValue else {
            throw ScriptPluginEditError.scriptNotFound(
                "Script manifest file does not exist: \(manifestStd.lastPathComponent)"
            )
        }

        let existingData: Data
        do {
            existingData = try Data(contentsOf: manifestStd)
        } catch {
            throw ScriptPluginEditError.invalidManifest(
                "Could not read script manifest '\(manifestStd.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        let parsedObject: Any
        do {
            parsedObject = try JSONSerialization.jsonObject(with: existingData, options: [])
        } catch {
            throw ScriptPluginEditError.invalidManifest(
                "Malformed JSON in script manifest '\(manifestStd.lastPathComponent)': \(error.localizedDescription)"
            )
        }

        guard let manifestDict = parsedObject as? [String: Any] else {
            throw ScriptPluginEditError.invalidManifest(
                "Malformed script manifest '\(manifestStd.lastPathComponent)': expected a JSON object."
            )
        }

        if let rawKind = manifestDict["kind"] as? String {
            let normalizedKind = rawKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalizedKind.isEmpty && normalizedKind != "script" {
                throw ScriptPluginEditError.invalidManifest(
                    "Manifest '\(manifestStd.lastPathComponent)' is not a script plugin."
                )
            }
        } else if manifestDict["kind"] != nil && !(manifestDict["kind"] is NSNull) {
            throw ScriptPluginEditError.invalidManifest(
                "Manifest '\(manifestStd.lastPathComponent)' has invalid 'kind'."
            )
        }

        return (plugin: existingScript, manifestURL: manifestStd, manifestDict: manifestDict)
    }

    private static func resolveValidatedScriptFile(
        pluginID rawPluginID: String,
        pluginsDirectory: URL,
        scriptPlugins: [ScriptPlugin]
    ) throws -> URL {
        let trimmedID = rawPluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        let (_, manifestStd, manifestDict) = try resolveAndLoadValidatedManifest(
            pluginID: trimmedID,
            pluginsDirectory: pluginsDirectory,
            scriptPlugins: scriptPlugins
        )

        guard let rawScriptFile = manifestDict["scriptFile"] as? String else {
            throw ScriptPluginEditError.scriptFileNotFound(
                "Script plugin '\(trimmedID)' does not declare a .lobster scriptFile."
            )
        }
        let scriptRel = rawScriptFile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !scriptRel.isEmpty else {
            throw ScriptPluginEditError.scriptFileNotFound(
                "Script plugin '\(trimmedID)' has an empty 'scriptFile'."
            )
        }
        if (scriptRel as NSString).isAbsolutePath || scriptRel.hasPrefix("/") || scriptRel.hasPrefix("~") {
            throw ScriptPluginEditError.symlinkOrEscapeRejected(
                "Refusing scriptFile '\(scriptRel)': path must be relative to the plugin directory."
            )
        }
        guard scriptRel.lowercased().hasSuffix(".lobster") else {
            throw ScriptPluginEditError.invalidManifest(
                "Script plugin '\(trimmedID)' scriptFile '\(scriptRel)' must be a .lobster file."
            )
        }

        let fm = FileManager.default
        let pluginsRootStd = pluginsDirectory.standardizedFileURL
        let pluginDirStd = manifestStd.deletingLastPathComponent().standardizedFileURL
        let scriptStd = pluginDirStd.appendingPathComponent(scriptRel).standardizedFileURL

        guard isStrictlyInside(candidate: scriptStd, directory: pluginDirStd) else {
            throw ScriptPluginEditError.symlinkOrEscapeRejected(
                "Refusing scriptFile '\(scriptRel)': path escapes plugin directory."
            )
        }

        try validatePathContainedWithoutSymlinks(
            candidateStd: scriptStd,
            pluginsRootStd: pluginsRootStd,
            kindLabel: "script source",
            fm: fm
        )

        let pluginDirReal = pluginDirStd.resolvingSymlinksInPath().standardizedFileURL
        let scriptReal = scriptStd.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictlyInside(candidate: scriptReal, directory: pluginDirReal) else {
            throw ScriptPluginEditError.symlinkOrEscapeRejected(
                "Refusing scriptFile '\(scriptRel)': resolved path escapes plugin directory."
            )
        }

        return scriptStd
    }

    private static func validatePathContainedWithoutSymlinks(
        candidateStd: URL,
        pluginsRootStd: URL,
        kindLabel: String,
        fm: FileManager
    ) throws {
        guard isStrictlyInside(candidate: candidateStd, directory: pluginsRootStd) else {
            throw ScriptPluginEditError.symlinkOrEscapeRejected(
                "Refusing to access \(kindLabel) outside plugins directory."
            )
        }

        let rootPrefix = pluginsRootStd.path.hasSuffix("/") ? pluginsRootStd.path : pluginsRootStd.path + "/"
        let relativePath = String(candidateStd.path.dropFirst(rootPrefix.count))
        let relativeComponents = relativePath.split(separator: "/").map(String.init)
        guard !relativeComponents.isEmpty else {
            throw ScriptPluginEditError.symlinkOrEscapeRejected(
                "Refusing to access invalid \(kindLabel) path."
            )
        }
        var walkURL = pluginsRootStd
        for component in relativeComponents {
            walkURL = walkURL.appendingPathComponent(component)
            if isSymbolicLink(atPath: walkURL.path, fm: fm) {
                throw ScriptPluginEditError.symlinkOrEscapeRejected(
                    "Refusing to access symlinked \(kindLabel) or directory '\(component)'."
                )
            }
        }

        let pluginsRootReal = pluginsRootStd.resolvingSymlinksInPath().standardizedFileURL
        let candidateReal = candidateStd.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictlyInside(candidate: candidateReal, directory: pluginsRootReal) else {
            throw ScriptPluginEditError.symlinkOrEscapeRejected(
                "Refusing to access \(kindLabel) whose resolved path escapes plugins directory."
            )
        }
    }

    private static func isSymbolicLink(atPath path: String, fm: FileManager) -> Bool {
        if (try? fm.destinationOfSymbolicLink(atPath: path)) != nil {
            return true
        }
        if let attrs = try? fm.attributesOfItem(atPath: path),
           let type = attrs[.type] as? FileAttributeType,
           type == .typeSymbolicLink {
            return true
        }
        return false
    }

    private static func isStrictlyInside(candidate: URL, directory: URL) -> Bool {
        let dirPath = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        let candPath = candidate.path
        return candPath.hasPrefix(dirPath) && candPath.count > dirPath.count
    }
}

// MARK: - Plugins Manager Kind Filter Categories & Pure Search Filter

enum PluginManagerFilterCategory: String, CaseIterable, Identifiable, Sendable, Equatable {
    case all
    case transitions
    case scripts
    case themes
    case errors

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .all: return "All"
        case .transitions: return "Transitions"
        case .scripts: return "Scripts"
        case .themes: return "Themes"
        case .errors: return "Errors"
        }
    }

    static func effectiveCategory(
        selected: PluginManagerFilterCategory,
        errorCount: Int
    ) -> PluginManagerFilterCategory {
        if selected == .errors && errorCount <= 0 {
            return .all
        }
        return selected
    }

    static func visibleCategories(errorCount: Int) -> [PluginManagerFilterCategory] {
        errorCount > 0
            ? [.all, .transitions, .scripts, .themes, .errors]
            : [.all, .transitions, .scripts, .themes]
    }
}

struct PluginManagerCategoryCounts: Sendable, Equatable {
    let all: Int
    let transitions: Int
    let scripts: Int
    let themes: Int
    let errors: Int

    var hasErrors: Bool { errors > 0 }

    func count(for category: PluginManagerFilterCategory) -> Int {
        switch category {
        case .all: return all
        case .transitions: return transitions
        case .scripts: return scripts
        case .themes: return themes
        case .errors: return errors
        }
    }
}

struct PluginManagerFilterEvaluation {
    let effectiveCategory: PluginManagerFilterCategory
    let totalCounts: PluginManagerCategoryCounts
    let filteredTransitions: [any HierarchyTransitionPlugin]
    let filteredScripts: [ScriptPlugin]
    let filteredThemes: [ThemePlugin]
    let filteredDiagnostics: [String]

    var showsTransitionsSection: Bool {
        switch effectiveCategory {
        case .all, .transitions:
            return true
        case .errors:
            return !filteredTransitions.isEmpty
        case .scripts, .themes:
            return false
        }
    }

    var showsScriptsSection: Bool {
        effectiveCategory == .all || effectiveCategory == .scripts
    }

    var showsThemesSection: Bool {
        effectiveCategory == .all || effectiveCategory == .themes
    }

    var showsDiagnosticsSection: Bool {
        !filteredDiagnostics.isEmpty && (effectiveCategory == .all || effectiveCategory == .errors)
    }

    var isEmptyResult: Bool {
        filteredTransitions.isEmpty
            && filteredScripts.isEmpty
            && filteredThemes.isEmpty
            && filteredDiagnostics.isEmpty
    }
}

enum PluginManagerSearchFilter {
    static func matches(query: String, fields: [String]) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return fields.contains { !$0.isEmpty && $0.localizedCaseInsensitiveContains(trimmed) }
    }

    static func errorCount(diagnostics: [String], shaderErrorsByID: [String: String]) -> Int {
        max(diagnostics.count, shaderErrorsByID.count)
    }

    static func evaluate(
        selectedCategory: PluginManagerFilterCategory,
        query: String,
        transitions: [any HierarchyTransitionPlugin],
        scripts: [ScriptPlugin],
        themes: [ThemePlugin],
        diagnostics: [String],
        shaderErrorsByID: [String: String],
        localize: (String) -> String
    ) -> PluginManagerFilterEvaluation {
        let errCount = errorCount(diagnostics: diagnostics, shaderErrorsByID: shaderErrorsByID)
        let effective = PluginManagerFilterCategory.effectiveCategory(
            selected: selectedCategory,
            errorCount: errCount
        )
        let counts = PluginManagerCategoryCounts(
            all: transitions.count + scripts.count + themes.count,
            transitions: transitions.count,
            scripts: scripts.count,
            themes: themes.count,
            errors: errCount
        )
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

        let matchedTransitions: [any HierarchyTransitionPlugin]
        switch effective {
        case .all, .transitions:
            matchedTransitions = transitions.filter { plugin in
                let isBuiltIn = HierarchyTransitionRegistry.builtInPluginIDs.contains(plugin.id)
                let localizedTitle = isBuiltIn ? localize(plugin.displayName) : plugin.displayName
                let localizedDesc = isBuiltIn ? localize(plugin.descriptionText) : plugin.descriptionText
                let shaderErr = shaderErrorsByID[plugin.id] ?? ""
                return matches(
                    query: trimmed,
                    fields: [localizedTitle, plugin.displayName, plugin.id, localizedDesc, plugin.descriptionText, shaderErr]
                )
            }
        case .errors:
            matchedTransitions = transitions.filter { plugin in
                guard let shaderErr = shaderErrorsByID[plugin.id], !shaderErr.isEmpty else {
                    return false
                }
                let isBuiltIn = HierarchyTransitionRegistry.builtInPluginIDs.contains(plugin.id)
                let localizedTitle = isBuiltIn ? localize(plugin.displayName) : plugin.displayName
                let localizedDesc = isBuiltIn ? localize(plugin.descriptionText) : plugin.descriptionText
                return matches(
                    query: trimmed,
                    fields: [localizedTitle, plugin.displayName, plugin.id, localizedDesc, plugin.descriptionText, shaderErr]
                )
            }
        case .scripts, .themes:
            matchedTransitions = []
        }

        let matchedScripts: [ScriptPlugin]
        if effective == .all || effective == .scripts {
            matchedScripts = scripts.filter { plugin in
                matches(
                    query: trimmed,
                    fields: [plugin.displayName, plugin.id, plugin.descriptionText, plugin.author]
                )
            }
        } else {
            matchedScripts = []
        }

        let matchedThemes: [ThemePlugin]
        if effective == .all || effective == .themes {
            matchedThemes = themes.filter { theme in
                let localizedTitle = theme.isBuiltIn ? localize(theme.displayName) : theme.displayName
                let localizedDesc = theme.isBuiltIn ? localize(theme.descriptionText) : theme.descriptionText
                return matches(
                    query: trimmed,
                    fields: [localizedTitle, theme.displayName, theme.id, localizedDesc, theme.descriptionText, theme.author]
                )
            }
        } else {
            matchedThemes = []
        }

        let matchedDiagnostics: [String]
        if effective == .all || effective == .errors {
            matchedDiagnostics = diagnostics.filter { msg in
                matches(query: trimmed, fields: [msg])
            }
        } else {
            matchedDiagnostics = []
        }

        return PluginManagerFilterEvaluation(
            effectiveCategory: effective,
            totalCounts: counts,
            filteredTransitions: matchedTransitions,
            filteredScripts: matchedScripts,
            filteredThemes: matchedThemes,
            filteredDiagnostics: matchedDiagnostics
        )
    }
}
