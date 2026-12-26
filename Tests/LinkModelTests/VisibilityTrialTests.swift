// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import LinkModel

private let all = Array(0..<VisibilityTrial.sampling)
private let sparse = [0, 2, 4, 5, 7, 9]

private struct Fixture {
    let start = ContinuousClock.now
    var time = 0
    var trial = VisibilityTrial()
    var now: ContinuousClock.Instant { start.advanced(by: .seconds(time)) }

    init() {
        trial.request()
        trial.begin(at: start)
    }

    mutating func advance(_ seconds: Int) {
        for _ in 0..<seconds {
            time += 1
            trial.tick(at: now)
        }
    }

    mutating func sample(_ leg: VisibilityTrial.Leg, _ signals: [(UUID, [Int])], bursts: Int = 1) {
        if leg != .open {
            #expect(trial.state == .confirm(leg, VisibilityTrial.confirmation))
            advance(2)
            trial.confirm(leg, at: now)
        }
        advance(VisibilityTrial.settling)
        for second in all {
            #expect(trial.state == .sample(leg, VisibilityTrial.sampling - second))
            for (id, seconds) in signals where seconds.contains(second) {
                for _ in 0..<bursts { trial.observe(id: id, at: now) }
            }
            advance(1)
        }
    }

    func report() throws -> VisibilityTrial.Report {
        guard case .finished(let report) = trial.state else {
            throw Failure.didNotFinish
        }
        return report
    }
    enum Failure: Error { case didNotFinish }
}

@Test func passiveSingleWithoutPowerOrName() throws {
    var f = Fixture()
    let reference = UUID(), target = UUID()
    f.sample(.open, [(reference, all), (target, sparse)])
    f.sample(.covered, [(reference, sparse)])
    f.sample(.restored, [(reference, all), (target, all)])
    let report = try f.report()
    #expect(report.outcome == .possible(1))
    #expect(report.secondsWithEvents == [10, 6, 10])
    #expect(!f.trial.state.busy)
}

@Test func passiveMultipleSignalsRemainAnonymous() throws {
    var f = Fixture()
    let a = UUID(), b = UUID()
    f.sample(.open, [(a, all), (b, all)])
    f.sample(.covered, [(UUID(), all)])
    f.sample(.restored, [(b, sparse), (a, all)])
    #expect(try f.report().outcome == .possible(2))
}

@Test func passivePersistentAndOccasionalGaps() throws {
    var f = Fixture()
    let a = UUID(), b = UUID()
    f.sample(.open, [(a, all), (b, all)])
    f.sample(.covered, [(a, [4]), (b, all)])
    f.sample(.restored, [(a, all), (b, all)])
    #expect(try f.report().outcome == .noPattern)
}

@Test func passiveDropoutNeedsIndependentCoverage() throws {
    for control in [[], [0,2,5,7,9], [0,1,2,3,4,5]] {
        var f = Fixture()
        let target = UUID()
        f.sample(.open, [(target, all)])
        f.sample(.covered, [(UUID(), control)], bursts: 30)
        f.sample(.restored, [(target, all)])
        #expect(try f.report().outcome == .controlGap)
    }
}

@Test func passiveNoDiscoveries() throws {
    var f = Fixture()
    f.sample(.open, [])
    f.sample(.covered, [])
    f.sample(.restored, [])
    let report = try f.report()
    #expect(report.outcome == .noEvents)
    #expect(report.secondsWithEvents == [0,0,0])
}

@Test func passiveBurstAndDifferentIDsDoNotMatch() throws {
    var f = Fixture()
    let a = UUID(), b = UUID(), c = UUID()
    f.sample(.open, [(a, [0,1,9]), (b, all), (c, all), (UUID(), all)], bursts: 25)
    f.sample(.covered, [(UUID(), all)])
    f.sample(.restored, [(a, all), (b, [0,1,4,7,9]), (c, [4,5,6,7,8,9]), (UUID(), all)])
    #expect(try f.report().outcome == .insufficient)
}

@Test func passiveIgnoresActionsSettlingAndLateCallbacks() throws {
    var f = Fixture()
    let id = UUID()
    var reads = 0
    func unexpected() -> UUID { reads += 1; return id }
    f.trial.observe(id: unexpected(), at: f.now)
    f.sample(.open, [(id, all)])
    f.trial.observe(id: unexpected(), at: f.now)
    f.trial.confirm(.restored, at: f.now)
    #expect(f.trial.state == .confirm(.covered, 20))
    f.trial.confirm(.covered, at: f.now)
    f.trial.observe(id: unexpected(), at: f.now.advanced(by: .milliseconds(1999)))
    f.advance(2)
    f.trial.observe(id: unexpected(), at: f.now.advanced(by: .seconds(10)))
    let control = UUID()
    for _ in all {
        f.trial.observe(id: control, at: f.now)
        f.advance(1)
    }
    f.sample(.restored, [(id, all)])
    f.trial.observe(id: unexpected(), at: f.now)
    #expect(reads == 0)
    #expect(try f.report().outcome == .possible(1))
}

@Test func passiveCancelInEveryPhaseAndRetry() throws {
    for stage in [0, 2, 12, 13] {
        var f = Fixture()
        let id = UUID()
        f.advance(stage)
        f.trial.stop("取消")
        f.trial.begin(at: f.now)
        f.trial.confirm(.covered, at: f.now)
        f.advance(1)
        #expect(f.trial.state == .stopped("取消"))
        #expect(!f.trial.state.busy)
        f.trial.request()
        f.trial.begin(at: f.now)
        f.sample(.open, [(id, all)])
        f.trial.stop("取消")
        f.trial.request()
        f.trial.begin(at: f.now)
        f.sample(.open, [])
        f.sample(.covered, [(UUID(), all)])
        f.sample(.restored, [(id, all)])
        #expect(try f.report().outcome == .insufficient)
    }
    var trial = VisibilityTrial()
    trial.request()
    trial.stop("取消授权等待")
    trial.begin(at: .now)
    #expect(!trial.state.busy)
}

@Test func passiveTimeoutCannotBeConfirmedLate() {
    var f = Fixture()
    f.advance(12)
    f.advance(19)
    #expect(f.trial.state == .confirm(.covered, 1))
    f.trial.confirm(.covered, at: f.now.advanced(by: .seconds(1)))
    guard case .stopped = f.trial.state else { Issue.record("Late confirmation"); return }
    var g = Fixture()
    g.advance(12)
    g.trial.confirm(.covered, at: g.now)
    g.advance(12)
    #expect(g.trial.state == .confirm(.restored, 20))
    g.advance(20)
    #expect(!g.trial.state.busy)
}

@Test func passiveClockInterruption() {
    var f = Fixture()
    f.advance(4)
    f.trial.tick(at: f.now.advanced(by: .seconds(2)))
    guard case .stopped = f.trial.state else { Issue.record("Suspension was missed"); return }
}
