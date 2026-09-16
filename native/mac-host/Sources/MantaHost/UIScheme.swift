import Foundation
import WebKit

/// Serves ui/ to the WKWebView over `manta://ui/…` instead of `file://`.
///
/// Every file:// document in WKWebView gets its own opaque origin, and WebKit
/// refuses to use a cross-origin image as a CSS mask. The panel's MANTA
/// wordmark is exactly that — `-webkit-mask:url('assets/manta-logo.png')` over
/// `background:currentColor`, so it picks up the theme colour — so on the
/// native host it reserved its 78 points of width and then painted nothing,
/// while the identical file worked in Electron. Loading the same image as a
/// data: URI rendered it, which is what pinned the cause to the origin rather
/// than to the asset or the CSS.
///
/// A custom scheme gives the document a real, stable origin, so masks, fonts
/// and any future fetch() behave the way they do in a browser. This is public
/// API; the alternative — setting the undocumented `allowFileAccessFromFileURLs`
/// preference — would fail silently the day that key is renamed, and a silently
/// missing logo is precisely the bug being fixed.
final class UISchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "manta"
    static let host = "ui"
    static var indexURL: URL { URL(string: "\(scheme)://\(host)/index.html")! }

    private let root: URL

    /// - Parameter root: the directory that *contains* `ui/`.
    init(root: URL) {
        self.root = root.appendingPathComponent("ui").standardizedFileURL
    }

    private static let types: [String: String] = [
        "html": "text/html; charset=utf-8",
        "css": "text/css; charset=utf-8",
        "js": "text/javascript; charset=utf-8",
        "json": "application/json",
        "png": "image/png",
        "jpg": "image/jpeg", "jpeg": "image/jpeg",
        "svg": "image/svg+xml",
        "woff2": "font/woff2", "woff": "font/woff", "ttf": "font/ttf",
        "txt": "text/plain; charset=utf-8",
    ]

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else {
            task.didFailWithError(URLError(.badURL)); return
        }
        // Resolve inside ui/ and confirm it stayed there: a crafted path must
        // not be able to read the rest of the bundle, or the disk.
        let rel = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path
        let file = root.appendingPathComponent(rel).standardizedFileURL
        guard file.path == root.path || file.path.hasPrefix(root.path + "/"),
              let data = try? Data(contentsOf: file) else {
            task.didFailWithError(URLError(.fileDoesNotExist)); return
        }
        let type = UISchemeHandler.types[file.pathExtension.lowercased()]
            ?? "application/octet-stream"
        let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": type,
                           "Content-Length": String(data.count),
                           "Cache-Control": "no-cache"])!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
