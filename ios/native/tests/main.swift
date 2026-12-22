// Checks of the live antifreeze (TamixLiveRecovery), of what is known of a
// signal before opening it (TamixHlsList, TamixSignalMemory), of the
// decisions of Picture in Picture (TamixPipRules) and of the signal picker
// (TamixSignalRules), which are Foundation only.
// They live in a subfolder because prepare.rb adds every *.swift of this
// folder to the app. On a Mac (or any Swift toolchain), from this folder:
//
//   swiftc -swift-version 5 -o /tmp/tamix-recovery TamixSignalClock.swift TamixSignalCheck.swift TamixPipRules.swift TamixSignalChoice.swift tests/main.swift && /tmp/tamix-recovery
//
// Exit code 0 when everything holds. The numbered scenarios are those of the
// bench that copies the real providers (22-dic-2026): 1xx one connection
// (.ts), 2xx lists (.m3u8), 3xx fillers, 4xx dead signals.
import Foundation

var checks = 0
var failures = 0

func expect(_ ok: Bool, _ what: String, line: Int = #line) {
    checks += 1
    if !ok {
        failures += 1
        print("FAIL (line \(line)): \(what)")
    }
}

func near(_ a: TimeInterval, _ b: TimeInterval) -> Bool { abs(a - b) < 0.001 }

/// A recovery whose connection opened at second 0.
func opened(_ format: TamixLiveFormat = .hls, at start: TimeInterval = 0) -> TamixLiveRecovery {
    var recovery = TamixLiveRecovery(format: format)
    recovery.opened(start)
    return recovery
}

/// One look at second `t`.
@discardableResult
func feed(
    _ recovery: inout TamixLiveRecovery, _ t: TimeInterval, pos: Int64,
    frames: Int64? = nil, bytes: Int64? = nil,
    lost: Int64? = nil, corrupted: Int64? = nil, breaks: Int64? = nil
) -> TamixLiveVerdict {
    recovery.look(TamixLiveSample(
        now: t, positionMs: pos, frames: frames, bytes: bytes,
        lost: lost, corrupted: corrupted, discontinuities: breaks))
}

/// The picture moves every second from second `from` to `to`, both included.
/// `data`: the last second in which bytes came.
func play(_ recovery: inout TamixLiveRecovery, from: Int, to: Int, data: Int = .max) {
    for second in from...to {
        feed(&recovery, TimeInterval(second), pos: Int64(second) * 1000, frames: Int64(second) * 25,
             bytes: Int64(min(second, data)) * 100_000)
    }
}

/// Everything VLC says stands still from second `from` to `to`: the first
/// second at which it is given up, or nil.
func still(_ recovery: inout TamixLiveRecovery, from: Int, to: Int, data: Int = .max) -> Int? {
    for second in from...to
    where feed(&recovery, TimeInterval(second), pos: Int64(from - 1) * 1000, frames: Int64(from - 1) * 25,
               bytes: Int64(min(second, data)) * 100_000) == .dropped {
        return second
    }
    return nil
}

// MARK: - A channel that is well

func testHealthyChannelIsLeftAlone() {
    for format in [TamixLiveFormat.hls, .ts] {
        var r = opened(format)
        for second in 1...40 {
            let verdict = feed(&r, TimeInterval(second), pos: Int64(second) * 1000, frames: Int64(second) * 25)
            expect(verdict == .wait, "a moving channel is never touched (second \(second))")
            expect(r.isMoving(TimeInterval(second)), "and it is known to move")
        }
        expect(r.stats == TamixAntifreezeStats(), "a moving channel counts nothing")
    }
}

/// 101: 20 s at once and then 10 s every 10 s, silent for up to 10.8 s in
/// between, with the picture always moving.
func test101TheProvidersSilenceIsNotAStop() {
    var r = opened(.ts)
    for second in 1...300 {
        let t = TimeInterval(second)
        let verdict = feed(&r, t, pos: Int64(second) * 1000, frames: Int64(second) * 25,
                           bytes: Int64(second / 11) * 4_000_000)
        expect(verdict == .wait, "silence, second \(second)")
    }
    expect(r.stats.stalls == 0 && r.stats.reloads == 0, "nothing counted: \(r.stats)")
}

/// The same with a burst that only just reaches: VLC's reading thread blocks
/// and its counters stand still while the picture goes on.
func test101TheCountersGoBlindBeforeThePictureStops() {
    var r = opened(.ts)
    for cycle in 0..<6 {
        let base = 1 + cycle * 11
        play(&r, from: base, to: base + 5, data: base)
        for second in (base + 6)...(base + 10) {
            let verdict = feed(&r, TimeInterval(second), pos: Int64(base + 5) * 1000, frames: Int64(base + 5) * 25,
                               bytes: Int64(base) * 100_000)
            expect(verdict == .wait, "blind, not stopped (second \(second))")
            expect(r.isMoving(TimeInterval(second)), "no spinner over a moving picture (second \(second))")
        }
    }
    expect(r.stats.stalls == 0, "no stop counted: \(r.stats)")
}

