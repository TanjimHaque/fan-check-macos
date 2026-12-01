import Foundation

public enum ControllerPhase: String, Codable {
    case system, waiting, active, testing, paused, suspended, recovering
}

public struct MaxTestResult: Codable, Equatable {
    public var passed: Bool
    public var peakRPM: [Int: Double]

    public var summary: String {
        let measurements = peakRPM.sorted { $0.key < $1.key }
            .map { "Fan \($0.key + 1) \(Int($0.value.rounded())) RPM" }
            .joined(separator: ", ")
        let outcome = passed ? "Both fans reached their test speed." : "At least one fan fell short of its test speed."
        return measurements.isEmpty ? outcome : "\(outcome) Peaks: \(measurements)."
    }
}

public struct ControllerStatus: Codable, Equatable {
    public var phase: ControllerPhase
    public var mode: ControlMode
    public var detail: String
    public var profileName: String?
    public var profileID: UUID?
    public var testRequested = false
    public var secondsRemaining: Int?
    public var targets: [Int: Double] = [:]
    public var lastTest: MaxTestResult?

    public static let system = ControllerStatus(phase: .system, mode: .system,
        detail: "macOS is managing the fans.")
}

public struct ServiceState: Codable {
    public var hardware: HardwareSnapshot
    public var control: ControllerStatus

    public init(hardware: HardwareSnapshot, control: ControllerStatus) {
        self.hardware = hardware
        self.control = control
    }
}

public struct ServiceCommand: Codable {
    public enum Action: String, Codable {
        case status, apply, system, test, cancelTest
    }
    public static let version = 1
    public var version = Self.version
    public var action: Action
    public var mode: ControlMode?
    public var profile: Profile?

    public init(_ action: Action, mode: ControlMode? = nil, profile: Profile? = nil) {
        self.action = action
        self.mode = mode
        self.profile = profile
    }
}

public struct ServiceReply: Codable {
    public var state: ServiceState
    public var error: String?

    public init(state: ServiceState, error: String? = nil) {
        self.state = state
        self.error = error
    }
}

public protocol RecoveryJournal: AnyObject {
    var pending: Bool { get }
    func arm() -> Bool
    func clear() -> Bool
}

public final class FanController {
    private struct Selection {
        var mode: ControlMode
        var profile: Profile
        var uid: UInt32
    }

    private enum ParkState {
        case initial, waiting, retried
    }

    private struct TargetWrite {
        var rpm: Double
        var confirmationDeadline: Double?
    }

    private let hardware: FanHardware
    private let journal: RecoveryJournal
    private var selection: Selection?
    private var testOwner: UInt32?
    private var testEnds: Double?
    private var testPeaks: [Int: Double] = [:]
    private var lastTest: MaxTestResult?
    private var park: ParkState = .initial
    private var preSpinDeadline: Double?
    private var controlled = false
    private var ownsRecovery = false
    private var attemptedManualInProcess = false
    private var returnedToSystemInProcess = false
    private var requests: [Int: TargetWrite] = [:]
    private var engine = CurveEngine()
    private var sleeping = false
    private var wakeDeadline: Double?
    private var safetyEventsAvailable = true
    private var last: HardwareSnapshot = .empty
    public private(set) var status = ControllerStatus.system

    public init(hardware: FanHardware, journal: RecoveryJournal) {
        self.hardware = hardware
        self.journal = journal
    }

    public var state: ServiceState { ServiceState(hardware: last, control: status) }

    public func disableWrites() { safetyEventsAvailable = false }

    private var owner: UInt32? { testOwner ?? selection?.uid }

    public func handle(_ command: ServiceCommand, user: UInt32, console: UInt32?, now: Double) -> ServiceReply {
        guard command.version == ServiceCommand.version else {
            return .init(state: state, error: "The app and helper use different versions. Reinstall together.")
        }
        guard user >= 500, user == console else {
            return .init(state: state, error: "Fan control is available to the active user on this Mac.")
        }
        reconcileConsole(console)
        switch command.action {
        case .status:
            return .init(state: state)
        case .system:
            lastTest = nil
            last = hardware.sample()
            if last.canControl && last.fans.contains(where: { $0.mode == 1 }) {
                // An explicit System selection can recover manual modes left by an earlier process.
                ownsRecovery = true
            }
            suspend(reason: nil)
        case .apply:
            guard let mode = command.mode, mode != .system, let profile = command.profile else {
                return .init(state: state, error: "Choose Fixed or Curve and provide a profile.")
            }
            guard !sleeping else { return .init(state: state, error: "Fan control is waiting for the Mac to wake.") }
            guard status.phase != .recovering else {
                return .init(state: state, error: "Wait for automatic control to be confirmed, then apply again.")
            }
            do {
                selection = Selection(mode: mode, profile: try profile.validated(), uid: user)
            } catch {
                return .init(state: state, error: error.localizedDescription)
            }
            endTest()
            lastTest = nil
            wakeDeadline = nil
            engine = CurveEngine()
            if !controlled { park = .initial }
        case .test:
            guard !sleeping else { return .init(state: state, error: "Fan control is waiting for the Mac to wake.") }
            guard status.phase != .recovering else {
                return .init(state: state, error: "Wait for automatic control to be confirmed, then start the test again.")
            }
            if testOwner == nil {
                testOwner = user
                lastTest = nil
                if !controlled { park = .initial }
            }
        case .cancelTest:
            if testOwner != nil {
                endTest()
                if selection == nil { suspend(reason: nil) }
            }
        }
        tick(now: now, console: console)
        return .init(state: state)
    }

