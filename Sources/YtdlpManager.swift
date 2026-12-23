import Foundation
import CryptoKit
import Combine

/// Where the yt-dlp executable currently in use comes from.
enum YtdlpSource: Equatable {
    /// App-managed copy in ~/Library/Application Support/WebMediaDownloader/yt-dlp
    case managed
    /// Homebrew (or other system) installation, used as fallback
    case homebrew
    /// No yt-dlp found
    case none
}

/// Installs, checks and updates the app-managed yt-dlp copy.
///
/// The app uses the official standalone macOS build (`yt-dlp_macos.zip`, folder variant)
/// from GitHub. It already contains curl_cffi (Cloudflare impersonation) and starts quickly.
/// The folder variant does not support `yt-dlp -U`, so updates are performed by downloading
/// the new release, verifying its SHA-256 checksum and atomically replacing the old folder.
@MainActor
final class YtdlpManager: ObservableObject {
    static let shared = YtdlpManager()
    
    @Published private(set) var source: YtdlpSource = .none
    @Published private(set) var installedVersion: String? = nil
    @Published private(set) var latestVersion: String? = nil
    @Published private(set) var impersonationAvailable = false
    @Published private(set) var isChecking = false
    @Published private(set) var isUpdating = false
    @Published private(set) var updateStatus: String? = nil
    @Published private(set) var lastError: String? = nil
    
    private init() {}
    
    // MARK: - Derived state
    
    var isInstalled: Bool { source != .none }
    
    /// True if the app-managed copy is installed but older than the latest release.
    var updateAvailable: Bool {
        guard source == .managed,
              let installed = installedVersion,
              let latest = latestVersion else { return false }
        return Self.compareVersions(installed, latest) == .orderedAscending
    }
    
    /// True if a newer release exists than the (Homebrew) version currently in use.
    var newerReleaseThanInstalled: Bool {
        guard let installed = installedVersion, let latest = latestVersion else { return false }
        return Self.compareVersions(installed, latest) == .orderedAscending
    }
    
    // MARK: - Paths (usable from any context)
    