func testATimestampJumpWithPicturesIsNotAStop() {
    var r = opened()
    play(&r, from: 1, to: 10)
    for second in 11...40 {
        // The time VLC reports stands still, the pictures keep coming.
        let verdict = feed(&r, TimeInterval(second), pos: 10_000, frames: Int64(second) * 25)
        expect(verdict == .wait, "pictures on screen, second \(second)")
    }
    expect(r.stats.stalls == 0, "no stop counted")
}

func testAnAudioOnlyChannelIsJudgedByItsTime() {
    var r = opened()
    for second in 1...30 {
        let verdict = feed(&r, TimeInterval(second), pos: Int64(second) * 1000, frames: 0)
        expect(verdict == .wait, "radio moving, second \(second)")
    }
}

/// A copy this phone cannot decode, or scrambled: VLC plays its sound over
/// black for ever, with its time moving.
func testSoundOverBlackIsNotAChannel() {
    func look(_ r: inout TamixLiveRecovery, _ second: Int, decoded: Int64?, video: Bool) -> TamixLiveVerdict {
        r.look(TamixLiveSample(now: TimeInterval(second), positionMs: Int64(second) * 1000, frames: 0,
                               bytes: Int64(second) * 100_000, decoded: decoded, hasVideo: video))
    }
    var r = opened(.ts)
    for second in 1...8 { expect(look(&r, second, decoded: 0, video: true) == .wait, "second \(second)") }
    expect(look(&r, 9, decoded: 0, video: true) == .dropped, "8 s of sound alone")
    expect(r.pictureless, "it never played")
    expect(r.dropped(9) == .offAir, "another copy, never the same one nor its other format")

    r = opened()
    for second in 1...30 { expect(look(&r, second, decoded: 0, video: false) == .wait, "a radio, second \(second)") }
    r = opened()
    for second in 1...30 { expect(look(&r, second, decoded: nil, video: true) == .wait, "VLC does not say") }
    r = opened()
    for second in 1...30 {
        expect(look(&r, second, decoded: second < 6 ? 0 : 25, video: true) == .wait, "a late key frame, second \(second)")
    }
    expect(!r.pictureless, "it plays")

    // The sound stops as well: the ordinary stop, not this one.
    r = opened()
    _ = look(&r, 1, decoded: 0, video: true)
    for second in 2...6 {
        _ = r.look(TamixLiveSample(now: TimeInterval(second), positionMs: 1000, frames: 0, bytes: 100_000,
                                   decoded: 0, hasVideo: true))
    }
    expect(!r.pictureless, "still, not black")
}

// MARK: - A picture that stops

/// 104: the connection goes silent for good. The cushion is played to its end
/// and only then is the signal opened again.
func test104ADeadConnectionIsReloadedWhenItsCushionIsSpent() {
    var r = opened(.ts)
    // The last bytes came at second 40 and VLC's counters stand still from
    // second 54: the picture lasts about 6 s more.
    play(&r, from: 1, to: 54, data: 40)
    for second in 55...58 {
        let verdict = feed(&r, TimeInterval(second), pos: 54_000, frames: 1350, bytes: 4_000_000)
        expect(verdict == .wait, "the cache still shows pictures (second \(second))")
    }
    expect(feed(&r, 59, pos: 54_000, frames: 1350, bytes: 4_000_000) == .dropped, "its last second, silent for 19 s")
    expect(r.dropped(59) == .reload(after: 0), "the same signal, at once")
    expect(r.reopensAtOnce, "without looking at it first")
    expect(near(r.stats.stalledSeconds, 0) && r.stats.stalls == 1, "one stop, still open: \(r.stats)")
}

func testAShortSilenceWithNoCushionWaitsForTheProvider() {
    var r = opened(.ts)
    // A poor burst: the picture stops 7 s into the silence.
    play(&r, from: 1, to: 11, data: 10)
    expect(still(&r, from: 12, to: 21, data: 10) == nil, "11 s of silence is what providers do")
    expect(still(&r, from: 12, to: 40, data: 10) == 22, "12 s is not")
}

