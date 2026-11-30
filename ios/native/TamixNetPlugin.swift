import Capacitor
import Foundation

/// Plain GETs for the web app, beside Capacitor's own HTTP: the exact URLSession
/// error code (Capacitor only hands over a translated sentence), the bytes as
/// they came whatever their content type, and a file instead of a base64 string
/// so a 90 MB list never crosses the bridge. The web app reads the file through
/// `convertFileSrc` and asks for it to be removed.
@objc(TamixNetPlugin)
public class TamixNetPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "TamixNetPlugin"
    public let jsName = "TamixNet"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "download", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "cancel", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "remove", returnType: CAPPluginReturnPromise),
    ]

    // No cookie store: a portal's `Cookie` header goes out exactly as given.
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 600
        return URLSession(configuration: configuration, delegate: TamixRedirectGuard(), delegateQueue: nil)
    }()

    private let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("tamix-net", isDirectory: true)

    private let lock = NSLock()
    private var running: [String: URLSessionTask] = [:]

    override public func load() {
        // Whatever a closed app left behind.
        try? FileManager.default.removeItem(at: folder)
    }

    private func track(_ id: String?, _ task: URLSessionTask?) {
        guard let id = id else { return }
        lock.lock()
        running[id] = task
        lock.unlock()
    }

    @objc func download(_ call: CAPPluginCall) {
        guard let address = call.getString("url"), let url = URL(string: address),
              url.scheme == "http" || url.scheme == "https"
        else {
            call.reject(NSURLErrorDomain, String(NSURLErrorBadURL))
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = (call.getDouble("timeoutMs") ?? 20000) / 1000
        for (name, value) in call.getObject("headers") ?? [:] {
            if let text = value as? String {
                request.setValue(text, forHTTPHeaderField: name)
            }
        }
        let folder = self.folder
        let id = call.getString("id")
        let task = session.downloadTask(with: request) { [weak self] location, response, error in
            self?.track(id, nil)
            if let error = error as NSError? {
                // The domain and the number only: the sentence names the host.
                call.reject(error.domain, String(error.code))
                return
            }
            guard let location = location, let response = response as? HTTPURLResponse else {
                call.reject(NSURLErrorDomain, String(NSURLErrorBadServerResponse))
                return
            }
            do {
                let files = FileManager.default
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
                let target = folder.appendingPathComponent(UUID().uuidString + ".bin")
                try files.moveItem(at: location, to: target)
                call.resolve(["status": response.statusCode, "path": target.path])
            } catch {
                let failure = error as NSError
                call.reject(failure.domain, String(failure.code))
            }
        }
        track(id, task)
        task.resume()
    }

    /// Stops a download the web app no longer waits for.
    @objc func cancel(_ call: CAPPluginCall) {
        if let id = call.getString("id") {
            lock.lock()
            let task = running.removeValue(forKey: id)
            lock.unlock()
            task?.cancel()
        }
        call.resolve()
    }

    /// Removes a file `download` made, and nothing else.
    @objc func remove(_ call: CAPPluginCall) {
        if let path = call.getString("path") {
            let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            if path.hasSuffix(".bin"), let uuid = UUID(uuidString: name) {
                let file = folder.appendingPathComponent(uuid.uuidString + ".bin")
                try? FileManager.default.removeItem(at: file)
            }
        }
        call.resolve()
    }
}

/// A redirect to another host, or from https down to http, never carries the
/// portal's identity with it.
final class TamixRedirectGuard: NSObject, URLSessionTaskDelegate {
    static let identityHeaders = ["Cookie", "SN", "Authorization"]

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var next = request
        let origin = task.originalRequest?.url
        // The hop just made counts too: a detour back does not restore trust.
        let hops = [origin, response.url, task.currentRequest?.url]
        let moved = hops.contains { $0?.host?.lowercased() != request.url?.host?.lowercased() }
        let downgraded = hops.contains { $0?.scheme == "https" } && request.url?.scheme != "https"
        if moved || downgraded {
            for name in TamixRedirectGuard.identityHeaders {
                next.setValue(nil, forHTTPHeaderField: name)
            }
        }
        completionHandler(next)
    }
}
