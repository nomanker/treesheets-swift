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
            manifestLabel: "built-in"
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
            manifestLabel: "built-in"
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
            manifestLabel: "built-in"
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
                    manifestLabel: label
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