/// 206: the list freezes for 20 s. VLC comes back by itself.
func test206ABriefStopOfAListIsLeftToVlc() {
    var r = opened()
    play(&r, from: 1, to: 50)
    expect(still(&r, from: 51, to: 55) == nil, "5 s: VLC is getting the next piece")
    play(&r, from: 56, to: 60)
    expect(r.stats.reloads == 0 && r.stats.stalls == 1, "one stop, no reload: \(r.stats)")
    expect(near(r.stats.stalledSeconds, 6), "its time: \(r.stats.stalledSeconds)")
}

func testAListThatStaysStoppedIsReloaded() {
    var r = opened()
    play(&r, from: 1, to: 50)
    expect(still(&r, from: 51, to: 80) == 56, "6 s after the last picture")
    expect(!r.isMoving(56), "and it is known to be stopped")
}

func testAFrozenPictureWithSoundIsAStop() {
    for format in [TamixLiveFormat.hls, .ts] {
        var r = opened(format)
        play(&r, from: 1, to: 10)
        var last = 0
        for second in 11...30 where last == 0 {
            // The time goes on (the sound) and so do the bytes.
            if feed(&r, TimeInterval(second), pos: Int64(second) * 1000, frames: 250,
                    bytes: Int64(second) * 100_000) == .dropped { last = second }
        }
        expect(last == 15, "5 s of frozen picture (\(format)): \(last)")
    }
}

func testNothingWaitsForever() {
    var r = opened(.ts)
    play(&r, from: 1, to: 10)
    // Bytes trickle in and no picture comes of them.
    expect(still(&r, from: 11, to: 60) == 41, "6 s blind and 25 s stopped")
}

func testALongGapMeansTheScreenWasAway() {
    var r = opened()
    play(&r, from: 1, to: 10)
    expect(feed(&r, 100, pos: 10_000, frames: 250) == .wait, "after a long gap nothing is concluded")
    expect(feed(&r, 105, pos: 10_000, frames: 250) == .wait, "the count starts from the gap")
    expect(feed(&r, 106, pos: 10_000, frames: 250) == .dropped, "6 s after it")
}

// MARK: - The end of a connection

/// 103 and 205: the provider closes, or a piece fails. VLC says it after its
/// last picture.
func test103AClosedConnectionIsOpenedAgainAtOnce() {
    for format in [TamixLiveFormat.hls, .ts] {
        var r = opened(format)
        play(&r, from: 1, to: 61, data: 44)
        expect(r.dropped(61.2, .closed) == .reload(after: 0), "no wait: the picture has stopped (\(format))")
        r.opened(61.2)
        feed(&r, 62.2, pos: 100, frames: 10)
        feed(&r, 63.2, pos: 1100, frames: 35)
        expect(r.stats.stalls == 1 && near(r.stats.stalledSeconds, 1), "one stop of 1 s: \(r.stats)")
    }
}

func testThreeReloadsThenTheSignalIsGivenUp() {
    var r = opened()
    play(&r, from: 1, to: 3)
    expect(r.dropped(4) == .reload(after: 0), "attempt 1: at once")
    expect(r.reopensAtOnce, "the first one trusts the address")
    expect(r.dropped(5) == .reload(after: 1), "attempt 2: 1 s")
    expect(!r.reopensAtOnce, "the next ones look at it")
    expect(r.dropped(6) == .reload(after: 3), "attempt 3: 3 s")
    expect(r.dropped(7) == .giveUp, "given up after 3 reloads")
    expect(r.dropped(8) == .giveUp, "and it stays there until the budget returns")
    expect(r.stats.reloads == 3 && r.stats.switches == 2, "counted: \(r.stats)")
    r.refill()
    expect(r.dropped(9) == .reload(after: 0), "the viewer asking again refills it")
}

/// 105: the provider is out for 15 s and answers 503 meanwhile.
func test105AProviderThatRestartsIsWaitedFor() {
    var r = opened(.ts)
    play(&r, from: 1, to: 70, data: 50)
    expect(r.dropped(70, .refused(503)) == .reload(after: 0), "it was playing: a 503 may pass")
    expect(r.dropped(71, .refused(503)) == .reload(after: 1), "again")
    expect(r.dropped(74, .refused(404)) == .giveUp, "a 404 does not")
}

/// 402: refused before any picture.
func test402ARefusalIsNotReloaded() {
    for status in [404, 407, 500, 503] {
        var r = opened()
        expect(r.dropped(0.2, .refused(status)) == .giveUp, "HTTP \(status)")
        expect(r.reloads == 0 && r.stats.reloads == 0, "no reload spent")
        expect(r.stats.switches == 1, "counted as given up")
    }
}

