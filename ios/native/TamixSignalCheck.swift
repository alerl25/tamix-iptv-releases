import Foundation

/// How a live channel travels. The two need different things of VLC and tell
/// a stop in different ways (see TamixLiveRecovery).
enum TamixLiveFormat: Equatable {
    /// A list of pieces (`.m3u8`): what "auto" asks for.
    case hls
    /// One endless connection (`.ts`, or an address without extension).
    case ts

    static func of(_ url: URL) -> TamixLiveFormat {
        ["m3u8", "m3u"].contains(url.pathExtension.lowercased()) ? .hls : .ts
    }

    /// The options VLC gets with a live channel. Every value was measured on
    /// 22-dic-2026 with libvlc 3.0.21 (the very version inside MobileVLCKit
    /// 3.6.0) against a bench that copies how real providers send; no option
    /// goes in without that (`:http-continuous` broke the counters in 0.40.3).
    var options: [String] {
        switch self {
        case .hls:
            // VLC's own HLS module keeps 15 s of pieces by default and stopped
            // 11.5 s when the list froze for 20 s; with these it holds all the
            // window has. It never starts further back than the third piece
            // (about 41 s behind on a 60 s window), so there is nothing to
            // raise after a stop. `network-caching` does nothing here (the
            // module fixes its own delay); it stays for whatever else a list
            // address turns out to be.
            return [":network-caching=10000", ":adaptive-livedelay=60000", ":adaptive-maxbuffer=60000"]
        case .ts:
            // Providers send 14-30 s at once and then 10 s every 10 s. VLC
            // shows a picture once `network-caching` has arrived: 6 s is the
            // most a channel sent in real time may wait. The rest of the burst
            // goes to the prefetch buffer: 64 MB hold 20 s of a 26 Mbps
            // channel (VLC's 16 MB do not).
            return [":network-caching=\(TamixLiveFormat.tsCachingMs)", ":prefetch-buffer-size=65536"]
        }
    }

    static let tsCachingMs = 6000

    /// How long the picture may go on after VLC's counters stand still. The
    /// thread that reads the provider is the one that publishes them: in one
    /// endless connection it blocks in a silence with the cache still full
    /// (measured: 10.9 s of moving picture with `network-caching` at 10 s).
    /// Pieces are read by another thread: there the counters tell the truth.
    var blindSeconds: TimeInterval {
        self == .ts ? TimeInterval(TamixLiveFormat.tsCachingMs) / 1000 : 0
    }
}

/// The facts of an HLS list that say whether the channel is on the air.
struct TamixHlsList: Equatable {
    /// `#EXT-X-ENDLIST`: it finishes. A live channel never does.
    let ended: Bool
    /// It points at other lists, not at pieces.
    let master: Bool
    let segments: Int
    /// What it lists, in seconds.
    let duration: TimeInterval
    /// Number of the piece after the last one listed.
    let edge: Int64
    let targetSeconds: TimeInterval

    /// Nil when the text is not a list.
    init?(_ text: String) {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
            .hasPrefix("#EXTM3U") else { return nil }
        var ended = false, master = false, pieces = 0, first: Int64 = 0, total: TimeInterval = 0, target: TimeInterval = 10
        for raw in text.split(whereSeparator: { $0.isNewline }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if let value = TamixHlsList.value(line, "#EXTINF:") {
                pieces += 1
                total += Double(value.prefix { $0 != "," }) ?? 0
            } else if line.hasPrefix("#EXT-X-ENDLIST") {
                ended = true
            } else if line.hasPrefix("#EXT-X-STREAM-INF") {
                master = true
            } else if let value = TamixHlsList.value(line, "#EXT-X-MEDIA-SEQUENCE:") {
                first = Int64(value) ?? 0
            } else if let value = TamixHlsList.value(line, "#EXT-X-TARGETDURATION:") {
                target = max(1, Double(value) ?? 10)
            }
        }
        self.ended = ended
        self.master = master
        segments = pieces
        duration = total
        edge = first + Int64(pieces)
        targetSeconds = target
    }

