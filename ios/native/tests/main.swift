// Checks of the live antifreeze (TamixLiveRecovery), which is Foundation only.
// They live in a subfolder because prepare.rb adds every *.swift of this
// folder to the app. On a Mac (or any Swift toolchain), from this folder:
//
//   swiftc -swift-version 5 -o /tmp/tamix-recovery TamixSignalClock.swift tests/main.swift && /tmp/tamix-recovery
//
// Exit code 0 when everything holds. Same scenarios as Android's
// TamixSignalWatchdogTest and the web's live-signal-watchdog spec.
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
func opened(at start: TimeInterval = 0) -> TamixLiveRecovery {
    var recovery = TamixLiveRecovery()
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
func play(_ recovery: inout TamixLiveRecovery, from: Int, to: Int, frames: Bool = false) {
    for second in from...to {
        feed(&recovery, TimeInterval(second), pos: Int64(second) * 1000,
             frames: frames ? Int64(second) * 25 : nil)
    }
}

// MARK: - Levels

func testHealthyChannelIsLeftAlone() {
    var r = opened()
    for second in 1...40 {
        let verdict = feed(&r, TimeInterval(second), pos: Int64(second) * 1000, frames: Int64(second) * 25)
        expect(verdict == .wait, "a moving channel is never touched (second \(second))")
    }
    expect(r.stats == TamixAntifreezeStats(), "a moving channel counts nothing")
}

func testLevelsOneTwoThree() {
    var r = opened()
    play(&r, from: 1, to: 3)
    // Still from second 3 (last move).
    expect(feed(&r, 4, pos: 3000) == .wait, "N1: 1 s of stop does nothing")
    expect(feed(&r, 5, pos: 3000) == .push, "N2: the nudge at 2 s")
    expect(feed(&r, 6, pos: 3000) == .wait, "N2 only once per stop (3 s)")
    expect(feed(&r, 7, pos: 3000) == .wait, "still waiting at 4 s")
    expect(feed(&r, 8, pos: 3000) == .dropped, "N3: reload at 5 s")
    expect(r.stats.pushes == 1, "one push")
    expect(r.stats.stalls == 1, "one stall")
    expect(r.reloads == 0, "the verdict alone spends nothing")
    expect(r.dropped(8) == .reload(after: 0.5), "first reload after 0.5 s")
    expect(r.reloads == 1, "one reload spent")
    // The signal is back after the reload; the stop lasted from second 3 to 10.5.
    r.opened(8.5)
    feed(&r, 9.5, pos: -1)
    feed(&r, 10.5, pos: 100)
    expect(r.stats.stalls == 1, "reloading a stop is the same stall")
    expect(near(r.stats.stalledSeconds, 7.5), "stalled time counted: \(r.stats.stalledSeconds)")
}

func testASecondStopOnTheSameConnectionIsNudgedAgain() {
    var r = opened()
    play(&r, from: 1, to: 3)
    feed(&r, 4, pos: 3000)
    expect(feed(&r, 5, pos: 3000) == .push, "first stop nudged")
    feed(&r, 6, pos: 4000)
    feed(&r, 7, pos: 5000)
    feed(&r, 8, pos: 5000)
    expect(feed(&r, 9, pos: 5000) == .push, "second stop nudged too")
    expect(r.stats.stalls == 2 && r.stats.pushes == 2, "two stalls, two pushes")
}

func testServerClosingOrErrorIsAStopNotAnEnd() {
    var r = opened()
    expect(r.dropped(3) == .reload(after: 0.5), "ended/error before any picture: reload")
    expect(r.stats.stalls == 0, "nothing played yet: not a stall")
    var played = opened()
    play(&played, from: 1, to: 5)
    expect(played.dropped(5.2) == .reload(after: 0.5), "ended after playing: reload")
    expect(played.stats.stalls == 1, "after playing it is a stall")
    played.finish(7)
    expect(near(played.stats.stalledSeconds, 1.8), "finish closes the stall: \(played.stats.stalledSeconds)")
}

func testThreeReloadsThenTheSignalIsGivenUp() {
    var r = opened()
    play(&r, from: 1, to: 3)
    expect(r.dropped(4) == .reload(after: 0.5), "attempt 1: 0.5 s")
    expect(r.dropped(5) == .reload(after: 1), "attempt 2: 1 s")
    expect(r.dropped(6) == .reload(after: 2), "attempt 3: 2 s")
    expect(r.dropped(7) == .switchSignal, "level 4 after 3 reloads")
    expect(r.dropped(8) == .switchSignal, "and it stays there until the budget returns")
    expect(r.stats.reloads == 3 && r.stats.switches == 2, "counted: \(r.stats)")
    r.refill()
    expect(r.dropped(9) == .reload(after: 0.5), "the viewer asking again refills it")
}

func testAnExplicitRefusalGoesStraightToLevelFour() {
    var r = opened()
    play(&r, from: 1, to: 3)
    expect(r.refused(4) == .switchSignal, "a 404 is not reloaded")
    expect(r.reloads == 0 && r.stats.reloads == 0, "no reload spent")
    expect(r.stats.switches == 1, "counted as level 4")
    var fresh = opened()
    expect(fresh.refused(1) == .switchSignal, "also before the first picture")
}

func testOnlyTheWebAnswersLevelFourWhenThereIsAnotherSignal() {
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
    feed(&r, 131, pos: 131_000)
    expect(r.reloads == 0, "30 s of playing: the budget is back")
    expect(r.consumeRefill(), "the caller is told once")
    expect(!r.consumeRefill(), "and only once")
    expect(r.dropped(132) == .reload(after: 0.5), "the next cut starts from 0.5 s again")
}

func testAStopInsideRestartsTheThirtySeconds() {
    var r = spendTwoReloads()
    play(&r, from: 101, to: 120)
    for second in 121...123 { feed(&r, TimeInterval(second), pos: 120_000) }
    play(&r, from: 124, to: 150)
    expect(r.reloads == 2, "a stop in the middle: not refilled at second 150")
    play(&r, from: 151, to: 153)
    expect(r.reloads == 2, "29 s since it moved again")
    play(&r, from: 154, to: 154)
    expect(r.reloads == 0, "30 s since it moved again")
}

// MARK: - Detection

func testBeforeTheFirstPicture() {
    var r = opened()
    for second in 1...6 {
        expect(feed(&r, TimeInterval(second), pos: -1) == .wait, "no picture yet, second \(second)")
    }
    expect(feed(&r, 7, pos: -1) == .dropped, "7 s without a picture: reload")
    expect(r.dropped(7) == .reload(after: 0.5), "the one reload before the first picture")
    // Opens again at 7.5 s; a second silent start gets 2 s.
    r.opened(7.5)
    expect(feed(&r, 8.5, pos: -1) == .wait, "1 s into the second try")
    expect(feed(&r, 9.5, pos: -1) == .dropped, "2 s of silence: given up (10 s in all)")
    expect(r.dropped(9.5) == .switchSignal, "no second reload before the first picture")
    expect(r.stats.switches == 1 && r.stats.reloads == 1, "counted: \(r.stats)")
}

func testASecondTryThatDelivers() {
    var r = opened()
    _ = r.dropped(7)
    r.opened(7.5)
    expect(feed(&r, 8.5, pos: -1, frames: 0, bytes: 1000) == .wait, "first look of the second try")
    expect(feed(&r, 9.5, pos: -1, frames: 0, bytes: 90_000) == .wait, "bytes arrive: the cache is filling")
    expect(feed(&r, 11.5, pos: -1, frames: 0, bytes: 400_000) == .wait, "and keeps filling")
}

func testBytesBuyASlowStartUntilTwentySeconds() {
    var r = opened()
    for second in 1...19 {
        let verdict = feed(&r, TimeInterval(second), pos: -1, frames: 0, bytes: Int64(second) * 100_000)
        expect(verdict == .wait, "bytes arriving, second \(second)")
    }
    expect(feed(&r, 20, pos: -1, frames: 0, bytes: 2_000_000) == .dropped, "20 s without a picture: reload anyway")
}

func testFrozenPictureWithSoundIsAStop() {
    var r = opened()
    play(&r, from: 1, to: 10, frames: true)
    // Time goes on (the sound), pictures stop at 250.
    expect(feed(&r, 11, pos: 11_000, frames: 250) == .wait, "1 s of frozen picture")
    expect(feed(&r, 12, pos: 12_000, frames: 250) == .push, "2 s of frozen picture: nudge")
    expect(feed(&r, 13, pos: 13_000, frames: 250) == .wait, "3 s")
    expect(feed(&r, 14, pos: 14_000, frames: 250) == .wait, "4 s")
    expect(feed(&r, 15, pos: 15_000, frames: 250) == .dropped, "5 s of frozen picture: reload")
}

func testATimestampJumpWithPicturesIsNotAStop() {
    var r = opened()
    play(&r, from: 1, to: 10, frames: true)
    for second in 11...40 {
        // The time VLC reports stands still, the pictures keep coming.
        let verdict = feed(&r, TimeInterval(second), pos: 10_000, frames: Int64(second) * 25)
        expect(verdict == .wait, "pictures on screen, second \(second)")
    }
    expect(r.stats.stalls == 0, "no stall counted")
}

func testWithoutPictureCountersBytesCarryTheProof() {
    var r = opened()
    play(&r, from: 1, to: 10)
    for second in 11...20 {
        let verdict = feed(&r, TimeInterval(second), pos: 10_000, bytes: Int64(second) * 100_000)
        expect(verdict == .wait, "VLC counts no pictures but bytes arrive, second \(second)")
    }
}

func testAStopWithDataArrivingIsVlcRefillingAndIsLeftAlone() {
    var r = opened()
    for second in 1...10 {
        feed(&r, TimeInterval(second), pos: Int64(second) * 1000, frames: 0, bytes: Int64(second) * 100_000)
    }
    // Everything stops at 10 s but the bytes keep coming: VLC refilling its cache.
    for second in 11...29 {
        let verdict = feed(&r, TimeInterval(second), pos: 10_000, frames: 0, bytes: Int64(second) * 100_000)
        expect(verdict != .dropped, "no reload while the cache refills (second \(second))")
    }
    expect(feed(&r, 30, pos: 10_000, frames: 0, bytes: 3_000_000) == .dropped,
           "stuck after the cache's 10 s plus the margin of 10 s")
}

func testARefillThatEndsNeverReloaded() {
    var r = opened()
    for second in 1...10 {
        feed(&r, TimeInterval(second), pos: Int64(second) * 1000, frames: Int64(second) * 25,
             bytes: Int64(second) * 100_000)
    }
    for second in 11...18 {
        let verdict = feed(&r, TimeInterval(second), pos: 10_000, frames: 250, bytes: Int64(second) * 100_000)
        expect(verdict != .dropped, "refilling, second \(second)")
    }
    expect(feed(&r, 19, pos: 11_000, frames: 275, bytes: 1_900_000) == .wait, "it plays again by itself")
    expect(r.stats.reloads == 0, "no reload was made")
}

func testWhenTheDataStopsToo() {
    var r = opened()
    for second in 1...10 {
        feed(&r, TimeInterval(second), pos: Int64(second) * 1000, frames: 0, bytes: Int64(second) * 100_000)
    }
    // The last bytes came at second 10.
    for second in 11...14 {
        let verdict = feed(&r, TimeInterval(second), pos: 10_000, frames: 0, bytes: 1_000_000)
        expect(verdict != .dropped, "4 s without data is not yet a reload (second \(second))")
    }
    expect(feed(&r, 15, pos: 10_000, frames: 0, bytes: 1_000_000) == .dropped, "5 s without data or picture: reload")
}

func testAFrozenPictureWithSoundAndDataIsStillAStop() {
    var r = opened()
    for second in 1...10 {
        feed(&r, TimeInterval(second), pos: Int64(second) * 1000, frames: Int64(second) * 25,
             bytes: Int64(second) * 100_000)
    }
    var last = TamixLiveVerdict.wait
    for second in 11...15 {
        last = feed(&r, TimeInterval(second), pos: Int64(second) * 1000, frames: 250,
                    bytes: Int64(second) * 100_000)
    }
    expect(last == .dropped, "the time goes on, the picture does not: 5 s")
}

func testAnAudioOnlyChannelIsJudgedByItsTime() {
    var r = opened()
    for second in 1...30 {
        let verdict = feed(&r, TimeInterval(second), pos: Int64(second) * 1000, frames: 0)
        expect(verdict == .wait, "radio moving, second \(second)")
    }
}

func testALongGapMeansTheScreenWasAway() {
    var r = opened()
    play(&r, from: 1, to: 10)
    expect(feed(&r, 100, pos: 10_000) == .wait, "after a long gap nothing is concluded")
    expect(feed(&r, 101, pos: 10_000) == .wait, "1 s after it")
    expect(feed(&r, 102, pos: 10_000) == .push, "the count starts from the gap")
}

func testTheFirstReloadAsksForASmallCacheAndTheNextOpeningTheFullOne() {
    var r = opened()
    play(&r, from: 1, to: 3)
    expect(r.cachingMs == 10_000, "playing: the full level")
    expect(r.dropped(4) == .reload(after: 0.5), "the first reload of the series")
    expect(r.cachingMs == 10_000, "reloads keep the full level so the next gap is covered: \(r.cachingMs)")
    r.opened(4.5)
    expect(r.cachingMs == 10_000, "once it opened, the next opening is the full level")
    expect(r.dropped(5) == .reload(after: 1), "a second reload")
    expect(r.cachingMs == 15_000, "the second reload (and the raised level) ask for the full level: \(r.cachingMs)")
    var start = opened()
    expect(start.dropped(7) == .reload(after: 0.5), "the reload before any picture")
    expect(start.cachingMs == 10_000, "it keeps the full level")
}

// MARK: - Telemetry

func testBufferingAfterPlayingIsOneStall() {
    var never = opened()
    never.buffering(1)
    expect(never.stats.stalls == 0, "buffering before the first picture is not a stall")
    var r = opened()
    play(&r, from: 1, to: 5)
    r.buffering(5.5)
    r.buffering(5.8)
    expect(r.stats.stalls == 1, "repeated buffering is one stall")
    feed(&r, 6, pos: 6000)
    expect(near(r.stats.stalledSeconds, 0.5), "its time: \(r.stats.stalledSeconds)")
}

// MARK: - Buffer

func testBufferLevels() {
    var fresh = opened()
    expect(fresh.bufferLevel == 0, "starts at level 0")
    expect(TamixLiveRecovery.quickStartCachingMs == 0, "the quick start is off")
    expect(fresh.cachingMs == 10_000, "first opening: the full 10 s")
    play(&fresh, from: 1, to: 3)
    expect(fresh.cachingMs == 10_000, "once it played: 10 s")
    var asked = TamixLiveRecovery(memory: TamixLiveBufferMemory(level: 1, calm: 0))
    asked.opened(0)
    expect(asked.cachingMs == 15_000, "a device at level 1 starts with 15 s")
    let top = TamixLiveRecovery(memory: TamixLiveBufferMemory(level: 2, calm: 0))
    expect(top.cachingMs == 20_000, "level 2: 20 s")
    let beyond = TamixLiveRecovery(memory: TamixLiveBufferMemory(level: 9, calm: 0))
    expect(beyond.bufferLevel == 2, "a remembered level out of range is cut to the top")
}

func testTwoStopsInAMinuteRaiseTheBuffer() {
    var r = opened()
    play(&r, from: 1, to: 3)
    feed(&r, 4, pos: 3000)
    expect(r.bufferLevel == 0, "one stop: same level")
    feed(&r, 5, pos: 4000)
    feed(&r, 6, pos: 5000)
    feed(&r, 7, pos: 5000)
    expect(r.bufferLevel == 1, "second stop within 60 s: level 1")
    expect(r.cachingMs == 15_000, "the next load asks 15 s")
    expect(r.stats.bufferLevel == 1, "telemetry has it")
    expect(r.memory.level == 1, "and the device remembers it")
    expect(TamixLiveRecovery(memory: r.memory).bufferLevel == 1, "the next channel starts there")
}

func testStopsAMinuteApartDoNotRaiseIt() {
    var r = opened()
    play(&r, from: 1, to: 3)
    feed(&r, 4, pos: 3000)
    play(&r, from: 5, to: 69)
    feed(&r, 70, pos: 69_000)
    expect(r.stats.stalls == 2, "two stalls: \(r.stats)")
    expect(r.bufferLevel == 0, "66 s apart: not raised")
}

func testTheSecondReloadRaisesItOnce() {
    var r = opened()
    play(&r, from: 1, to: 3)
    _ = r.dropped(4)
    expect(r.bufferLevel == 0, "first reload: same level")
    _ = r.dropped(5)
    expect(r.bufferLevel == 1, "second reload of the channel: level 1")
    _ = r.dropped(6)
    expect(r.bufferLevel == 1, "the third does not raise it again")
}

func testTheBufferStopsAtTheTopAndComesDownAfterFiveCalmMinutes() {
    var top = TamixLiveRecovery(memory: TamixLiveBufferMemory(level: 2, calm: 0))
    top.opened(0)
    play(&top, from: 1, to: 3)
    feed(&top, 4, pos: 3000)
    feed(&top, 5, pos: 4000)
    feed(&top, 6, pos: 5000)
    feed(&top, 7, pos: 5000)
    expect(top.bufferLevel == 2, "two more stops: it does not go past 20 s")

    var r = TamixLiveRecovery(memory: TamixLiveBufferMemory(level: 1, calm: 0))
    r.opened(0)
    play(&r, from: 1, to: 300)
    expect(r.bufferLevel == 1, "299 s without a stop: not yet")
    feed(&r, 301, pos: 301_000)
    expect(r.bufferLevel == 0, "300 s without a stop: one level down")
    play(&r, from: 302, to: 700)
    expect(r.bufferLevel == 0, "never below level 0")
}

func testAStopRestartsTheCalmCount() {
    var r = TamixLiveRecovery(memory: TamixLiveBufferMemory(level: 1, calm: 0))
    r.opened(0)
    play(&r, from: 1, to: 200)
    feed(&r, 201, pos: 200_000)
    feed(&r, 202, pos: 200_000)
    play(&r, from: 203, to: 501)
    expect(r.bufferLevel == 1, "299 s since the stop: not yet")
    feed(&r, 502, pos: 502_000)
    expect(r.bufferLevel == 0, "300 s since the stop: down")
}

func testTheCalmCountSurvivesAChannelChange() {
    var r = TamixLiveRecovery(memory: TamixLiveBufferMemory(level: 1, calm: 0))
    r.opened(0)
    play(&r, from: 1, to: 200)
    var next = TamixLiveRecovery(memory: r.memory)
    next.opened(0)
    play(&next, from: 1, to: 102)
    expect(next.bufferLevel == 0, "199 s + 101 s on two channels: down")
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

testHealthyChannelIsLeftAlone()
testLevelsOneTwoThree()
testASecondStopOnTheSameConnectionIsNudgedAgain()
testServerClosingOrErrorIsAStopNotAnEnd()
testThreeReloadsThenTheSignalIsGivenUp()
testAnExplicitRefusalGoesStraightToLevelFour()
testBufferLevels()
testTheFirstReloadAsksForASmallCacheAndTheNextOpeningTheFullOne()
testFaultCountersAreSummedOverReloads()
testTwoStopsInAMinuteRaiseTheBuffer()
testStopsAMinuteApartDoNotRaiseIt()
testTheSecondReloadRaisesItOnce()
testTheBufferStopsAtTheTopAndComesDownAfterFiveCalmMinutes()
testAStopRestartsTheCalmCount()
testTheCalmCountSurvivesAChannelChange()
testOnlyTheWebAnswersLevelFourWhenThereIsAnotherSignal()
testBudgetReturnsAfter30SecondsOfPlaying()
testAStopInsideRestartsTheThirtySeconds()
testBeforeTheFirstPicture()
testASecondTryThatDelivers()
testBytesBuyASlowStartUntilTwentySeconds()
testFrozenPictureWithSoundIsAStop()
testATimestampJumpWithPicturesIsNotAStop()
testWithoutPictureCountersBytesCarryTheProof()
testAStopWithDataArrivingIsVlcRefillingAndIsLeftAlone()
testARefillThatEndsNeverReloaded()
testWhenTheDataStopsToo()
testAFrozenPictureWithSoundAndDataIsStillAStop()
testAnAudioOnlyChannelIsJudgedByItsTime()
testALongGapMeansTheScreenWasAway()
testBufferingAfterPlayingIsOneStall()

print("\(checks) checks, \(failures) failed")
exit(failures == 0 ? 0 : 1)
