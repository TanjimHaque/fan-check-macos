import Foundation

public enum ControllerPhase: String, Codable {
    case system, waiting, active, testing, paused, suspended, recovering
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

    private let hardware: FanHardware
    private let journal: RecoveryJournal
    private var selection: Selection?
    private var testOwner: UInt32?
    private var testEnds: Double?
    private var park: ParkState = .initial
    private var preSpinDeadline: Double?
    private var controlled = false
    private var requests: [Int: Double] = [:]
    private var writeTimes: [Int: Double] = [:]
    private var engine = CurveEngine()
    private var sleeping = false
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
        switch command.action {
        case .status:
            return .init(state: state)
        case .system:
            selection = nil
            endTest()
            suspend(reason: nil)
        case .apply:
            guard let mode = command.mode, mode != .system, let profile = command.profile else {
                return .init(state: state, error: "Choose Fixed or Curve and provide a profile.")
            }
            guard !sleeping else { return .init(state: state, error: "Fan control is waiting for the Mac to wake.") }
            do {
                selection = Selection(mode: mode, profile: try profile.validated(), uid: user)
            } catch {
                return .init(state: state, error: error.localizedDescription)
            }
            endTest()
            engine = CurveEngine()
            if !controlled { park = .initial }
        case .test:
            guard !sleeping else { return .init(state: state, error: "Fan control is waiting for the Mac to wake.") }
            if testOwner == nil {
                testOwner = user
                testEnds = nil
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
            endTest()
            if selection?.uid != console { selection = nil }
            park = .initial
            engine = CurveEngine()
            if restoreIfNeeded() {
                status = reporting(.paused, "Cooling is managed by macOS during sleep.")
            }
        } else {
            tick(now: now, console: console)
        }
    }

    public func stop() {
        selection = nil
        endTest()
        suspend(reason: nil)
    }

    public func tick(now: Double, console: UInt32?) {
        last = hardware.sample()
        if let owner, owner != console {
            selection = nil
            endTest()
            suspend(reason: "The active user changed. macOS is managing the fans.")
            return
        }

        if !controlled && journal.pending && !restoreIfNeeded() { return }
        if sleeping { return }

        if let testEnds, now >= testEnds {
            endTest()
            if selection == nil {
                suspend(reason: nil)
                return
            }
            engine = CurveEngine()
        }

        guard owner != nil else {
            if status.phase == .recovering || status.phase == .paused || status.phase == .waiting {
                status = .system
            }
            return
        }

        guard safetyEventsAvailable, last.canControl, last.fans.map(\.id) == [0, 1],
              last.fans.allSatisfy({
                  $0.limits != nil && ($0.actual.map { (0...10000).contains($0) } ?? false) &&
                  ($0.target.map { (0...10000).contains($0) } ?? false) && $0.mode != nil
              }) else {
            suspend(reason: "Fan control is unavailable. macOS is managing the fans.")
            return
        }
        if let fault = last.thermalFault {
            suspend(reason: fault)
            return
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
            for fan in last.fans {
                guard let target = proposed[fan.id], hardware.setManual(fan: fan.id),
                      hardware.target(fan: fan.id, rpm: target) else {
                    requestDeclined(parked: parked)
                    return
                }
                requests[fan.id] = target
                writeTimes[fan.id] = now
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
                      let lastRequest = requests[fan.id], let written = writeTimes[fan.id] else {
                    requestDeclined(parked: parked)
                    return
                }
                if now - written >= 0.85, let reported = fan.target, abs(reported - lastRequest) > 100 {
                    requestDeclined(parked: parked)
                    return
                }
                if abs(lastRequest - target) >= 30 {
                    guard hardware.target(fan: fan.id, rpm: target) else {
                        requestDeclined(parked: parked)
                        return
                    }
                    requests[fan.id] = target
                    writeTimes[fan.id] = now
                }
            }
        }

        if testOwner != nil {
            if preSpinDeadline == nil && testEnds == nil { testEnds = now + 10 }
            status = reporting(.testing, "Max test is running.")
            status.secondsRemaining = testEnds.map { Int(ceil(max(0, $0 - now))) }
        } else {
            status = reporting(.active, "Your profile is active.")
        }
        status.targets = requests
    }

    private func endTest() {
        testOwner = nil
        testEnds = nil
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
        engine = CurveEngine()
        if restoreIfNeeded() {
            status = reason.map { reporting(.suspended, $0) } ?? .system
        }
    }

    @discardableResult
    private func restoreIfNeeded() -> Bool {
        controlled = false
        requests.removeAll()
        writeTimes.removeAll()
        preSpinDeadline = nil
        guard journal.pending else { return true }
        let left = hardware.restore(fan: 0)
        let right = hardware.restore(fan: 1)
        guard left, right, journal.clear() else {
            status = reporting(.recovering, "Checking that both fans return to macOS control.")
            return false
        }
        return true
    }
}
