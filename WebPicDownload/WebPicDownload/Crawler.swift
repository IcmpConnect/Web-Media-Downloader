import Foundation
import CryptoKit
import Combine

actor DownloadTracker {
    private var historyData: DownloadHistoryData
    private var downloadedUrls: Set<String>
    private var downloadedHashes: Set<String>
    private var stats: CrawlStats
    private let targetFolder: URL
    private var onStatsUpdate: (@Sendable (CrawlStats) -> Void)?
    
    init(targetFolder: URL, initialHistory: DownloadHistoryData, initialStats: CrawlStats, onStatsUpdate: (@Sendable (CrawlStats) -> Void)?) {
        self.targetFolder = targetFolder
        self.historyData = initialHistory
        self.downloadedUrls = Set(initialHistory.downloadedUrls)
        self.downloadedHashes = Set(initialHistory.downloadedHashes)
        self.stats = initialStats
        self.onStatsUpdate = onStatsUpdate
    }
    
    func isUrlDownloaded(_ urlStr: String) -> Bool {
        return downloadedUrls.contains(urlStr)
    }
    
    func isHashDownloaded(_ hash: String) -> Bool {
        return downloadedHashes.contains(hash)
    }
    
    func recordFound(count: Int) {
        stats.imagesFound += count
        notifyStats()
    }
    
    func recordPageCrawled() {
        stats.pagesCrawled += 1
        notifyStats()
    }
    
    func recordSkipped() {
        stats.imagesSkipped += 1
        notifyStats()
    }
    
    func recordError() {
        stats.errors += 1
        notifyStats()
    }
    
    func recordSuccess(url: String, hash: String?, bytes: Int64) {
        stats.imagesDownloaded += 1
        stats.bytesDownloaded += bytes
        downloadedUrls.insert(url)
        if let h = hash {
            downloadedHashes.insert(h)
        }
        let record = DownloadHistoryRecord(url: url, hash: hash, timestamp: Date())
        historyData.records.append(record)
        historyData.downloadedUrls.append(url)
        if let h = hash {
            historyData.downloadedHashes.append(h)
        }
        notifyStats()
        saveHistory()
    }
    
    func recordVideoSuccess(url: String) {
        stats.imagesDownloaded += 1
        downloadedUrls.insert(url)
        let record = DownloadHistoryRecord(url: url, hash: nil, timestamp: Date())
        historyData.records.append(record)
        historyData.downloadedUrls.append(url)
        notifyStats()
        saveHistory()
    }
    
    func getStats() -> CrawlStats {
        return stats
    }
    
    private var lastNotificationTime: TimeInterval = 0
    
    private func notifyStats(force: Bool = false) {
        let now = Date().timeIntervalSince1970
        if !force && now - lastNotificationTime < 0.15 {
            return
        }
        lastNotificationTime = now
        let current = stats
        onStatsUpdate?(current)
    }
    
    private func saveHistory() {
        DownloadHistoryManager.save(historyData, to: targetFolder)
    }
}

class Crawler: ObservableObject {
    enum YtdlpResult {
        case success
        case skippedMinSize
        case failed
    }

    let startUrl: String
    let targetFolder: URL
    let minSizeKB: Double
    let minVideoSizeMB: Double
    let maxDepth: Int
    let followExternal: Bool
    let preventDuplicates: Bool
    let structureByPage: Bool
    let downloadImages: Bool
    let downloadVideos: Bool
    let downloadDocuments: Bool
    let downloadAudios: Bool
    let isSearchMode: Bool
    let isListMode: Bool
    let useChromeCookies: Bool
    let useJavaScriptMode: Bool
    let searchResultsLimit: Int
    let maxConcurrentImageDownloads: Int
    let maxConcurrentVideoDownloads: Int
    let maxConcurrentDocumentDownloads: Int
    let maxConcurrentAudioDownloads: Int
    
    // Cancellation and Pause state
    private(set) var isCancelled = false
    private(set) var hasFailed = false
    private(set) var isPaused = false
    
    // Stats and callbacks
    private var stats = CrawlStats()
    var onLog: (@Sendable (String, LogEntry.LogType) -> Void)?
    var onStatsUpdate: (@Sendable (CrawlStats) -> Void)?
    
    init(
        startUrl: String,
        targetFolder: URL,
        minSizeKB: Double,
        minVideoSizeMB: Double = 0,
        maxDepth: Int,
        followExternal: Bool,
        preventDuplicates: Bool,
        structureByPage: Bool,
        downloadImages: Bool,
        downloadVideos: Bool,
        downloadDocuments: Bool = false,
        downloadAudios: Bool = false,
        isSearchMode: Bool,
        isListMode: Bool,
        useChromeCookies: Bool,
        useJavaScriptMode: Bool = false,
        searchResultsLimit: Int,
        maxConcurrentImageDownloads: Int = 4,
        maxConcurrentVideoDownloads: Int = 2,
        maxConcurrentDocumentDownloads: Int = 4,
        maxConcurrentAudioDownloads: Int = 4
    ) {
        self.startUrl = startUrl
        self.targetFolder = targetFolder
        self.minSizeKB = minSizeKB
        self.minVideoSizeMB = minVideoSizeMB
        self.maxDepth = maxDepth
        self.followExternal = followExternal
        self.preventDuplicates = preventDuplicates
        self.structureByPage = structureByPage
        self.downloadImages = downloadImages
        self.downloadVideos = downloadVideos
        self.downloadDocuments = downloadDocuments
        self.downloadAudios = downloadAudios
        self.isSearchMode = isSearchMode
        self.isListMode = isListMode
        self.useChromeCookies = useChromeCookies
        self.useJavaScriptMode = useJavaScriptMode
        self.searchResultsLimit = searchResultsLimit
        self.maxConcurrentImageDownloads = maxConcurrentImageDownloads
        self.maxConcurrentVideoDownloads = maxConcurrentVideoDownloads
        self.maxConcurrentDocumentDownloads = maxConcurrentDocumentDownloads
        self.maxConcurrentAudioDownloads = maxConcurrentAudioDownloads
    }
    
    // Active process tracking for immediate termination on cancel
    private var activeProcesses = [Process]()
    private let processLock = NSLock()
    
    func cancel() {
        isCancelled = true
        isPaused = false // Resume if paused to exit cleanly
        processLock.lock()
        for proc in activeProcesses {
            if proc.isRunning {
                proc.terminate()
            }
        }
        activeProcesses.removeAll()
        processLock.unlock()
        log("Crawler-Abbruch angefordert...", type: .warning)
    }
    
    @discardableResult
    private func registerActiveProcess(_ task: Process) -> Bool {
        processLock.lock()
        defer { processLock.unlock() }
        if isCancelled { return false }
        activeProcesses.append(task)
        return true
    }
    
    private func unregisterActiveProcess(_ task: Process) {
        processLock.lock()
        defer { processLock.unlock() }
        activeProcesses.removeAll { $0 === task }
    }
    
    func pause() {
        isPaused = true
        log("Crawler pausiert.", type: .warning)
    }
    
    func resume() {
        isPaused = false
        log("Crawler fortgesetzt.", type: .info)
    }
    
    // --- MAIN ENGINE ---
    
