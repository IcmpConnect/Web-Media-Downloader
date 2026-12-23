import Foundation
import WebKit

/// Renders a webpage with JavaScript enabled in an offscreen WKWebView and returns the resulting HTML.
/// Used only when the user enables the optional "JavaScript mode" for dynamic pages.
@MainActor
final class JavaScriptRenderer: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<String?, Never>?
    private var timeoutTask: Task<Void, Never>?
    
    /// Loads `url`, waits for the DOM and a short settle period for lazy/JS players, and returns `outerHTML`.
    static func renderHTML(url: URL, timeoutSeconds: TimeInterval = 15, settleMilliseconds: UInt64 = 1800) async -> String? {
        let renderer = JavaScriptRenderer()
        return await renderer.load(url: url, timeoutSeconds: timeoutSeconds, settleMilliseconds: settleMilliseconds)
    }
    
    private func load(url: URL, timeoutSeconds: TimeInterval, settleMilliseconds: UInt64) async -> String? {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = .all
        
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 900), configuration: config)
        webView.navigationDelegate = self
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        self.webView = webView
        
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            self.continuation = cont
            self.timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                await self?.finishWithCurrentDOM()
            }
            let request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
            webView.load(request)
            
            // Keep settle interval referenced when didFinish fires
            self.settleNanoseconds = settleMilliseconds * 1_000_000
        }
    }
    
    private var settleNanoseconds: UInt64 = 1_800_000_000
    
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: self.settleNanoseconds)
            await self.finishWithCurrentDOM()
        }
    }
    
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        complete(with: nil)
    }
    
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        complete(with: nil)
    }
    
    private func finishWithCurrentDOM() async {
        guard let webView = self.webView, continuation != nil else { return }
        let html = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            webView.evaluateJavaScript("document.documentElement.outerHTML") { result, _ in
                cont.resume(returning: result as? String)
            }
        }
        complete(with: html)
    }
    
    private func complete(with html: String?) {
        timeoutTask?.cancel()
        timeoutTask = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
        
        if let cont = continuation {
            continuation = nil
            cont.resume(returning: html)
        }
    }
}
