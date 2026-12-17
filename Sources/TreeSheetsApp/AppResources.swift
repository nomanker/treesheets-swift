import AppKit
import Foundation

/// Resolves bundled assets (`examples/`, `images/nuvola/dropdown/`, `scripts/`, `translations/`, `docs/`, and `treesheets-lobster`)
/// inside `Bundle.main.resourceURL` when running as packaged `TreeSheets.app`, with seamless fallback to development workspace paths.
enum AppResources {
    private static let devWorkspaceProjectRoot = "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project"

    /// Candidate root directories that may contain `examples/`, `images/`, `scripts/`, `translations/`, `docs/`.
    static func assetRoots() -> [URL] {
        var roots: [URL] = []
        let fm = FileManager.default

        func appendIfDirectory(_ url: URL?) {
            guard let url else { return }
            let standardized = url.standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: standardized.path, isDirectory: &isDir), isDir.boolValue else {
                return
            }
            let hasAssets = fm.fileExists(atPath: standardized.appendingPathComponent("examples").path)
                || fm.fileExists(atPath: standardized.appendingPathComponent("scripts").path)
                || fm.fileExists(atPath: standardized.appendingPathComponent("images").path)
            if hasAssets && !roots.contains(standardized) {
                roots.append(standardized)
            }
        }

        // 1. Packaged macOS .app Contents/Resources
        appendIfDirectory(Bundle.main.resourceURL)

        // 2. Relative to executable path (handles .build/debug/TreeSheetsApp inside worktrees or main repo)
        let execURL = URL(fileURLWithPath: CommandLine.arguments.first ?? Bundle.main.executablePath ?? fm.currentDirectoryPath)
            .resolvingSymlinksInPath()
        var ancestor = execURL.deletingLastPathComponent()
        for _ in 0..<8 {
            appendIfDirectory(ancestor.appendingPathComponent("Assets"))
            appendIfDirectory(ancestor.appendingPathComponent("treesheet/upstream/TS"))
            appendIfDirectory(ancestor.appendingPathComponent("upstream/TS"))
            let parent = ancestor.deletingLastPathComponent()
            if parent.path == ancestor.path { break }
            ancestor = parent
        }

        // 3. Relative to current working directory
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        appendIfDirectory(cwd.appendingPathComponent("Assets"))
        appendIfDirectory(cwd.appendingPathComponent("treesheet/upstream/TS"))
        appendIfDirectory(cwd.appendingPathComponent("../treesheet/upstream/TS"))
        appendIfDirectory(cwd.appendingPathComponent("../../treesheet/upstream/TS"))

        // 4. Explicit workspace fallback
        appendIfDirectory(URL(fileURLWithPath: devWorkspaceProjectRoot).appendingPathComponent("treesheet/upstream/TS"))