/// 302: 15 s of black sent at once, and closed.
func test302AFillerIsNotReloaded() {
    var r = opened(.ts)
    play(&r, from: 1, to: 16, data: 2)
    expect(r.dropped(16.2, .closed) == .offAir, "the filler is the provider saying no")
    expect(r.stats.reloads == 0, "no reload spent")
    // A real channel cut 45 s in, after sending all along.
    var real = opened(.ts)
    play(&real, from: 1, to: 58, data: 41)
    expect(real.dropped(58.2, .closed) == .reload(after: 0), "a channel is not a filler")
}

/// 403: it connects and never sends anything.
func test403ASilentSignalIsGivenUpWithoutReloads() {
    var r = opened(.ts)
    for second in 1...9 {
        expect(feed(&r, TimeInterval(second), pos: -1, frames: 0, bytes: 0) == .wait, "second \(second)")
    }
    expect(feed(&r, 10, pos: -1, frames: 0, bytes: 0) == .dropped, "10 s without a byte")
    expect(r.dropped(10) == .giveUp, "the same one again would be 10 s more")
    expect(r.stats.reloads == 0 && r.stats.stalls == 0, "it never played: \(r.stats)")
}

func testBytesBuyASlowStartUntilTwentySeconds() {
    var r = opened()
    for second in 1...19 {
        let verdict = feed(&r, TimeInterval(second), pos: -1, frames: 0, bytes: Int64(second) * 100_000)
        expect(verdict == .wait, "bytes arriving, second \(second)")
    }
    expect(feed(&r, 20, pos: -1, frames: 0, bytes: 2_000_000) == .dropped, "20 s without a picture")
}

func testOnlyTheWebAnswersWhenThereIsAnotherSignal() {
    expect(TamixLiveRecovery.escalation(failover: true, alreadyAsked: false) == .askWeb, "another signal: ask the web")
    expect(TamixLiveRecovery.escalation(failover: true, alreadyAsked: true) == .retryAlone, "asked already: retry alone")
    expect(TamixLiveRecovery.escalation(failover: false, alreadyAsked: false) == .retryAlone, "a single signal: retry alone")
}

// MARK: - Budget

func spendTwoReloads() -> TamixLiveRecovery {
    var r = opened()
    play(&r, from: 1, to: 3)
    _ = r.dropped(4)
    _ = r.dropped(5)
    r.opened(100)
    return r
}

func testBudgetReturnsAfter30SecondsOfPlaying() {
    var r = spendTwoReloads()
    play(&r, from: 101, to: 130)
    expect(r.reloads == 2, "29 s of playing is not enough")
    expect(!r.consumeRefill(), "no refill yet")
    play(&r, from: 131, to: 131)
    expect(r.reloads == 0, "30 s of playing: the budget is back")
    expect(r.consumeRefill(), "the caller is told once")
    expect(!r.consumeRefill(), "and only once")
    expect(r.dropped(132) == .reload(after: 0), "the next cut starts from the first wait again")
}

func testAStopInsideRestartsTheThirtySeconds() {
    var r = spendTwoReloads()
    play(&r, from: 101, to: 120)
    _ = still(&r, from: 121, to: 123)
    play(&r, from: 124, to: 153)
    expect(r.reloads == 2, "a stop in the middle: 29 s since it moved again")
    play(&r, from: 154, to: 154)
    expect(r.reloads == 0, "30 s since it moved again")
}

func testFaultCountersAreSummedOverReloads() {
    var r = opened()
    for second in 1...3 { feed(&r, TimeInterval(second), pos: Int64(second) * 1000, lost: 0, corrupted: 0, breaks: 0) }
    feed(&r, 4, pos: 4000, lost: 5, corrupted: 2, breaks: 1)
    feed(&r, 5, pos: 5000, lost: 7, corrupted: 2, breaks: 1)
    expect(r.stats.lostPictures == 7, "lost: \(r.stats.lostPictures)")
    expect(r.stats.corruptedPackets == 2, "corrupted: \(r.stats.corruptedPackets)")
    expect(r.stats.discontinuities == 1, "discontinuities: \(r.stats.discontinuities)")
    // A reload: VLC's counters start from zero again.
    r.opened(10)
    feed(&r, 11, pos: 100, lost: 1)
    feed(&r, 12, pos: 1100, lost: 3)
    expect(r.stats.lostPictures == 9, "a new connection adds to the total: \(r.stats.lostPictures)")
    feed(&r, 13, pos: 2100)
    expect(r.stats.lostPictures == 9, "unknown counters add nothing")
}

// MARK: - Before opening it

func address(_ text: String) -> URL { URL(string: text)! }

func list(from first: Int, pieces: Int, end: Bool = false, seconds: Int = 10) -> String {
    var text = "#EXTM3U\r\n#EXT-X-VERSION:3\r\n#EXT-X-TARGETDURATION:\(seconds)\r\n#EXT-X-MEDIA-SEQUENCE:\(first)\r\n"
    for piece in first..<(first + pieces) { text += "#EXTINF:\(seconds).000,\r\n/hls/\(piece).ts\r\n" }
    return end ? text + "#EXT-X-ENDLIST\r\n" : text
}

