import Capacitor
import Foundation

/// What the web asks to play (native-player.types.ts, `NativePlayRequest`).
struct TamixPlayRequest {
    let url: URL
    let title: String
    let userAgent: String?
    let headers: [String: String]
    let startMs: Int64
    let isLive: Bool
    /// Echoed in every event so a late one of an older session is ignored.
    let session: String?
    /// The session whose zap this answers.
    let replaces: String?
    /// The web has other signals of this channel.
    let failover: Bool
    var live: TamixLiveData
    /// Live only: every signal of the channel, in the web's order, with the
    /// texts already translated (the picker shows them as they come).
    let signals: [TamixSignal]
    /// Already translated title of the signal button and its list.
    let signalsTitle: String?

    /// The headers VLC sends with the stream (it lets only these two be set),
    /// for whoever looks at the address before it: a provider that filters by
    /// User-Agent must see the same one.
    var vlcHeaders: [String: String] {
        var result = ["User-Agent": "VLC/3.0.21 LibVLC/3.0.21"]
        if let agent = userAgent, !agent.isEmpty { result["User-Agent"] = agent }
        if let referer = headers.first(where: { $0.key.lowercased() == "referer" })?.value {
            result["Referer"] = referer
        }
        return result
    }

    /// Nil when there is no address to play.
    init?(call: CAPPluginCall) {
        guard let address = call.getString("url"), let parsed = URL(string: address) else { return nil }
        let liveStream = call.getBool("isLive") ?? false
        var texts: [String: String] = [:]
        for (key, value) in call.getObject("headers") ?? [:] {
            if let text = value as? String { texts[key] = text }
        }
        url = parsed
        title = call.getString("title") ?? ""
        userAgent = call.getString("userAgent")
        headers = texts
        startMs = liveStream ? 0 : Int64(max(0, call.getDouble("startMs") ?? 0))
        isLive = liveStream
        session = call.getString("sessionId")
        replaces = call.getString("replaces")
        failover = liveStream && (call.getBool("failover") ?? false)
        if liveStream {
            live = TamixLiveData(
                channels: TamixChannelWindow(call.getObject("channels")),
                logo: call.getString("logo"),
                schedule: call.getObject("schedule")
            )
        } else {
            live = TamixLiveData()
        }
        signals = liveStream ? TamixPlayRequest.parseSignals(call.getArray("signals")) : []
        let heading = call.getString("signalsTitle")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        signalsTitle = heading.isEmpty ? nil : heading
    }

    /// Entries that are not a signal object are skipped (never an address here).
    private static func parseSignals(_ list: JSArray?) -> [TamixSignal] {
        guard let list = list else { return [] }
        var result: [TamixSignal] = []
        for entry in list {
            guard let item = entry as? JSObject, let id = item["id"] as? String,
                  let label = item["label"] as? String else { continue }
            result.append(TamixSignal(
                id: id,
                label: label,
                detail: (item["detail"] as? String) ?? "",
                active: (item["active"] as? Bool) ?? false
            ))
        }
        return TamixSignalRules.usable(result)
    }
}

struct TamixProgram {
    let title: String
    let start: Date
    let stop: Date

    init?(_ source: JSObject?) {
        guard let source = source, let text = source["title"] as? String, !text.isEmpty else { return nil }
        title = text
        start = Date(timeIntervalSince1970: TamixProgram.seconds(source["startMs"]))
        stop = Date(timeIntervalSince1970: TamixProgram.seconds(source["stopMs"]))
    }

    private static func seconds(_ value: JSValue?) -> Double {
        ((value as? NSNumber)?.doubleValue ?? 0) / 1000
    }
}

/// What the web knows about the live channel: neighbours, logo, what is on.
struct TamixLiveData {
    let channels: TamixChannelWindow
    let logo: String?
    var now: TamixProgram?
    var next: TamixProgram?

    init() {
        channels = TamixChannelWindow(nil)
        logo = nil
        now = nil
        next = nil
    }

    init(channels: TamixChannelWindow, logo: String?, schedule: JSObject?) {
        self.channels = channels
        self.logo = logo
        now = TamixProgram(schedule?["now"] as? JSObject)
        next = TamixProgram(schedule?["next"] as? JSObject)
    }
}

struct TamixChannel {
    let id: String?
    let name: String?
    let logo: String?
}

/// Slice of the web's channel list around the playing one. Indexes are 0-based.
struct TamixChannelWindow {
    private(set) var total = 0
    private(set) var current = 0
    private var offset = 0
    private var items: [TamixChannel] = []

    /// Empty when the web gave no list, or not one that makes sense.
    init(_ source: JSObject?) {
        guard let source = source, let list = source["items"] as? JSArray else { return }
        let count = TamixChannelWindow.int(source["total"]) ?? 0
        let playing = TamixChannelWindow.int(source["current"]) ?? -1
        let first = TamixChannelWindow.int(source["offset"]) ?? 0
        guard playing >= 0, playing < count, first >= 0 else { return }
        var channels: [TamixChannel] = []
        for entry in list {
            guard let item = entry as? JSObject else { return }
            channels.append(TamixChannel(
                id: TamixChannelWindow.text(item["id"]),
                name: TamixChannelWindow.text(item["name"]),
                logo: TamixChannelWindow.text(item["logo"])
            ))
        }
        total = count
        current = playing
        offset = first
        items = channels
    }

    var canZap: Bool { total > 1 }

    /// Nil outside the slice: only its number is known then.
    func channel(at index: Int) -> TamixChannel? {
        let position = index - offset
        return position >= 0 && position < items.count ? items[position] : nil
    }

    private static func int(_ value: JSValue?) -> Int? { (value as? NSNumber)?.intValue }

    private static func text(_ value: JSValue?) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text
    }
}
