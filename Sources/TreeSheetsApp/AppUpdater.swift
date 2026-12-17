import AppKit
import Foundation

struct ReleaseUpdateInfo: Equatable, Sendable {
    let version: String
    let tagName: String
    let downloadURL: URL
    let releaseNotesURL: URL?
}

enum UpdateCheckState: Equatable, Sendable {
    case idle
    case checking
    case upToDate
    case available(ReleaseUpdateInfo)
    case downloading(String)
    case failed(String)
}

/// Zero-dependency, no-bridge GitHub Releases self-updater modeled after TermBridge Herdr's `AppUpdater.swift`.
/// - Checks `https://github.com/nomanker/treesheets-swift/releases/latest` (Web JSON first to avoid
///   the 60 req/hr unauthenticated GitHub REST API rate limit, with REST API fallback).
/// - Downloads `TreeSheets-macos-<arch>.zip`, unpacks via `ditto`, verifies `Contents/MacOS/TreeSheets`,
///   and launches a completely detached `nohup` atomic swap-with-rollback script that replaces the `.app`
///   bundle cleanly after exit and relaunches with `open -n`.
enum AppUpdater {
    static let repoOwner = "nomanker"
    static let repoName = "treesheets-swift"
    static let repoBase = "https://github.com/\(repoOwner)/\(repoName)"
    static let latestReleaseWeb = URL(string: "\(repoBase)/releases/latest")!
    static let latestReleaseAPI = URL(string: "https://api.github.com/repos/\(repoOwner)/\(repoName)/releases/latest")!
    static let fallbackReleaseVersion = "0.1.0"

    static var currentVersion: String {
        if let rel = (Bundle.main.object(forInfoDictionaryKey: "TSReleaseVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rel.isEmpty {
            return rel
        }
        return fallbackReleaseVersion
    }

    static var currentArch: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    static var expectedAssetName: String {
        "TreeSheets-macos-\(currentArch).zip"
    }

    static func checkForUpdates() async throws -> ReleaseUpdateInfo? {
        // Primary: GitHub web /releases/latest JSON (avoids api.github.com 60/hr IP 403 rate limit)
        do {
            return try await checkViaWebLatest()
        } catch {
            return try await checkViaRestAPI()
        }
    }

    private static func checkViaWebLatest() async throws -> ReleaseUpdateInfo? {
        var req = URLRequest(url: latestReleaseWeb)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("TreeSheetsSwift/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 15

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "AppUpdater", code: (response as? HTTPURLResponse)?.statusCode ?? -1)
        }

        let tagName: String
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let tag = json["tag_name"] as? String, !tag.isEmpty {
            tagName = tag
        } else if let finalURL = http.url?.absoluteString,
                  let range = finalURL.range(of: "/releases/tag/") {
            tagName = String(finalURL[range.upperBound...])
                .components(separatedBy: CharacterSet(charactersIn: "?#/"))
                .first ?? ""
        } else {
            throw NSError(domain: "AppUpdater", code: 1)
        }
        guard !tagName.isEmpty else { throw NSError(domain: "AppUpdater", code: 1) }

        let remoteVersion = normalizeVersion(tagName)
        guard isNewerVersion(remote: remoteVersion, current: currentVersion) else {
            return nil
        }

        let assetName = expectedAssetName
        guard let downloadURL = URL(string: "\(repoBase)/releases/download/\(tagName)/\(assetName)") else {
            throw NSError(domain: "AppUpdater", code: 2)
        }

        var headReq = URLRequest(url: downloadURL)
        headReq.httpMethod = "HEAD"
        headReq.setValue("TreeSheetsSwift/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        headReq.timeoutInterval = 15
        let (_, headResp) = try await URLSession.shared.data(for: headReq)
        guard let headHTTP = headResp as? HTTPURLResponse, (200...299).contains(headHTTP.statusCode) else {
            throw NSError(domain: "AppUpdater", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Release \(tagName) 中暂未找到 \(assetName)（可能仍在构建中，请稍候 1 分钟再试）"
            ])
        }

        return ReleaseUpdateInfo(
            version: remoteVersion,
            tagName: tagName,
            downloadURL: downloadURL,
            releaseNotesURL: URL(string: "\(repoBase)/releases/tag/\(tagName)")
        )
    }

