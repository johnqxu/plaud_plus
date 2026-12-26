// SPDX-License-Identifier: MPL-2.0
import Foundation
import LinkModel
import Testing

// A discovery can arrive just before the 100 ms prompt refresh. Those three
// readings cannot be treated as stationary while the prompt still says move.
@Test func promptBoundaryDoesNotSupplyMissingFourthBin() {
    var session = MotionSession()
    let start = ContinuousClock.now
    let id = UUID()
    session.request()
    session.begin(at: start)
    for second in 0...39 {
        let moment = start.advanced(by: .seconds(second))
        let legOffset = second % 13
        if legOffset == 5 {
            session.tick(at: moment.advanced(by: .milliseconds(-50)))
            guard case .running(let step) = session.state, step.moving else {
                Issue.record("Expected movement prompt"); return
            }
            session.observe(id: id, rssi: [-40, -60, -40][second/13],
                            at: moment.advanced(by: .milliseconds(10)))
        }
        session.tick(at: moment.advanced(by: .milliseconds(50)))
        if [6, 9, 12].contains(legOffset) {
            session.observe(id: id, rssi: [-40, -60, -40][second/13],
                            at: moment.advanced(by: .milliseconds(350)))
        }
    }
    #expect(session.state == .finished(.insufficient))
}

private func record(_ trial: inout MotionTrial, _ segments: [[Int]], copies: Int = 1) {
    let id = UUID()
    for (leg, readings) in segments.enumerated() {
        for (offset, reading) in readings.enumerated() {
            for copy in 0..<copies {
                trial.observe(id: id, rssi: reading,
                              elapsed: Double(5 + leg * 13 + offset) + Double(copy) / Double(copies))
            }
        }
    }
}

private func steady(_ rssi: Int) -> [Int] { Array(repeating: rssi, count: 8) }

@Test func incompleteTargetCanBeMaskedByBackground() {
    var trial = MotionTrial()
    record(&trial, [steady(-47), [-70, 127, -68, 127, -69], steady(-48)], copies: 12)
    record(&trial, [steady(-65), steady(-65), steady(-65)])
    let outcome = trial.finish()
    #expect(outcome == .noPattern)
}

@Test func smallCoherentChangeStillFailsThreshold() {
    var trial = MotionTrial()
    record(&trial, [steady(-51), steady(-60), steady(-50)])
    let outcome = trial.finish()
    #expect(outcome == .noPattern)
}

@Test func persistentAttenuationCanMimicMotion() {
    // A stationary source shadowed in the middle leg is indistinguishable
    // from actual movement if both generate the same RSSI values.
    var trial = MotionTrial()
    record(&trial, [[-52,-53,-54,-53,-55,-54,-53,-52],
                    [-71,-72,-72,-70,-69,-71,-71,-74],
                    [-55,-53,-52,-55,-56,-54,-53,-54]])
    let outcome = trial.finish()
    #expect(outcome == .single(drop: 18, rebound: 17))
}

@Test func delayedMovementReducesMeasuredDifference() {
    var trial = MotionTrial()
    record(&trial, [steady(-40), [-40,-41,-45,-46,-49,-55,-60,-61], steady(-41)])
    let outcome = trial.finish()
    #expect(outcome == .noPattern)
}

@Test func thresholdAndMedianDeviationBoundaries() {
    var trial = MotionTrial()
    record(&trial, [steady(-46), steady(-56), steady(-46)])
    let atMinimum = trial.finish()
    #expect(atMinimum == .single(drop: 10, rebound: 10))
    trial = MotionTrial()
    record(&trial, [steady(-41), [-52,-60,-52,-60,-52,-60,-52,-60], steady(-45)])
    let belowAdaptive = trial.finish()
    #expect(belowAdaptive == .noPattern)
    trial = MotionTrial()
    record(&trial, [steady(-41), [-51,-61,-51,-61,-51,-61,-51,-61], steady(-41)])
    let atAdaptive = trial.finish()
    #expect(atAdaptive == .single(drop: 15, rebound: 15))
}