func testTheFormatOfAnAddress() {
    expect(TamixLiveFormat.of(address("http://tv.example/live/u/p/7.m3u8")) == .hls, "a list")
    expect(TamixLiveFormat.of(address("http://tv.example/live/u/p/7.M3U8?token=a.ts")) == .hls, "whatever its query")
    expect(TamixLiveFormat.of(address("http://tv.example/live/u/p/7.ts")) == .ts, "one connection")
    expect(TamixLiveFormat.of(address("http://tv.example/u/p/7")) == .ts, "no extension: panels send .ts")
}

func testTheOptionsVlcGets() {
    for format in [TamixLiveFormat.hls, .ts] {
        expect(!format.options.contains { $0.contains("http-continuous") }, "0.40.3: it breaks the counters")
        expect(format.options.filter { $0.hasPrefix(":network-caching=") }.count == 1, "one cache")
    }
    expect(TamixLiveFormat.hls.blindSeconds == 0, "a list has nothing blind")
    expect(TamixLiveFormat.ts.options.contains(":network-caching=\(Int(TamixLiveFormat.ts.blindSeconds * 1000))"),
           "one connection is blind for as long as its cache")
}

func testReadingAList() {
    let live = TamixHlsList(list(from: 40, pieces: 6))
    expect(live?.segments == 6 && live?.edge == 46 && live?.targetSeconds == 10, "read: \(String(describing: live))")
    expect(live?.offAir == false, "on the air")
    // 301: the filler.
    expect(TamixHlsList(list(from: 0, pieces: 1, end: true, seconds: 15))?.offAir == true, "15 s that finish: filler")
    expect(TamixHlsList(list(from: 0, pieces: 360, end: true))?.offAir == false, "an hour that finishes: a programme")
    expect(TamixHlsList(list(from: 0, pieces: 0))?.offAir == false, "nothing yet: it may be starting")
    let master = TamixHlsList("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\n720.m3u8\n#EXT-X-ENDLIST\n")
    expect(master?.master == true && master?.offAir == false, "a list of lists says nothing of the channel")
    expect(TamixHlsList("\u{FEFF}#EXTM3U\n#EXTINF:10,\na.ts\n")?.segments == 1, "with a byte order mark")
    expect(TamixHlsList("<html>#EXTM3U</html>") == nil, "not a list")
    expect(TamixHlsList("") == nil, "nothing")
}

/// 401: many channels lead to the same dead server.
func test401ADeadServerIsRememberedForTenMinutes() {
    var memory = TamixSignalMemory()
    let dead = address("http://dead.example:8080/live/play/tokenA/1")
    expect(!memory.isDeadServer(dead, 0), "unknown")
    memory.serverIsDead(dead, 0)
    expect(memory.isDeadServer(address("http://DEAD.example:8080/other/2.ts"), 5), "another channel, the same server")
    expect(!memory.isDeadServer(address("http://dead.example/other"), 5), "another port is another server")
    expect(memory.isDeadServer(dead, 599) && !memory.isDeadServer(dead, 600), "ten minutes")
    memory.serverIsDead(dead, 700)
    memory.serverAnswers(dead)
    expect(!memory.isDeadServer(dead, 701), "it answered: forgotten")
    memory.serverIsDead(dead, 700)
    memory.forget()
    expect(!memory.isDeadServer(dead, 701), "the viewer asked again: looked at again")
    expect(TamixSignalMemory.server(address("https://a.example/x")) == "a.example:443", "the port of https")
}

func testAChannelOffTheAirIsSoInBothFormats() {
    var memory = TamixSignalMemory()
    memory.channelIsOffAir(address("http://tv.example/live/u/p/7.m3u8"), 0)
    expect(memory.isOffAir(address("http://tv.example/live/u/p/7.ts"), 1), "its .ts is the same filler")
    expect(!memory.isOffAir(address("http://tv.example/live/u/p/8.ts"), 1), "another channel is not")
    expect(!memory.isOffAir(address("http://tv.example/live/u/p/7.ts"), 60), "for a minute")
}