    private static func checkViaRestAPI() async throws -> ReleaseUpdateInfo? {
        var request = URLRequest(url: latestReleaseAPI)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("TreeSheetsSwift/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            let msg: String
            switch code {
            case 403:
                msg = "GitHub API 限流 (HTTP 403)，请稍后重试"
            case 404:
                msg = "暂未找到已发布的 Release（HTTP 404）"
            default:
                msg = "GitHub 接口返回 HTTP \(code)"
            }
            throw NSError(domain: "AppUpdater", code: code, userInfo: [
                NSLocalizedDescriptionKey: msg
            ])
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tagName = json["tag_name"] as? String,
              let assets = json["assets"] as? [[String: Any]] else {
            throw NSError(domain: "AppUpdater", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "无法解析 Release 信息"
            ])
        }

        let remoteVersion = normalizeVersion(tagName)
        guard isNewerVersion(remote: remoteVersion, current: currentVersion) else {
            return nil
        }

        let assetName = expectedAssetName
        guard let asset = assets.first(where: { ($0["name"] as? String) == assetName }),
              let urlStr = asset["browser_download_url"] as? String,
              let downloadURL = URL(string: urlStr) else {
            throw NSError(domain: "AppUpdater", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Release \(tagName) 中暂未找到 \(assetName)（可能仍在构建中，请稍候 1 分钟再试）"
            ])
        }