    public func powerChanged(sleeping: Bool, console: UInt32?, now: Double) {
        self.sleeping = sleeping
        if sleeping {
            wakeDeadline = nil
            endTest()
            if selection?.uid != console { selection = nil }
            park = .initial
            engine = CurveEngine()
            if restoreIfNeeded() {
                status = reporting(.paused, "Cooling is managed by macOS during sleep.")
            }
        } else {
            hardware.reopen()
            wakeDeadline = selection == nil ? nil : now + 8
            tick(now: now, console: console)
        }
    }

    public func stop() {
        selection = nil
        endTest()
        suspend(reason: nil)
    }

    public func tick(now: Double, console: UInt32?) {
        defer { status.lastTest = lastTest }
        last = hardware.sample()
        reconcileConsole(console)

        let manualOutsideProfile = last.fans.contains { $0.mode == 1 }
        let journalNeedsRecovery = journal.pending && (!returnedToSystemInProcess || manualOutsideProfile)
        if !controlled && (ownsRecovery || journalNeedsRecovery) && !restoreIfNeeded() { return }
        if sleeping {
            status = reporting(.paused, "Cooling is managed by macOS during sleep.")
            return
        }

        guard owner != nil else {
            if status.phase == .recovering || status.phase == .paused || status.phase == .waiting {
                status = .system
            }
            return
        }

        guard safetyEventsAvailable else {
            suspend(reason: "Power notifications are unavailable. macOS is managing the fans.")
            return
        }
        if last.requiresSystemCooling {
            suspend(reason: "macOS needs to manage cooling at the current temperature.")
            return
        }
        if let wakeDeadline, now < wakeDeadline, !last.hasControlReadings {
            status = reporting(.paused, "Waiting for fresh fan and temperature readings after wake.")
            return
        }
        wakeDeadline = nil
        guard last.hasControlReadings else {
            suspend(reason: "Fan control is unavailable. macOS is managing the fans.")
            return
        }
        if testEnds != nil {
            for fan in last.fans {
                testPeaks[fan.id] = max(testPeaks[fan.id, default: 0], fan.actual ?? 0)
            }
            if let testEnds, now >= testEnds {
                let passed = last.fans.allSatisfy { fan in
                    (testPeaks[fan.id] ?? 0) >= (fan.maximum ?? .infinity) * 0.9 &&
                    fan.mode == 1 && abs((fan.target ?? 0) - (fan.maximum ?? 0)) <= 100
                }
                lastTest = MaxTestResult(passed: passed, peakRPM: testPeaks)
                endTest()
                if !passed || selection == nil {
                    suspend(reason: passed ? nil : "The max test ended and macOS is managing the fans.")
                    return
                }
                engine = CurveEngine()
            }
        }

        let parked = last.fans.contains { ($0.actual ?? 0) < 500 }
        if park == .waiting {
            if parked {
                status = reporting(.waiting, "Waiting for macOS to start the fans.")
                return
            }
            park = .retried
        }

        let proposed: [Int: Double]
        if testOwner != nil {
            proposed = Dictionary(uniqueKeysWithValues: last.fans.compactMap { fan in
                fan.limits.map { (fan.id, $0.upperBound) }
            })
        } else if let selection,
                  let targets = engine.targets(profile: selection.profile, mode: selection.mode, snapshot: last, now: now) {
            proposed = targets
        } else {
            suspend(reason: "Temperature data is unavailable. macOS is managing the fans.")
            return
        }

        if !controlled {
            guard last.fans.allSatisfy(\.automatic) else {
                suspend(reason: "Another controller may be using the fans.")
                return
            }
            guard journal.arm() else {
                suspend(reason: "Could not save the recovery state.")
                return
            }
            ownsRecovery = true
            returnedToSystemInProcess = false
            for fan in last.fans {
                attemptedManualInProcess = true
                guard let target = proposed[fan.id], hardware.setManual(fan: fan.id),
                      hardware.target(fan: fan.id, rpm: target) else {
                    requestDeclined(parked: parked)
                    return
                }
                requests[fan.id] = TargetWrite(rpm: target, confirmationDeadline: now + 2)
            }
            controlled = true
            preSpinDeadline = parked ? now + 4 : nil
            if !parked { park = .retried }
        } else {
            if parked && preSpinDeadline == nil { preSpinDeadline = now + 4 }
            if let deadline = preSpinDeadline {
                if !parked {
                    preSpinDeadline = nil
                    park = .retried
                } else if now >= deadline {
                    requestDeclined(parked: true)
                    return
                }
            }
            for fan in last.fans {
                guard fan.mode == 1, let target = proposed[fan.id],
                      var request = requests[fan.id], let reported = fan.target else {
                    requestDeclined(parked: parked)
                    return
                }
                if abs(reported - request.rpm) > 100 {
                    if let deadline = request.confirmationDeadline, now < deadline { continue }
                    requestDeclined(parked: parked)
                    return
                }
                request.confirmationDeadline = nil
                if abs(request.rpm - target) >= 30 {
                    guard hardware.target(fan: fan.id, rpm: target) else {
                        requestDeclined(parked: parked)
                        return
                    }
                    request = TargetWrite(rpm: target, confirmationDeadline: now + 2)
                }
                requests[fan.id] = request
            }
        }

        if testOwner != nil {
            if preSpinDeadline == nil && testEnds == nil { testEnds = now + 10 }
            status = reporting(.testing, "Max test is running.")
            status.secondsRemaining = testEnds.map { Int(ceil(max(0, $0 - now))) }
        } else {
            status = reporting(.active, "Your profile is active.")
        }
        status.targets = requests.mapValues(\.rpm)
    }

