import CSMC
import CommonCrypto
import Darwin
import FanCore
import Foundation
import SystemConfiguration

private final class CPUWorkload: @unchecked Sendable {
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var stopped = false

    init() {
        for _ in 0..<min(8, ProcessInfo.processInfo.activeProcessorCount) {
            DispatchQueue.global(qos: .userInitiated).async(group: group) { [self] in
                var input = [UInt8](repeating: 0, count: 16_384)
                var output = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
                while isRunning {
                    for _ in 0..<32 {
                        _ = CC_SHA512(&input, CC_LONG(input.count), &output)
                        input[0] = output[0]
                    }
                }
            }
        }
    }

    private var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !stopped
    }

    func finish() {
        lock.lock()
        stopped = true
        lock.unlock()
        group.wait()
    }
}

/// Opt-in maintenance check. Only the local administrator can run it with the installed service stopped.
final class HardwareAcceptance {
    private enum CheckError: LocalizedError {
        case failed(String)
        var errorDescription: String? {
            switch self { case .failed(let message): return message }
        }
    }

    private let hardware = SMCFanHardware(allowsWrites: true)
    private let journal = DiskJournal()
    private var controller: FanController!
    private let uid: UInt32
    private var sleptInSystem = false
    private var woke = false
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    private static func consoleUser() -> UInt32? {
        var uid: uid_t = 0
        guard let name = SCDynamicStoreCopyConsoleUser(nil, &uid, nil) as String?,
              name != "loginwindow", uid >= 500 else { return nil }
        return uid
    }

    private init(uid: UInt32) {
        self.uid = uid
        controller = FanController(hardware: hardware, journal: journal)
    }