func testAListThatStopsGrowingIsFrozen() {
    var memory = TamixSignalMemory()
    let channel = address("http://tv.example/live/u/p/7.m3u8")
    let first = TamixHlsList(list(from: 40, pieces: 6))!, next = TamixHlsList(list(from: 41, pieces: 6))!
    expect(!memory.isFrozen(channel, first, 0), "first look")
    expect(!memory.isFrozen(channel, first, 29), "20 s of a frozen list is an outage that passes")
    expect(memory.isFrozen(channel, first, 30), "three pieces late: frozen")
    expect(!memory.isFrozen(channel, next, 31), "it grew")
    expect(!memory.isFrozen(channel, next, 60), "and the count starts again")
    expect(!memory.isFrozen(address("http://tv.example/live/u/p/8.m3u8"), next, 90), "another channel")
}

testHealthyChannelIsLeftAlone()
test101TheProvidersSilenceIsNotAStop()
test101TheCountersGoBlindBeforeThePictureStops()
testATimestampJumpWithPicturesIsNotAStop()
testAnAudioOnlyChannelIsJudgedByItsTime()
testSoundOverBlackIsNotAChannel()
test104ADeadConnectionIsReloadedWhenItsCushionIsSpent()
testAShortSilenceWithNoCushionWaitsForTheProvider()
test206ABriefStopOfAListIsLeftToVlc()
testAListThatStaysStoppedIsReloaded()
testAFrozenPictureWithSoundIsAStop()
testNothingWaitsForever()
testALongGapMeansTheScreenWasAway()
test103AClosedConnectionIsOpenedAgainAtOnce()
testThreeReloadsThenTheSignalIsGivenUp()
test105AProviderThatRestartsIsWaitedFor()
test402ARefusalIsNotReloaded()
test302AFillerIsNotReloaded()
test403ASilentSignalIsGivenUpWithoutReloads()
testBytesBuyASlowStartUntilTwentySeconds()
testOnlyTheWebAnswersWhenThereIsAnotherSignal()
testBudgetReturnsAfter30SecondsOfPlaying()
testAStopInsideRestartsTheThirtySeconds()
testFaultCountersAreSummedOverReloads()
testTheFormatOfAnAddress()
testTheOptionsVlcGets()
testReadingAList()
test401ADeadServerIsRememberedForTenMinutes()
testAChannelOffTheAirIsSoInBothFormats()
testAListThatStopsGrowingIsFrozen()

// MARK: - Picture in Picture

func testPipSizeKeepsTheShapeAndNeverGrows() {
    var size = TamixPipRules.targetSize(sourceWidth: 1920, sourceHeight: 1080)
    expect(size.width == 1280 && size.height == 720, "1080p is brought to 1280x720: \(size)")
    size = TamixPipRules.targetSize(sourceWidth: 1280, sourceHeight: 720)
    expect(size.width == 1280 && size.height == 720, "720p is left: \(size)")
    size = TamixPipRules.targetSize(sourceWidth: 640, sourceHeight: 360)
    expect(size.width == 640 && size.height == 360, "a small picture does not grow: \(size)")
    size = TamixPipRules.targetSize(sourceWidth: 3840, sourceHeight: 2160)
    expect(size.width == 1280 && size.height == 720, "4K is brought down: \(size)")
    size = TamixPipRules.targetSize(sourceWidth: 720, sourceHeight: 576)
    expect(size.width == 720 && size.height == 576, "SD is left: \(size)")
}

func testPipSizeIsEvenAndHasAFloor() {
    var size = TamixPipRules.targetSize(sourceWidth: 1281, sourceHeight: 721)
    expect(size.width % 2 == 0 && size.height % 2 == 0, "even sides: \(size)")
    size = TamixPipRules.targetSize(sourceWidth: 1919, sourceHeight: 1079)
    expect(size.width % 2 == 0 && size.height % 2 == 0, "even sides after scaling: \(size)")
    size = TamixPipRules.targetSize(sourceWidth: 4, sourceHeight: 2)
    expect(size.width >= TamixPipRules.minSide && size.height >= TamixPipRules.minSide, "a floor: \(size)")
    // A picture taller than wide keeps its shape.
    size = TamixPipRules.targetSize(sourceWidth: 1500, sourceHeight: 3000)
    expect(size.width == 1280 && size.height == 2560, "portrait: \(size)")
}

func testPipSizeWhenTheSourceIsUnknown() {
    let size = TamixPipRules.targetSize(sourceWidth: 0, sourceHeight: 0)
    expect(size.width == 1280 && size.height == 720, "16:9 until the size is known: \(size)")
    let other = TamixPipRules.targetSize(sourceWidth: 0, sourceHeight: 100, maxWidth: 640)
    expect(other.width == 640 && other.height == 360, "own limit: \(other)")
}