    private func endTest() {
        testOwner = nil
        testEnds = nil
        testPeaks.removeAll()
    }

    private func reconcileConsole(_ console: UInt32?) {
        guard let owner, owner != console else { return }
        suspend(reason: "The active user changed. macOS is managing the fans.")
    }

    private func reporting(_ phase: ControllerPhase, _ detail: String) -> ControllerStatus {
        .init(phase: phase, mode: selection?.mode ?? .system, detail: detail,
              profileName: selection?.profile.name, profileID: selection?.profile.id,
              testRequested: testOwner != nil)
    }

    private func requestDeclined(parked: Bool) {
        if parked && park == .initial {
            if restoreIfNeeded() {
                park = .waiting
                engine = CurveEngine()
                status = reporting(.waiting, "Waiting for macOS to start the fans.")
            } else {
                selection = nil
                endTest()
            }
        } else {
            suspend(reason: "The fan controller declined the request. macOS is managing the fans.")
        }
    }

    private func suspend(reason: String?) {
        selection = nil
        endTest()
        park = .initial
        wakeDeadline = nil
        engine = CurveEngine()
        if restoreIfNeeded() {
            status = reason.map { reporting(.suspended, $0) } ?? .system
        }
    }

    @discardableResult
    private func restoreIfNeeded() -> Bool {
        controlled = false
        requests.removeAll()
        preSpinDeadline = nil
        guard ownsRecovery || journal.pending else { return true }
        ownsRecovery = true
        // Retain durable recovery until a fresh connection confirms that both writes took effect.
        guard journal.pending || journal.arm() else {
            status = reporting(.recovering, "Could not save the recovery state. Checking both fans.")
            let left = hardware.restore(fan: 0)
            let right = hardware.restore(fan: 1)
            _ = left && right
            return false
        }
        let left = hardware.restore(fan: 0)
        let right = hardware.restore(fan: 1)
        let verified = hardware.readFansIndependently()
        guard left, right, verified.map(\.id) == [0, 1], verified.allSatisfy(\.automatic) else {
            status = reporting(.recovering, "Checking that both fans return to macOS control.")
            return false
        }
        // A process that issued manual writes can verify a live handoff, but only a new
        // process can verify the state after the original connection has been torn down.
        if !attemptedManualInProcess && !journal.clear() {
            status = reporting(.recovering, "Checking that both fans return to macOS control.")
            return false
        }
        returnedToSystemInProcess = attemptedManualInProcess
        ownsRecovery = false
        return true
    }
}
