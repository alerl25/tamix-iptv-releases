import Foundation
import Network
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What a live address turned out to be, before VLC opens it.
enum TamixProbeResult: Equatable {
    /// VLC may open it, at this address.
    case ready(URL, TamixLiveFormat)
    /// The provider answers, and there is nothing to watch: its filler, or a
    /// server that takes no connections.
    case offAir
    case refused(httpStatus: Int)
    /// Nobody answered in time.
    case silent
}

/// A look at a live address before VLC opens it (22-dic-2026). VLC tells
/// nothing of what this needs to know: it takes 25 s to give up on a server
/// that accepts no connection (`ipv4-timeout` does not reach its http module),
/// plays a filler to its end as if it were the channel, and never says where
/// a redirect led.
///
/// It takes no connection of the account from VLC: the panel's answer (a
/// redirect, 0.2 s) is read without following it, the server behind it gets a
/// bare TCP connection that asks for nothing, and only the list of an HLS
/// channel is downloaded, which is what VLC does with it every 10 s anyway.
/// Everything is closed before `done` runs. A `.ts` address that answers the
/// stream itself would be the connection: it is cut at its headers, and that
/// provider is not looked at again.
///
/// Main thread only.
final class TamixSignalProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// For each step: the panel, the server, the list.
    static let patience: TimeInterval = 4
    private static let maxHops = 5
    private static let maxListBytes = 512 * 1024

    /// Shared by every channel until the app closes.
    static var memory = TamixSignalMemory()

    private var session: URLSession?
    private var connection: NWConnection?
    private var deadline: DispatchWorkItem?
    private var done: ((TamixProbeResult) -> Void)?
    /// Goes up with every look: an answer already on its way is dropped.
    private var turn = 0
    private var origin: URL?
    private var hop: URL?
    private var hops = 0
    private var format = TamixLiveFormat.hls
    private var headers: [String: String] = [:]
    private var body = Data()
    private var readingList = false

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// `done` runs on the main thread, later, unless `cancel` comes first.
    func start(_ url: URL, headers: [String: String], done: @escaping (TamixProbeResult) -> Void) {
        cancel()
        self.done = done
        self.headers = headers
        origin = url
        hops = 0
        format = TamixLiveFormat.of(url)
        if TamixSignalProbe.memory.isOffAir(url, now) {
            finish(.offAir)
        } else if format == .ts, TamixSignalProbe.memory.isDirect(url) {
            finish(.ready(url, .ts))
        } else if url.user == nil, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            ask(url)
        } else {
            // Another protocol, or an address that signs in by itself: VLC's.
            finish(.ready(url, format))
        }
    }

    func cancel() {
        turn += 1
        done = nil
        close()
    }

    private func close() {
        deadline?.cancel()
        deadline = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        // Its sockets go with it: nothing is kept alive beside VLC's.
        session?.invalidateAndCancel()
        session = nil
        body = Data()
        readingList = false
    }

    private func finish(_ result: TamixProbeResult) {
        close()
        if result == .offAir, let origin = origin {
            TamixSignalProbe.memory.channelIsOffAir(origin, now)
        }
        let answer = done, mine = turn
        done = nil
        // Later: the caller may still be opening.
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.turn == mine else { return }
            answer?(result)
        }
    }

    private func wait(_ expired: @escaping () -> Void) {
        deadline?.cancel()
        let work = DispatchWorkItem(block: expired)
        deadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + TamixSignalProbe.patience, execute: work)
    }

    // MARK: - The panel and the list

    private func ask(_ url: URL) {
        hop = url
        hops += 1
        body = Data()
        readingList = false
        session?.invalidateAndCancel()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        let next = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        session = next
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        next.dataTask(with: request).resume()
        wait { [weak self] in self?.finish(.silent) }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Read, not followed: the server it leads to is looked at first.
        completionHandler(nil)
        guard session === self.session, let next = request.url else { return }
        redirected(to: next)
    }

    private func redirected(to next: URL) {
        guard hops < TamixSignalProbe.maxHops else {
            finish(.silent)
            return
        }
        if TamixLiveFormat.of(next) == .hls { format = .hls }
        if TamixSignalProbe.memory.isDeadServer(next, now) {
            finish(.offAir)
            return
        }
        knock(next)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard session === self.session, let http = response as? HTTPURLResponse, let url = hop else {
            completionHandler(.cancel)
            return
        }
        if (300..<400).contains(http.statusCode) {
            // Already on its way (`willPerformHTTPRedirection`).
            completionHandler(.cancel)
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            completionHandler(.cancel)
            finish(.refused(httpStatus: http.statusCode))
            return
        }
        if (http.mimeType ?? "").lowercased().contains("mpegurl") { format = .hls }
        guard format == .hls else {
            completionHandler(.cancel)
            TamixSignalProbe.memory.answersItself(url)
            finish(.ready(origin ?? url, .ts))
            return
        }
        readingList = true
        completionHandler(.allow)
        wait { [weak self] in self?.finish(.silent) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard session === self.session, readingList else { return }
        body.append(data)
        // Not a list: some panels answer the stream itself to `.m3u8`.
        let start = body.prefix(3)
        if body.count > TamixSignalProbe.maxListBytes || start.first == 0x47 { judgeList() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard session === self.session, connection == nil else { return }
        if readingList, error == nil {
            judgeList()
        } else {
            finish(.silent)
        }
    }

    /// VLC gets the address the list came from: it asks that one again every
    /// 10 s anyway, and a second visit to the panel would be another session
    /// of the same account.
    private func judgeList() {
        readingList = false
        guard let url = hop else { return }
        guard let list = TamixHlsList(String(decoding: body, as: UTF8.self)) else {
            finish(.ready(origin ?? url, .ts))
            return
        }
        if list.offAir || (!list.master && TamixSignalProbe.memory.isFrozen(origin ?? url, list, now)) {
            finish(.offAir)
        } else {
            finish(.ready(url, .hls))
        }
    }

    // MARK: - The server behind the redirect

    /// A bare TCP connection: whether it takes any, without asking for the
    /// stream (which would be the account's connection).
    private func knock(_ url: URL) {
        guard let name = url.host, !name.isEmpty,
              let port = NWEndpoint.Port(rawValue: UInt16(clamping: url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)))
        else {
            finish(.silent)
            return
        }
        // The panel's answer has been read: its connection goes first.
        session?.invalidateAndCancel()
        session = nil
        let next = NWConnection(host: NWEndpoint.Host(name), port: port, using: .tcp)
        connection = next
        next.stateUpdateHandler = { [weak self, weak next] state in
            guard let self = self, let next = next, next === self.connection else { return }
            switch state {
            case .ready:
                self.connection?.stateUpdateHandler = nil
                self.connection?.cancel()
                self.connection = nil
                self.deadline?.cancel()
                self.serverAnswers(url)
            case .waiting(let error), .failed(let error):
                switch error {
                case .posix(.ECONNREFUSED), .posix(.ETIMEDOUT), .posix(.EHOSTUNREACH), .posix(.EHOSTDOWN),
                     .posix(.ECONNRESET), .dns:
                    self.serverIsDead(url)
                case .posix(.ENETDOWN), .posix(.ENETUNREACH):
                    // The phone's network, not the server.
                    self.finish(.silent)
                default: break
                }
            default: break
            }
        }
        next.start(queue: .main)
        wait { [weak self] in self?.serverIsDead(url) }
    }

    private func serverIsDead(_ url: URL) {
        // The panel has just answered, so the phone has a network: it is the server.
        TamixSignalProbe.memory.serverIsDead(url, now)
        finish(.offAir)
    }

    private func serverAnswers(_ url: URL) {
        TamixSignalProbe.memory.serverAnswers(url)
        if format == .hls {
            ask(url)
        } else {
            // The panel's address, not this one: what it carries may be good
            // for one connection only.
            finish(.ready(origin ?? url, .ts))
        }
    }
}
