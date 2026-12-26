// SPDX-License-Identifier: MPL-2.0
import Foundation

/// A movement pattern is never a device identity. No peer handle leaves this type.
public struct MotionTrial {
    public static let moveSeconds = 5
    public static let sampleSeconds = 8
    public static let legSeconds = moveSeconds + sampleSeconds
    public static let duration = legSeconds * 3
    private static let minimumBins = 4

    public struct Step: Equatable {
        public let leg: Int
        public let moving: Bool
        public let remaining: Int

        public init?(elapsed: TimeInterval) {
            guard elapsed >= 0, elapsed < Double(MotionTrial.duration) else { return nil }
            leg = Int(elapsed) / MotionTrial.legSeconds
            let offset = Int(elapsed) % MotionTrial.legSeconds
            moving = offset < MotionTrial.moveSeconds
            remaining = (moving ? MotionTrial.moveSeconds : MotionTrial.legSeconds) - offset
        }
    }

    public enum Result: Equatable {
        case noEvents, insufficient, noPattern
        case single(drop: Int, rebound: Int)
        case ambiguous(count: Int)
    }

    /// Failure counters only. No identifiers, per-signal readings, or history.
    public struct Summary: Equatable {
        public fileprivate(set) var legCoverage = [0, 0, 0]
        public fileprivate(set) var incomplete = 0
        public fileprivate(set) var unstable = 0
        public fileprivate(set) var inconsistent = 0
        public fileprivate(set) var weakChange = 0
        public var complete: Int { unstable + inconsistent + weakChange }
    }
    public private(set) var summary: Summary?

    // Keep only short-lived, one-second bins. A burst of duplicate callbacks must
    // not give one second more weight than another or pass the coverage test.
    private struct Trace {
        var bins: [Int: [Int]] = [:]

        mutating func append(_ value: Int, second: Int) {
            if (bins[second]?.count ?? 0) < 32 { bins[second, default: []].append(value) }
        }

        func levels(leg: Int) -> [Double] {
            let start = leg * MotionTrial.legSeconds + MotionTrial.moveSeconds
            return (start..<(start + MotionTrial.sampleSeconds)).compactMap { second in
                guard let values = bins[second] else { return nil }
                return median(values.map(Double.init))
            }
        }
    }

    private var traces: [UUID: Trace] = [:]
    private var received = false
    public private(set) var active = true

    public init() {}

    public mutating func observe(id: @autoclosure () -> UUID, rssi: Int, elapsed: TimeInterval) {
        guard active, let step = Step(elapsed: elapsed), !step.moving else { return }
        received = true
        guard (-110 ... -1).contains(rssi) else { return }
        traces[id(), default: Trace()].append(rssi, second: Int(elapsed))
    }

    public mutating func cancel() {
        traces.removeAll(keepingCapacity: false)
        active = false
        received = false
    }

    public mutating func finish() -> Result? {
        guard active else { return nil }
        defer { cancel() }
        guard received else { return .noEvents }
        var counters = Summary()
        var matches = 0
        var result: Result = .noPattern
        for trace in traces.values {
            let legs = (0..<3).map { trace.levels(leg: $0) }
            for index in legs.indices where legs[index].count >= Self.minimumBins {
                counters.legCoverage[index] += 1
            }
            guard legs.allSatisfy({ $0.count >= Self.minimumBins }) else {
                counters.incomplete += 1
                continue
            }
            let centers = legs.map(median)
            let spread = zip(legs, centers).map { values, center in
                median(values.map { abs($0 - center) })
            }
            let drop = centers[0] - centers[1]
            let rebound = centers[2] - centers[1]
            // Conservative heuristics, not a distance estimate or a model signature.
            // Count only the first failed test per trace; the thresholds are unchanged.
            guard let worst = spread.max(), worst <= 5 else {
                counters.unstable += 1
                continue
            }
            guard drop > 0, rebound > 0, abs(centers[0] - centers[2]) <= 8 else {
                counters.inconsistent += 1
                continue
            }
            guard min(drop, rebound) >= max(10, 3 * worst) else {
                counters.weakChange += 1
                continue
            }
            matches += 1
            result = .single(drop: Int(drop.rounded()), rebound: Int(rebound.rounded()))
        }
        if matches > 1 { return .ambiguous(count: matches) }
        if matches == 1 { return result }
        summary = counters
        return counters.complete > 0 ? .noPattern : .insufficient
    }
}

private func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    let mid = sorted.count / 2
    return (sorted[mid] + sorted[(sorted.count - 1) / 2]) / 2
}

/// Drives prompts and samples from the same monotonic clock. A long interruption
/// invalidates the trial because the user may have missed a movement cue.
public struct MotionSession {
    public enum State: Equatable {
        case ready, waiting, running(MotionTrial.Step), finished(MotionTrial.Result), stopped(String)
        public var busy: Bool {
            switch self {
            case .waiting, .running: true
            default: false
            }
        }
    }

    public private(set) var state: State = .ready
    public private(set) var summary: MotionTrial.Summary?
    private var trial: MotionTrial?
    private var start: ContinuousClock.Instant?
    private var lastTick: ContinuousClock.Instant?

    public init() {}

    public mutating func request() {
        guard !state.busy else { return }
        summary = nil
        state = .waiting
    }

    public mutating func begin(at now: ContinuousClock.Instant) {
        guard state == .waiting, let first = MotionTrial.Step(elapsed: 0) else { return }
        start = now
        lastTick = now
        trial = MotionTrial()
        state = .running(first)
    }

    public mutating func stop(_ message: String) {
        clear()
        summary = nil
        state = .stopped(message)
    }

    private mutating func clear() {
        trial = nil
        start = nil
        lastTick = nil
    }

    public mutating func tick(at now: ContinuousClock.Instant) {
        guard let lastTick, let elapsed = elapsed(at: now) else { return }
        guard lastTick.duration(to: now) < .seconds(2) else {
            stop("测试中断或超时，已清除样本。请保持窗口可见后重试。")
            return
        }
        self.lastTick = now
        if let step = MotionTrial.Step(elapsed: elapsed) {
            state = .running(step)
        } else if let result = trial?.finish() {
            summary = trial?.summary
            clear()
            state = .finished(result)
        }
    }

    public mutating func observe(id: @autoclosure () -> UUID, rssi: Int, at now: ContinuousClock.Instant) {
        // A callback may beat the next UI tick after a transition. Both the
        // published prompt and the sample timestamp must belong to this hold.
        guard case .running(let prompt) = state, !prompt.moving,
              let elapsed = elapsed(at: now),
              let sample = MotionTrial.Step(elapsed: elapsed),
              !sample.moving, sample.leg == prompt.leg else { return }
        trial?.observe(id: id(), rssi: rssi, elapsed: elapsed)
    }

    private func elapsed(at now: ContinuousClock.Instant) -> TimeInterval? {
        guard let start, now >= start else { return nil }
        let delta = start.duration(to: now).components
        return Double(delta.seconds) + Double(delta.attoseconds) / 1e18
    }
}
