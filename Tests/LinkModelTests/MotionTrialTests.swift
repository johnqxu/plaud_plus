// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import LinkModel

private func feed(_ test: inout MotionTrial, _ id: UUID, _ levels: [Int], count: Int = 8) {
    for (leg, value) in levels.enumerated() {
        for sample in 0..<count {
            let time = leg * MotionTrial.legSeconds + MotionTrial.moveSeconds + sample
            test.observe(id: id, rssi: value, elapsed: Double(time))
        }
    }
}

@Test func motionBoundaries() {
    #expect(MotionTrial.Step(elapsed: -1) == nil)
    #expect(MotionTrial.Step(elapsed: 0)?.remaining == 5)
    #expect(MotionTrial.Step(elapsed: 4.99)?.moving == true)
    #expect(MotionTrial.Step(elapsed: 5)?.remaining == 8)
    #expect(MotionTrial.Step(elapsed: 12.99)?.remaining == 1)
    #expect(MotionTrial.Step(elapsed: 13)?.leg == 1)
    #expect(MotionTrial.Step(elapsed: 18)?.moving == false)
    #expect(MotionTrial.Step(elapsed: 26)?.leg == 2)
    #expect(MotionTrial.Step(elapsed: 39) == nil)
}

@Test func transitionAndInvalidValuesDoNotReadIDs() {
    var test = MotionTrial()
    var reads = 0
    func peer() -> UUID { reads += 1; return UUID() }
    for time: Double in [-1, 0, 4.99, 14, 29, 39, 50] {
        test.observe(id: peer(), rssi: -32, elapsed: time)
    }
    let empty = test.finish()
    #expect(empty == .noEvents)
    test = MotionTrial()
    for invalid in [127, -127, -111, 0, 3, 1000] {
        test.observe(id: peer(), rssi: invalid, elapsed: 7)
    }
    let invalid = test.finish()
    #expect(reads == 0)
    #expect(invalid == .insufficient)
}

@Test func motionAnonymousWithOutliers() {
    var test = MotionTrial()
    let id = UUID()
    feed(&test, id, [-41, -69, -43])
    feed(&test, UUID(), [-25, -25, -25])
    for _ in 0..<100 {
        test.observe(id: id, rssi: -100, elapsed: 6.2)
        test.observe(id: id, rssi: -12, elapsed: 19)
        test.observe(id: id, rssi: -98, elapsed: 30.9)
    }
    let result = test.finish()
    #expect(result == .single(drop: 28, rebound: 26))
    #expect(!test.active)
    let repeated = test.finish()
    #expect(repeated == nil)
}

@Test func weakOneWayOrUnstableSignals() {
    var test = MotionTrial()
    feed(&test, UUID(), [-41, -44, -41])
    feed(&test, UUID(), [-41, -63, -63])
    feed(&test, UUID(), [-65, -39, -68])
    feed(&test, UUID(), [-25, -75, -45])
    let noisy = UUID()
    for second in 5...12 {
        for (index, center) in [-42, -70, -43].enumerated() {
            test.observe(id: noisy, rssi: center + (second.isMultiple(of: 2) ? 11 : -11),
                         elapsed: Double(second + 13 * index))
        }
    }
    let result = test.finish()
    #expect(result == .noPattern)
}

@Test func burstOrSplitIDsInsufficient() {
    var test = MotionTrial()
    let id = UUID()
    for _ in 0..<50 { feed(&test, id, [-25, -70, -26], count: 3) }
    feed(&test, UUID(), [-43, -76])
    feed(&test, UUID(), [0, 0, -44])
    let result = test.finish()
    #expect(result == .insufficient)
}

@Test func multipleMatchesHaveNoWinner() {
    var test = MotionTrial()
    feed(&test, UUID(), [-26, -79, -26])
    feed(&test, UUID(), [-65, -80, -62], count: 4)
    let result = test.finish()
    #expect(result == .ambiguous(count: 2))
}

@Test func cancelledTestAndRetryCannotShareHistory() {
    var test = MotionTrial()
    let id = UUID()
    feed(&test, id, [-40, -73])
    test.cancel()
    feed(&test, id, [-40, -73, -41])
    let first = test.finish()
    #expect(first == nil)
    test = MotionTrial()
    feed(&test, id, [0, 0, -41])
    let retry = test.finish()
    #expect(retry == .insufficient)
}

@Test func interruptedClockDiscardsTrialAndLateCallbacks() {
    var session = MotionSession()
    let now = ContinuousClock.now
    session.request()
    session.stop("取消等待")
    session.begin(at: now)
    #expect(!session.state.busy)
    session.request()
    session.begin(at: now)
    session.tick(at: now.advanced(by: .seconds(4)))
    guard case .stopped = session.state else { Issue.record("Expected interruption"); return }
    var reads = 0
    func lateID() -> UUID { reads += 1; return UUID() }
    session.observe(id: lateID(), rssi: -47, at: now.advanced(by: .seconds(7)))
    #expect(reads == 0)
    session.request()
    session.begin(at: now)
    session.stop("测试已取消")
    session.tick(at: now.advanced(by: .seconds(39)))
    #expect(session.state == .stopped("测试已取消"))
}

@Test func timeBoundSessionCollectsOnlySteadyPeriods() {
    var session = MotionSession()
    let now = ContinuousClock.now
    let id = UUID()
    session.request()
    session.begin(at: now)
    for second in 0...39 {
        let timestamp = now.advanced(by: .seconds(second))
        session.tick(at: timestamp)
        guard second < 39 else { break }
        #expect(session.state.busy)
        let moving = second % 13 < 5
        let value = moving ? -100 : [-39, -65, -42][second / 13]
        session.observe(id: id, rssi: value, at: timestamp)
    }
    #expect(session.state == .finished(.single(drop: 26, rebound: 23)))
    #expect(!session.state.busy)
    session.request()
    session.begin(at: now)
    for second in 0...39 { session.tick(at: now.advanced(by: .seconds(second))) }
    #expect(session.state == .finished(.noEvents))
}