        let notesURL = (json["html_url"] as? String).flatMap(URL.init(string:))
        return ReleaseUpdateInfo(
            version: remoteVersion,
            tagName: tagName,
            downloadURL: downloadURL,
            releaseNotesURL: notesURL
        )
    }

    /// Resolves a writable destination for the updated `.app` bundle.
    /// If the currently running bundle is inside macOS AppTranslocation, a read-only mount (e.g. DMG),
    /// or not an `.app` bundle (e.g. `swift run`), falls back to `/Applications/TreeSheets.app`
    /// or `~/Applications/TreeSheets.app`.
    static func resolveInstallDestination(bundleURL currentBundle: URL = Bundle.main.bundleURL) -> URL {
        let fm = FileManager.default
        let path = currentBundle.path
        let isTranslocatedOrReadOnly =
            path.contains("/AppTranslocation/") ||
            path.hasPrefix("/Volumes/") ||
            !fm.isWritableFile(atPath: currentBundle.deletingLastPathComponent().path)

        if currentBundle.pathExtension == "app" && !isTranslocatedOrReadOnly {
            return currentBundle
        }

        let systemApps = URL(fileURLWithPath: "/Applications")
        if fm.isWritableFile(atPath: systemApps.path) {
            return systemApps.appendingPathComponent("TreeSheets.app")
        }

        let userApps = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        try? fm.createDirectory(at: userApps, withIntermediateDirectories: true)
        return userApps.appendingPathComponent("TreeSheets.app")
    }

    /// Downloads the release zip, unpacks and validates it, spawns a completely detached `nohup`
    /// updater script that swaps the bundle atomically (with rollback on error) and relaunches
    /// with `open -n`, then lets the caller terminate cleanly.
    static func downloadAndInstall(_ info: ReleaseUpdateInfo) async throws {
        let targetAppURL = resolveInstallDestination()
        let workDir = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("treesheets-macos-update-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let zipURL = workDir.appendingPathComponent("update.zip")
        var req = URLRequest(url: info.downloadURL)
        req.setValue("TreeSheetsSwift/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 180

        let (tempDownloadURL, response) = try await URLSession.shared.download(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "AppUpdater", code: code, userInfo: [
                NSLocalizedDescriptionKey: "下载更新包失败（HTTP \(code)）"
            ])
        }

        if FileManager.default.fileExists(atPath: zipURL.path) {
            try FileManager.default.removeItem(at: zipURL)
        }
        try FileManager.default.moveItem(at: tempDownloadURL, to: zipURL)

        let extractDir = workDir.appendingPathComponent("extracted")
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zipURL.path, extractDir.path]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else {
            throw NSError(domain: "AppUpdater", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "解压更新包失败"
            ])
        }

        let extractedApps = (try? FileManager.default.contentsOfDirectory(
            at: extractDir,
            includingPropertiesForKeys: nil
        ))?.filter { $0.pathExtension == "app" } ?? []
        let newAppURL = extractedApps.first(where: { $0.lastPathComponent == "TreeSheets.app" })
            ?? extractedApps.first
            ?? extractDir.appendingPathComponent("TreeSheets.app")
        let newExecURL = newAppURL.appendingPathComponent("Contents/MacOS/TreeSheets")
        guard FileManager.default.isExecutableFile(atPath: newExecURL.path) else {
            throw NSError(domain: "AppUpdater", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "更新包内容不完整（未找到可执行文件 TreeSheets）"
            ])
        }

        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        #!/usr/bin/env bash
        set -euo pipefail
        TARGET="$1"
        NEW_APP="$2"
        WORKDIR="$3"
        LOG="/tmp/treesheets-swift-update.log"
        exec >>"$LOG" 2>&1
        echo "[$(date '+%H:%M:%S')] starting update -> $TARGET (waiting for pid \(pid))"

        for _ in $(seq 1 60); do
          if ! kill -0 \(pid) 2>/dev/null; then break; fi
          sleep 0.2
        done
        sleep 0.3

        PARENT="$(dirname "$TARGET")"
        mkdir -p "$PARENT"
        STAGE="$PARENT/.TreeSheets-update-$$.app"
        BACKUP="$PARENT/.TreeSheets-backup-$$.app"
        rm -rf "$STAGE" "$BACKUP"

        /usr/bin/ditto "$NEW_APP" "$STAGE"
        xattr -dr com.apple.quarantine "$STAGE" 2>/dev/null || true

        if [ -d "$TARGET" ]; then
          mv "$TARGET" "$BACKUP"
        fi
        if mv "$STAGE" "$TARGET"; then
          rm -rf "$BACKUP"
        else
          echo "swap failed, rolling back"
          [ -d "$BACKUP" ] && mv "$BACKUP" "$TARGET"
          open -n "$TARGET" || true
          exit 1
        fi

        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET" 2>/dev/null || true
        echo "[$(date '+%H:%M:%S')] launching updated app: $TARGET"
        open -n "$TARGET"
        rm -rf "$WORKDIR"
        """
        let scriptURL = workDir.appendingPathComponent("apply-update.sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        // Detach completely via nohup background subshell so terminating the
        // current app never sends SIGHUP or kills the swap script.
        let detacher = Process()
        detacher.executableURL = URL(fileURLWithPath: "/bin/sh")
        detacher.arguments = [
            "-c",
            "nohup /bin/bash \"$1\" \"$2\" \"$3\" \"$4\" >/dev/null 2>&1 </dev/null &",
            "_",
            scriptURL.path,
            targetAppURL.path,
            newAppURL.path,
            workDir.path,
        ]
        detacher.standardOutput = FileHandle.nullDevice
        detacher.standardError = FileHandle.nullDevice
        try detacher.run()
        detacher.waitUntilExit()

        try? await Task.sleep(nanoseconds: 250_000_000)
    }

    static func normalizeVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }

    static func isNewerVersion(remote: String, current: String) -> Bool {
        let rParts = normalizeVersion(remote)
            .split(separator: "-")
            .first?
            .split(separator: ".")
            .map { Int($0) ?? 0 } ?? []
        let cParts = normalizeVersion(current)
            .split(separator: "-")
            .first?
            .split(separator: ".")
            .map { Int($0) ?? 0 } ?? []
        let count = max(rParts.count, cParts.count)
        for i in 0..<count {
            let rv = i < rParts.count ? rParts[i] : 0
            let cv = i < cParts.count ? cParts[i] : 0
            if rv != cv { return rv > cv }
        }
        return false
    }
}
