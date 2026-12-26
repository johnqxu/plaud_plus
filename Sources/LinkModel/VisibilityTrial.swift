// SPDX-License-Identifier: MPL-2.0
import Foundation

/// A single, opt-in passive comparison. Inputs are discovery events only.
/// The public result contains no signal identifiers or raw event times.
public struct VisibilityTrial {
    public static let settling = 2
    public static let sampling = 10
    public static let confirmation = 20
    public static let maximum = 80

    public enum Leg: Int, CaseIterable, Equatable { case open, covered, restored }
    public enum Outcome: Equatable {
        case noEvents, insufficient, controlGap, noPattern
        case possible(Int)
    }
    public struct Report: Equatable {
        public let secondsWithEvents: [Int]
        public let outcome: Outcome
    }
    public enum State: Equatable {
        case ready, waiting
        case settle(Leg, Int), sample(Leg, Int), confirm(Leg, Int)
        case finished(Report), stopped(String)

        public var busy: Bool {
            switch self {
            case .settle, .sample, .confirm, .waiting: true
            default: false
            }
        }
    }

    // One bit per second. A burst cannot substitute for sustained visibility.
    private struct Coverage {
        var bits: UInt16 = 0
        mutating func mark(_ second: Int) { bits |= 1 << second }
        var count: Int { bits.nonzeroBitCount }
        var sustained: Bool {
            count >= 6 && (bits & 0b1111).nonzeroBitCount >= 2 &&
                (bits >> (VisibilityTrial.sampling - 4)).nonzeroBitCount >= 2
        }
    }

    private struct Samples {
        private let salt = UUID()
        private var first = [Int: Coverage]()
        private var covered = Set<Int>()
        private var last = [Int: Coverage]()
        private var activity = Array(repeating: Coverage(), count: Leg.allCases.count)

        mutating func record(_ id: UUID, leg: Leg, second: Int) {
            activity[leg.rawValue].mark(second)
            // Use a fresh salt every round. Only first-leg tokens can be followed.
            var hasher = Hasher()
            hasher.combine(salt)
            hasher.combine(id)
            let token = hasher.finalize()
            switch leg {
            case .open:
                first[token, default: Coverage()].mark(second)
            case .covered:
                if first[token]?.sustained == true { covered.insert(token) }
            case .restored:
                if first[token]?.sustained == true {
                    last[token, default: Coverage()].mark(second)
                }
            }
        }

        func report() -> Report {
            let seconds = activity.map(\.count)
            let stable = last.filter { $0.value.sustained }
            let matches = stable.keys.filter { !covered.contains($0) }.count
            let outcome: Outcome
            if seconds.allSatisfy({ $0 == 0 }) {
                outcome = .noEvents
            } else if !activity[Leg.covered.rawValue].sustained {
                // Do not infer disappearance from a scan-wide gap.
                outcome = .controlGap
            } else if stable.isEmpty {
                outcome = .insufficient
            } else if matches == 0 {
                outcome = .noPattern
            } else {
                outcome = .possible(matches)
            }
            return Report(secondsWithEvents: seconds, outcome: outcome)
        }
    }

    public private(set) var state: State = .ready
    private var samples: Samples?
    private var started: ContinuousClock.Instant?
    private var phaseStart: ContinuousClock.Instant?
    private var previous: ContinuousClock.Instant?

    public init() {}

    public mutating func request() {
        guard !state.busy else { return }
        state = .waiting
    }

    public mutating func begin(at now: ContinuousClock.Instant) {
        guard state == .waiting else { return }
        samples = Samples()
        started = now
        previous = now
        phaseStart = now
        state = .settle(.open, Self.settling)
    }

    public mutating func confirm(_ leg: Leg, at now: ContinuousClock.Instant) {
        guard case .confirm(let pending, _) = state, pending == leg else { return }
        // Check the deadline even if the button event beats the next UI tick.
        tick(at: now)
        guard case .confirm = state else { return }
        phaseStart = now
        state = .settle(leg, Self.settling)
    }

    public mutating func observe(id: @autoclosure () -> UUID, at now: ContinuousClock.Instant) {
        guard case .sample(let leg, _) = state, let phaseStart, let started,
              now >= phaseStart, now < phaseStart.advanced(by: .seconds(Self.sampling)),
              now < started.advanced(by: .seconds(Self.maximum)) else { return }
        let second = Int(phaseStart.duration(to: now).components.seconds)
        samples?.record(id(), leg: leg, second: second)
    }

    public mutating func tick(at now: ContinuousClock.Instant) {
        guard let previous, let started, let phaseStart, now >= previous else { return }
        guard now < started.advanced(by: .seconds(Self.maximum)),
              previous.duration(to: now) < .seconds(2) else {
            stop("对照中断或超时，已清除本轮样本。")
            return
        }
        self.previous = now
        let elapsed = Int(phaseStart.duration(to: now).components.seconds)
        switch state {
        case .settle(let leg, _):
            if elapsed < Self.settling {
                state = .settle(leg, Self.settling - elapsed)
            } else {
                self.phaseStart = now
                state = .sample(leg, Self.sampling)
            }
        case .sample(let leg, _):
            if elapsed < Self.sampling {
                state = .sample(leg, Self.sampling - elapsed)
            } else if let next = Leg(rawValue: leg.rawValue + 1) {
                self.phaseStart = now
                state = .confirm(next, Self.confirmation)
            } else if let report = samples?.report() {
                clear()
                state = .finished(report)
            }
        case .confirm(let leg, _):
            if elapsed < Self.confirmation {
                state = .confirm(leg, Self.confirmation - elapsed)
            } else {
                stop("等待确认超时，已清除本轮样本。")
            }
        default: break
        }
    }

    public mutating func stop(_ message: String) {
        clear()
        state = .stopped(message)
    }

    private mutating func clear() {
        samples = nil
        started = nil
        phaseStart = nil
        previous = nil
    }
}