func testTheAntifreezeSeesTheRightPictureCounter() {
    expect(TamixPipRules.frames(render: .normal, vlc: 120, delivered: 5) == 120, "normal: VLC's")
    expect(TamixPipRules.frames(render: .normal, vlc: nil, delivered: 5) == nil, "normal: VLC says nothing")
    expect(TamixPipRules.frames(render: .pip, vlc: 0, delivered: 77) == 77, "PiP: the ones handed over")
    expect(TamixPipRules.frames(render: .pip, vlc: nil, delivered: 0) == 0, "PiP: none yet")
}

/// A live channel in the PiP mode whose counter moves is never read as a stop.
func testAMovingPipCounterKeepsTheAntifreezeQuiet() {
    var r = opened(.ts)
    var delivered: Int64 = 0
    for t in 1...12 {
        delivered += 25
        let frames = TamixPipRules.frames(render: .pip, vlc: 0, delivered: delivered)
        let verdict = feed(&r, TimeInterval(t), pos: Int64(t) * 1000, frames: frames, bytes: Int64(t) * 400_000)
        expect(verdict == .wait, "second \(t): \(verdict)")
    }
}

func testWhatThePipWindowAsksOfALiveChannel() {
    expect(TamixPipRules.playback(setPlaying: false, live: true, active: true) == .stopLive, "pause stops live")
    expect(TamixPipRules.playback(setPlaying: true, live: true, active: false) == .restartLive, "play opens it")
    expect(TamixPipRules.playback(setPlaying: true, live: true, active: true) == .none, "already playing")
    expect(TamixPipRules.playback(setPlaying: false, live: true, active: false) == .none, "already stopped")
}

func testWhatThePipWindowAsksOfAFilm() {
    expect(TamixPipRules.playback(setPlaying: false, live: false, active: true) == .pause, "pause")
    expect(TamixPipRules.playback(setPlaying: true, live: false, active: true) == .resume, "resume")
    expect(TamixPipRules.playback(setPlaying: true, live: false, active: false) == .resume, "resume when paused")
}

func testSkippingInTheWindowStaysInsideTheFilm() {
    expect(TamixPipRules.skipTarget(positionMs: 60_000, durationMs: 600_000, deltaMs: 10_000) == 70_000, "forward")
    expect(TamixPipRules.skipTarget(positionMs: 60_000, durationMs: 600_000, deltaMs: -10_000) == 50_000, "back")
    expect(TamixPipRules.skipTarget(positionMs: 5_000, durationMs: 600_000, deltaMs: -10_000) == 0, "not before the start")
    expect(TamixPipRules.skipTarget(positionMs: 599_000, durationMs: 600_000, deltaMs: 10_000) == 598_000, "not past the end")
    expect(TamixPipRules.skipTarget(positionMs: 5_000, durationMs: -1, deltaMs: 10_000) == 15_000, "unknown length")
    expect(TamixPipRules.skipTarget(positionMs: 1_000, durationMs: -1, deltaMs: -10_000) == 0, "unknown length, start")
}

func testWhenPipIsOfferedAndStartedAndKept() {
    expect(TamixPipRules.shouldOffer(systemSupported: true, bridgeAvailable: true), "offered")
    expect(!TamixPipRules.shouldOffer(systemSupported: false, bridgeAvailable: true), "iOS says no")
    expect(!TamixPipRules.shouldOffer(systemSupported: true, bridgeAvailable: false), "no player from libvlc")
    expect(TamixPipRules.shouldStartOnLeave(render: .pip, playing: true, alreadyActive: false), "starts on leaving")
    expect(!TamixPipRules.shouldStartOnLeave(render: .normal, playing: true, alreadyActive: false), "normal render: never")
    expect(!TamixPipRules.shouldStartOnLeave(render: .pip, playing: false, alreadyActive: false), "nothing playing")
    expect(!TamixPipRules.shouldStartOnLeave(render: .pip, playing: true, alreadyActive: true), "already open")
    expect(TamixPipRules.closesInBackground(pipActive: false), "without a window the connection goes")
    expect(!TamixPipRules.closesInBackground(pipActive: true), "with a window it stays")
}

func testHowAPipWindowEnds() {
    expect(TamixPipRules.exit(restoreAsked: true) == .restore, "tapped: back to the app")
    expect(TamixPipRules.exit(restoreAsked: false) == .closed, "closed: the player closes")
}

func testThePipWindowOpensByTheGestureOnlyWhileTheNormalPicturePlays() {
    expect(TamixPipRules.shouldArm(supported: true, render: .normal, playing: true, blocked: false), "armed")
    expect(!TamixPipRules.shouldArm(supported: false, render: .normal, playing: true, blocked: false), "no PiP here")
    expect(!TamixPipRules.shouldArm(supported: true, render: .pip, playing: true, blocked: false), "already PiP")
    expect(!TamixPipRules.shouldArm(supported: true, render: .normal, playing: false, blocked: false), "nothing plays")
    expect(!TamixPipRules.shouldArm(supported: true, render: .normal, playing: true, blocked: true), "a change is on its way")
    expect(TamixPipRules.switchesOnStart(render: .normal, armed: true), "the gesture moves the stream")
    expect(!TamixPipRules.switchesOnStart(render: .pip, armed: false), "the button already moved it")
    expect(!TamixPipRules.switchesOnStart(render: .normal, armed: false), "not armed: nothing to move")
}

