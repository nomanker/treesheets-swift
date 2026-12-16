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

// MARK: - 1-Click Plugin Bundle Importer (`INSTALLPLUGIN` & Drag-and-Drop)

enum PluginKind: String, Sendable, Equatable {
    case transition
    case script
    case theme
}

struct InstalledPluginResult: Sendable, Equatable {
    let kind: PluginKind
    let id: String
    let displayName: String
    let destinationDirectory: URL
    let manifestURL: URL
    let copiedFiles: [String]
    let didOverwriteExisting: Bool
}

enum PluginBundleImportError: LocalizedError, Equatable {
    case sourceNotFound(String)
    case noManifestInDirectory(String)
    case multipleManifestsInDirectory(String)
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
    case copyFailed(String)

    var errorDescription: String? {
        switch self {
        case .sourceNotFound(let msg),
             .noManifestInDirectory(let msg),
             .multipleManifestsInDirectory(let msg),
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
             .copyFailed(let msg):
            return msg
        }
    }
}

/// Validates and atomically installs either a standalone `.tsplugin.json` manifest (+ referenced sibling
/// `.metal` / `.lobster` file) or a plugin bundle directory into `<pluginsDir>/<sanitized-id>/`.
enum PluginBundleImporter {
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
                    "Unsupported plugin file '\(resolvedSource.lastPathComponent)' (expected .tsplugin.json, plugin.json, or a plugin folder)."
                )
            }
            sourceManifestURL = resolvedSource
            sourceBaseDir = resolvedSource.deletingLastPathComponent().standardizedFileURL
        }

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

        // Stage everything into a hidden temporary directory on the same volume, then swap atomically.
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

        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        } catch {
            throw PluginBundleImportError.copyFailed("Could not create staging directory: \(error.localizedDescription)")
        }

        var copiedRelativePaths: [String] = []
        let destManifestRelativeName: String

        if isDirectoryImport {
            destManifestRelativeName = sourceManifestURL.lastPathComponent
            for entry in directoryFilesToCopy {
                let targetURL = stagingDir.appendingPathComponent(entry.relativePath).standardizedFileURL
                guard isStrictlyInside(candidate: targetURL, directory: stagingDir.standardizedFileURL) else {
                    throw PluginBundleImportError.pathTraversalRejected(
                        "Path traversal rejected while staging '\(entry.relativePath)'."
                    )
                }
                try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let fileData = try Data(contentsOf: entry.sourceURL)
                try fileData.write(to: targetURL, options: .atomic)
                copiedRelativePaths.append(entry.relativePath)
            }
        } else {
            destManifestRelativeName = "manifest.tsplugin.json"
            let stagedManifestURL = stagingDir.appendingPathComponent(destManifestRelativeName)
            do {
                try manifestData.write(to: stagedManifestURL, options: .atomic)
                copiedRelativePaths.append(destManifestRelativeName)
                if let asset = referencedAsset {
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

        let didOverwrite = fm.fileExists(atPath: destDir.path)
        do {
            if didOverwrite {
                _ = try fm.replaceItemAt(destDir, withItemAt: stagingDir, backupItemName: nil, options: [])
                didMoveStaging = true
            } else {
                try fm.moveItem(at: stagingDir, to: destDir)
                didMoveStaging = true
            }
        } catch {
            throw PluginBundleImportError.copyFailed("Failed installing plugin '\(pluginID)': \(error.localizedDescription)")
        }

        let finalManifestURL = destDir.appendingPathComponent(destManifestRelativeName).standardizedFileURL
        return InstalledPluginResult(
            kind: kind,
            id: pluginID,
            displayName: displayName,
            destinationDirectory: destDir,
            manifestURL: finalManifestURL,
            copiedFiles: copiedRelativePaths.sorted(),
            didOverwriteExisting: didOverwrite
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
