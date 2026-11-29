import AppKit
import CryptoKit
import Darwin
import Foundation
import Observation

struct AppReleaseInfo: Sendable, Equatable {
    let version: String
    let title: String
    let releaseNotes: String
    let publishedAt: String?
    let zipDownloadURL: URL?
    let checksumsURL: URL?
    let htmlReleaseURL: URL?
}

enum UpdateCheckState: Equatable {
    case idle
    case checking
    case upToDate(currentVersion: String)
    case updateAvailable(AppReleaseInfo)
    case downloading(progress: Double)
    case installing
    case unconfigured
    case error(String)
}

@Observable
final class UpdateService: NSObject, URLSessionDownloadDelegate {
    var state: UpdateCheckState = .idle
    var availableRelease: AppReleaseInfo? = nil
    var currentVersionNotes: String = ""
    var dismissedBannerForVersion: String? = nil

    var checkAutomaticallyOnLaunch: Bool {
        didSet {
            UserDefaults.standard.set(checkAutomaticallyOnLaunch, forKey: "flowfile.autoCheckUpdates")
        }
    }

    /// Official update repository ("owner/repo"). Pinned at build time; user defaults can NOT redirect updates,
    /// so local malware cannot point FlowFile at a malicious update server.
    let updateSourceRepoOrURL: String

    private var downloadContinuation: CheckedContinuation<URL, Error>?
    private var activeDownloadTask: URLSessionDownloadTask?