    func start() async {
        var visitedUrls = Set<String>()
        let historyData = loadDownloadHistory()
        
        let tracker = DownloadTracker(
            targetFolder: targetFolder,
            initialHistory: historyData,
            initialStats: stats,
            onStatsUpdate: onStatsUpdate
        )
        var queue = [(url: URL, depth: Int)]()
        
        var domain = "localhost"
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let dateStr = formatter.string(from: Date())
        
        if isListMode {
            log("Verarbeite URL-Liste...", type: .info)
            let lines = startUrl.components(separatedBy: .newlines)
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    if let url = URL(string: trimmed) {
                        queue.append((url, 0))
                    } else {
                        log("Ignoriere ungültige URL in Liste: \(trimmed)", type: .warning)
                    }
                }
            }
            domain = "url_liste"
        } else if isSearchMode {
            log("Führe globale Internet-Suche nach Begriffen: '\(startUrl)' durch...", type: .info)
            guard let encodedQuery = startUrl.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
                log("Fehler beim Erstellen der Suchanfragen-URL.", type: .error)
                hasFailed = true
                return
            }
            
            var resultUrls = [URL]()
            var searchHtml = ""
            var searchSuccess = false
            
            // Try DuckDuckGo first
            if let searchUrl = URL(string: "https://html.duckduckgo.com/html/?q=\(encodedQuery)") {
                do {
                    log("Lade Suchergebnisse von DuckDuckGo...", type: .info)
                    searchHtml = try await fetchHTML(from: searchUrl)
                    if searchHtml.contains("anomaly-modal") {
                        log("DuckDuckGo fordert ein CAPTCHA. Weiche auf Yahoo-Suche aus...", type: .warning)
                    } else {
                        resultUrls = parseDuckDuckGoResults(html: searchHtml)
                        searchSuccess = true
                    }
                } catch {
                    log("DuckDuckGo-Abfrage fehlgeschlagen (HTTP-Fehler oder blockiert). Weiche auf Yahoo-Suche aus...", type: .warning)
                }
            }
            
            // Fallback to Yahoo Search if DuckDuckGo failed or was blocked
            if !searchSuccess {
                if let yahooUrl = URL(string: "https://search.yahoo.com/search?q=\(encodedQuery)") {
                    do {
                        log("Lade Suchergebnisse von Yahoo Search...", type: .info)
                        searchHtml = try await fetchHTML(from: yahooUrl)
                        resultUrls = parseYahooResults(html: searchHtml)
                        searchSuccess = true
                    } catch {
                        log("Fehler beim Abrufen der Yahoo-Suchergebnisse: \(error.localizedDescription)", type: .error)
                        hasFailed = true
                        return
                    }
                }
            }
            
            // Extract restricted site if present (e.g. site:domain)
            var restrictedHost: String? = nil
            if let range = startUrl.range(of: " site:") {
                restrictedHost = String(startUrl[range.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
            }
            
            // Filter results to remove search engine domains and apply site restriction
            var filteredUrls = [URL]()
            for url in resultUrls {
                let host = url.host?.lowercased() ?? ""
                
                let isSearchEngine = host.contains("duckduckgo.com") || host.contains("yahoo.com") || host.contains("yahoo.net") || host.contains("yimg.com") || host.contains("yahooapis.com") || host.contains("live.com") || host.contains("bing.com")
                if isSearchEngine { continue }
                
                if let restricted = restrictedHost {
                    let cleanHost = host.replacingOccurrences(of: "www.", with: "")
                    let cleanRestricted = restricted.replacingOccurrences(of: "www.", with: "")
                    if cleanHost != cleanRestricted && !cleanHost.hasSuffix("." + cleanRestricted) {
                        continue
                    }
                }
                
                filteredUrls.append(url)
            }
            
            let uniqueResults = Array(Set(filteredUrls)).prefix(searchResultsLimit)
            if uniqueResults.isEmpty {
                log("Keine Suchergebnisse für '\(startUrl)' gefunden.", type: .warning)
                hasFailed = true
                return
            }
            
            log("\(uniqueResults.count) Suchergebnisse gefunden. Starte Crawling dieser Seiten...", type: .info)
            for resUrl in uniqueResults {
                queue.append((resUrl, 0))
            }
            domain = "suche_" + startUrl.lowercased()
                .replacingOccurrences(of: "[^a-z0-9]", with: "_", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
            if domain.count > 30 {
                domain = String(domain.prefix(30))
            }
        } else {
            guard let url = URL(string: startUrl) else {
                log("Ungültige Start-URL: \(startUrl)", type: .error)
                hasFailed = true
                return
            }
            queue.append((url, 0))
            domain = url.host ?? "localhost"
        }
        
        let seriesFolderName = "\(domain.replacingOccurrences(of: "www.", with: ""))_\(dateStr)"
        let jobTargetFolder = targetFolder.appendingPathComponent(seriesFolderName)
        
        log("Ziel-Ordnerpfad für diese Serie: \(jobTargetFolder.path)", type: .info)
        log("Parallelität: max. \(maxConcurrentImageDownloads) Bilder, max. \(maxConcurrentAudioDownloads) Audios, max. \(maxConcurrentDocumentDownloads) Dokumente, max. \(maxConcurrentVideoDownloads) Videos gleichzeitig.", type: .info)
        let videoMinInfo = downloadVideos ? (minVideoSizeMB > 0 ? ", Min. Videogröße: \(Int(minVideoSizeMB)) MB" : ", Min. Videogröße: Keine") : ""
        if isListMode {
            log("Crawler gestartet im URL-Listen-Modus. \(queue.count) URLs geladen, Minimale Größe: \(Int(minSizeKB)) KB\(videoMinInfo), Bilder: \(downloadImages ? "Ja" : "Nein"), Audios: \(downloadAudios ? "Ja" : "Nein"), Dokumente: \(downloadDocuments ? "Ja" : "Nein"), Videos: \(downloadVideos ? "Ja" : "Nein")", type: .info)
        } else if isSearchMode {
            log("Crawler gestartet. Suchbegriff: \(startUrl), Minimale Größe: \(Int(minSizeKB)) KB\(videoMinInfo), Max. Tiefe: \(maxDepth), Bilder: \(downloadImages ? "Ja" : "Nein"), Audios: \(downloadAudios ? "Ja" : "Nein"), Dokumente: \(downloadDocuments ? "Ja" : "Nein"), Videos: \(downloadVideos ? "Ja" : "Nein")", type: .info)
        } else {
            log("Crawler gestartet. Start-URL: \(startUrl), Minimale Größe: \(Int(minSizeKB)) KB\(videoMinInfo), Max. Tiefe: \(maxDepth), Bilder: \(downloadImages ? "Ja" : "Nein"), Audios: \(downloadAudios ? "Ja" : "Nein"), Dokumente: \(downloadDocuments ? "Ja" : "Nein"), Videos: \(downloadVideos ? "Ja" : "Nein")", type: .info)
        }
        
        // Fast-path for URL-List Mode when downloading ONLY videos
        if isListMode && downloadVideos && !downloadImages && !downloadDocuments && !downloadAudios {
            let videoUrls = queue.map { $0.url }
            queue.removeAll()
            
            log("Starte parallele Video-Downloads für \(videoUrls.count) URLs (max. \(maxConcurrentVideoDownloads) gleichzeitig)...", type: .info)
            
            let concurrency = max(1, maxConcurrentVideoDownloads)
            await withTaskGroup(of: Void.self) { group in
                var activeCount = 0
                for url in videoUrls {
                    if self.isCancelled { break }
                    while self.isPaused && !self.isCancelled {
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                    if self.isCancelled { break }
                    
                    if activeCount >= concurrency {
                        await group.next()
                        activeCount -= 1
                    }
                    
                    if self.isCancelled { break }
                    
                    let urlStr = url.absoluteString
                    if visitedUrls.contains(urlStr) { continue }
                    visitedUrls.insert(urlStr)
                    
                    activeCount += 1
                    group.addTask {
                        await self.processVideoItem(
                            url: url,
                            jobTargetFolder: jobTargetFolder,
                            tracker: tracker
                        )
                    }
                }
                await group.waitForAll()
            }
            
            // Clean up empty directories in fast-path
            cleanEmptyDirectories(at: jobTargetFolder)
            
            self.stats = await tracker.getStats()
            self.triggerStatsUpdate()
            if stats.imagesDownloaded == 0 && !FileManager.default.fileExists(atPath: jobTargetFolder.path) {
                log("Keine Videos heruntergeladen. Leerer Zielordner wurde entfernt.", type: .info)
            }
            log("Alle Einträge der URL-Liste wurden verarbeitet.", type: .success)
            return
        }
        
        var queuedUrls = Set(queue.map { $0.url.absoluteString })
        var checkedSitemapHosts = Set<String>()
        var checkedFeedUrls = Set<String>()
        
        while !queue.isEmpty && !isCancelled {
            if isPaused {
                try? await Task.sleep(nanoseconds: 500_000_000) // 0.5s
                continue
            }
            
            let current = queue.removeFirst()
            let url = current.url
            let depth = current.depth
            queuedUrls.remove(url.absoluteString)
            
            if visitedUrls.contains(url.absoluteString) { continue }
            visitedUrls.insert(url.absoluteString)
            
            log("Verarbeite URL: \(url.absoluteString) (Tiefe: \(depth)/\(maxDepth))", type: .info)
            await tracker.recordPageCrawled()
            
            let isDirectAudio = downloadAudios && self.hasAudioExtension(url: url)
            let isDirectDoc = downloadDocuments && self.hasDocumentExtension(url: url)
            let isDirectImg = downloadImages && self.hasImageExtension(url: url)
            let isDirectVid = downloadVideos && self.hasVideoExtension(url: url)
            
            if isDirectAudio || isDirectDoc || isDirectImg || isDirectVid {
                log("Direkte Datei-URL erkannt: \(url.absoluteString)", type: .info)
                await tracker.recordFound(count: 1)
                await downloadFile(url: url, targetFolder: jobTargetFolder, refererUrl: nil, tracker: tracker)
                self.stats = await tracker.getStats()
                self.triggerStatsUpdate()
                continue
            }
            
            let isAudioPlatform = downloadAudios && self.isAudioPlatformItem(url: url)
            let isVideoPlatform = downloadVideos && (isListMode || self.isVideoPlatformItem(url: url))
            if isVideoPlatform || isAudioPlatform {
                let audioOnly = isAudioPlatform || !downloadVideos
                await processMediaPlatformItem(url: url, jobTargetFolder: jobTargetFolder, tracker: tracker, isAudioOnly: audioOnly)
                self.stats = await tracker.getStats()
                self.triggerStatsUpdate()
                if depth >= maxDepth {
                    continue
                }
            }
            
            do {
                var html = try await fetchHTML(from: url)
                if useJavaScriptMode && !isVideoPlatform && !isAudioPlatform {
                    log("JavaScript-Modus: Rendere Seite im Hintergrund...", type: .info)
                    if let renderedHtml = await JavaScriptRenderer.renderHTML(url: url), !renderedHtml.isEmpty {
                        html = renderedHtml
                    } else {
                        log("JavaScript-Rendering fehlgeschlagen, verwende klassisches HTML.", type: .warning)
                    }
                }
                
                var suggestedNames: [URL: String] = extractSuggestedFilenames(from: html, baseUrl: url)
                var mediaUrls = parseMediaUrls(from: html, baseUrl: url)
                if downloadAudios || downloadVideos {
                    let wixResult = await fetchWixFeaturesMediaUrls(from: html, baseUrl: url)
                    if !wixResult.urls.isEmpty {
                        let existing = Set(mediaUrls)
                        for wixUrl in wixResult.urls where !existing.contains(wixUrl) {
                            mediaUrls.append(wixUrl)
                        }
                        for (k, v) in wixResult.names where suggestedNames[k] == nil {
                            suggestedNames[k] = v
                        }
                    }
                }
                
                // Discover RSS/Podcast feeds referenced on this page
                if downloadAudios || downloadVideos {
                    let feedUrls = extractRssFeedUrls(from: html, baseUrl: url)
                    for feedUrl in feedUrls where !checkedFeedUrls.contains(feedUrl.absoluteString) {
                        checkedFeedUrls.insert(feedUrl.absoluteString)
                        let feedResult = await fetchRssFeedItems(from: feedUrl, baseUrl: url)
                        if !feedResult.mediaUrls.isEmpty {
                            log("RSS-Feed gefunden (\(feedUrl.lastPathComponent)): \(feedResult.mediaUrls.count) Medien-URLs.", type: .info)
                            let existing = Set(mediaUrls)
                            for mUrl in feedResult.mediaUrls where !existing.contains(mUrl) {
                                mediaUrls.append(mUrl)
                            }
                            for (k, v) in feedResult.names where suggestedNames[k] == nil {
                                suggestedNames[k] = v
                            }
                        }
                    }
                }
                let fileConcurrency = max(1, max(
                    downloadImages ? maxConcurrentImageDownloads : 0,
                    downloadAudios ? maxConcurrentAudioDownloads : 0,
                    downloadDocuments ? maxConcurrentDocumentDownloads : 0
                ))
                log("\(mediaUrls.count) Medien-, Audio- und Dokument-URLs auf dieser Seite gefunden. Starte Downloads (max. \(fileConcurrency) gleichzeitig)...", type: .info)
                await tracker.recordFound(count: mediaUrls.count)
                
                // Determine folder for this page's files
                var pageFolder = jobTargetFolder
                if structureByPage {
                    let subpageName = getSubpageFolderName(pageUrl: url, startUrl: startUrl, html: html, isSearchMode: isSearchMode)
                    pageFolder = jobTargetFolder.appendingPathComponent(subpageName)
                }
                
                // Concurrent download of media and document files
                await withTaskGroup(of: Void.self) { group in
                    var activeCount = 0
                    for mediaUrl in mediaUrls {
                        if self.isCancelled { break }
                        while self.isPaused && !self.isCancelled {
                            try? await Task.sleep(nanoseconds: 200_000_000)
                        }
                        if self.isCancelled { break }
                        
                        if activeCount >= fileConcurrency {
                            await group.next()
                            activeCount -= 1
                        }
                        
                        if self.isCancelled { break }
                        
                        let nameHint = suggestedNames[mediaUrl]
                        activeCount += 1
                        group.addTask {
                            await self.downloadFile(
                                url: mediaUrl,
                                targetFolder: pageFolder,
                                refererUrl: url.absoluteString,
                                suggestedName: nameHint,
                                tracker: tracker
                            )
                        }
                    }
                    await group.waitForAll()
                }
                
                // Clean up pageFolder if it ended up empty
                if structureByPage && pageFolder != jobTargetFolder {
                    removeDirectoryIfEmpty(at: pageFolder)
                }
                
                // Follow links if depth < maxDepth
                if depth < maxDepth {
                    var discoveredLinks = parseLinks(from: html, baseUrl: url)
                    
                    // Check sitemap.xml once per host at depth 0
                    if !isSearchMode && depth == 0, let host = url.host?.lowercased(), !checkedSitemapHosts.contains(host) {
                        checkedSitemapHosts.insert(host)
                        let sitemapLinks = await fetchSitemapLinks(for: url)
                        if !sitemapLinks.isEmpty {
                            log("Sitemap gefunden: \(sitemapLinks.count) zusätzliche Seiten-URLs ergänzt.", type: .info)
                            discoveredLinks.append(contentsOf: sitemapLinks)
                        }
                    }
                    
                    for link in discoveredLinks {
                        let isHttp = link.scheme == "http" || link.scheme == "https"
                        let isSameHost: Bool
                        if isSearchMode {
                            isSameHost = self.isSameHost(link.host, url.host)
                        } else {
                            if let startUrlObj = URL(string: startUrl) {
                                isSameHost = self.isSameHost(link.host, startUrlObj.host)
                            } else {
                                isSameHost = self.isSameHost(link.host, url.host)
                            }
                        }
                        
                        if isHttp && (followExternal || isSameHost) {
                            let linkStr = link.absoluteString
                            if !visitedUrls.contains(linkStr) && !queuedUrls.contains(linkStr) {
                                queuedUrls.insert(linkStr)
                                queue.append((link, depth + 1))
                            }
                        }
                    }
                }
                
            } catch {
                if !isVideoPlatform && !isAudioPlatform {
                    log("Fehler bei URL \(url.absoluteString): \(error.localizedDescription)", type: .error)
                    await tracker.recordError()
                }
            }
            
            self.stats = await tracker.getStats()
            self.triggerStatsUpdate()
        }
        
        self.stats = await tracker.getStats()
        self.triggerStatsUpdate()
        
        // Clean up empty directories across the entire crawl
        cleanEmptyDirectories(at: jobTargetFolder)
        if stats.imagesDownloaded == 0 && !FileManager.default.fileExists(atPath: jobTargetFolder.path) {
            log("Keine neuen Mediendateien heruntergeladen. Leerer Zielordner wurde entfernt.", type: .info)
        }
    }
    
    // --- HELPER NETWORKING & PARSING ---
    
    private func fetchHTML(from url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("de-DE,de;q=0.9,en-US;q=0.8,en;q=0.7", forHTTPHeaderField: "Accept-Language")
        
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NSError(domain: "Crawler", code: 1, userInfo: [NSLocalizedDescriptionKey: "Ungültige HTTP-Antwort"])
        }
        
        guard (200...299).contains(httpResponse.statusCode) else {
            throw NSError(domain: "Crawler", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP-Fehler \(httpResponse.statusCode)"])
        }
        
        if let html = String(data: data, encoding: .utf8) {
            return html
        } else if let html = String(data: data, encoding: .isoLatin1) {
            return html
        } else {
            throw NSError(domain: "Crawler", code: 2, userInfo: [NSLocalizedDescriptionKey: "Konnte HTML-Codierung nicht entschlüsseln"])
        }
    }
    
    private func fetchWixFeaturesMediaUrls(from html: String, baseUrl: URL) async -> (urls: [URL], names: [URL: String]) {
        guard html.contains("siteassets.parastorage.com/pages/pages/thunderbolt"),
              html.contains("thunderbolt-features") else {
            return ([], [:])
        }
        
        guard let linkRegex = try? NSRegularExpression(pattern: "<link\\b[^>]+>", options: [.caseInsensitive]) else {
            return ([], [:])
        }
        let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
        let linkTags = linkRegex.matches(in: html, options: [], range: nsRange).compactMap { match -> String? in
            guard let range = Range(match.range, in: html) else { return nil }
            return String(html[range])
        }
        
        var featureUrls: [URL] = []
        for tag in linkTags {
            guard tag.contains("thunderbolt-features"),
                  tag.contains("id=\"features_") || tag.contains("id='features_"),
                  !tag.contains("features_masterPage") else {
                continue
            }
            if let href = extractMatches(in: tag, regex: "href=[\"']([^\"']+)[\"']").first {
                let unescaped = href.replacingOccurrences(of: "&amp;", with: "&")
                if let url = URL(string: unescaped, relativeTo: baseUrl)?.absoluteURL {
                    featureUrls.append(url)
                }
            }
        }
        
        var extracted: [URL] = []
        var names: [URL: String] = [:]
        for featureUrl in featureUrls {
            if isCancelled { break }
            do {
                let jsonText = try await fetchHTML(from: featureUrl)
                let normalizedJson = jsonText.replacingOccurrences(of: "\\/", with: "/")
                let found = parseMediaUrls(from: normalizedJson, baseUrl: baseUrl)
                extracted.append(contentsOf: found)
                
                // Extract readable track names from Wix MusicPlayer playlists
                if let data = jsonText.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) {
                    Self.collectWixTrackNames(from: obj, baseUrl: baseUrl, into: &names)
                }
            } catch {
                // Ignore individual feature JSON fetch errors
            }
        }
        return (extracted, names)
    }
    
    private static func collectWixTrackNames(from value: Any, baseUrl: URL, into names: inout [URL: String]) {
        if let dict = value as? [String: Any] {
            if let urlStr = dict["url"] as? String,
               let url = URL(string: urlStr, relativeTo: baseUrl)?.absoluteURL,
               let trackName = dict["trackName"] as? String,
               !trackName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let cleanTrack = trackName.trimmingCharacters(in: .whitespacesAndNewlines)
                if let artist = dict["artistName"] as? String, !artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    names[url] = "\(artist.trimmingCharacters(in: .whitespacesAndNewlines)) - \(cleanTrack)"
                } else {
                    names[url] = cleanTrack
                }
            }
            for (_, nested) in dict {
                collectWixTrackNames(from: nested, baseUrl: baseUrl, into: &names)
            }
        } else if let array = value as? [Any] {
            for item in array {
                collectWixTrackNames(from: item, baseUrl: baseUrl, into: &names)
            }
        }
    }
    
    private func extractSuggestedFilenames(from html: String, baseUrl: URL) -> [URL: String] {
        var names: [URL: String] = [:]
        
        // 1. <a href="..." download="name.ext">
        let aTags = (try? NSRegularExpression(pattern: "<a\\b[^>]+>", options: [.caseInsensitive]))?
            .matches(in: html, options: [], range: NSRange(html.startIndex..<html.endIndex, in: html))
            .compactMap { Range($0.range, in: html).map { String(html[$0]) } } ?? []
        for tag in aTags {
            if let href = extractMatches(in: tag, regex: "\\bhref=[\"']([^\"']+)[\"']").first,
               let dlName = extractMatches(in: tag, regex: "\\bdownload=[\"']([^\"']+)[\"']").first,
               !dlName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let url = URL(string: href.replacingOccurrences(of: "&amp;", with: "&"), relativeTo: baseUrl)?.absoluteURL {
                names[url] = dlName.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        
        // 2. <audio src="..." title="...">
        let audioTags = (try? NSRegularExpression(pattern: "<audio\\b[^>]+>", options: [.caseInsensitive]))?
            .matches(in: html, options: [], range: NSRange(html.startIndex..<html.endIndex, in: html))
            .compactMap { Range($0.range, in: html).map { String(html[$0]) } } ?? []
        for tag in audioTags {
            if let src = extractMatches(in: tag, regex: "\\b(?:src|data-src)=[\"']([^\"']+)[\"']").first,
               let title = extractMatches(in: tag, regex: "\\btitle=[\"']([^\"']+)[\"']").first,
               !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let url = URL(string: src.replacingOccurrences(of: "&amp;", with: "&"), relativeTo: baseUrl)?.absoluteURL {
                names[url] = title.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        
        // 3. JSON-LD contentUrl paired with name / headline
        let ldBlocks = extractMatches(in: html, regex: "<script[^>]+type=[\"']application/ld\\+json[\"'][^>]*>([\\s\\S]*?)</script>")
        func collectLdNames(_ value: Any) {
            if let dict = value as? [String: Any] {
                if let contentUrl = dict["contentUrl"] as? String,
                   let url = URL(string: contentUrl, relativeTo: baseUrl)?.absoluteURL,
                   let title = (dict["name"] as? String) ?? (dict["headline"] as? String),
                   !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    names[url] = title.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                for (_, nested) in dict {
                    collectLdNames(nested)
                }
            } else if let array = value as? [Any] {
                for item in array {
                    collectLdNames(item)
                }
            }
        }
        for block in ldBlocks {
            if let data = block.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) {
                collectLdNames(json)
            }
        }
        
        return names
    }
    
    private func extractRssFeedUrls(from html: String, baseUrl: URL) -> [URL] {
        guard let linkRegex = try? NSRegularExpression(pattern: "<link\\b[^>]+>", options: [.caseInsensitive]) else {
            return []
        }
        let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
        var feeds: [URL] = []
        for match in linkRegex.matches(in: html, options: [], range: nsRange) {
            guard let range = Range(match.range, in: html) else { continue }
            let tag = String(html[range]).lowercased()
            guard tag.contains("application/rss+xml") || tag.contains("application/atom+xml") else { continue }
            if let href = extractMatches(in: String(html[range]), regex: "\\bhref=[\"']([^\"']+)[\"']").first {
                let unescaped = href.replacingOccurrences(of: "&amp;", with: "&")
                if let url = URL(string: unescaped, relativeTo: baseUrl)?.absoluteURL {
                    feeds.append(url)
                }
            }
        }
        return feeds
    }
    
    private func fetchRssFeedItems(from feedUrl: URL, baseUrl: URL) async -> (mediaUrls: [URL], names: [URL: String]) {
        guard let xml = try? await fetchHTML(from: feedUrl) else { return ([], [:]) }
        var mediaUrls: [URL] = []
        var names: [URL: String] = [:]
        
        let itemRegex = try? NSRegularExpression(pattern: "<item\\b[^>]*>([\\s\\S]*?)</item>", options: [.caseInsensitive])
        let nsRange = NSRange(xml.startIndex..<xml.endIndex, in: xml)
        let items = itemRegex?.matches(in: xml, options: [], range: nsRange).compactMap {
            Range($0.range(at: 1), in: xml).map { String(xml[$0]) }
        } ?? []
        
        for item in items {
            let rawTitle = extractMatches(in: item, regex: "<title>(?:<!\\[CDATA\\[)?([\\s\\S]*?)(?:\\]\\]>)?</title>").first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let enclosures = extractMatches(in: item, regex: "<enclosure[^>]+\\burl=[\"']([^\"']+)[\"']")
            for enc in enclosures {
                let unescaped = enc.replacingOccurrences(of: "&amp;", with: "&")
                if let u = URL(string: unescaped, relativeTo: baseUrl)?.absoluteURL {
                    let isAud = downloadAudios && hasAudioExtension(url: u)
                    let isVid = downloadVideos && hasVideoExtension(url: u)
                    if isAud || isVid {
                        mediaUrls.append(u)
                        if let title = rawTitle, !title.isEmpty {
                            names[u] = title
                        }
                    }
                }
            }
        }
        return (mediaUrls, names)
    }
    
    private func fetchSitemapLinks(for pageUrl: URL, limit: Int = 500) async -> [URL] {
        guard var components = URLComponents(url: pageUrl, resolvingAgainstBaseURL: false) else { return [] }
        components.path = "/sitemap.xml"
        components.query = nil
        components.fragment = nil
        guard let sitemapUrl = components.url else { return [] }
        
        guard let xml = try? await fetchHTML(from: sitemapUrl),
              xml.lowercased().contains("<loc>") else {
            return []
        }
        
        let locs = extractMatches(in: xml, regex: "<loc>\\s*([^<]+?)\\s*</loc>")
        var result: [URL] = []
        for raw in locs {
            let clean = raw.replacingOccurrences(of: "&amp;", with: "&").trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.lowercased().hasSuffix(".xml") { continue }
            guard let u = URL(string: clean) else { continue }
            if !hasImageExtension(url: u) && !hasAudioExtension(url: u) && !hasVideoExtension(url: u) && !hasDocumentExtension(url: u) {
                result.append(u)
                if result.count >= limit { break }
            }
        }
        return result
    }
    
    private func extractMatches(in html: String, regex: String) -> [String] {
        guard let r = try? NSRegularExpression(pattern: regex, options: [.caseInsensitive]) else { return [] }
        let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
        let matches = r.matches(in: html, options: [], range: nsRange)
        return matches.compactMap { match -> String? in
            guard match.numberOfRanges > 1 else { return nil }
            let r = match.range(at: 1)
            guard let range = Range(r, in: html) else { return nil }
            return String(html[range])
        }
    }
    
    private func extractSrcsetUrls(from html: String, attribute: String) -> [String] {
        var results: [String] = []
        let matches = extractMatches(in: html, regex: "\\b\(attribute)=[\"']([^\"']+)[\"']")
        for srcset in matches {
            let parts = srcset.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            for part in parts {
                if let first = part.components(separatedBy: " ").first, !first.isEmpty {
                    results.append(first)
                }
            }
        }
        return results
    }
    
    private func extractMetaContent(in html: String, properties: [String]) -> [String] {
        let lowerProps = Set(properties.map { $0.lowercased() })
        guard let metaRegex = try? NSRegularExpression(pattern: "<meta\\b[^>]+>", options: [.caseInsensitive]) else { return [] }
        let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
        var results: [String] = []
        for match in metaRegex.matches(in: html, options: [], range: nsRange) {
            guard let range = Range(match.range, in: html) else { continue }
            let tag = String(html[range])
            let key = extractMatches(in: tag, regex: "\\b(?:property|name)=[\"']([^\"']+)[\"']").first?.lowercased()
            if let key, lowerProps.contains(key),
               let content = extractMatches(in: tag, regex: "\\bcontent=[\"']([^\"']+)[\"']").first,
               !content.isEmpty {
                results.append(content)
            }
        }
        return results
    }
    
    private func extractJsonLdMediaUrls(in html: String) -> [String] {
        let blocks = extractMatches(in: html, regex: "<script[^>]+type=[\"']application/ld\\+json[\"'][^>]*>([\\s\\S]*?)</script>")
        var results: [String] = []
        
        func collect(from value: Any) {
            if let dict = value as? [String: Any] {
                let rawTypes: [String]
                if let t = dict["@type"] as? String {
                    rawTypes = [t.lowercased()]
                } else if let ts = dict["@type"] as? [String] {
                    rawTypes = ts.map { $0.lowercased() }
                } else {
                    rawTypes = []
                }
                
                let isAudioObj = rawTypes.contains { ["audioobject", "musicrecording", "podcastepisode", "radioepisode"].contains($0) }
                let isVideoObj = rawTypes.contains { ["videoobject", "movie", "tvepisode", "clip"].contains($0) }
                let isImageObj = rawTypes.contains { ["imageobject", "photograph"].contains($0) }
                
                let includeAudio = downloadAudios && (isAudioObj || rawTypes.isEmpty)
                let includeVideo = downloadVideos && (isVideoObj || rawTypes.isEmpty)
                let includeImage = downloadImages && isImageObj
                
                if includeAudio || includeVideo || includeImage {
                    for key in ["contentUrl", "embedUrl"] {
                        if let s = dict[key] as? String, !s.isEmpty {
                            results.append(s)
                        }
                    }
                    if isImageObj && downloadImages, let u = dict["url"] as? String, !u.isEmpty {
                        results.append(u)
                    }
                    if isAudioObj && downloadAudios, let u = dict["url"] as? String, !u.isEmpty {
                        results.append(u)
                    }
                }
                
                // Thumbnail / image fields on any object when downloading images
                if downloadImages, let img = dict["image"] {
                    if let s = img as? String, !s.isEmpty {
                        results.append(s)
                    } else if let arr = img as? [String] {
                        results.append(contentsOf: arr.filter { !$0.isEmpty })
                    } else if let imgDict = img as? [String: Any], let u = imgDict["url"] as? String, !u.isEmpty {
                        results.append(u)
                    }
                }
                
                for (_, nested) in dict {
                    collect(from: nested)
                }
            } else if let array = value as? [Any] {
                for item in array {
                    collect(from: item)
                }
            }
        }
        
        for rawBlock in blocks {
            let trimmed = rawBlock.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = trimmed.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) else { continue }
            collect(from: json)
        }
        return results
    }
    
    private func extractAbsoluteAndRelativeMediaUrls(in text: String, extensionsPattern: String) -> [String] {
        var results: [String] = []
        let absPattern = "(https?://[^\"'\\s<>{}$]+?\\.(?:\(extensionsPattern))(?:/[^\"'\\s<>{}$]*)?(?:\\?[^\"'\\s<>{}$]*)?)"
        if let r = try? NSRegularExpression(pattern: absPattern, options: [.caseInsensitive]) {
            let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
            for match in r.matches(in: text, options: [], range: nsRange) {
                if let range = Range(match.range(at: 1), in: text) {
                    results.append(String(text[range]))
                }
            }
        }
        
        // Quoted relative paths like "/media/folge1.mp3" or "audio/track.mp3?v=2"
        let relPattern = "[\"']((?:/|\\.\\./|\\./)?[a-zA-Z0-9_\\-./%]+\\.(?:\(extensionsPattern))(?:\\?[^\"'\\s<>{}$]*)?)[\"']"
        if let r = try? NSRegularExpression(pattern: relPattern, options: [.caseInsensitive]) {
            let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
            for match in r.matches(in: text, options: [], range: nsRange) {
                if let range = Range(match.range(at: 1), in: text) {
                    let candidate = String(text[range])
                    if !candidate.lowercased().hasPrefix("http") && !candidate.hasPrefix("//") {
                        results.append(candidate)
                    }
                }
            }
        }
        return results
    }
    
    private func parseMediaUrls(from html: String, baseUrl: URL) -> [URL] {
        var urls = Set<String>()
        let normalizedText = html.replacingOccurrences(of: "\\/", with: "/")
        
        // 1. Images: <img>, lazy-loading attributes, srcset/data-srcset, <video poster>, CSS url(...)
        if downloadImages {
            urls.formUnion(extractMatches(in: html, regex: "<img[^>]+\\bsrc=[\"']([^\"']+)[\"']"))
            urls.formUnion(extractMatches(in: html, regex: "<img[^>]+\\b(?:data-src|data-lazy-src|data-original|data-hi-res-src)=[\"']([^\"']+)[\"']"))
            urls.formUnion(extractMatches(in: html, regex: "<video[^>]+\\bposter=[\"']([^\"']+)[\"']"))
            urls.formUnion(extractMatches(in: html, regex: "\\b(?:data-bg|data-background|data-background-image)=[\"']([^\"']+)[\"']"))
            
            // srcset and data-srcset inside <img> or <source>
            urls.formUnion(extractSrcsetUrls(from: html, attribute: "srcset"))
            urls.formUnion(extractSrcsetUrls(from: html, attribute: "data-srcset"))
            
            // CSS inline style background-image
            let bgMatches = extractMatches(in: html, regex: "url\\(['\"]?([^'\")\\s]+)['\"]?\\)")
            urls.formUnion(bgMatches)
            
            // Open Graph / Twitter image meta tags
            urls.formUnion(extractMetaContent(in: html, properties: ["og:image", "og:image:url", "og:image:secure_url", "twitter:image"]))
        }
        
        // 2. <source> tags (used by <video>, <audio>, and <picture>)
        if downloadVideos || downloadAudios || downloadImages {
            let sourceTags = (try? NSRegularExpression(pattern: "<source\\b[^>]+>", options: [.caseInsensitive]))?
                .matches(in: html, options: [], range: NSRange(html.startIndex..<html.endIndex, in: html))
                .compactMap { Range($0.range, in: html).map { String(html[$0]) } } ?? []
            
            for tag in sourceTags {
                let typeAttr = extractMatches(in: tag, regex: "\\btype=[\"']([^\"']+)[\"']").first?.lowercased() ?? ""
                let candidates = extractMatches(in: tag, regex: "\\b(?:src|data-src)=[\"']([^\"']+)[\"']")
                for candidate in candidates {
                    let isAudExt = candidate.range(of: "\\.(mp3|m4a|aac|wav|flac|ogg|oga|opus|wma|aiff|alac|weba)(\\?|$)", options: [.regularExpression, .caseInsensitive]) != nil
                    let isVidExt = candidate.range(of: "\\.(mp4|webm|ogg|ogv|mov|avi|mkv|flv|wmv|m4v|3gp|m3u8|mpd)(\\?|$)", options: [.regularExpression, .caseInsensitive]) != nil
                    let isImgExt = candidate.range(of: "\\.(jpg|jpeg|png|gif|webp|avif|svg)(\\?|$)", options: [.regularExpression, .caseInsensitive]) != nil
                    
                    if downloadAudios && (typeAttr.hasPrefix("audio/") || isAudExt) {
                        urls.insert(candidate)
                    } else if downloadVideos && (typeAttr.hasPrefix("video/") || typeAttr.contains("mpegurl") || typeAttr.contains("dash+xml") || isVidExt) {
                        urls.insert(candidate)
                    } else if downloadImages && (typeAttr.hasPrefix("image/") || isImgExt) {
                        urls.insert(candidate)
                    } else if (downloadVideos && !typeAttr.hasPrefix("audio/") && !typeAttr.hasPrefix("image/")) {
                        urls.insert(candidate)
                    }
                }
            }
        }
        
        // 3. Videos: <video>, lazy data-attributes, <iframe> embeds, meta tags, absolute & relative script/JSON URLs
        if downloadVideos {
            urls.formUnion(extractMatches(in: html, regex: "<video[^>]+\\b(?:src|data-src)=[\"']([^\"']+)[\"']"))
            urls.formUnion(extractMatches(in: html, regex: "\\b(?:data-video|data-video-url)=[\"']([^\"']+)[\"']"))
            
            // <iframe> tags for embedded video platforms
            let videoIframeHosts = [
                "youtube.com", "youtu.be", "youtube-nocookie.com", "vimeo.com", "dailymotion.com",
                "twitch.tv", "rumble.com", "odysee.com", "bitchute.com", "streamable.com",
                "wistia.com", "arte.tv", "ardmediathek.de", "zdf.de", "eporner.com"
            ]
            let iframeSrc = extractMatches(in: html, regex: "<iframe[^>]+\\b(?:src|data-src)=[\"']([^\"']+)[\"']")
            for src in iframeSrc {
                let lower = src.lowercased()
                if videoIframeHosts.contains(where: { lower.contains($0) }) {
                    urls.insert(src)
                }
            }
            
            // Open Graph video meta tags
            urls.formUnion(extractMetaContent(in: html, properties: ["og:video", "og:video:url", "og:video:secure_url"]))
            
            // Extract hidden streaming manifests (.m3u8, .mpd) or direct video files from JS/raw text (absolute & relative)
            urls.formUnion(extractAbsoluteAndRelativeMediaUrls(in: normalizedText, extensionsPattern: "m3u8|mpd|mp4|webm|mov|avi|mkv|flv|wmv|m4v|3gp"))
        }
        
        // 4. Audios: <audio>, lazy data-attributes, <enclosure>, <iframe> embeds, meta tags, absolute & relative script/JSON URLs
        if downloadAudios {
            urls.formUnion(extractMatches(in: html, regex: "<audio[^>]+\\b(?:src|data-src)=[\"']([^\"']+)[\"']"))
            urls.formUnion(extractMatches(in: html, regex: "\\b(?:data-audio|data-audio-url|data-mp3)=[\"']([^\"']+)[\"']"))
            
            // Podcast and RSS enclosures: <enclosure url="..." type="audio/..." />
            let enclosureSrc = extractMatches(in: html, regex: "<enclosure[^>]+\\burl=[\"']([^\"']+)[\"']")
            urls.formUnion(enclosureSrc)
            
            // <iframe> tags for embedded audio/podcast players
            let audioIframeHosts = [
                "soundcloud.com", "bandcamp.com", "podigee.io", "buzzsprout.com",
                "anchor.fm", "podbean.com", "spreaker.com", "mixcloud.com",
                "audiomack.com", "transistor.fm", "captivate.fm", "libsyn.com",
                "simplecast.com", "megaphone.fm", "ardaudiothek.de", "ardsounds.de"
            ]
            let iframeSrc = extractMatches(in: html, regex: "<iframe[^>]+\\b(?:src|data-src)=[\"']([^\"']+)[\"']")
            for src in iframeSrc {
                let lower = src.lowercased()
                if audioIframeHosts.contains(where: { lower.contains($0) }) {
                    urls.insert(src)
                }
            }
            
            // Open Graph audio meta tags
            urls.formUnion(extractMetaContent(in: html, properties: ["og:audio", "og:audio:url", "og:audio:secure_url"]))
            
            // Direct audio regex scanning (absolute & relative, incl. .weba)
            urls.formUnion(extractAbsoluteAndRelativeMediaUrls(in: normalizedText, extensionsPattern: "mp3|m4a|aac|wav|flac|ogg|oga|opus|wma|aiff|alac|weba"))
        }
        
        // 4a. Structured data (JSON-LD) for AudioObject / VideoObject / ImageObject
        if downloadAudios || downloadVideos || downloadImages {
            urls.formUnion(extractJsonLdMediaUrls(in: html))
        }
        
        // 4b. <embed> and <object> tags for documents (e.g. PDFs)
        if downloadDocuments {
            let embedSrc = extractMatches(in: html, regex: "<embed[^>]+src=[\"']([^\"']+)[\"']")
            for src in embedSrc {
                if let u = URL(string: src, relativeTo: baseUrl), self.hasDocumentExtension(url: u) {
                    urls.insert(src)
                }
            }
            let objectData = extractMatches(in: html, regex: "<object[^>]+data=[\"']([^\"']+)[\"']")
            for data in objectData {
                if let u = URL(string: data, relativeTo: baseUrl), self.hasDocumentExtension(url: u) {
                    urls.insert(data)
                }
            }
        }
        
        // 5. <a> tags with media, audio & document extensions
        let aHrefs = extractMatches(in: html, regex: "<a[^>]+href=[\"']([^\"']+)[\"']")
        for href in aHrefs {
            let isImg = downloadImages && href.range(of: "\\.(jpg|jpeg|png|gif|webp|avif|svg)(\\?|$)", options: [.regularExpression, .caseInsensitive]) != nil
            let isVid = downloadVideos && href.range(of: "\\.(mp4|webm|ogg|ogv|mov|avi|mkv|flv|wmv|m4v|3gp)(\\?|$)", options: [.regularExpression, .caseInsensitive]) != nil
            let isDoc = downloadDocuments && href.range(of: "\\.(pdf|docx?|docm?|dotx?|xlsx?|xlsm?|xltx?|xlsb|pptx?|pptm?|ppsx?|potx?|odt|ods|odp|odg|rtf|txt|csv|epub|mobi)(\\?|$)", options: [.regularExpression, .caseInsensitive]) != nil
            let isAud = downloadAudios && href.range(of: "\\.(mp3|m4a|aac|wav|flac|ogg|oga|opus|wma|aiff|alac|weba)(\\?|$)", options: [.regularExpression, .caseInsensitive]) != nil
            if isImg || isVid || isDoc || isAud {
                urls.insert(href)
            }
        }
        
        // Resolve relative URLs
        var resolvedUrls = [URL]()
        for rawUrlStr in urls {
            let urlStr = rawUrlStr.replacingOccurrences(of: "&amp;", with: "&")
            let lower = urlStr.lowercased()
            if urlStr.isEmpty || lower.hasPrefix("data:") || lower.hasPrefix("blob:") || lower.hasPrefix("javascript:") { continue }
            if let resolved = URL(string: urlStr, relativeTo: baseUrl) {
                resolvedUrls.append(resolved.absoluteURL)
            }
        }
        
        return resolvedUrls
    }
    
    private func parseLinks(from html: String, baseUrl: URL) -> [URL] {
        let hrefs = extractMatches(in: html, regex: "<a[^>]+href=[\"']([^\"']+)[\"']")
        var urls = Set<URL>()
        for rawHref in hrefs {
            let href = rawHref.replacingOccurrences(of: "&amp;", with: "&")
            if href.hasPrefix("#") || href.hasPrefix("javascript:") || href.hasPrefix("mailto:") || href.hasPrefix("tel:") { continue }
            if let resolved = URL(string: href, relativeTo: baseUrl) {
                var components = URLComponents(url: resolved.absoluteURL, resolvingAgainstBaseURL: false)
                components?.fragment = nil
                if let cleanUrl = components?.url {
                    // Do not follow links that are direct media or document downloads
                    if self.hasImageExtension(url: cleanUrl) || self.hasDocumentExtension(url: cleanUrl) || self.hasAudioExtension(url: cleanUrl) || self.hasVideoExtension(url: cleanUrl) {
                        continue
                    }
                    urls.insert(cleanUrl)
                }
            }
        }
        return Array(urls)
    }
    
    private func getSubpageFolderName(pageUrl: URL, startUrl: String, html: String, isSearchMode: Bool) -> String {
        let isHome: Bool
        if isSearchMode {
            isHome = false
        } else {
            if let startUrlObj = URL(string: startUrl) {
                isHome = pageUrl.absoluteString == startUrlObj.absoluteString || pageUrl.path == "/" || pageUrl.path.isEmpty
            } else {
                isHome = pageUrl.path == "/" || pageUrl.path.isEmpty
            }
        }
        
        if isHome {
            if let titleMatch = extractMatches(in: html, regex: "<title>([^<]+)</title>").first {
                let clean = titleMatch.replacingOccurrences(of: "[^a-zA-Z0-9_\\- ]", with: "_", options: .regularExpression)
                    .replacingOccurrences(of: "\\s+", with: "_", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
                return clean.isEmpty ? "home" : String(clean.prefix(50))
            }
            return "home"
        }
        
        var relativePath = pageUrl.path
        if !isSearchMode, let startUrlObj = URL(string: startUrl), !self.isSameHost(pageUrl.host, startUrlObj.host) {
            relativePath = (pageUrl.host ?? "external") + relativePath
        } else if isSearchMode {
            relativePath = (pageUrl.host ?? "external") + relativePath
        }
        
        let clean = relativePath
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .replacingOccurrences(of: "[^a-zA-Z0-9_\\-/]", with: "_", options: .regularExpression)
            .replacingOccurrences(of: "/", with: "_")
        
        return clean.isEmpty ? "subpage" : String(clean.prefix(50))
    }
    
    private func parseDuckDuckGoResults(html: String) -> [URL] {
        var foundUrls = [URL]()
        let hrefs = extractMatches(in: html, regex: "<a[^>]+href=[\"']([^\"']+)[\"']")
        
        for href in hrefs {
            let cleanHref = href.replacingOccurrences(of: "&amp;", with: "&")
            if cleanHref.contains("uddg=") {
                if let components = URLComponents(string: cleanHref),
                   let uddgItem = components.queryItems?.first(where: { $0.name == "uddg" }),
                   let decodedVal = uddgItem.value,
                   let targetUrl = URL(string: decodedVal) {
                    foundUrls.append(targetUrl)
                }
            } else if !cleanHref.contains("duckduckgo.com") && (cleanHref.hasPrefix("http://") || cleanHref.hasPrefix("https://")) {
                if let targetUrl = URL(string: cleanHref) {
                    foundUrls.append(targetUrl)
                }
            }
        }
        return foundUrls
    }
    
    private func parseYahooResults(html: String) -> [URL] {
        var foundUrls = [URL]()
        let hrefs = extractMatches(in: html, regex: "<a[^>]+href=[\"']([^\"']+)[\"']")
        
        for href in hrefs {
            let cleanHref = href.replacingOccurrences(of: "&amp;", with: "&")
            if cleanHref.contains("/RU=") {
                if let ruRange = cleanHref.range(of: "/RU="), let rkRange = cleanHref.range(of: "/RK=") {
                    let startIdx = ruRange.upperBound
                    let endIdx = rkRange.lowerBound
                    let encodedUrl = String(cleanHref[startIdx..<endIdx])
                    if let decodedVal = encodedUrl.removingPercentEncoding,
                       let targetUrl = URL(string: decodedVal) {
                        foundUrls.append(targetUrl)
                    }
                } else if let ruRange = cleanHref.range(of: "/RU=") {
                    let startIdx = ruRange.upperBound
                    let encodedUrl = String(cleanHref[startIdx...])
                    let cleanEncoded = encodedUrl.components(separatedBy: "/").first ?? encodedUrl
                    if let decodedVal = cleanEncoded.removingPercentEncoding,
                       let targetUrl = URL(string: decodedVal) {
                        foundUrls.append(targetUrl)
                    }
                }
            } else if !cleanHref.contains("yahoo.com") && !cleanHref.contains("yimg.com") && (cleanHref.hasPrefix("http://") || cleanHref.hasPrefix("https://")) {
                if let targetUrl = URL(string: cleanHref) {
                    foundUrls.append(targetUrl)
                }
            }
        }
        return foundUrls
    }
    
    private func processMediaPlatformItem(url: URL, jobTargetFolder: URL, tracker: DownloadTracker, isAudioOnly: Bool = false) async {
        let urlStr = url.absoluteString
        let itemLabel = isAudioOnly ? "Audio" : "Video"
        if await tracker.isUrlDownloaded(urlStr) {
            log("Übersprungen: \(itemLabel) bereits im Verlauf - URL: \(urlStr)", type: .info)
            await tracker.recordSkipped()
            return
        }
        
        log("Übergebe an yt-dlp (\(itemLabel)): \(urlStr)", type: .info)
        
        var pageFolder = jobTargetFolder
        if structureByPage {
            let subpageName = getSubpageFolderName(pageUrl: url, startUrl: startUrl, html: "", isSearchMode: isSearchMode)
            pageFolder = jobTargetFolder.appendingPathComponent(subpageName)
        }
        
        let result = await downloadWithYtdlp(url: url, targetFolder: pageFolder, isAudioOnly: isAudioOnly)
        switch result {
        case .success:
            log("\(itemLabel) erfolgreich verarbeitet: \(url.lastPathComponent)", type: .success)
            await tracker.recordVideoSuccess(url: urlStr)
        case .skippedMinSize:
            log("Übersprungen: \(itemLabel) erreicht nicht die Mindestgröße - URL: \(urlStr)", type: .info)
            await tracker.recordSkipped()
        case .failed:
            log("yt-dlp Download fehlgeschlagen oder abgebrochen: \(url.lastPathComponent)", type: .warning)
            await tracker.recordError()
        }
        
        // Clean up pageFolder if it ended up empty
        if structureByPage && pageFolder != jobTargetFolder {
            removeDirectoryIfEmpty(at: pageFolder)
        }
    }
    
    private func processVideoItem(url: URL, jobTargetFolder: URL, tracker: DownloadTracker) async {
        await processMediaPlatformItem(url: url, jobTargetFolder: jobTargetFolder, tracker: tracker, isAudioOnly: false)
    }
    
    private func downloadFile(url: URL, targetFolder: URL, refererUrl: String?, suggestedName: String? = nil, tracker: DownloadTracker) async {
        let urlStr = url.absoluteString
        if await tracker.isUrlDownloaded(urlStr) {
            log("Übersprungen: Bereits heruntergeladen (Verlauf) - URL: \(urlStr)", type: .info)
            await tracker.recordSkipped()
            return
        }
        
        let isVideoPlatform = downloadVideos && (self.isVideoPlatform(url: url) || self.hasVideoExtension(url: url))
        if isVideoPlatform {
            let res = await downloadWithYtdlp(url: url, targetFolder: targetFolder, refererUrl: refererUrl)
            switch res {
            case .success:
                await tracker.recordVideoSuccess(url: urlStr)
                return
            case .skippedMinSize:
                await tracker.recordSkipped()
                if structureByPage {
                    removeDirectoryIfEmpty(at: targetFolder)
                }
                return
            case .failed:
                break
            }
        }
        
        let isAudioPlatform = downloadAudios && self.isAudioPlatformItem(url: url)
        if isAudioPlatform {
            let res = await downloadWithYtdlp(url: url, targetFolder: targetFolder, refererUrl: refererUrl, isAudioOnly: true)
            switch res {
            case .success:
                await tracker.recordVideoSuccess(url: urlStr)
                return
            case .skippedMinSize:
                await tracker.recordSkipped()
                if structureByPage {
                    removeDirectoryIfEmpty(at: targetFolder)
                }
                return
            case .failed:
                break
            }
        }
        
        do {
            // Try HEAD request first for headers
            var headRequest = URLRequest(url: url)
            headRequest.httpMethod = "HEAD"
            headRequest.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
            if let ref = refererUrl {
                headRequest.setValue(ref, forHTTPHeaderField: "Referer")
            }
            
            var contentLength: Int64? = nil
            var mimeType: String? = nil
            
            if let (_, response) = try? await URLSession.shared.data(for: headRequest),
               let httpResponse = response as? HTTPURLResponse {
                if let lenHeader = httpResponse.value(forHTTPHeaderField: "Content-Length"), let len = Int64(lenHeader) {
                    contentLength = len
                }
                mimeType = httpResponse.mimeType
            }
            
            let minSizeBytes = Int64(minSizeKB * 1024)
            let isPotentiallyVid = downloadVideos && self.hasVideoExtension(url: url)
            let effectiveMinSizeBytes: Int64
            if isPotentiallyVid && minVideoSizeMB > 0 {
                effectiveMinSizeBytes = max(minSizeBytes, Int64(minVideoSizeMB * 1024 * 1024))
            } else {
                effectiveMinSizeBytes = minSizeBytes
            }
            
            // Size filter check
            if let len = contentLength, len < effectiveMinSizeBytes {
                let sizeDisplay = effectiveMinSizeBytes >= 1024 * 1024 ? "\(len / (1024 * 1024)) MB" : "\(len / 1024) KB"
                log("Übersprungen: Datei ist zu klein (\(sizeDisplay)) - URL: \(urlStr)", type: .info)
                await tracker.recordSkipped()
                return
            }
            
            // MIME check
            if let mime = mimeType {
                let isImg = downloadImages && (mime.hasPrefix("image/") || (mime.contains("octet-stream") && self.hasImageExtension(url: url)))
                let isVid = downloadVideos && (mime.hasPrefix("video/") || (mime.contains("octet-stream") && self.hasVideoExtension(url: url)))
                let isDoc = downloadDocuments && self.isDocumentMime(mime, url: url)
                let isAud = downloadAudios && self.isAudioMime(mime, url: url)
                if !isImg && !isVid && !isDoc && !isAud {
                    log("Übersprungen: Ungültiger MIME-Typ (\(mime)) - URL: \(urlStr)", type: .info)
                    return
                }
            }
            
            // GET request streamed directly to disk
            var getRequest = URLRequest(url: url)
            getRequest.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
            if let ref = refererUrl {
                getRequest.setValue(ref, forHTTPHeaderField: "Referer")
            }
            
            let (tempUrl, response) = try await URLSession.shared.download(for: getRequest)
            defer {
                try? FileManager.default.removeItem(at: tempUrl)
            }
            guard let httpResponse = response as? HTTPURLResponse else { return }
            
            guard httpResponse.statusCode == 200 else {
                log("Fehler beim Laden von \(urlStr): HTTP \(httpResponse.statusCode)", type: .error)
                await tracker.recordError()
                return
            }
            
            let fileAttrs = try? FileManager.default.attributesOfItem(atPath: tempUrl.path)
            let actualSize = (fileAttrs?[.size] as? Int64) ?? 0
            let isActualVid = downloadVideos && ((httpResponse.mimeType?.hasPrefix("video/") ?? false) || self.hasVideoExtension(url: url))
            let finalMinSizeBytes: Int64
            if isActualVid && minVideoSizeMB > 0 {
                finalMinSizeBytes = max(minSizeBytes, Int64(minVideoSizeMB * 1024 * 1024))
            } else {
                finalMinSizeBytes = minSizeBytes
            }
            if actualSize < finalMinSizeBytes {
                let sizeDisplay = finalMinSizeBytes >= 1024 * 1024 ? "\(actualSize / (1024 * 1024)) MB" : "\(actualSize / 1024) KB"
                log("Übersprungen: Datei ist zu klein (\(sizeDisplay)) - URL: \(urlStr)", type: .info)
                await tracker.recordSkipped()
                return
            }
            
            let finalMime = httpResponse.mimeType ?? ""
            let isImg = downloadImages && (finalMime.hasPrefix("image/") || (finalMime.contains("octet-stream") && self.hasImageExtension(url: url)))
            let isVid = downloadVideos && (finalMime.hasPrefix("video/") || (finalMime.contains("octet-stream") && self.hasVideoExtension(url: url)))
            let isDoc = downloadDocuments && self.isDocumentMime(finalMime, url: url)
            let isAud = downloadAudios && self.isAudioMime(finalMime, url: url)
            if !finalMime.isEmpty && !isImg && !isVid && !isDoc && !isAud {
                log("Übersprungen: Ungültiger MIME-Typ (\(finalMime)) - URL: \(urlStr)", type: .info)
                return
            }
            
            // Duplicate content checking (streaming chunked MD5)
            var hashString: String? = nil
            if preventDuplicates {
                let computedHash = try await Self.computeMD5(of: tempUrl)
                
                if await tracker.isHashDownloaded(computedHash) {
                    log("Übersprungen: Dateiinhalt ist ein Duplikat (MD5: \(computedHash)) - URL: \(urlStr)", type: .info)
                    await tracker.recordSkipped()
                    return
                }
                hashString = computedHash
            }
            
            let label = isVid ? "Video" : (isAud ? "Audio" : (isDoc ? "Dokument" : "Bild"))
            let ext = getExtension(fromMime: finalMime, url: url, isVideo: isVid, isDocument: isDoc, isAudio: isAud)
            let headerFilename = Self.extractContentDispositionFilename(from: httpResponse.value(forHTTPHeaderField: "Content-Disposition"))
            var baseName: String
            if let suggested = suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines), !suggested.isEmpty {
                baseName = suggested
            } else if let headerName = headerFilename, !headerName.isEmpty {
                baseName = headerName
            } else {
                baseName = getFilename(from: url)
            }
            if !baseName.lowercased().hasSuffix(ext.lowercased()) {
                baseName += ext
            }
            baseName = sanitizeFilename(baseName)
            if baseName.count > 180 {
                let truncated = String(baseName.prefix(180 - ext.count))
                baseName = truncated + ext
            }
            
            // Lazy directory creation
            try FileManager.default.createDirectory(at: targetFolder, withIntermediateDirectories: true, attributes: nil)
            
            var fileUrl = targetFolder.appendingPathComponent(baseName)
            let nameOnly = (baseName as NSString).deletingPathExtension
            var counter = 1
            
            while FileManager.default.fileExists(atPath: fileUrl.path) {
                fileUrl = targetFolder.appendingPathComponent("\(nameOnly)_\(counter)\(ext)")
                counter += 1
            }
            
            do {
                try FileManager.default.moveItem(at: tempUrl, to: fileUrl)
            } catch {
                try FileManager.default.copyItem(at: tempUrl, to: fileUrl)
            }
            
            log("Gespeichert: \(label) - \(fileUrl.lastPathComponent) (\(actualSize / 1024) KB)", type: .success)
            await tracker.recordSuccess(url: urlStr, hash: hashString, bytes: actualSize)
            
        } catch {
            log("Fehler beim Herunterladen von \(urlStr): \(error.localizedDescription)", type: .error)
            await tracker.recordError()
            if structureByPage {
                removeDirectoryIfEmpty(at: targetFolder)
            }
        }
    }
    
    private static func computeMD5(of fileUrl: URL) async throws -> String {
        try await Task.detached(priority: .utility) {
            let handle = try FileHandle(forReadingFrom: fileUrl)
            defer { try? handle.close() }
            var hasher = Insecure.MD5()
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
            return hasher.finalize().map { String(format: "%02hhx", $0) }.joined()
        }.value
    }
    
    private static func extractContentDispositionFilename(from header: String?) -> String? {
        guard let header, !header.isEmpty else { return nil }
        // RFC 5987: filename*=UTF-8''encoded%20name.mp3
        if let starRange = header.range(of: "filename*=", options: .caseInsensitive) {
            var value = String(header[starRange.upperBound...])
            if let semi = value.firstIndex(of: ";") { value = String(value[..<semi]) }
            value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if let tick = value.range(of: "''") {
                let encoded = String(value[tick.upperBound...])
                if let decoded = encoded.removingPercentEncoding, !decoded.isEmpty {
                    return decoded
                }
            }
        }
        // Standard: filename="name.mp3" or filename=name.mp3
        if let range = header.range(of: "filename=", options: .caseInsensitive) {
            var value = String(header[range.upperBound...])
            if let semi = value.firstIndex(of: ";") { value = String(value[..<semi]) }
            value = value.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
            if !value.isEmpty { return value }
        }
        return nil
    }
    
    private func getExtension(fromMime mime: String, url: URL, isVideo: Bool, isDocument: Bool, isAudio: Bool = false) -> String {
        let cleanMime = mime.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let map: [String: String] = [
            "image/jpeg": ".jpg",
            "image/jpg": ".jpg",
            "image/png": ".png",
            "image/gif": ".gif",
            "image/webp": ".webp",
            "image/svg+xml": ".svg",
            "image/avif": ".avif",
            "image/x-icon": ".ico",
            "video/mp4": ".mp4",
            "video/webm": ".webm",
            "video/ogg": ".ogg",
            "video/quicktime": ".mov",
            "video/x-matroska": ".mkv",
            "video/x-ms-wmv": ".wmv",
            "video/x-flv": ".flv",
            "audio/mpeg": ".mp3",
            "audio/mp3": ".mp3",
            "audio/mp4": ".m4a",
            "audio/x-m4a": ".m4a",
            "audio/aac": ".aac",
            "audio/wav": ".wav",
            "audio/x-wav": ".wav",
            "audio/flac": ".flac",
            "audio/x-flac": ".flac",
            "audio/ogg": ".ogg",
            "audio/vorbis": ".ogg",
            "audio/opus": ".opus",
            "audio/webm": ".weba",
            "audio/x-ms-wma": ".wma",
            "audio/aiff": ".aiff",
            "audio/x-aiff": ".aiff",
            "application/pdf": ".pdf",
            "application/x-pdf": ".pdf",
            "application/msword": ".doc",
            "application/vnd.openxmlformats-officedocument.wordprocessingml.document": ".docx",
            "application/vnd.openxmlformats-officedocument.wordprocessingml.template": ".dotx",
            "application/vnd.ms-excel": ".xls",
            "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": ".xlsx",
            "application/vnd.openxmlformats-officedocument.spreadsheetml.template": ".xltx",
            "application/vnd.ms-powerpoint": ".ppt",
            "application/vnd.openxmlformats-officedocument.presentationml.presentation": ".pptx",
            "application/vnd.openxmlformats-officedocument.presentationml.slideshow": ".ppsx",
            "application/vnd.oasis.opendocument.text": ".odt",
            "application/vnd.oasis.opendocument.spreadsheet": ".ods",
            "application/vnd.oasis.opendocument.presentation": ".odp",
            "application/vnd.oasis.opendocument.graphics": ".odg",
            "application/rtf": ".rtf",
            "text/rtf": ".rtf",
            "text/plain": ".txt",
            "text/csv": ".csv",
            "application/epub+zip": ".epub"
        ]
        if let mapped = map[cleanMime] { return mapped }
        
        let urlExt = url.pathExtension.lowercased()
        if !urlExt.isEmpty {
            return "." + urlExt
        }
        
        if isVideo { return ".mp4" }
        if isAudio { return ".mp3" }
        if isDocument { return ".pdf" }
        return ".jpg"
    }
    
    private func getFilename(from url: URL) -> String {
        let lastComp = url.lastPathComponent
        if !lastComp.isEmpty && lastComp != "/" {
            return lastComp.removingPercentEncoding ?? lastComp
        }
        return "download"
    }
    
    private func sanitizeFilename(_ filename: String) -> String {
        let invalidCharacters = CharacterSet(charactersIn: "\\/:*?\"<>|")
        var sanitized = filename.components(separatedBy: invalidCharacters).joined(separator: "_")
        while sanitized.hasPrefix(".") || sanitized.hasPrefix(" ") {
            sanitized.removeFirst()
        }
        return sanitized.isEmpty ? "file" : sanitized
    }
    
    // --- DIRECTORY MANAGEMENT & CLEANUP ---
    
    private func isDirectoryEmpty(at url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
            return false
        }
        let meaningful = contents.filter { $0 != ".DS_Store" && !$0.hasPrefix("._") }
        return meaningful.isEmpty
    }
    
    private func removeDirectoryIfEmpty(at url: URL) {
        guard url.path != targetFolder.path else { return }
        if isDirectoryEmpty(at: url) {
            try? FileManager.default.removeItem(at: url)
        }
    }
    
    private func cleanEmptyDirectories(at rootUrl: URL) {
        guard rootUrl.path != targetFolder.path else { return }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootUrl.path, isDirectory: &isDir), isDir.boolValue else {
            return
        }
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: rootUrl.path) else {
            return
        }
        
        for item in items {
            if item == ".DS_Store" || item.hasPrefix("._") { continue }
            let childUrl = rootUrl.appendingPathComponent(item)
            var childIsDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: childUrl.path, isDirectory: &childIsDir), childIsDir.boolValue {
                cleanEmptyDirectories(at: childUrl)
            }
        }
        
        if isDirectoryEmpty(at: rootUrl) {
            try? FileManager.default.removeItem(at: rootUrl)
        }
    }
    
    // --- HELPER LOGS ---
    
    private func log(_ message: String, type: LogEntry.LogType) {
        onLog?(message, type)
    }
    
    private func triggerStatsUpdate() {
        onStatsUpdate?(stats)
    }
    
    private func loadDownloadHistory() -> DownloadHistoryData {
        let history = DownloadHistoryManager.load(from: targetFolder)
        log("Download-Historie geladen: \(history.downloadedUrls.count) URLs, \(history.downloadedHashes.count) Dateiinhalte bekannt.", type: .info)
        return history
    }
    
    private func isSameHost(_ host1: String?, _ host2: String?) -> Bool {
        guard let h1 = host1?.lowercased(), let h2 = host2?.lowercased() else { return false }
        let clean1 = h1.hasPrefix("www.") ? String(h1.dropFirst(4)) : h1
        let clean2 = h2.hasPrefix("www.") ? String(h2.dropFirst(4)) : h2
        if clean1 == clean2 { return true }
        if clean1.hasSuffix("." + clean2) || clean2.hasSuffix("." + clean1) { return true }
        let isArd1 = clean1.contains("ardsounds.de") || clean1.contains("ardaudiothek.de")
        let isArd2 = clean2.contains("ardsounds.de") || clean2.contains("ardaudiothek.de")
        if isArd1 && isArd2 { return true }
        return false
    }
    
    private func hasVideoExtension(url: URL) -> Bool {
        return url.absoluteString.range(of: "\\.(mp4|webm|m3u8|mpd|mov|avi|mkv|flv|wmv|m4v|3gp)(?:/|\\?|$)", options: [.regularExpression, .caseInsensitive]) != nil
    }
    
    private func hasImageExtension(url: URL) -> Bool {
        return url.absoluteString.range(of: "\\.(jpg|jpeg|png|gif|webp|avif|svg)(?:/|\\?|$)", options: [.regularExpression, .caseInsensitive]) != nil
    }
    
    private func hasDocumentExtension(url: URL) -> Bool {
        return url.absoluteString.range(of: "\\.(pdf|docx?|docm?|dotx?|xlsx?|xlsm?|xltx?|xlsb|pptx?|pptm?|ppsx?|potx?|odt|ods|odp|odg|rtf|txt|csv|epub|mobi)(?:/|\\?|$)", options: [.regularExpression, .caseInsensitive]) != nil
    }
    
    private func isDocumentMime(_ mime: String, url: URL) -> Bool {
        let clean = mime.lowercased()
        if clean.contains("pdf") ||
           clean.contains("msword") ||
           clean.contains("officedocument") ||
           clean.contains("wordprocessingml") ||
           clean.contains("spreadsheetml") ||
           clean.contains("presentationml") ||
           clean.contains("opendocument") ||
           clean.contains("excel") ||
           clean.contains("powerpoint") ||
           clean.contains("rtf") ||
           clean.contains("epub") ||
           clean.contains("mobipocket") ||
           clean.contains("text/csv") ||
           (clean.contains("text/plain") && hasDocumentExtension(url: url)) ||
           (clean.contains("octet-stream") && hasDocumentExtension(url: url)) {
            return true
        }
        return false
    }
    
    private func hasAudioExtension(url: URL) -> Bool {
        return url.absoluteString.range(of: "\\.(mp3|m4a|aac|wav|flac|ogg|oga|opus|wma|aiff|alac|weba)(?:/|\\?|$)", options: [.regularExpression, .caseInsensitive]) != nil
    }
    
    private func isAudioMime(_ mime: String, url: URL) -> Bool {
        let clean = mime.lowercased()
        if clean.hasPrefix("audio/") ||
           clean.contains("audio/mpeg") ||
           clean.contains("audio/mp3") ||
           clean.contains("audio/mp4") ||
           clean.contains("audio/x-m4a") ||
           clean.contains("audio/aac") ||
           clean.contains("audio/wav") ||
           clean.contains("audio/flac") ||
           clean.contains("audio/ogg") ||
           clean.contains("audio/opus") ||
           (clean.contains("octet-stream") && hasAudioExtension(url: url)) {
            return true
        }
        return false
    }
    
    private func isAudioPlatformDomain(url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        let domains = [
            "ardsounds.de", "ardaudiothek.de", "soundcloud.com", "audiomack.com",
            "bandcamp.com", "mixcloud.com", "podcasts.apple.com", "podcast.de", "deezer.com",
            "podigee.io", "buzzsprout.com", "anchor.fm", "podbean.com", "spreaker.com",
            "transistor.fm", "captivate.fm", "libsyn.com", "simplecast.com", "megaphone.fm"
        ]
        return domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }
    
    private func isAudioPlatformItem(url: URL) -> Bool {
        guard isAudioPlatformDomain(url: url) else { return false }
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()
        let urlStr = url.absoluteString.lowercased()
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if cleanPath.isEmpty { return false }
        
        if host.contains("ardsounds.de") || host.contains("ardaudiothek.de") {
            return urlStr.contains("/episode/") || urlStr.contains("urn:ard:episode:") || urlStr.contains("/sendung/") || urlStr.contains("urn:ard:show:") || urlStr.contains("urn:ard:")
        }
        if host.contains("soundcloud.com") {
            let segments = cleanPath.components(separatedBy: "/").filter { !$0.isEmpty }
            let nonItemPrefixes = ["discover", "stream", "search", "upload", "popular", "charts", "pages", "tags", "people", "messages", "settings", "terms-of-use", "mobile", "you", "stations", "feed"]
            return segments.count >= 2 && !nonItemPrefixes.contains(segments[0])
        }
        if host.contains("bandcamp.com") {
            return urlStr.contains("/track/") || urlStr.contains("/album/")
        }
        if host.contains("podcasts.apple.com") {
            return urlStr.contains("/podcast/") || urlStr.contains("id")
        }
        if host.contains("podcast.de") {
            return urlStr.contains("/podcast/") || urlStr.contains("/episode/")
        }
        if host.contains("mixcloud.com") || host.contains("audiomack.com") || host.contains("deezer.com") {
            let segments = cleanPath.components(separatedBy: "/").filter { !$0.isEmpty }
            return segments.count >= 2
        }
        return !cleanPath.isEmpty
    }
    
    private func isAudioPlatform(url: URL) -> Bool {
        return isAudioPlatformItem(url: url)
    }
    
    private func isVideoPlatformDomain(url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        let domains = [
            "youtube.com", "youtu.be", "vimeo.com", "dailymotion.com", "twitch.tv", "tiktok.com", "x.com", "twitter.com",
            "facebook.com", "instagram.com", "reddit.com", "linkedin.com", "tumblr.com", "pinterest.com", "telegram.org",
            "bilibili.com", "bitchute.com", "rumble.com", "rutube.ru", "odysee.com", "streamable.com", "wistia.com",
            "9gag.com", "imgur.com", "newgrounds.com",
            "3sat.de", "ardmediathek.de", "arte.tv", "br.de", "ndr.de", "mdr.de", "wdr.de", "phoenix.de", "tagesschau.de",
            "zdf.de", "servus.com", "kika.de", "rtl.de", "rtl.lu", "n-tv.de", "orf.at", "playsuisse.ch", "srf.ch", 
            "rts.ch", "rsi.ch", "rtve.es", "raiplay.it", "1tv.ru", "bbc.co.uk", "bbc.com", "itv.com", "cbsnews.com",
            "cnn.com", "foxnews.com", "nbcnews.com", "abcnews.go.com", "reuters.com", "bloomberg.com", "sbs.com.au", "abc.net.au",
            "heavyfetish.com", "4kporn.xxx", "eporner.com"
        ]
        return domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }
    
    private func isVideoPlatformItem(url: URL) -> Bool {
        guard isVideoPlatformDomain(url: url) else { return false }
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()
        let urlStr = url.absoluteString.lowercased()
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if cleanPath.isEmpty { return false }
        
        if host.contains("eporner.com") {
            return urlStr.contains("/video-") || urlStr.contains("/hd-porn/") || urlStr.contains("/embed/")
        }
        
        if host.contains("youtube.com") || host.contains("youtu.be") {
            return urlStr.contains("/watch") || urlStr.contains("youtu.be/") || urlStr.contains("/embed/") || urlStr.contains("/v/") || urlStr.contains("/shorts/")
        }
        if host.contains("vimeo.com") {
            if urlStr.contains("/video/") { return true }
            if !cleanPath.isEmpty && cleanPath.allSatisfy({ $0.isNumber }) {
                return true
            }
            return false
        }
        if host.contains("dailymotion.com") || host.contains("dai.ly") {
            return urlStr.contains("/video/") || host.contains("dai.ly")
        }
        if host.contains("tiktok.com") {
            return urlStr.contains("/video/") || urlStr.contains("/v/")
        }
        if host.contains("twitch.tv") {
            return urlStr.contains("/videos/") || urlStr.contains("/clip/")
        }
        if host.contains("x.com") || host.contains("twitter.com") {
            return urlStr.contains("/status/")
        }
        if host.contains("facebook.com") {
            return urlStr.contains("/videos/") || urlStr.contains("/watch/") || urlStr.contains("/reel/")
        }
        if host.contains("instagram.com") {
            return urlStr.contains("/p/") || urlStr.contains("/reel/") || urlStr.contains("/tv/")
        }
        if host.contains("bilibili.com") {
            return urlStr.contains("/video/")
        }
        if host.contains("heavyfetish.com") || host.contains("4kporn.xxx") {
            return urlStr.contains("/videos/")
        }
        if host.contains("ardmediathek.de") {
            return urlStr.contains("/video/") || urlStr.contains("urn:ard:video:") || urlStr.contains("/player/")
        }
        if host.contains("zdf.de") {
            return urlStr.contains("/video/") || urlStr.contains("/player/") || urlStr.contains("/beitrag/")
        }
        if host.contains("arte.tv") {
            return urlStr.contains("/videos/") || urlStr.contains("/player/")
        }
        
        let videoKeywords = ["/video/", "/videos/", "/video-", "/player/", "/play/", "/watch/", "/clip/", "/beitrag/"]
        return videoKeywords.contains { urlStr.contains($0) }
    }
    
    private func isVideoPlatform(url: URL) -> Bool {
        return isVideoPlatformItem(url: url)
    }
    
    private func findYtdlpPath() -> String? {
        // App-managed copy first, then Homebrew/system installations
        if let path = YtdlpManager.resolveExecutablePath() {
            return path
        }
        
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        task.arguments = ["yt-dlp"]
        let pipe = Pipe()
        task.standardOutput = pipe
        try? task.run()
        task.waitUntilExit()
        
        if task.terminationStatus == 0,
           let data = try? pipe.fileHandleForReading.readToEnd(),
           let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !path.isEmpty {
            return path
        }
        
        return nil
    }
    
    private func downloadWithYtdlp(url: URL, targetFolder: URL, refererUrl: String? = nil, isAudioOnly: Bool = false) async -> YtdlpResult {
        guard let ytdlpPath = findYtdlpPath() else {
            log("yt-dlp wurde nicht gefunden. Bitte unter 'System-Werkzeuge' auf 'yt-dlp einrichten' klicken.", type: .warning)
            return .failed
        }
        
        // 1. Try with Chrome cookies if enabled
        if useChromeCookies {
            log("Versuche Download mit Chrome-Cookies...", type: .info)
            let result = await runYtdlpProcess(ytdlpPath: ytdlpPath, url: url, targetFolder: targetFolder, refererUrl: refererUrl, useCookies: true, isAudioOnly: isAudioOnly)
            if result == .success || result == .skippedMinSize {
                return result
            }
            log("Download mit Chrome-Cookies fehlgeschlagen. Versuche es ohne Cookies...", type: .warning)
        }
        
        // 2. Try/Retry without cookies
        let result = await runYtdlpProcess(ytdlpPath: ytdlpPath, url: url, targetFolder: targetFolder, refererUrl: refererUrl, useCookies: false, isAudioOnly: isAudioOnly)
        if result != .success {
            removeDirectoryIfEmpty(at: targetFolder)
        }
        return result
    }
    
    private func runYtdlpProcess(ytdlpPath: String, url: URL, targetFolder: URL, refererUrl: String?, useCookies: Bool, isAudioOnly: Bool = false) async -> YtdlpResult {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: ytdlpPath)
        
        var args = [
            "--no-playlist",
            "-P", targetFolder.path,
            "--extractor-args", "generic:impersonate"
        ]
        if isAudioOnly {
            args.append(contentsOf: ["-x", "--audio-format", "mp3"])
        } else if minVideoSizeMB > 0 {
            args.append(contentsOf: ["--min-filesize", "\(Int(minVideoSizeMB))M"])
        }
        if useCookies {
            args.append(contentsOf: ["--cookies-from-browser", "chrome"])
        }
        if let ref = refererUrl {
            args.append(contentsOf: ["--referer", ref])
        }
        args.append(url.absoluteString)
        task.arguments = args
        
        var env = ProcessInfo.processInfo.environment
        let currentPath = env["PATH"] ?? ""
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + currentPath
        task.environment = env
        
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        
        let fileHandle = pipe.fileHandleForReading
        let startTime = Date()
        
        final class OutputState: @unchecked Sendable {
            private let lock = NSLock()
            private var pendingBuffer = ""
            private var skippedMinSize = false
            private var lastProgressLogTime: TimeInterval = 0
            
            func appendAndDrainLines(_ chunk: String) -> [String] {
                lock.withLock {
                    pendingBuffer += chunk
                    let parts = pendingBuffer.components(separatedBy: CharacterSet.newlines)
                    guard parts.count > 1 else { return [] }
                    pendingBuffer = parts.last ?? ""
                    return Array(parts.dropLast())
                }
            }
            
            func flushRemaining(extra: String?) -> (lines: [String], skipped: Bool) {
                lock.withLock {
                    if let extra { pendingBuffer += extra }
                    let lines = pendingBuffer.components(separatedBy: CharacterSet.newlines)
                    pendingBuffer = ""
                    return (lines, skippedMinSize)
                }
            }
            
            func markSkippedMinSize() {
                lock.withLock { skippedMinSize = true }
            }
            
            func shouldLogProgress(force: Bool, now: TimeInterval) -> Bool {
                lock.withLock {
                    if force || now - lastProgressLogTime > 1.5 {
                        lastProgressLogTime = now
                        return true
                    }
                    return false
                }
            }
        }
        
        let outputState = OutputState()
        let processLine: @Sendable (String) -> Void = { [weak self] rawLine in
            guard let self else { return }
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if trimmed.contains("File is smaller than min-filesize") || trimmed.contains("is smaller than min-filesize") {
                outputState.markSkippedMinSize()
            }
            if trimmed.contains("ERROR:") {
                if trimmed.contains("Cloudflare anti-bot challenge") {
                    self.log("[Cloudflare-Schutz] Website erfordert Anti-Bot-Impersonation (curl_cffi). Bitte unter System-Werkzeuge installieren.", type: .warning)
                }
                if trimmed.contains("Video has been deleted") || trimmed.contains("Unable to extract hash") || trimmed.contains("This video has been removed") || trimmed.contains("Video has been removed") {
                    self.log("[Video-Status] Das Video wurde vom Anbieter gelöscht oder ist nicht mehr verfügbar.", type: .warning)
                }
                if trimmed.contains("Confirm you are on the latest version") {
                    self.log("[Update-Hinweis] Bitte unter 'System-Werkzeuge' yt-dlp aktualisieren und erneut versuchen.", type: .warning)
                }
                self.log("[yt-dlp-Fehler] \(trimmed)", type: .error)
            } else if trimmed.contains("WARNING:") {
                self.log("[yt-dlp-Warnung] \(trimmed)", type: .warning)
            } else if trimmed.hasPrefix("[download]") && trimmed.contains("%") {
                if outputState.shouldLogProgress(force: trimmed.contains("100%"), now: Date().timeIntervalSince1970) {
                    self.log("[yt-dlp] \(trimmed)", type: .ytdlp)
                }
            } else {
                self.log("[yt-dlp] \(trimmed)", type: .ytdlp)
            }
        }
        
        do {
            guard registerActiveProcess(task) else {
                return .failed
            }
            
            defer {
                fileHandle.readabilityHandler = nil
                unregisterActiveProcess(task)
            }
            
            fileHandle.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                guard let chunk = String(data: data, encoding: .utf8) else { return }
                let completeLines = outputState.appendAndDrainLines(chunk)
                for line in completeLines {
                    processLine(line)
                }
            }
            
            try task.run()
            
            while task.isRunning {
                if isCancelled {
                    task.terminate()
                    fileHandle.readabilityHandler = nil
                    log("yt-dlp Prozess abgebrochen.", type: .warning)
                    removeDirectoryIfEmpty(at: targetFolder)
                    return .failed
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            
            task.waitUntilExit()
            fileHandle.readabilityHandler = nil
            
            let tail = (try? fileHandle.readToEnd()).flatMap { $0.isEmpty ? nil : String(data: $0, encoding: .utf8) }
            let finalState = outputState.flushRemaining(extra: tail)
            for line in finalState.lines {
                processLine(line)
            }
            
            if finalState.skipped {
                log("Übersprungen: Video ist kleiner als Mindestgröße (\(Int(minVideoSizeMB)) MB).", type: .info)
                removeDirectoryIfEmpty(at: targetFolder)
                return .skippedMinSize
            }
            
            if task.terminationStatus == 0 {
                if !isAudioOnly && minVideoSizeMB > 0 {
                    let minSizeBytes = Int64(minVideoSizeMB * 1024 * 1024)
                    if let currentFiles = try? FileManager.default.contentsOfDirectory(atPath: targetFolder.path) {
                        for fileName in currentFiles {
                            let fileUrl = targetFolder.appendingPathComponent(fileName)
                            if self.hasVideoExtension(url: fileUrl) {
                                if let attrs = try? FileManager.default.attributesOfItem(atPath: fileUrl.path),
                                   let modDate = attrs[.modificationDate] as? Date,
                                   modDate >= startTime.addingTimeInterval(-5.0),
                                   let fileSize = attrs[.size] as? Int64 {
                                    if fileSize < minSizeBytes {
                                        log("Übersprungen: Video ist kleiner als Mindestgröße (\(fileSize / (1024 * 1024)) MB < \(Int(minVideoSizeMB)) MB) - \(fileName). Datei gelöscht.", type: .info)
                                        try? FileManager.default.removeItem(at: fileUrl)
                                        removeDirectoryIfEmpty(at: targetFolder)
                                        return .skippedMinSize
                                    }
                                }
                            }
                        }
                    }
                }
                
                let itemLabel = isAudioOnly ? "Audio" : "Video"
                log("\(itemLabel) erfolgreich über yt-dlp heruntergeladen.", type: .success)
                return .success
            } else {
                log("yt-dlp beendete mit Fehlercode \(task.terminationStatus).", type: .error)
                removeDirectoryIfEmpty(at: targetFolder)
                return .failed
            }
        } catch {
            log("Fehler beim Ausführen von yt-dlp: \(error.localizedDescription)", type: .error)
            removeDirectoryIfEmpty(at: targetFolder)
            return .failed
        }
    }
}
