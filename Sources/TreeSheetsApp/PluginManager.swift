import Foundation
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

/// Combined result of reloading both transition (`.metal`) and script (`.lobster`) drop-in plugins.
struct UnifiedPluginLoadReport: Sendable, Equatable {
    let transitionReport: PluginLoadReport
    let scriptReport: ScriptPluginLoadReport
    let errors: [String]

    init(
        transitionReport: PluginLoadReport = PluginLoadReport(),
        scriptReport: ScriptPluginLoadReport = ScriptPluginLoadReport(),
        errors: [String]? = nil
    ) {
        self.transitionReport = transitionReport
        self.scriptReport = scriptReport
        self.errors = errors ?? Self.mergeErrors(
            transitionErrors: transitionReport.errors,
            scriptErrors: scriptReport.errors
        )
    }

    var totalLoadedCount: Int {
        transitionReport.loadedIDs.count + scriptReport.plugins.count
    }

    /// Merges errors from both loaders without duplicating identical unreadable or malformed-JSON diagnostics
    /// for the same manifest file.
    private static func mergeErrors(
        transitionErrors: [String],
        scriptErrors: [String]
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

        for err in transitionErrors {
            if seenExact.insert(err).inserted {
                merged.append(err)
                if let key = sharedFailureKey(for: err) {
                    seenSharedManifestFailures.insert(key)
                }
            }
        }
        for err in scriptErrors {
            if let key = sharedFailureKey(for: err), seenSharedManifestFailures.contains(key) {
                continue
            }
            if seenExact.insert(err).inserted {
                merged.append(err)
            }
        }
        return merged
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

/// Unified loader coordinating both `HierarchyTransitionPluginLoader` and `ScriptPluginLoader`.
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
        return UnifiedPluginLoadReport(
            transitionReport: transitionReport,
            scriptReport: scriptReport
        )
    }
}