    static func run() -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        guard geteuid() == 0, SMCFanHardware.model == SMCFanHardware.initialModel,
              let uid = consoleUser(), let lock = ControllerLock() else {
            fputs("Use the hardware verification script from the local administrator session.\n", stderr)
            return 1
        }
        defer { withExtendedLifetime(lock) {} }
        let check = HardwareAcceptance(uid: uid)
        let powerEvents = fc_watch_power({ context, sleeping in
            guard let context else { return }
            Unmanaged<HardwareAcceptance>.fromOpaque(context).takeUnretainedValue().powerEvent(sleeping: sleeping)
        }, Unmanaged.passUnretained(check).toOpaque())
        guard powerEvents else {
            fputs("Could not register for macOS power notifications.\n", stderr)
            return 1
        }
        let signals = [SIGTERM, SIGINT, SIGQUIT].map { signalNumber -> DispatchSourceSignal in
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler {
                check.controller.stop()
                exit(1)
            }
            source.resume()
            return source
        }
        defer {
            check.controller.stop()
            withExtendedLifetime(signals) {}
        }
        do {
            try check.exercise()
            return 0
        } catch {
            fputs("Hardware check failed: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private func require(_ condition: Bool, _ label: String) throws {
        if !condition { throw CheckError.failed(label) }
    }

    private func tick() {
        controller.tick(now: now, console: Self.consoleUser())
    }

    private func wait(seconds: Double, until condition: () -> Bool) -> Bool {
        let deadline = now + seconds
        repeat {
            tick()
            if condition() { return true }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.25))
        } while now < deadline
        return false
    }

    private var bothInSystem: Bool {
        let fans = hardware.sample().fans
        return fans.count == 2 && fans.allSatisfy(\.automatic) && !journal.pending
    }

    private func command(_ command: ServiceCommand) throws {
        let reply = controller.handle(command, user: uid, console: Self.consoleUser(), now: now)
        if let error = reply.error { throw CheckError.failed(error) }
    }

    private func applyFixed() throws {
        var profile = Profile.presets[1]
        profile.linked = false
        profile.left.fixedRPM = 2200
        profile.right.fixedRPM = 2600
        try command(.init(.apply, mode: .fixed, profile: profile))
    }

    private func tracks(_ expected: [Int: Double], tolerance: Double = 250) -> Bool {
        let found = hardware.sample().fans
        return found.count == 2 && found.allSatisfy { reading in
            guard let target = expected[reading.id], let actual = reading.actual,
                  let reported = reading.target else { return false }
            return reading.mode == 1 && abs(reported - target) <= 100 && abs(actual - target) <= tolerance
        }
    }

    private func powerEvent(sleeping: Bool) {
        settlePowerChange(controller, sleeping: sleeping, console: Self.consoleUser())
        if sleeping {
            sleptInSystem = bothInSystem && controller.status.phase == .paused
            if sleptInSystem { print("PASS actual sleep notification returned both fans to macOS") }
        } else {
            woke = true
        }
    }

    private func waitForSpinning() throws {
        let spinning = { self.hardware.sample().fans.filter { ($0.actual ?? 0) >= 500 }.count == 2 }
        if spinning() { return }

        print("Fans are parked. Giving macOS up to 65 seconds to start them during a CPU workload.")
        let workload = CPUWorkload()
        defer { workload.finish() }
        try require(wait(seconds: 65) {
            spinning() || self.hardware.sample().requiresSystemCooling
        } && spinning() && !hardware.sample().requiresSystemCooling,
            "Both fans must be spinning under macOS at ordinary temperatures to run this check.")
    }

    private func exercise() throws {
        tick()
        try require(bothInSystem, "Start from macOS fan control and close other fan utilities.")
        try waitForSpinning()

        try applyFixed()
        try require(wait(seconds: 12) { self.tracks([0: 2200, 1: 2600]) }, "Fixed RPM did not track the requested targets.")
        print("PASS fixed control tracked 2,200 and 2,600 RPM")

        var profile = Profile.presets[1]
        profile.linked = false
        profile.response.hysteresis = 0
        profile.response.cooldown = 0
        profile.response.riseRate = 3000
        profile.response.fallRate = 2000
        profile.left.points = [.init(25, 22), .init(80, 40)]
        profile.right.points = [.init(25, 34), .init(80, 55)]
        try command(.init(.apply, mode: .curve, profile: profile))
        try require(wait(seconds: 12) {
            let snapshot = self.hardware.sample()
            guard let temperature = snapshot.temperature(.hottest) else { return false }
            let expected = Dictionary(uniqueKeysWithValues: snapshot.fans.compactMap { reading in
                reading.limits.map { limits in
                    (reading.id, limits.lowerBound + (limits.upperBound - limits.lowerBound) *
                     profile.setting(for: reading.id).speed(at: temperature))
                }
            })
            return self.controller.status.mode == .curve && self.tracks(expected, tolerance: 350)
        }, "The physical fans did not track the editable temperature curve.")
        print("PASS independent curve targets matched the live temperature")

        try command(.init(.test))
        try require(wait(seconds: 14) {
            self.controller.status.lastTest?.passed == true && self.controller.status.mode == .curve
        }, "Both fans did not pass the timed maximum test and restore the curve.")
        if let test = controller.status.lastTest { print("PASS \(test.summary)") }

        // The caller has explicitly authorized a short sleep and will wake the Mac.
        print("The Mac will sleep now. Wake it with a key after the display turns off.")
        let sleep = Process()
        sleep.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        sleep.arguments = ["sleepnow"]
        try sleep.run()
        sleep.waitUntilExit()
        try require(sleep.terminationStatus == 0, "macOS declined the sleep command.")
        try require(wait(seconds: 30) { self.woke && self.sleptInSystem },
                    "The actual sleep and wake notifications were not observed.")
        try require(wait(seconds: 15) {
            self.controller.status.phase == .active && self.controller.status.mode == .curve &&
            self.hardware.sample().fans.allSatisfy { $0.mode == 1 }
        }, "The same user's curve did not resume after wake.")
        print("PASS same-user profile resumed after actual wake")

        try command(.init(.system))
        try require(wait(seconds: 5) { self.bothInSystem }, "Could not confirm System control.")
        print("PASS explicit System control restored both fans")

        try applyFixed()
        try require(wait(seconds: 12) { self.tracks([0: 2200, 1: 2600]) } && journal.pending,
                    "Could not prepare the interrupted-helper recovery check.")
        print("PASS journal armed with both fans in manual mode. Interrupting this test helper.")
        // The script restarts launchd immediately so the installed helper must recover the journal.
        kill(getpid(), SIGKILL)
    }
}