    /// The provider's filler for a channel that is not broadcasting: a list
    /// that finishes in under a minute (measured: one 15 s piece in black). A
    /// longer one that finishes is something to watch; an empty one may be a
    /// channel the provider is starting.
    var offAir: Bool { !master && ended && duration < TamixLiveRecovery.fillerSeconds }

    private static func value(_ line: String, _ tag: String) -> String? {
        line.hasPrefix(tag) ? line.dropFirst(tag.count).trimmingCharacters(in: .whitespaces) : nil
    }
}

/// What is remembered of the provider between channels, for the run of the
/// app: in memory only, and never an address with an account in it on disk or
/// in a log.
struct TamixSignalMemory {
    /// Many channels redirect to the same server, and a dead one costs 4 s
    /// each time it is tried.
    static let deadServer: TimeInterval = 600
    /// The web tries the `.ts` of a channel whose `.m3u8` failed: the filler
    /// is the same channel, and in `.ts` it takes 15 s of black to notice.
    static let offAir: TimeInterval = 60
    /// A list whose last piece is the same after this long (and three pieces)
    /// is frozen for good.
    static let frozen: TimeInterval = 30

    private var servers: [String: TimeInterval] = [:]
    private var channels: [String: TimeInterval] = [:]
    /// Addresses that answer the stream themselves, without a redirect: there
    /// is nothing to look at beforehand and looking takes the only connection.
    private var direct: Set<String> = []
    private var edge: (channel: String, value: Int64, at: TimeInterval)?

    /// `host:port` in lower case; nil without a host.
    static func server(_ url: URL) -> String? {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return "\(host):\(url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80))"
    }

    /// The channel whatever its format.
    static func channel(_ url: URL) -> String {
        (server(url) ?? "") + url.deletingPathExtension().path
    }

    mutating func serverIsDead(_ url: URL, _ now: TimeInterval) {
        if let key = TamixSignalMemory.server(url) { servers[key] = now }
    }

    mutating func serverAnswers(_ url: URL) {
        if let key = TamixSignalMemory.server(url) { servers[key] = nil }
    }

    func isDeadServer(_ url: URL, _ now: TimeInterval) -> Bool {
        guard let key = TamixSignalMemory.server(url), let at = servers[key] else { return false }
        return now - at < TamixSignalMemory.deadServer
    }

    mutating func channelIsOffAir(_ url: URL, _ now: TimeInterval) {
        channels = channels.filter { now - $0.value < TamixSignalMemory.offAir }
        channels[TamixSignalMemory.channel(url)] = now
    }

    func isOffAir(_ url: URL, _ now: TimeInterval) -> Bool {
        guard let at = channels[TamixSignalMemory.channel(url)] else { return false }
        return now - at < TamixSignalMemory.offAir
    }

    mutating func answersItself(_ url: URL) {
        if let key = TamixSignalMemory.server(url) { direct.insert(key) }
    }

    func isDirect(_ url: URL) -> Bool {
        TamixSignalMemory.server(url).map { direct.contains($0) } ?? false
    }

    /// The viewer asks again: what was given up is looked at again.
    mutating func forget() {
        servers = [:]
        channels = [:]
        edge = nil
    }

    /// Whether the list of this channel has stopped growing since the last
    /// time it was looked at. A new edge starts the count again.
    mutating func isFrozen(_ url: URL, _ list: TamixHlsList, _ now: TimeInterval) -> Bool {
        let channel = TamixSignalMemory.channel(url)
        if let last = edge, last.channel == channel, last.value == list.edge {
            return now - last.at >= max(TamixSignalMemory.frozen, 3 * list.targetSeconds)
        }
        edge = (channel, list.edge, now)
        return false
    }
}