        return roots
    }

    private static func subdirectory(_ relativePath: String) -> URL? {
        let fm = FileManager.default
        for root in assetRoots() {
            let candidate = root.appendingPathComponent(relativePath)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                return candidate
            }
        }
        return nil
    }

    // MARK: - Examples (37 Bundled .cts Files)

    static func examplesRootURL() -> URL? {
        subdirectory("examples")
    }

    static func allExampleNames() -> [String] {
        guard let root = examplesRootURL(),
              let enumerator = FileManager.default.enumerator(
                  at: root,
                  includingPropertiesForKeys: [.isRegularFileKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        let rootPrefix = root.standardizedFileURL.path.hasSuffix("/")
            ? root.standardizedFileURL.path
            : root.standardizedFileURL.path + "/"

        var results: [String] = []
        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension.lowercased() == "cts" else { continue }
            let fullPath = fileURL.standardizedFileURL.path
            if fullPath.hasPrefix(rootPrefix) {
                let rel = String(fullPath.dropFirst(rootPrefix.count))
                results.append(rel)
            } else {
                results.append(fileURL.lastPathComponent)
            }
        }
        return results.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func exampleURL(named relativeName: String) -> URL? {
        guard let root = examplesRootURL() else { return nil }
        let clean = relativeName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let direct = root.appendingPathComponent(clean)
        if FileManager.default.isReadableFile(atPath: direct.path) {
            return direct
        }
        // Fallback by last path component if caller passed basename
        let targetBase = (clean as NSString).lastPathComponent
        for item in allExampleNames() where (item as NSString).lastPathComponent == targetBase {
            let candidate = root.appendingPathComponent(item)
            if FileManager.default.isReadableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    // MARK: - Nuvola Symbol Dropdown Icons

    static func nuvolaDropdownRootURL() -> URL? {
        subdirectory("images/nuvola/dropdown")
    }

    static func allNuvolaIconNames() -> [String] {
        guard let dir = nuvolaDropdownRootURL(),
              let contents = try? FileManager.default.contentsOfDirectory(
                  at: dir,
                  includingPropertiesForKeys: nil,
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        return contents
            .filter { $0.pathExtension.lowercased() == "png" }
            .map(\.lastPathComponent)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func nuvolaIconURL(named filename: String) -> URL? {
        guard let dir = nuvolaDropdownRootURL() else { return nil }
        let base = (filename as NSString).lastPathComponent
        let url = dir.appendingPathComponent(base)
        return FileManager.default.isReadableFile(atPath: url.path) ? url : nil
    }

    static func nuvolaIconData(named filename: String) -> Data? {
        guard let url = nuvolaIconURL(named: filename) else { return nil }
        return try? Data(contentsOf: url)
    }

    @MainActor
    private static var cachedNuvolaImages: [String: NSImage] = [:]

    @MainActor
    static func nuvolaNSImage(named filename: String) -> NSImage? {
        if let existing = cachedNuvolaImages[filename] {
            return existing
        }
        guard let data = nuvolaIconData(named: filename),
              let img = NSImage(data: data) else {
            return nil
        }
        cachedNuvolaImages[filename] = img
        return img
    }

    // MARK: - Bundled Lobster Scripts

    static func scriptsRootURL() -> URL? {
        subdirectory("scripts")
    }

    static func allBundledScriptNames() -> [String] {
        guard let dir = scriptsRootURL(),
              let contents = try? FileManager.default.contentsOfDirectory(
                  at: dir,
                  includingPropertiesForKeys: nil,
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        return contents
            .filter { $0.pathExtension.lowercased() == "lobster" }
            .map(\.lastPathComponent)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func bundledScriptURL(named filename: String) -> URL? {
        guard let dir = scriptsRootURL() else { return nil }
        let base = (filename as NSString).lastPathComponent
        let url = dir.appendingPathComponent(base)
        return FileManager.default.isReadableFile(atPath: url.path) ? url : nil
    }

    // MARK: - Translations & Docs

    static func translationsRootURL() -> URL? {
        subdirectory("translations")
    }

    static func translationMOFileURL(for catalog: String) -> URL? {
        guard let dir = translationsRootURL() else { return nil }
        let url = dir.appendingPathComponent(catalog).appendingPathComponent("ts.mo")
        return FileManager.default.isReadableFile(atPath: url.path) ? url : nil
    }

    static func availableTranslationCatalogs() -> [String] {
        guard let dir = translationsRootURL(),
              let contents = try? FileManager.default.contentsOfDirectory(
                  at: dir,
                  includingPropertiesForKeys: [.isDirectoryKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return ["zh_CN", "zh_TW"]
        }
        var catalogs = Set<String>(["zh_CN", "zh_TW"])
        for entry in contents {
            let mo = entry.appendingPathComponent("ts.mo")
            if FileManager.default.isReadableFile(atPath: mo.path) {
                catalogs.insert(entry.lastPathComponent)
            }
        }
        return catalogs.sorted()
    }

    static func docsRootURL() -> URL? {
        subdirectory("docs")
    }

    static func docFileURL(named filename: String, docsDirectoryOverride: URL? = nil) -> URL? {
        guard let dir = docsDirectoryOverride ?? docsRootURL() else { return nil }
        let base = (filename as NSString).lastPathComponent
        let url = dir.appendingPathComponent(base)
        return FileManager.default.isReadableFile(atPath: url.path) ? url : nil
    }

    /// Mirrors `case A_TUTORIALWEBPAGE` in `upstream/src/document.h:2660-2684`:
    /// searches `docs/tutorial-<lang>.html` → `docs/tutorial-<lang2>.html` → `docs/tutorial.html`,
    /// bypassing localized suffixes when `languagePreference` is explicitly `"en"`.
    static func tutorialWebpageURL(
        languagePreference: String,
        resolvedCatalog: String,
        docsDirectoryOverride: URL? = nil
    ) -> URL? {
        guard let dir = docsDirectoryOverride ?? docsRootURL() else { return nil }
        let prefLower = languagePreference
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "_")
            .lowercased()
        let rawCatalog = resolvedCatalog
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "_")
        let isExplicitEnglish = (prefLower == "en" || prefLower.hasPrefix("en_"))
        let lang: String
        if isExplicitEnglish || rawCatalog.lowercased() == "en" {
            lang = ""
        } else {
            lang = rawCatalog
        }
        let lang2 = String(lang.prefix(2))
        var suffixes: [String] = []
        for candidate in ["-\(lang)", "-\(lang2)", ""] {
            if candidate.count == 1 { continue }
            if !suffixes.contains(candidate) {
                suffixes.append(candidate)
            }
        }
        for suffix in suffixes {
            let url = dir.appendingPathComponent("tutorial\(suffix).html")
            if FileManager.default.isReadableFile(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    // MARK: - Lobster Native Runtime Binary

    static func lobsterExecutableURL() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []

        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("treesheets-lobster"))
        }
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(execDir.appendingPathComponent("treesheets-lobster"))
            candidates.append(execDir.appendingPathComponent("../Resources/treesheets-lobster"))
        }

        let execURL = URL(fileURLWithPath: CommandLine.arguments.first ?? fm.currentDirectoryPath)
            .resolvingSymlinksInPath()
        var ancestor = execURL.deletingLastPathComponent()
        for _ in 0..<8 {
            candidates.append(ancestor.appendingPathComponent("treesheet/dist-desktop/treesheets-lobster"))
            candidates.append(ancestor.appendingPathComponent("dist-desktop/treesheets-lobster"))
            let parent = ancestor.deletingLastPathComponent()
            if parent.path == ancestor.path { break }
            ancestor = parent
        }

        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent("treesheet/dist-desktop/treesheets-lobster"))
        candidates.append(cwd.appendingPathComponent("../treesheet/dist-desktop/treesheets-lobster"))
        candidates.append(cwd.appendingPathComponent("../../treesheet/dist-desktop/treesheets-lobster"))
        candidates.append(URL(fileURLWithPath: devWorkspaceProjectRoot).appendingPathComponent("treesheet/dist-desktop/treesheets-lobster"))

        for url in candidates {
            let std = url.standardizedFileURL
            if fm.isExecutableFile(atPath: std.path) {
                return std
            }
        }
        return nil
    }
}
