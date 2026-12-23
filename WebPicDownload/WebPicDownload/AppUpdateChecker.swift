import Foundation
import Combine

/// Checks GitHub Releases for newer versions of WebMediaDownloader itself.
@MainActor
final class AppUpdateChecker: ObservableObject {
    static let shared = AppUpdateChecker()
    nonisolated static let repository = "IcmpConnect/Web-Media-Downloader"
    
    @Published private(set) var currentVersion: String
    @Published private(set) var latestVersion: String? = nil
    @Published private(set) var releaseURL: URL? = nil
    @Published private(set) var isChecking = false
    
    private init() {
        self.currentVersion = Self.normalizeTag(
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.1.0"
        )
    }
    
    var updateAvailable: Bool {
        guard let latest = latestVersion else { return false }
        return YtdlpManager.compareVersions(currentVersion, latest) == .orderedAscending
    }
    
    func checkForUpdates() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        
        guard let result = await Self.fetchLatestRelease() else { return }
        latestVersion = result.version
        releaseURL = result.url
    }
    
    nonisolated static func normalizeTag(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("v") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }
    
    nonisolated private static func fetchLatestRelease() async -> (version: String, url: URL)? {
        let releasesPage = URL(string: "https://github.com/\(repository)/releases/latest")!
        
        if let apiUrl = URL(string: "https://api.github.com/repos/\(repository)/releases/latest") {
            var request = URLRequest(url: apiUrl)
            request.timeoutInterval = 12
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("WebMediaDownloader", forHTTPHeaderField: "User-Agent")
            if let (data, response) = try? await URLSession.shared.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let tag = json["tag_name"] as? String, !tag.isEmpty {
                let htmlUrl = (json["html_url"] as? String).flatMap(URL.init(string:)) ?? releasesPage
                return (normalizeTag(tag), htmlUrl)
            }
        }
        
        // Redirect fallback (avoids API rate limits)
        var headRequest = URLRequest(url: releasesPage)
        headRequest.httpMethod = "HEAD"
        headRequest.timeoutInterval = 12
        if let (_, response) = try? await URLSession.shared.data(for: headRequest),
           let finalUrl = response.url,
           finalUrl.path.contains("/releases/tag/") {
            let tag = finalUrl.lastPathComponent
            if !tag.isEmpty {
                return (normalizeTag(tag), finalUrl)
            }
        }
        return nil
    }
}