    nonisolated static var baseDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("WebMediaDownloader", isDirectory: true)
    }
    
    nonisolated static var installDirectory: URL {
        baseDirectory.appendingPathComponent("yt-dlp", isDirectory: true)
    }
    
    nonisolated static var managedExecutableURL: URL {
        installDirectory.appendingPathComponent("yt-dlp_macos")
    }
    
    nonisolated static let systemCandidates = [
        "/opt/homebrew/bin/yt-dlp",
        "/usr/local/bin/yt-dlp",
        "/usr/bin/yt-dlp",
        "/bin/yt-dlp"
    ]
    
    /// Returns the yt-dlp executable to use: the app-managed copy first, then Homebrew/system.
    nonisolated static func resolveExecutablePath() -> String? {
        let fm = FileManager.default
        let managed = managedExecutableURL.path
        if fm.isExecutableFile(atPath: managed) {
            return managed
        }
        return systemCandidates.first { fm.isExecutableFile(atPath: $0) }
    }
    
    /// Environment for child processes, so yt-dlp finds ffmpeg and deno from Homebrew.
    nonisolated static func processEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let currentPath = env["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + currentPath
        return env
    }
    
    // MARK: - Checking
    
    /// Determines the installed version and optionally asks GitHub for the latest release.
    func refresh(checkForUpdates: Bool = true) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        
        let path = Self.resolveExecutablePath()
        if let path {
            source = (path == Self.managedExecutableURL.path) ? .managed : .homebrew
            installedVersion = await Self.readVersion(executablePath: path)
            impersonationAvailable = await Self.checkImpersonation(executablePath: path)
        } else {
            source = .none
            installedVersion = nil
            impersonationAvailable = false
        }
        
        if checkForUpdates {
            do {
                latestVersion = try await Self.fetchLatestTag()
                lastError = nil
            } catch {
                lastError = loc("Update-Prüfung fehlgeschlagen: \(error.localizedDescription)",
                                "Update check failed: \(error.localizedDescription)")
            }
        }
    }
    
    // MARK: - Install / Update
    
    /// Downloads the latest yt-dlp release into the app-managed folder (install or update).
    @discardableResult
    func installOrUpdate(log: @escaping (String, LogEntry.LogType) -> Void) async -> Bool {
        guard !isUpdating else { return false }
        isUpdating = true
        lastError = nil
        defer {
            isUpdating = false
            updateStatus = nil
        }
        
        let fm = FileManager.default
        let stagingDir = Self.baseDirectory.appendingPathComponent("yt-dlp.staging-\(UUID().uuidString)", isDirectory: true)
        var downloadedZip: URL? = nil
        defer {
            try? fm.removeItem(at: stagingDir)
            if let zip = downloadedZip { try? fm.removeItem(at: zip) }
        }
        
        do {
            updateStatus = loc("Suche neueste Version...", "Looking up latest version...")
            let tag = try await Self.fetchLatestTag()
            let releaseBase = "https://github.com/yt-dlp/yt-dlp/releases/download/\(tag)/"
            
            // 1. Download archive
            updateStatus = loc("Lade yt-dlp \(tag) herunter...", "Downloading yt-dlp \(tag)...")
            log(loc("Lade yt-dlp \(tag) von GitHub herunter...", "Downloading yt-dlp \(tag) from GitHub..."), .info)
            guard let zipUrl = URL(string: releaseBase + "yt-dlp_macos.zip"),
                  let sumsUrl = URL(string: releaseBase + "SHA2-256SUMS") else {
                throw Self.error(loc("Ungültige Download-Adresse.", "Invalid download URL."))
            }
            
            try fm.createDirectory(at: Self.baseDirectory, withIntermediateDirectories: true)
            let (tempZip, zipResponse) = try await URLSession.shared.download(from: zipUrl)
            let localZip = Self.baseDirectory.appendingPathComponent("yt-dlp-download-\(UUID().uuidString).zip")
            try fm.moveItem(at: tempZip, to: localZip)
            downloadedZip = localZip
            guard (zipResponse as? HTTPURLResponse)?.statusCode == 200 else {
                throw Self.error(loc("Download fehlgeschlagen (HTTP \((zipResponse as? HTTPURLResponse)?.statusCode ?? 0)).",
                                     "Download failed (HTTP \((zipResponse as? HTTPURLResponse)?.statusCode ?? 0))."))
            }
            
            // 2. Verify SHA-256 checksum
            updateStatus = loc("Prüfe Prüfsumme...", "Verifying checksum...")
            let (sumsData, sumsResponse) = try await URLSession.shared.data(from: sumsUrl)
            guard (sumsResponse as? HTTPURLResponse)?.statusCode == 200,
                  let sumsText = String(data: sumsData, encoding: .utf8),
                  let expected = Self.expectedHash(in: sumsText, for: "yt-dlp_macos.zip") else {
                throw Self.error(loc("Prüfsummen-Datei konnte nicht geladen werden.", "Could not load checksum file."))
            }
            let actual = try await Self.sha256(of: localZip)
            guard actual.lowercased() == expected.lowercased() else {
                throw Self.error(loc("Prüfsumme stimmt nicht überein – Download verworfen.", "Checksum mismatch – download discarded."))
            }
            log(loc("Prüfsumme (SHA-256) bestätigt.", "Checksum (SHA-256) verified."), .info)
            
            // 3. Unpack into staging folder
            updateStatus = loc("Entpacke...", "Unpacking...")
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            let unzip = await Self.runProcess(path: "/usr/bin/ditto", arguments: ["-x", "-k", localZip.path, stagingDir.path])
            guard unzip.status == 0 else {
                throw Self.error(loc("Entpacken fehlgeschlagen: \(unzip.output)", "Unpacking failed: \(unzip.output)"))
            }
            let stagedExe = stagingDir.appendingPathComponent("yt-dlp_macos")
            guard fm.fileExists(atPath: stagedExe.path) else {
                throw Self.error(loc("Archiv enthält kein yt-dlp_macos.", "Archive does not contain yt-dlp_macos."))
            }
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stagedExe.path)
            
            // 4. Smoke test the new version before replacing the old one
            updateStatus = loc("Teste neue Version...", "Testing new version...")
            guard let newVersion = await Self.readVersion(executablePath: stagedExe.path) else {
                throw Self.error(loc("Neue yt-dlp-Version lässt sich nicht starten.", "New yt-dlp version does not start."))
            }
            
            // 5. Atomically replace the installed folder
            let finalDir = Self.installDirectory
            var backupDir: URL? = nil
            if fm.fileExists(atPath: finalDir.path) {
                let backup = Self.baseDirectory.appendingPathComponent("yt-dlp.old-\(UUID().uuidString)", isDirectory: true)
                try fm.moveItem(at: finalDir, to: backup)
                backupDir = backup
            }
            do {
                try fm.moveItem(at: stagingDir, to: finalDir)
            } catch {
                if let backup = backupDir { try? fm.moveItem(at: backup, to: finalDir) }
                throw error
            }
            if let backup = backupDir { try? fm.removeItem(at: backup) }
            
            log(loc("yt-dlp \(newVersion) erfolgreich installiert (eigene Version der App).",
                    "yt-dlp \(newVersion) installed successfully (app-managed copy)."), .success)
            latestVersion = tag
            await refresh(checkForUpdates: false)
            if !impersonationAvailable {
                log(loc("Hinweis: Anti-Bot-Modul (curl_cffi) wurde in der neuen Version nicht erkannt.",
                        "Note: Anti-bot module (curl_cffi) was not detected in the new version."), .warning)
            }
            return true
        } catch {
            let message = loc("yt-dlp-Installation fehlgeschlagen: \(error.localizedDescription)",
                              "yt-dlp installation failed: \(error.localizedDescription)")
            lastError = message
            log(message, .error)
            return false
        }
    }
    
    // MARK: - Helpers
    
    nonisolated static func readVersion(executablePath: String) async -> String? {
        let result = await runProcess(path: executablePath, arguments: ["--version"])
        guard result.status == 0 else { return nil }
        let version = result.output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
        return version
    }
    
    nonisolated static func checkImpersonation(executablePath: String) async -> Bool {
        let result = await runProcess(path: executablePath, arguments: ["--list-impersonate-targets"])
        return result.output.contains("curl_cffi") && !result.output.contains("(unavailable)")
    }
    
    /// Latest stable tag, via GitHub API with a redirect-based fallback (no API rate limit).
    nonisolated static func fetchLatestTag() async throws -> String {
        if let apiUrl = URL(string: "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest") {
            var request = URLRequest(url: apiUrl)
            request.timeoutInterval = 15
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("WebMediaDownloader", forHTTPHeaderField: "User-Agent")
            if let (data, response) = try? await URLSession.shared.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let tag = json["tag_name"] as? String,
               !tag.isEmpty {
                return tag
            }
        }
        
        // Fallback: https://github.com/yt-dlp/yt-dlp/releases/latest redirects to .../tag/<version>
        guard let pageUrl = URL(string: "https://github.com/yt-dlp/yt-dlp/releases/latest") else {
            throw error("Invalid URL")
        }
        var request = URLRequest(url: pageUrl)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 15
        let (_, response) = try await URLSession.shared.data(for: request)
        if let finalUrl = response.url, finalUrl.path.contains("/releases/tag/") {
            let tag = finalUrl.lastPathComponent
            if !tag.isEmpty { return tag }
        }
        throw error(text("Neueste Version konnte nicht ermittelt werden.", "Could not determine latest version."))
    }
    
    nonisolated static func expectedHash(in sums: String, for fileName: String) -> String? {
        for line in sums.components(separatedBy: .newlines) {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            if parts.count >= 2, parts.last?.trimmingCharacters(in: CharacterSet(charactersIn: "*")) == fileName {
                return parts.first
            }
        }
        return nil
    }
    
    nonisolated static func sha256(of fileUrl: URL) async throws -> String {
        try await Task.detached(priority: .utility) {
            let handle = try FileHandle(forReadingFrom: fileUrl)
            defer { try? handle.close() }
            var hasher = SHA256()
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }
    
    /// Compares versions like "2026.12.12" or "2026.12.12.1" numerically.
    nonisolated static func compareVersions(_ a: String, _ b: String) -> ComparisonResult {
        let pa = a.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        let pb = b.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x < y { return .orderedAscending }
            if x > y { return .orderedDescending }
        }
        return .orderedSame
    }
    
    /// Runs a short-lived process off the main thread and returns exit code and combined output.
    nonisolated static func runProcess(path: String, arguments: [String]) async -> (status: Int32, output: String) {
        await Task.detached(priority: .utility) { () -> (status: Int32, output: String) in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: path)
            task.arguments = arguments
            task.environment = processEnvironment()
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = pipe
            do {
                try task.run()
            } catch {
                return (-1, error.localizedDescription)
            }
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            task.waitUntilExit()
            return (task.terminationStatus, String(decoding: data, as: UTF8.self))
        }.value
    }
    
    /// Thread-safe localization for nonisolated contexts (reads the stored app language).
    nonisolated static func text(_ deText: String, _ enText: String) -> String {
        (UserDefaults.standard.string(forKey: "app_language") ?? "de") == "en" ? enText : deText
    }
    
    nonisolated private static func error(_ message: String) -> NSError {
        NSError(domain: "YtdlpManager", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