@Test func anonymousCountsSeparateCoverageAndFirstFailedCondition() throws {
    var trial = MotionTrial()
    // One incomplete trace, three well-covered but separately rejected traces.
    record(&trial, [steady(-42), [-70,-69,-71], steady(-40)])
    record(&trial, [steady(-42), [-58,-71,-60,-72,-59,-73,-60,-74], steady(-42)])
    record(&trial, [steady(-47), steady(-69), steady(-58)])
    record(&trial, [steady(-47), steady(-55), steady(-46)])
    let result = trial.finish()
    #expect(result == .noPattern)
    let summary = try #require(trial.summary)
    #expect(summary.legCoverage == [4, 3, 4])
    #expect(summary.incomplete == 1)
    #expect(summary.complete == 3)
    #expect(summary.unstable == 1)
    #expect(summary.inconsistent == 1)
    #expect(summary.weakChange == 1)
}

@Test func equalPerLegCoverageDoesNotImplySameSource() throws {
    var trial = MotionTrial()
    record(&trial, [steady(-40), steady(-65), []])
    record(&trial, [[], [], steady(-42)])
    let outcome = trial.finish()
    #expect(outcome == .insufficient)
    let summary = try #require(trial.summary)
    #expect(summary.legCoverage == [1, 1, 1])
    #expect(summary.complete == 0)
    #expect(summary.incomplete == 2)
}

@Test func invalidOnlyAndNoEventsRemainDistinct() throws {
    var trial = MotionTrial()
    record(&trial, [steady(127), steady(-127), steady(0)])
    let outcome = trial.finish()
    #expect(outcome == .insufficient)
    let summary = try #require(trial.summary)
    #expect(summary.legCoverage == [0,0,0])
    #expect(summary.incomplete == 0)
    trial = MotionTrial()
    let empty = trial.finish()
    #expect(empty == .noEvents)
    #expect(trial.summary == nil)
}

@Test func sessionPublishesOnlyFinalSummaryAndClearsOnRetry() {
    let start = ContinuousClock.now
    let id = UUID()
    var session = MotionSession()
    session.request()
    session.begin(at: start)
    for second in 0..<39 {
        let moment = start.advanced(by: .seconds(second))
        session.tick(at: moment)
        session.observe(id: id, rssi: -51, at: moment)
        #expect(session.summary == nil)
    }
    session.tick(at: start.advanced(by: .seconds(39)))
    #expect(session.state == .finished(.noPattern))
    #expect(session.summary?.inconsistent == 1)
    session.request()
    #expect(session.summary == nil)
    session.stop("取消")
    #expect(session.summary == nil)
}

@Test func earlyTransitionCanAlsoHideAThresholdMatch() {
    // Same inputs, compared with the old timestamp-only admission rule.
    let id = UUID()
    let start = ContinuousClock.now
    var oldTiming = MotionTrial()
    var session = MotionSession()
    session.request()
    session.begin(at: start)
    let levels = [[-43,-42,-40,-40],[-50,-51,-51,-52],[-41,-40,-42,-41]]
    for second in 0...39 {
        let moment = start.advanced(by: .seconds(second))
        if second == 5 {
            session.tick(at: moment.advanced(by: .milliseconds(-50)))
            session.observe(id: id, rssi: -63, at: moment.advanced(by: .milliseconds(10)))
            oldTiming.observe(id: id, rssi: -63, elapsed: 5.01)
        }
        session.tick(at: moment.advanced(by: .milliseconds(50)))
        if let bin = [6,8,10,12].firstIndex(of: second % 13) {
            let signal = levels[second / 13][bin]
            session.observe(id: id, rssi: signal, at: moment.advanced(by: .milliseconds(100)))
            oldTiming.observe(id: id, rssi: signal, elapsed: Double(second) + 0.1)
        }
    }
    let before = oldTiming.finish()
    #expect(before == .noPattern)
    #expect(session.state == .finished(.single(drop: 10, rebound: 10)))
}