    var currentAppVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }

    static let officialRepository = "nordiccraft/FlowFile"

    override init() {
        let autoCheck = UserDefaults.standard.object(forKey: "flowfile.autoCheckUpdates") as? Bool ?? true
        let bundledSource = ((Bundle.main.infoDictionary?["FFUpdateRepository"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.checkAutomaticallyOnLaunch = autoCheck
        self.updateSourceRepoOrURL = Self.isValidRepoSlug(bundledSource) ? bundledSource : Self.officialRepository
        // Remove any legacy override written by older versions
        UserDefaults.standard.removeObject(forKey: "flowfile.updateSource.v2")
        super.init()
    }

    static func isValidRepoSlug(_ value: String) -> Bool {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return parts.allSatisfy { !$0.isEmpty && $0.unicodeScalars.allSatisfy { allowed.contains($0) } }
    }

    /// Only GitHub-hosted release assets are accepted as download sources.
    static func isTrustedAssetURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return host == "github.com"
            || host == "api.github.com"
            || host == "objects.githubusercontent.com"
            || host == "release-assets.githubusercontent.com"
    }

    var hasVisibleUpdateBanner: Bool {
        guard let rel = availableRelease else { return false }
        return dismissedBannerForVersion != rel.version
    }

    // MARK: - Check for Updates

    @MainActor
    func checkForUpdates(silent: Bool = false) async {
        switch state {
        case .downloading, .installing:
            return
        default:
            break
        }

        let source = effectiveSource
        guard !source.isEmpty else {
            if !silent {
                state = .unconfigured
            }
            return
        }

        guard let endpointURL = resolveEndpointURL(from: source),
              endpointURL.scheme?.lowercased() == "https" else {
            if !silent {
                state = .error(tr("Oppdateringsadresse må bruke HTTPS: \(source)", "Update source must use HTTPS: \(source)"))
            }
            return
        }

        if !silent {
            state = .checking
        }

        do {
            var request = URLRequest(url: endpointURL)
            request.timeoutInterval = 12
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue("no-cache", forHTTPHeaderField: "Pragma")
            request.setValue("FlowFile-Updater/\(currentAppVersion)", forHTTPHeaderField: "User-Agent")

            let ephemeralConfig = URLSessionConfiguration.ephemeral
            ephemeralConfig.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            ephemeralConfig.urlCache = nil
            let session = URLSession(configuration: ephemeralConfig)
            defer { session.finishTasksAndInvalidate() }

            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                if http.statusCode == 404 {
                    if !silent {
                        state = .error(tr(
                            "Fant ingen publiserte utgivelser (Releases) på «\(source)» ennå.",
                            "No published releases found at '\(source)' yet."
                        ))
                    }
                    return
                }
                throw NSError(
                    domain: "UpdateService",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                )
            }

            let release = try Self.parseReleasePayload(data: data)
            if Self.isVersion(release.version, newerThan: currentAppVersion) {
                self.availableRelease = release
                self.state = .updateAvailable(release)
            } else {
                self.availableRelease = nil
                if Self.normalizeVersion(release.version) == Self.normalizeVersion(currentAppVersion) {
                    self.currentVersionNotes = release.releaseNotes
                }
                if !silent {
                    self.state = .upToDate(currentVersion: currentAppVersion)
                } else {
                    self.state = .idle
                }
            }
        } catch {
            if !silent {
                self.state = .error(tr(
                    "Kunne ikke sjekke oppdateringer: \(error.localizedDescription)",
                    "Could not check for updates: \(error.localizedDescription)"
                ))
            }
        }
    }

    // MARK: - Download, Verify SHA-256 & Code Signature, Atomic In-Process Swap & Relaunch

    @MainActor
    func downloadAndInstall(_ release: AppReleaseInfo, onBeforeTerminate: (() -> Void)? = nil) async {
        switch state {
        case .downloading, .installing:
            return
        default:
            break
        }

        guard let downloadURL = release.zipDownloadURL,
              downloadURL.scheme?.lowercased() == "https" else {
            if let webURL = release.htmlReleaseURL {
                NSWorkspace.shared.open(webURL)
            } else {
                state = .error(tr(
                    "Utgivelsen mangler HTTPS-nedlasting (FlowFile-Update.zip).",
                    "Release is missing HTTPS update archive (FlowFile-Update.zip)."
                ))
            }
            return
        }

        state = .downloading(progress: 0.02)
        let runningBundleURL = Bundle.main.bundleURL.standardizedFileURL
        let targetVersion = release.version

        do {
            Self.appendUpdateLog("Downloading FlowFile \(targetVersion) from \(downloadURL.absoluteString)")
            let downloadedTempURL = try await downloadFileWithProgress(from: downloadURL)
            state = .installing

            let destinationAppURL = try await Task.detached(priority: .userInitiated) { () -> URL in
                let stagingDir = URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("flowfile-update-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                defer {
                    try? FileManager.default.removeItem(at: stagingDir)
                }

                let zipFilename = downloadURL.lastPathComponent.isEmpty ? "FlowFile-Update.zip" : downloadURL.lastPathComponent
                let zipTarget = stagingDir.appendingPathComponent(zipFilename)
                try FileManager.default.moveItem(at: downloadedTempURL, to: zipTarget)

                // Require SHA256SUMS.txt over HTTPS (fail closed if missing, unreadable, or mismatched)
                guard let checksumsURL = release.checksumsURL,
                      checksumsURL.scheme?.lowercased() == "https" else {
                    throw NSError(
                        domain: "UpdateService",
                        code: 10,
                        userInfo: [NSLocalizedDescriptionKey: tr(
                            "Utgivelsen mangler gyldig SHA256SUMS.txt over HTTPS. Oppdateringen ble avbrutt.",
                            "Release is missing a valid HTTPS SHA256SUMS.txt manifest. Update aborted."
                        )]
                    )
                }
                try await Self.verifySHA256Checksum(of: zipTarget, filename: zipFilename, checksumsURL: checksumsURL)
                Self.appendUpdateLog("Verified SHA-256 checksum for \(zipFilename)")

                let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
                try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

                try Self.extractZip(at: zipTarget, into: extractDir)

                let extractedApp = extractDir.appendingPathComponent("FlowFile.app", isDirectory: true)
                let extractedBinary = extractedApp.appendingPathComponent("Contents/MacOS/FlowFile")
                guard FileManager.default.fileExists(atPath: extractedBinary.path) else {
                    throw NSError(
                        domain: "UpdateService",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: tr(
                            "Oppdateringspakken inneholdt ikke en gyldig FlowFile.app.",
                            "Update archive did not contain a valid FlowFile.app."
                        )]
                    )
                }

                try Self.verifyBundleIdentityAndSignature(at: extractedApp, runningBundleURL: runningBundleURL)
                Self.appendUpdateLog("Verified bundle signature for FlowFile \(targetVersion)")

                let destination = Self.resolveTargetAppLocation(runningBundleURL: runningBundleURL)
                try Self.preflightValidateTargetLocation(destination)

                // Perform atomic bundle swap WHILE running so errors surface in UI and launchd teardown never kills a mid-copy script
                try Self.installExtractedBundleAtomically(extractedApp: extractedApp, destinationAppURL: destination)
                Self.appendUpdateLog("Atomically installed FlowFile \(targetVersion) at \(destination.path)")
                return destination
            }.value

            // Close sheets & windows, flush preferences, launch new app in its own LaunchServices job, and exit immediately
            onBeforeTerminate?()
            for window in NSApp.windows {
                if let sheet = window.attachedSheet {
                    window.endSheet(sheet)
                }
                window.orderOut(nil)
            }
            UserDefaults.standard.synchronize()
            ShareHubService.cleanupStaleStagingDirectories()

            Self.relaunchInstalledAppAndExit(at: destinationAppURL)
        } catch {
            Self.appendUpdateLog("Update failed: \(error.localizedDescription)")
            state = .error(tr(
                "Oppdatering feilet: \(error.localizedDescription)",
                "Update failed: \(error.localizedDescription)"
            ))
        }
    }

    // MARK: - Networking & URLSessionDownloadDelegate

    @MainActor
    private func downloadFileWithProgress(from url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            self.downloadContinuation = continuation
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 180
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            let session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("FlowFile-Updater/\(currentAppVersion)", forHTTPHeaderField: "User-Agent")
            let task = session.downloadTask(with: request)
            self.activeDownloadTask = task
            task.resume()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let fraction: Double
        if totalBytesExpectedToWrite > 0 {
            fraction = min(0.99, max(0.03, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        } else {
            let estimated = 1.0 - exp(-Double(max(0, totalBytesWritten)) / 3_500_000.0)
            fraction = min(0.92, max(0.05, estimated))
        }
        if case .downloading = self.state {
            self.state = .downloading(progress: fraction)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let continuation = self.downloadContinuation
        self.downloadContinuation = nil
        self.activeDownloadTask = nil

        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            let err = NSError(
                domain: "UpdateService",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
            )
            session.finishTasksAndInvalidate()
            continuation?.resume(throwing: err)
            return
        }

        let persisted = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("flowfile-dl-\(UUID().uuidString).bin")
        do {
            try FileManager.default.moveItem(at: location, to: persisted)
            session.finishTasksAndInvalidate()
            continuation?.resume(returning: persisted)
        } catch {
            session.finishTasksAndInvalidate()
            continuation?.resume(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let continuation = self.downloadContinuation
        self.downloadContinuation = nil
        self.activeDownloadTask = nil
        session.finishTasksAndInvalidate()
        continuation?.resume(throwing: error)
    }

    // MARK: - Helpers

    private var effectiveSource: String {
        updateSourceRepoOrURL
    }

    private func resolveEndpointURL(from source: String) -> URL? {
        // Only "owner/repo" slugs are accepted; arbitrary HTTPS endpoints are not allowed.
        guard Self.isValidRepoSlug(source) else { return nil }
        return URL(string: "https://api.github.com/repos/\(source)/releases/latest")
    }

    static func parseReleasePayload(data: Data) throws -> AppReleaseInfo {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "UpdateService", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON"])
        }

        let rawTag = (json["tag_name"] as? String) ?? (json["version"] as? String) ?? ""
        let cleanVersion = normalizeVersion(rawTag)
        guard !cleanVersion.isEmpty else {
            throw NSError(domain: "UpdateService", code: 4, userInfo: [NSLocalizedDescriptionKey: "Missing version tag"])
        }

        let title = (json["name"] as? String) ?? "FlowFile \(cleanVersion)"
        let rawNotes = (json["body"] as? String) ?? (json["notes"] as? String) ?? ""
        let notes = cleanReleaseNotes(rawNotes)
        let published = (json["published_at"] as? String)
        let htmlURL = (json["html_url"] as? String).flatMap(URL.init(string:))

        var zipURL: URL? = nil
        var fallbackZipURL: URL? = nil
        var checksumsURL: URL? = nil

        if let assets = json["assets"] as? [[String: Any]] {
            for asset in assets {
                guard let name = (asset["name"] as? String)?.lowercased(),
                      let dlStr = asset["browser_download_url"] as? String,
                      let dlURL = URL(string: dlStr),
                      isTrustedAssetURL(dlURL) else { continue }
                if name == "flowfile-update.zip" {
                    zipURL = dlURL
                } else if name.hasSuffix(".zip") && fallbackZipURL == nil {
                    fallbackZipURL = dlURL
                } else if name == "sha256sums.txt" {
                    checksumsURL = dlURL
                }
            }
        }
        if zipURL == nil {
            zipURL = fallbackZipURL
        }

        return AppReleaseInfo(
            version: cleanVersion,
            title: title,
            releaseNotes: notes,
            publishedAt: published,
            zipDownloadURL: zipURL,
            checksumsURL: checksumsURL,
            htmlReleaseURL: htmlURL
        )
    }

    /// Strips GitHub installation instructions, Homebrew commands, and SHA-256 checksum footers
    /// from a GitHub Release body so only human-readable "What's new" notes are shown in-app.
    static func cleanReleaseNotes(_ rawBody: String) -> String {
        let normalized = rawBody
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let cutoffMarkers = [
            "<!-- flowfile-install-footer -->",
            "#### sømløs installasjon",
            "#### manuell installasjon",
            "#### sha-256",
            "#### seamless installation",
            "#### manual installation",
        ]

        var sliced = normalized
        let lower = sliced.lowercased()
        var earliestCut: String.Index? = nil
        for marker in cutoffMarkers {
            if let range = lower.range(of: marker) {
                if let current = earliestCut {
                    if range.lowerBound < current {
                        earliestCut = range.lowerBound
                    }
                } else {
                    earliestCut = range.lowerBound
                }
            }
        }
        if let cut = earliestCut {
            sliced = String(sliced[..<cut])
        }

        var outputLines: [String] = []
        for rawLine in sliced.components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let lowerTrimmed = trimmed.lowercased()

            if outputLines.allSatisfy({ $0.isEmpty }) {
                if trimmed.isEmpty { continue }
                if lowerTrimmed.hasPrefix("### flowfile ") || lowerTrimmed.hasPrefix("## flowfile ") {
                    continue
                }
                if lowerTrimmed.hasPrefix("bygget direkte fra åpen swift-kildekode") {
                    continue
                }
                if lowerTrimmed.hasPrefix("hva er nytt og forbedret i flowfile")
                    || lowerTrimmed.hasPrefix("### hva er nytt")
                    || lowerTrimmed.hasPrefix("## hva er nytt")
                    || lowerTrimmed.hasPrefix("what's new in flowfile") {
                    continue
                }
            }

            if trimmed == "---" || trimmed == "***" {
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                outputLines.append("• " + String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
            } else {
                outputLines.append(trimmed)
            }
        }

        var collapsed: [String] = []
        var previousBlank = false
        for line in outputLines {
            if line.isEmpty {
                if !previousBlank && !collapsed.isEmpty {
                    collapsed.append("")
                }
                previousBlank = true
            } else {
                collapsed.append(line)
                previousBlank = false
            }
        }

        return collapsed.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizeVersion(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("v") {
            s.removeFirst()
        }
        return s
    }

    static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let cParts = normalizeVersion(candidate).split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
        let curParts = normalizeVersion(current).split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
        let count = max(cParts.count, curParts.count)
        for i in 0..<count {
            let a = i < cParts.count ? cParts[i] : 0
            let b = i < curParts.count ? curParts[i] : 0
            if a != b { return a > b }
        }
        return false
    }

    private static func verifySHA256Checksum(of fileURL: URL, filename: String, checksumsURL: URL) async throws {
        var request = URLRequest(url: checksumsURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        let (checksumData, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "UpdateService", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: tr(
                    "Kunne ikke hente SHA256SUMS.txt (HTTP \(http.statusCode)). Oppdateringen ble avbrutt.",
                    "Could not fetch SHA256SUMS.txt (HTTP \(http.statusCode)). Update aborted."
                )
            ])
        }
        try verifySHA256Checksum(of: fileURL, filename: filename, manifestData: checksumData)
    }

    static func verifySHA256Checksum(of fileURL: URL, filename: String, manifestData: Data) throws {
        guard let text = String(data: manifestData, encoding: .utf8) else {
            throw NSError(domain: "UpdateService", code: 11, userInfo: [
                NSLocalizedDescriptionKey: tr(
                    "SHA256SUMS.txt har ugyldig tegnkoding. Oppdateringen ble avbrutt.",
                    "SHA256SUMS.txt is not valid UTF-8. Update aborted."
                )
            ])
        }

        var expectedHex: String? = nil
        for line in text.components(separatedBy: .newlines) {
            let parts = line.split(whereSeparator: { $0.isWhitespace })
            if parts.count >= 2 {
                let candidateFile = String(parts[1]).trimmingCharacters(in: CharacterSet(charactersIn: "*./"))
                if candidateFile.caseInsensitiveCompare(filename) == .orderedSame {
                    expectedHex = String(parts[0]).lowercased()
                    break
                }
            }
        }

        guard let expected = expectedHex,
              expected.count == 64,
              expected.allSatisfy(\.isHexDigit) else {
            throw NSError(domain: "UpdateService", code: 12, userInfo: [
                NSLocalizedDescriptionKey: tr(
                    "Fant ingen gyldig SHA-256-oppføring for \(filename) i SHA256SUMS.txt.",
                    "No valid SHA-256 entry found for \(filename) in SHA256SUMS.txt."
                )
            ])
        }

        let archiveData = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        let digest = SHA256.hash(data: archiveData)
        let actualHex = digest.map { String(format: "%02x", $0) }.joined()

        if actualHex != expected {
            throw NSError(domain: "UpdateService", code: 9, userInfo: [
                NSLocalizedDescriptionKey: tr(
                    "SHA-256-sjekksum stemte ikke med utgivelsen. Oppdateringen ble avbrutt.",
                    "SHA-256 checksum mismatch against release manifest. Update aborted."
                )
            ])
        }
    }

    private static func extractZip(at zipURL: URL, into directory: URL) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-x", "-k", zipURL.path, directory.path]
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            throw NSError(domain: "UpdateService", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "Kunne ikke pakke ut oppdateringsarkiv."
            ])
        }
    }

    private static func verifyBundleIdentityAndSignature(at appURL: URL, runningBundleURL: URL) throws {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String,
              bundleID == "com.flowfile.app" else {
            throw NSError(domain: "UpdateService", code: 8, userInfo: [
                NSLocalizedDescriptionKey: tr(
                    "Ugyldig applikasjons-ID i oppdateringspakken.",
                    "Invalid bundle identifier in update archive."
                )
            ])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = ["--verify", "--deep", "--strict", appURL.path]
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            throw NSError(domain: "UpdateService", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: tr(
                    "Kodesignaturen på oppdateringen kunne ikke bekreftes.",
                    "Code signature verification failed on downloaded update."
                )
            ])
        }

        if runningBundleURL.pathExtension == "app",
           let currentTeam = extractTeamIdentifier(for: runningBundleURL) {
            let incomingTeam = extractTeamIdentifier(for: appURL)
            if incomingTeam != currentTeam {
                throw NSError(domain: "UpdateService", code: 13, userInfo: [
                    NSLocalizedDescriptionKey: tr(
                        "Utgiversertifikat (Team ID) på oppdateringen stemmer ikke med installert app.",
                        "Update TeamIdentifier does not match the installed application."
                    )
                ])
            }
        }
    }

    private static func extractTeamIdentifier(for appURL: URL) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = ["-dv", "--verbose=2", appURL.path]
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        do {
            try proc.run()
            let data = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0,
                  let text = String(data: data, encoding: .utf8) else {
                return nil
            }
            for line in text.components(separatedBy: .newlines) where line.hasPrefix("TeamIdentifier=") {
                let value = String(line.dropFirst("TeamIdentifier=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty && value != "not set" {
                    return value
                }
            }
            return nil
        } catch {
            return nil
        }
    }

    static func preflightValidateTargetLocation(_ destinationAppURL: URL) throws {
        let path = destinationAppURL.path
        if path.contains("/AppTranslocation/") {
            throw NSError(domain: "UpdateService", code: 14, userInfo: [
                NSLocalizedDescriptionKey: tr(
                    "FlowFile kjører fra en skrivebeskyttet karantene-sti (App Translocation). Flytt FlowFile.app til /Applications før du oppdaterer.",
                    "FlowFile is running from a read-only App Translocation path. Move FlowFile.app to /Applications before updating."
                )
            ])
        }

        let fm = FileManager.default
        let parentDir = destinationAppURL.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: parentDir.path) else {
            throw NSError(domain: "UpdateService", code: 15, userInfo: [
                NSLocalizedDescriptionKey: tr(
                    "Mappen «\(parentDir.path)» er skrivebeskyttet (f.eks. et åpent diskbilde). Kopier FlowFile.app til /Applications først.",
                    "Folder '\(parentDir.path)' is not writable (e.g. a mounted disk image). Copy FlowFile.app to /Applications first."
                )
            ])
        }

        if fm.fileExists(atPath: path) && !fm.isWritableFile(atPath: path) {
            throw NSError(domain: "UpdateService", code: 16, userInfo: [
                NSLocalizedDescriptionKey: tr(
                    "Har ikke skriverettigheter til å oppdatere «\(path)».",
                    "Insufficient write permissions to update '\(path)'."
                )
            ])
        }
    }

    private static func resolveTargetAppLocation(runningBundleURL: URL) -> URL {
        if runningBundleURL.pathExtension == "app" {
            return runningBundleURL
        }
        return URL(fileURLWithPath: "/Applications/FlowFile.app")
    }

    /// Atomically stages and swaps the verified `.app` bundle on the target volume while the app is still running.
    /// If any filesystem or macOS App Management permission error occurs, the existing bundle is left intact (or rolled back)
    /// and a descriptive error is thrown directly to the UI before quitting.
    static func installExtractedBundleAtomically(
        extractedApp: URL,
        destinationAppURL: URL
    ) throws {
        let fm = FileManager.default
        let parentDir = destinationAppURL.deletingLastPathComponent()
        let token = UUID().uuidString.lowercased()
        let stagedURL = parentDir.appendingPathComponent(".flowfile-stage-\(token)", isDirectory: true)
        let backupURL = parentDir.appendingPathComponent(".flowfile-backup-\(token)", isDirectory: true)

        try? fm.removeItem(at: stagedURL)
        try? fm.removeItem(at: backupURL)

        let dittoProc = Process()
        dittoProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        dittoProc.arguments = [extractedApp.path, stagedURL.path]
        let errPipe = Pipe()
        dittoProc.standardOutput = FileHandle.nullDevice
        dittoProc.standardError = errPipe
        try dittoProc.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        dittoProc.waitUntilExit()
        if dittoProc.terminationStatus != 0 {
            try? fm.removeItem(at: stagedURL)
            let detail = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw NSError(domain: "UpdateService", code: 20, userInfo: [
                NSLocalizedDescriptionKey: tr(
                    "Kunne ikke klargjøre ny versjon i «\(parentDir.path)»\(detail.isEmpty ? "." : ": \(detail)") Kontroller Systeminnstillinger → Personvern og sikkerhet → Appadministrasjon.",
                    "Could not stage new version in '\(parentDir.path)'\(detail.isEmpty ? "." : ": \(detail)") Check System Settings → Privacy & Security → App Management."
                )
            ])
        }

        let xattrProc = Process()
        xattrProc.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattrProc.arguments = ["-dr", "com.apple.quarantine", stagedURL.path]
        xattrProc.standardOutput = FileHandle.nullDevice
        xattrProc.standardError = FileHandle.nullDevice
        try? xattrProc.run()
        xattrProc.waitUntilExit()

        let hadExistingDestination = fm.fileExists(atPath: destinationAppURL.path)
        if hadExistingDestination {
            do {
                try fm.moveItem(at: destinationAppURL, to: backupURL)
            } catch {
                try? fm.removeItem(at: stagedURL)
                throw NSError(domain: "UpdateService", code: 21, userInfo: [
                    NSLocalizedDescriptionKey: tr(
                        "Kunne ikke oppdatere «\(destinationAppURL.path)» (\(error.localizedDescription)). Tillat FlowFile under Systeminnstillinger → Personvern og sikkerhet → Appadministrasjon.",
                        "Could not replace '\(destinationAppURL.path)' (\(error.localizedDescription)). Allow FlowFile under System Settings → Privacy & Security → App Management."
                    )
                ])
            }
        }

        do {
            try fm.moveItem(at: stagedURL, to: destinationAppURL)
        } catch {
            if hadExistingDestination && fm.fileExists(atPath: backupURL.path) {
                try? fm.moveItem(at: backupURL, to: destinationAppURL)
            }
            try? fm.removeItem(at: stagedURL)
            throw NSError(domain: "UpdateService", code: 22, userInfo: [
                NSLocalizedDescriptionKey: tr(
                    "Kunne ikke fullføre oppdatering av «\(destinationAppURL.path)»: \(error.localizedDescription)",
                    "Could not finalize update at '\(destinationAppURL.path)': \(error.localizedDescription)"
                )
            ])
        }

        try? fm.removeItem(at: backupURL)
    }

    private static func relaunchInstalledAppAndExit(at destinationAppURL: URL) -> Never {
        let lsregisterPath = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        if FileManager.default.isExecutableFile(atPath: lsregisterPath) {
            let reg = Process()
            reg.executableURL = URL(fileURLWithPath: lsregisterPath)
            reg.arguments = ["-f", destinationAppURL.path]
            reg.standardOutput = FileHandle.nullDevice
            reg.standardError = FileHandle.nullDevice
            try? reg.run()
            reg.waitUntilExit()
        }

        let openProc = Process()
        openProc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        openProc.arguments = ["-n", destinationAppURL.path]
        openProc.standardInput = FileHandle.nullDevice
        openProc.standardOutput = FileHandle.nullDevice
        openProc.standardError = FileHandle.nullDevice
        do {
            try openProc.run()
            openProc.waitUntilExit()
            appendUpdateLog("Relaunched new instance via /usr/bin/open -n (status \(openProc.terminationStatus)); exiting old PID \(ProcessInfo.processInfo.processIdentifier)")
        } catch {
            appendUpdateLog("Failed /usr/bin/open -n: \(error.localizedDescription); exiting old PID \(ProcessInfo.processInfo.processIdentifier)")
        }

        Darwin.exit(0)
    }

    /// Per-user log (not world-writable /tmp), opened with O_NOFOLLOW so a planted symlink can't redirect writes.
    static var updateLogURL: URL {
        let logs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/FlowFile", isDirectory: true)
        return logs.appendingPathComponent("update.log")
    }

    private static func appendUpdateLog(_ message: String) {
        let formatter = ISO8601DateFormatter()
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        let logURL = updateLogURL
        try? FileManager.default.createDirectory(
            at: logURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let fd = open(logURL.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        line.withCString { ptr in
            _ = Darwin.write(fd, ptr, strlen(ptr))
        }
    }
}