func testAWindowStillOpeningKeepsTheStreamInTheBackground() {
    expect(!TamixPipRules.closesInBackground(pipActive: false, pipStarting: true), "opening: kept")
    expect(!TamixPipRules.closesInBackground(pipActive: true, pipStarting: false), "open: kept")
    expect(TamixPipRules.closesInBackground(pipActive: false, pipStarting: false), "neither: closed")
}

func testTheWaitingPicturesHaveTheShapeOfTheVideo() {
    var size = TamixPipRules.placeholderSize(ratio: 16.0 / 9.0)
    expect(size.width == 160 && size.height == 90, "16:9 \(size)")
    size = TamixPipRules.placeholderSize(ratio: 4.0 / 3.0)
    expect(size.width == 160 && size.height == 120, "4:3 \(size)")
    size = TamixPipRules.placeholderSize(ratio: 0)
    expect(size.width == 160 && size.height == 90, "unknown: 16:9 \(size)")
    size = TamixPipRules.placeholderSize(ratio: .nan)
    expect(size.width == 160 && size.height == 90, "nonsense: 16:9 \(size)")
    size = TamixPipRules.placeholderSize(ratio: 2.39)
    expect(size.height % 2 == 0 && size.height >= TamixPipRules.minSide, "even, floored \(size)")
}

// MARK: - Signals

func channelSignal(_ id: String, _ label: String = "Señal", detail: String = "", active: Bool = false) -> TamixSignal {
    TamixSignal(id: id, label: label, detail: detail, active: active)
}

func testTheSignalButtonNeedsTwoLiveSignals() {
    let two = [channelSignal("a", active: true), channelSignal("b")]
    expect(TamixSignalRules.offers(live: true, two), "two signals")
    expect(!TamixSignalRules.offers(live: false, two), "films have none")
    expect(!TamixSignalRules.offers(live: true, [channelSignal("a", active: true)]), "one is no choice")
    expect(!TamixSignalRules.offers(live: true, []), "none")
    expect(!TamixSignalRules.offers(live: true, [channelSignal("a"), channelSignal(" ", "x"), channelSignal("c", " ")]),
           "entries without id or label do not count")
}

func testPickingASignalAsksOnlyForAnotherOne() {
    let list = [channelSignal("a", active: true), channelSignal("b"), channelSignal("c")]
    expect(TamixSignalRules.pick("b", in: list) == "b", "another one")
    expect(TamixSignalRules.pick("a", in: list) == nil, "the active one: nothing to ask")
    expect(TamixSignalRules.pick("z", in: list) == nil, "not in the list")
}

func testTheSecondLineOfASignal() {
    expect(TamixSignalRules.detail(channelSignal("a", detail: "ES | Deportes")) == "ES | Deportes", "shown")
    expect(TamixSignalRules.detail(channelSignal("a", detail: "  ")) == nil, "nothing to say")
}

func testWhyASignalWasGivenUp() {
    expect(TamixSignalRules.failureReason(everPlayed: false) == "empty", "never showed a picture")
    expect(TamixSignalRules.failureReason(everPlayed: true) == "cut", "played, then dropped")
}

testPipSizeKeepsTheShapeAndNeverGrows()
testPipSizeIsEvenAndHasAFloor()
testPipSizeWhenTheSourceIsUnknown()
testTheAntifreezeSeesTheRightPictureCounter()
testAMovingPipCounterKeepsTheAntifreezeQuiet()
testWhatThePipWindowAsksOfALiveChannel()
testWhatThePipWindowAsksOfAFilm()
testSkippingInTheWindowStaysInsideTheFilm()
testWhenPipIsOfferedAndStartedAndKept()
testHowAPipWindowEnds()
testThePipWindowOpensByTheGestureOnlyWhileTheNormalPicturePlays()
testAWindowStillOpeningKeepsTheStreamInTheBackground()
testTheWaitingPicturesHaveTheShapeOfTheVideo()
testTheSignalButtonNeedsTwoLiveSignals()
testPickingASignalAsksOnlyForAnotherOne()
testTheSecondLineOfASignal()
testWhyASignalWasGivenUp()

print("\(checks) checks, \(failures) failed")
exit(failures == 0 ? 0 : 1)
